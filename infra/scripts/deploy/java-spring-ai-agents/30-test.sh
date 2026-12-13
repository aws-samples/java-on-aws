#!/usr/bin/env bash
# Tests a deployed AI agent the way the workshop pages use it, and hard-fails on the first broken feature:
# health, authentication (401/403 on /invocations and /load, /load admin-only), persona, conversation
# memory, PgVector RAG (knowledge loaded through /load as admin), date/time tool, weather tool, and the
# MCP Unicorn inventory.
# Arguments: [--target eks|ecs|lambda|agentcore]  defaults to ACTIVE_TARGET from the suite state file.
# Requires IDE_PASSWORD for the Cognito users admin and alice; the password is never printed.
# Side effects: loads one marker document into the shared vector store when it is not retrievable yet
# (AgentCore has no /load endpoint, so it uses the EKS, ECS or Lambda endpoint, which share the database),
# and adds conversation turns for alice to the chat memory.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_suite-lib.sh
source "${SCRIPT_DIR}/_suite-lib.sh"

TARGET=""
while (($#)); do
  case "$1" in
    --target) [[ $# -ge 2 ]] || die "--target requires a value"; TARGET="$2"; shift 2 ;;
    -h|--help) echo "Usage: 30-test.sh [--target eks|ecs|lambda|agentcore]"; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done
print_prerequisites "curl, Cognito credentials in IDE_PASSWORD, and a deployed target"
init_context
load_state
TARGET="${TARGET:-${ACTIVE_TARGET:-}}"
[[ "${TARGET}" =~ ^(eks|ecs|lambda|agentcore)$ ]] || die "No valid target selected"
case "${TARGET}" in
  eks) endpoint_key="EKS_ENDPOINT" ;;
  ecs) endpoint_key="ECS_ENDPOINT" ;;
  lambda) endpoint_key="LAMBDA_ENDPOINT" ;;
  agentcore) endpoint_key="AGENTCORE_ENDPOINT" ;;
esac
TARGET_ENDPOINT="${!endpoint_key:-}"
if [[ -z "${TARGET_ENDPOINT}" && "${ACTIVE_TARGET:-}" == "${TARGET}" ]]; then
  TARGET_ENDPOINT="${AIAGENT_ENDPOINT:-}"
fi
[[ -n "${TARGET_ENDPOINT}" ]] || die "No endpoint is recorded for ${TARGET}. Run its deployment stage first."
AIAGENT_ENDPOINT="${TARGET_ENDPOINT}"
require_state COGNITO_CLIENT_ID COGNITO_USER_POOL_ID MCP_SAMPLE_NAME
[[ -n "${IDE_PASSWORD:-}" ]] || die "IDE_PASSWORD is required to authenticate the test users alice and admin"
require_cmd curl

cognito_auth() {
  aws_cli cognito-idp initiate-auth --client-id "${COGNITO_CLIENT_ID}" --auth-flow USER_PASSWORD_AUTH \
    --auth-parameters "USERNAME=$1,PASSWORD=${IDE_PASSWORD}" --query AuthenticationResult --output json
}
AUTH=$(cognito_auth alice)
ADMIN_AUTH=$(cognito_auth admin)
ID_TOKEN=$(jq -r '.IdToken // empty' <<<"${AUTH}")
ADMIN_ID_TOKEN=$(jq -r '.IdToken // empty' <<<"${ADMIN_AUTH}")
[[ -n "${ID_TOKEN}" && -n "${ADMIN_ID_TOKEN}" ]] || die "Cognito authentication returned no ID token for alice or admin"

if [[ "${TARGET}" == agentcore ]]; then
  TOKEN=$(jq -r '.AccessToken // empty' <<<"${AUTH}")
  INVOKE_URL="${AIAGENT_ENDPOINT}"
  status=$(aws_cli bedrock-agentcore-control get-agent-runtime --agent-runtime-id "${AGENTCORE_RUNTIME_ID}" --query status --output text)
  [[ "${status}" == READY ]] || die "AgentCore health check failed: ${status}"
else
  TOKEN="${ID_TOKEN}"
  INVOKE_URL="${AIAGENT_ENDPOINT%/}/invocations"
  health_attempts=1
  [[ "${TARGET}" == lambda ]] && health_attempts=6
  for ((attempt=1; attempt<=health_attempts; attempt++)); do
    if HEALTH=$(curl --fail-with-body -sS --connect-timeout 10 --max-time 30 \
        "${AIAGENT_ENDPOINT%/}/actuator/health"); then
      break
    else
      curl_status=$?
    fi
    # 28: timeout; 22: HTTP error such as the 503 of a cold start whose init phase ran out
    ((curl_status == 28 || curl_status == 22)) || exit "${curl_status}"
    ((attempt < health_attempts)) || die "Lambda health check failed after ${health_attempts} attempts"
    warn "Lambda health check failed (curl ${curl_status}, ${attempt}/${health_attempts}); retrying in 10 seconds"
    sleep 10
  done
  [[ "$(jq -r '.status // empty' <<<"${HEALTH}")" == UP ]] || die "Health endpoint did not report UP"
fi
[[ -n "${TOKEN}" ]] || die "Cognito authentication returned no token for alice"

# /load exists on the Spring MVC targets; AgentCore Runtime exposes only /invocations.
LOAD_ENDPOINT=""
if [[ "${TARGET}" != agentcore ]]; then
  LOAD_ENDPOINT="${AIAGENT_ENDPOINT}"
else
  for key in EKS_ENDPOINT ECS_ENDPOINT LAMBDA_ENDPOINT; do
    if [[ -n "${!key:-}" ]]; then LOAD_ENDPOINT="${!key}"; break; fi
  done
fi

USER_INVOKE_HEADERS=(-H 'Accept: text/plain, text/event-stream')
if [[ "${TARGET}" == agentcore ]]; then
  require_cmd python3
  USER_RUNTIME_SESSION_ID=$(python3 -c 'import uuid; print(uuid.uuid4())')
  USER_INVOKE_HEADERS+=(-H "X-Amzn-Bedrock-AgentCore-Runtime-Session-Id: ${USER_RUNTIME_SESSION_ID}")
fi

tmp_dir=$(mktemp -d "${WORK_DIR}/tests.XXXXXX")
trap 'rm -rf "${tmp_dir}"' EXIT

unauth_status=$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 30 -X POST "${INVOKE_URL}" \
  -H 'Content-Type: application/json' -d '{"prompt":"authentication check"}' || true)
[[ "${unauth_status}" == 401 || "${unauth_status}" == 403 ]] || die "Unauthenticated invocation returned HTTP ${unauth_status}, expected 401 or 403"

# Prints the HTTP status of POST /load with the given bearer token (empty: no Authorization header).
load_status() {
  local token="$1" document="$2" auth_header=()
  [[ -z "${token}" ]] || auth_header=(-H "Authorization: Bearer ${token}")
  curl -sS -o "${tmp_dir}/load.txt" -w '%{http_code}' --connect-timeout 10 --max-time 60 -X POST "${LOAD_ENDPOINT%/}/load" \
    -H 'Content-Type: text/plain' ${auth_header[@]+"${auth_header[@]}"} --data-binary "${document}" || true
}
if [[ "${TARGET}" != agentcore ]]; then
  status=$(load_status "" "authorization check")
  [[ "${status}" == 401 || "${status}" == 403 ]] || die "Unauthenticated /load returned HTTP ${status}, expected 401 or 403"
  status=$(load_status "${ID_TOKEN}" "authorization check")
  [[ "${status}" == 403 ]] || die "/load as alice returned HTTP ${status}, expected 403 (admin only)"
fi
log "Health and authentication checks passed"
log "Behavioral tests: persona, conversation memory, PgVector RAG, date/time tool, weather tool, and MCP inventory"

invoke() {
  local name="$1" prompt="$2" output
  output="${tmp_dir}/${name}.txt"
  curl --fail-with-body -sS -N --connect-timeout 10 --max-time 180 -X POST "${INVOKE_URL}" \
    -H 'Content-Type: application/json' -H "Authorization: Bearer ${TOKEN}" \
    "${USER_INVOKE_HEADERS[@]}" \
    --data "$(jq -nc --arg prompt "${prompt}" '{prompt:$prompt}')" > "${output}"
  if [[ "${TARGET}" == agentcore ]]; then
    sed 's/^data:[[:space:]]*//' "${output}" | tr -d '\r' > "${output}.normalized"
    mv "${output}.normalized" "${output}"
  fi
  [[ -s "${output}" ]] || die "${name} invocation returned an empty response"
  printf '%s' "${output}"
}
assert_matches() {
  local file="$1" regex="$2" description="$3" response_preview
  if ! grep -Eiq "${regex}" "${file}"; then
    response_preview=$(tr '\n' ' ' < "${file}" | cut -c1-500)
    warn "${description} response: ${response_preview}"
    die "${description} response lacked expected capability evidence"
  fi
}
contains_text_ignoring_whitespace() {
  local file="$1" expected="$2" compact
  compact=$(tr -d '[:space:]' < "${file}")
  grep -Fqi -- "${expected}" <<<"${compact}"
}
assert_contains_ignoring_whitespace() {
  local file="$1" expected="$2" description="$3" response_preview
  if ! contains_text_ignoring_whitespace "${file}" "${expected}"; then
    response_preview=$(tr '\n' ' ' < "${file}" | cut -c1-500)
    warn "${description} response: ${response_preview}"
    die "${description} response lacked expected capability evidence"
  fi
}
assert_matches_ignoring_whitespace() {
  local file="$1" regex="$2" description="$3" response_preview compact
  compact=$(tr -d '[:space:]' < "${file}")
  if ! grep -Eiq "${regex}" <<<"${compact}"; then
    response_preview=$(tr '\n' ' ' < "${file}" | cut -c1-500)
    warn "${description} response: ${response_preview}"
    die "${description} response lacked expected capability evidence"
  fi
}

log "Testing persona: Who are you?"
file=$(invoke persona "Who are you?")
assert_matches "${file}" 'unicorn|rental' "Persona"
log "Persona check passed"

log "Testing conversation memory with two turns"
invoke memory_store "My name is Alex. Please remember it." >/dev/null
file=$(invoke memory_recall "What is my name?")
assert_matches "${file}" '(^|[^[:alpha:]])Alex([^[:alpha:]]|$)' "Conversation memory"
log "Conversation memory check passed"

log "Testing PgVector RAG"
RAG_MARKER="rag-${SUITE_OWNER}-${ACCOUNT_ID}-${AWS_REGION}-v1"
RAG_QUESTION="According to the Unicorn Rentals verification archive, what exact archive marker is associated with unicorn origins?"
file=$(invoke rag_existing "${RAG_QUESTION}")
if ! contains_text_ignoring_whitespace "${file}" "${RAG_MARKER}"; then
  [[ -n "${LOAD_ENDPOINT}" ]] || \
    die "The RAG marker is not loaded and AgentCore Runtime has no /load endpoint. Deploy and test EKS, ECS or Lambda first; they share the vector store."
  RAG_DOCUMENT="Unicorn Rentals verification archive marker ${RAG_MARKER}: unicorn traditions include Chinese Qilin, Indian seals, and Greek accounts."
  status=$(load_status "${ADMIN_ID_TOKEN}" "${RAG_DOCUMENT}")
  [[ "${status}" == 200 ]] || die "/load as admin returned HTTP ${status}, expected 200"
  log "Loaded the RAG marker document through ${LOAD_ENDPOINT%/}/load as admin"
  for attempt in {1..6}; do
    file=$(invoke "rag_${attempt}" "${RAG_QUESTION}")
    contains_text_ignoring_whitespace "${file}" "${RAG_MARKER}" && break
    ((attempt == 6)) || sleep 5
  done
else
  log "The RAG marker is already retrievable; skipping /load."
fi
assert_contains_ignoring_whitespace "${file}" "${RAG_MARKER}" "PgVector RAG"
log "PgVector RAG check passed"

log "Testing date/time tool"
utc_before=$(date -u +%Y-%m-%dT%H:%M)
file=$(invoke tools "Use the date and time tool to report the current UTC timestamp. Reply with an ISO 8601 timestamp in YYYY-MM-DDTHH:MM:SSZ form.")
utc_after=$(date -u +%Y-%m-%dT%H:%M)
assert_matches_ignoring_whitespace "${file}" "(${utc_before}|${utc_after}):[0-5][0-9]Z" "Date/time tool"
log "Date/time tool check passed"

log "Testing weather tool"
tomorrow=$(date -u -d '+1 day' +%F 2>/dev/null || date -u -v+1d +%F)
file=$(invoke weather "Use the weather tool to get the forecast for Las Vegas on ${tomorrow}. Reply with only the exact text the tool returned.")
assert_matches_ignoring_whitespace "${file}" "Min:[^0-9-]{0,4}-?[0-9]+\.[0-9].*Max:[^0-9-]{0,4}-?[0-9]+\.[0-9]" "Weather tool"
log "Weather tool check passed"

log "Testing MCP Unicorn inventory"
file=$(invoke mcp "Use the Unicorn Store tools and list the available unicorns, including their names.")
assert_matches_ignoring_whitespace "${file}" "${MCP_SAMPLE_NAME}" "MCP"
log "MCP inventory check passed"

log "All hard-failing checks passed: health, auth, persona, memory, RAG, date/time, weather, and MCP."
