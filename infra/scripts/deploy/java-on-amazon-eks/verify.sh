#!/bin/bash
# =============================================================================
# verify.sh — end-of-bootstrap checks for the java-on-amazon-eks environment.
#
# Each check names what a participant would hit if it failed. Waits for the things
# that are legitimately still provisioning when the platform installs finish (the
# app's ALB, the sensor's first measurement, the Grafana dashboard); everything else
# must already be there.
# Exit 1 on the first hard failure so the bootstrap signals FAILURE, not a green stack
# with a broken session.
# =============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/retry.sh"
[ -f /etc/profile.d/workshop.sh ] && source /etc/profile.d/workshop.sh

APP_NS="unicorn-store-spring"
ENV_DIR="${HOME}/environment"
FAIL=0
fail() { log_error "$*"; FAIL=1; }

# 1. Application answers through the ALB (the load script needs it).
log_info "Waiting for the application's ALB..."
URL=""
for _ in $(seq 1 60); do
  HOST="$(kubectl -n "${APP_NS}" get ingress "${APP_NS}" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
  if [ -n "${HOST}" ] && [ "$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 "http://${HOST}/actuator/health" || true)" = "200" ]; then
    URL="http://${HOST}"; break
  fi
  sleep 5
done
[ -n "${URL}" ] && log_success "Application: ${URL}" || fail "Application not reachable through the ALB after 5 min"

# The workshop NodePool is pinned to one instance family (nodepool-pin.sh) and the app runs on it.
FAMILY="${INSTANCE_FAMILY:-m6a}"
kubectl get nodepool "${NODEPOOL:-workshop}" -o json 2>/dev/null \
  | jq -e --arg fam "${FAMILY}" '.spec.template.spec.requirements[]
      | select(.key == "eks.amazonaws.com/instance-family" and .values == [$fam])' >/dev/null 2>&1 \
  && log_success "NodePool ${NODEPOOL:-workshop} pinned to ${FAMILY}" \
  || fail "NodePool ${NODEPOOL:-workshop} not pinned to ${FAMILY} (nodepool-pin.sh)"
NODES="$(kubectl -n "${APP_NS}" get pods -l app="${APP_NS}" -o jsonpath='{.items[*].spec.nodeName}' 2>/dev/null || true)"
[ -n "${NODES}" ] || fail "no ${APP_NS} pod scheduled"
for n in $(echo "${NODES}" | tr ' ' '\n' | sort -u); do
  f="$(kubectl get node "${n}" -o jsonpath='{.metadata.labels.eks\.amazonaws\.com/instance-family}' 2>/dev/null || true)"
  [ "${f}" = "${FAMILY}" ] && log_success "App node ${n} is ${FAMILY}" || fail "App node ${n} is ${f:-unknown}, not ${FAMILY} (nodepool-pin.sh)"
done

# 2. Starting-point repo and files the pages rely on.
[ -d "${ENV_DIR}/${APP_NS}/.git" ] || fail "${ENV_DIR}/${APP_NS} is not a git repo"
git -C "${ENV_DIR}/${APP_NS}" log --format=%s -n 1 2>/dev/null | grep -q "^Starting point" \
  && log_success "Starting-point commit present" || fail "starting-point commit missing"
for f in k8s/deployment.yaml scripts/load.sh scripts/build.sh AGENTS.md; do
  [ -f "${ENV_DIR}/${APP_NS}/${f}" ] || fail "missing ${f} in the participant repo"
done
grep -q "org.crac" "${ENV_DIR}/${APP_NS}/pom.xml" && fail "pom.xml still carries org.crac (de-spoil failed)"
grep -q "perf-profile/sidecar" "${ENV_DIR}/${APP_NS}/k8s/deployment.yaml" && fail "deployment.yaml already carries the profiler label"

# 3. Prebuilt fallback tags.
for tag in aot-prebuilt crac-prebuilt; do
  aws ecr describe-images --repository-name "${APP_NS}" --image-ids imageTag="${tag}" >/dev/null 2>&1 \
    || fail "ECR ${APP_NS}:${tag} missing"
done

# 4. Platform: profiler policy and its image, boost controller, sensor.
kubectl get mutatingpolicy inject-perf-profiler >/dev/null 2>&1 && log_success "Sidecar inject policy present" || fail "MutatingPolicy inject-perf-profiler missing"
PROFILER_IMAGE="$(kubectl get mutatingpolicy inject-perf-profiler -o json 2>/dev/null | grep -o '[^" ]*/perf-profiler@sha256:[0-9a-f]*' | head -1 || true)"
[ -n "${PROFILER_IMAGE}" ] \
  && aws ecr describe-images --repository-name perf-profiler --image-ids imageDigest="${PROFILER_IMAGE#*@}" >/dev/null 2>&1 \
  && log_success "Profiler image in ECR (${PROFILER_IMAGE#*@})" \
  || fail "Profiler image ${PROFILER_IMAGE:-of inject-perf-profiler} not found in ECR perf-profiler"
kubectl -n kube-startup-cpu-boost-system rollout status deploy/kube-startup-cpu-boost-controller-manager --timeout=180s >/dev/null 2>&1 \
  && log_success "Startup CPU Boost controller Ready" || fail "Startup CPU Boost controller not Ready"
kubectl -n monitoring rollout status deploy/perf-sensor --timeout=60s >/dev/null 2>&1 && log_success "perf-sensor Ready" || fail "perf-sensor not Ready"

# 5. Sensor answers with facts for the app, over the IDE's port-forward service (what
#    Claude Code and the content use).
systemctl is-active --quiet perf-sensor-port-forward && log_success "port-forward service active" \
  || fail "systemd service perf-sensor-port-forward not active (perf-sensor.sh install)"
for _ in $(seq 1 15); do curl -sf localhost:8090/actuator/health >/dev/null 2>&1 && break; sleep 2; done
M="$(curl -s --max-time 60 "localhost:8090/api/v1/measure/${APP_NS}" || true)"
echo "${M}" | jq -e '.workload.memLimitMi != null and .runtime.uptimeSeconds != null' >/dev/null 2>&1 \
  && log_success "perf-sensor measures ${APP_NS} (limit $(echo "${M}" | jq -r .workload.memLimitMi) Mi, uptime $(echo "${M}" | jq -r .runtime.uptimeSeconds) s)" \
  || fail "perf-sensor returned no workload/runtime facts for ${APP_NS}: $(echo "${M}" | head -c 300)"

# 6. Grafana through its load balancer: sign-in, the Sensor dashboard, the Profiles
#    Drilldown app and the two datasources the pages use.
G_HOST="$(kubectl -n monitoring get svc grafana -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
G_USER="$(kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.username}' 2>/dev/null | base64 -d 2>/dev/null || true)"
G_PASS="$(kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null || true)"
gapi() { curl -s --connect-timeout 5 --max-time 15 -u "${G_USER}:${G_PASS}" "http://${G_HOST}$1" || true; }
if [ -n "${G_HOST}" ] && [ "$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 15 \
     -u "${G_USER}:${G_PASS}" "http://${G_HOST}/api/user" || true)" = "200" ]; then
  log_success "Grafana sign-in works (http://${G_HOST})"
  DASH=0
  for _ in $(seq 1 12); do
    gapi "/api/search?query=Java%20on%20EKS" \
      | jq -e '.[] | select(.title == "Java on EKS — Sensor" and .folderTitle == "Workshop Dashboards")' >/dev/null 2>&1 \
      && { DASH=1; break; }
    sleep 5
  done
  [ "${DASH}" -eq 1 ] && log_success "Dashboard 'Java on EKS — Sensor' in Workshop Dashboards" \
    || fail "Dashboard 'Java on EKS — Sensor' not in folder Workshop Dashboards (perf-sensor.sh install)"
  gapi "/api/plugins/grafana-pyroscope-app/settings" | jq -e '.enabled == true' >/dev/null 2>&1 \
    && log_success "Profiles Drilldown app (grafana-pyroscope-app) enabled" \
    || fail "Grafana app grafana-pyroscope-app not installed or not enabled"
  for ds in promds pyroscope; do
    gapi "/api/datasources/uid/${ds}/health" | jq -e '.status == "OK"' >/dev/null 2>&1 \
      && log_success "Grafana datasource ${ds} OK" || fail "Grafana datasource ${ds} not healthy"
  done
else
  fail "Grafana sign-in failed through the load balancer (host ${G_HOST:-missing}, secret grafana-admin)"
fi

# 7. Skills for the coding agents (skills.sh).
for s in java-on-eks-checklist java-on-eks-optimization; do
  [ -f "${ENV_DIR}/skills/${s}/SKILL.md" ] || fail "skill ${s} missing in ${ENV_DIR}/skills"
done

# 8. Claude Code wiring on the IDE.
[ -f "${ENV_DIR}/.mcp.json" ] && jq -e '.mcpServers["perf-sensor"] and .mcpServers["eks-mcp"]' "${ENV_DIR}/.mcp.json" >/dev/null \
  && log_success ".mcp.json has perf-sensor + eks-mcp" || fail ".mcp.json missing or incomplete"
jq -e '.permissions.deny | index("Bash")' "${ENV_DIR}/.claude/settings.json" >/dev/null 2>&1 \
  && log_success "settings.json denies Bash" || fail "settings.json does not deny Bash"
for s in java-on-eks-checklist java-on-eks-optimization; do
  [ -f "${ENV_DIR}/.claude/skills/${s}/SKILL.md" ] || fail "skill link ${ENV_DIR}/.claude/skills/${s} missing or broken"
done
command -v claude >/dev/null 2>&1 || [ -x "${HOME}/.local/bin/claude" ] || fail "claude CLI not installed"
# eks-mcp runs through uvx (ide/tools.sh installs uv): the package named in .mcp.json must start.
UVX_BIN="$(command -v uvx || echo "${HOME}/.local/bin/uvx")"
EKS_MCP_PKG="$(jq -r '.mcpServers["eks-mcp"].args[0] // empty' "${ENV_DIR}/.mcp.json" 2>/dev/null)"
if [ -x "${UVX_BIN}" ] && [ -n "${EKS_MCP_PKG}" ] && timeout 120 "${UVX_BIN}" "${EKS_MCP_PKG}" --help >/dev/null 2>&1; then
  log_success "eks-mcp starts through uvx (${EKS_MCP_PKG})"
else
  fail "eks-mcp does not start: uvx missing at ${UVX_BIN} or ${EKS_MCP_PKG:-the eks-mcp package} not runnable"
fi

# 9. Claude Code answers through Amazon Bedrock. Runs in an empty directory, so no MCP
#    servers start and `claude -c` in ~/environment does not resume this session.
CLAUDE_BIN="$(command -v claude || echo "${HOME}/.local/bin/claude")"
CLAUDE_DIR="$(mktemp -d)"
if retry_command 5 5 LOG "Claude Code on Bedrock" \
    "(cd '${CLAUDE_DIR}' && timeout 120 '${CLAUDE_BIN}' -p 'Reply with the single word ok' | grep -qi ok)"; then
  log_success "Claude Code answers through Bedrock"
else
  fail "Claude Code got no answer from Bedrock (model access, region or IAM)"
fi
rm -rf "${CLAUDE_DIR}"

# 10. code-server opens from IdeUrl without the login page (Caddy turns ?tkn= into the
# session cookie, ide/code-server.sh) and asks for the password without it.
if [ "${IDE_TYPE:-code-editor}" = "code-server" ]; then
  systemctl is-active --quiet code-server@ec2-user \
    && log_success "code-server service active" || fail "code-server service not active (ide/code-server.sh)"
  COOKIE="$(curl -s -D - -o /dev/null --max-time 10 "http://127.0.0.1/?folder=${ENV_DIR}&tkn=${IDE_PASSWORD}" \
    | tr -d '\r' | sed -n 's/^[Ss]et-[Cc]ookie: \(code-server-session=[^;]*\).*/\1/p')"
  CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H "Cookie: ${COOKIE}" "http://127.0.0.1/?folder=${ENV_DIR}")"
  [ -n "${COOKIE}" ] && [ "${CODE}" = "200" ] \
    && log_success "IdeUrl signs in to code-server" || fail "IdeUrl does not sign in to code-server (got ${CODE})"
  ANON="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1/?folder=${ENV_DIR}")"
  [ "${ANON}" = "302" ] \
    && log_success "code-server asks for the password without the token" || fail "code-server answers without the token (got ${ANON})"
fi

if [ "${FAIL}" -eq 0 ]; then
  echo "✅ Success: java-on-amazon-eks environment verified (app ${URL})"
else
  echo "❌ java-on-amazon-eks environment has failures (see above)"
  exit 1
fi
