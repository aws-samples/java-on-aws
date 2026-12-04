#!/bin/bash
# =============================================================================
# verify.sh — end-of-bootstrap checks for the java-on-aws environment.
#
# Checks the Grafana items the analysis pages use: sign-in through the load balancer,
# the three workshop dashboards, the two analysis alert rules, the three webhook
# contact points with their notification policy routes, the datasources and the
# Profiles Drilldown app. Exit 1 when any check fails, so the bootstrap signals FAILURE.
# =============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
[ -f /etc/profile.d/workshop.sh ] && source /etc/profile.d/workshop.sh

FOLDER_NAME="Workshop Dashboards"
DASHBOARDS=("JVM Metrics - EKS & ECS" "HTTP Metrics" "Latency Metrics")
ALERT_RULES=("High JVM Threads" "High HTTP Rate")
CONTACT_POINTS=(thread-dump-lambda-webhook ai-jvm-analyzer-webhook perf-analyzer-webhook)
DATASOURCES=(promds pyroscope cloudwatch)
FAIL=0
fail() { log_error "$*"; FAIL=1; }

G_HOST="$(kubectl -n monitoring get svc grafana -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
G_USER="$(kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.username}' 2>/dev/null | base64 -d 2>/dev/null || true)"
G_PASS="$(kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null || true)"
gapi() { curl -s --connect-timeout 5 --max-time 15 -u "${G_USER}:${G_PASS}" "http://${G_HOST}$1" || true; }

if [ -z "${G_HOST}" ] || [ "$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 15 \
     -u "${G_USER}:${G_PASS}" "http://${G_HOST}/api/user" || true)" != "200" ]; then
  log_error "Grafana sign-in failed through the load balancer (host ${G_HOST:-missing}, secret grafana-admin)"
  echo "❌ java-on-aws environment has failures (see above)"
  exit 1
fi
log_success "Grafana sign-in works (http://${G_HOST})"

# 1. Dashboards in the workshop folder.
SEARCH="$(gapi "/api/search?type=dash-db")"
for d in "${DASHBOARDS[@]}"; do
  echo "${SEARCH}" | jq -e --arg t "${d}" --arg f "${FOLDER_NAME}" \
      '.[] | select(.title == $t and .folderTitle == $f)' >/dev/null 2>&1 \
    && log_success "Dashboard '${d}' in ${FOLDER_NAME}" || fail "Dashboard '${d}' not in folder ${FOLDER_NAME}"
done

# 2. Alert rules (analysis.sh).
RULES="$(gapi "/api/v1/provisioning/alert-rules")"
for r in "${ALERT_RULES[@]}"; do
  echo "${RULES}" | jq -e --arg t "${r}" '.[] | select(.title == $t)' >/dev/null 2>&1 \
    && log_success "Alert rule '${r}' present" || fail "Alert rule '${r}' missing (analysis.sh)"
done

# 3. Contact points and their notification policy routes.
POINTS="$(gapi "/api/v1/provisioning/contact-points")"
POLICY="$(gapi "/api/v1/provisioning/policies")"
for c in "${CONTACT_POINTS[@]}"; do
  echo "${POINTS}" | jq -e --arg n "${c}" '.[] | select(.name == $n)' >/dev/null 2>&1 \
    && log_success "Contact point ${c} present" || fail "Contact point ${c} missing"
  echo "${POLICY}" | jq -e --arg n "${c}" '.routes // [] | .[] | select(.receiver == $n)' >/dev/null 2>&1 \
    && log_success "Notification policy routes to ${c}" || fail "No notification policy route to ${c}"
done

# 4. Datasources and the Profiles Drilldown app.
for ds in "${DATASOURCES[@]}"; do
  gapi "/api/datasources/uid/${ds}/health" | jq -e '.status == "OK"' >/dev/null 2>&1 \
    && log_success "Grafana datasource ${ds} OK" || fail "Grafana datasource ${ds} not healthy"
done
gapi "/api/plugins/grafana-pyroscope-app/settings" | jq -e '.enabled == true' >/dev/null 2>&1 \
  && log_success "Profiles Drilldown app (grafana-pyroscope-app) enabled" \
  || fail "Grafana app grafana-pyroscope-app not installed or not enabled"

if [ "${FAIL}" -eq 0 ]; then
  echo "✅ Success: java-on-aws environment verified"
else
  echo "❌ java-on-aws environment has failures (see above)"
  exit 1
fi
