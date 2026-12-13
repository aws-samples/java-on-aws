#!/bin/bash
# 20-test.sh — test the deployed AI agent the way a participant uses it: log in as alice
# (Cognito, IDE_PASSWORD) and send one prompt per workshop feature to the AgentCore Runtime,
# each checked against an expected answer. Runs after 01-12.
#
# Arguments: none. Environment: AWS_REGION and IDE_PASSWORD (set on the workshop IDE).
# Side effects: a test conversation in AgentCore Memory, one trip and one expense in the
# backoffice tables for alice. Exit status 0 when every check passes, 1 otherwise.
set -uo pipefail

echo "=============================================="
echo "20-test.sh - Test AI Agent Runtime"
echo "=============================================="

: "${AWS_REGION:?AWS_REGION is not set}"
: "${IDE_PASSWORD:?IDE_PASSWORD is not set}"

## Find the runtime and the Cognito client

RUNTIME_ARN=$(aws bedrock-agentcore-control list-agent-runtimes --region "${AWS_REGION}" --no-cli-pager \
    --query "agentRuntimes[?agentRuntimeName=='aiagent'].agentRuntimeArn | [0]" --output text)
RUNTIME_ID=$(aws bedrock-agentcore-control list-agent-runtimes --region "${AWS_REGION}" --no-cli-pager \
    --query "agentRuntimes[?agentRuntimeName=='aiagent'].agentRuntimeId | [0]" --output text)
if [ -z "${RUNTIME_ID}" ] || [ "${RUNTIME_ID}" = "None" ]; then
    echo "Error: AgentCore Runtime aiagent not found. Run 08-aiagent-runtime.sh first."
    exit 1
fi
RUNTIME_STATUS=$(aws bedrock-agentcore-control get-agent-runtime --agent-runtime-id "${RUNTIME_ID}" \
    --region "${AWS_REGION}" --no-cli-pager --query 'status' --output text)
echo "Runtime ${RUNTIME_ID}: ${RUNTIME_STATUS}"
if [ "${RUNTIME_STATUS}" != "READY" ]; then
    echo "Error: Runtime is not READY"
    exit 1
fi

POOL_ID=$(aws cognito-idp list-user-pools --max-results 50 --region "${AWS_REGION}" --no-cli-pager \
    --query "UserPools[?Name=='aiagent-user-pool'].Id | [0]" --output text)
CLIENT_ID=$(aws cognito-idp list-user-pool-clients --user-pool-id "${POOL_ID}" --region "${AWS_REGION}" \
    --no-cli-pager --query "UserPoolClients[?ClientName=='aiagent-client'].ClientId | [0]" --output text)

## Log in as alice

TOKEN=$(aws cognito-idp initiate-auth --client-id "${CLIENT_ID}" --auth-flow USER_PASSWORD_AUTH \
    --auth-parameters "USERNAME=alice,PASSWORD=${IDE_PASSWORD}" --region "${AWS_REGION}" --no-cli-pager \
    --query 'AuthenticationResult.AccessToken' --output text) || { echo "Error: Cognito login as alice failed"; exit 1; }
echo "Logged in as alice"

ENDPOINT="https://bedrock-agentcore.${AWS_REGION}.amazonaws.com/runtimes/$(echo -n "${RUNTIME_ARN}" | jq -sRr @uri)/invocations?qualifier=DEFAULT"
SESSION_ID="test-$(date +%s)-$(cat /proc/sys/kernel/random/uuid | tr -d -)"
FAILED=0

# check NAME REGEX PROMPT: send PROMPT in the test session, pass when the HTTP status is 200
# and the streamed answer (chunks joined) matches REGEX (case-insensitive)
check() {
    local name="$1" regex="$2" prompt="$3" out code answer
    out=$(curl -s -N --max-time 240 -w '\n%{http_code}' -X POST "${ENDPOINT}" \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer ${TOKEN}" \
        -H "X-Amzn-Bedrock-AgentCore-Runtime-Session-Id: ${SESSION_ID}" \
        -d "$(jq -n --arg p "${prompt}" '{prompt: $p}')")
    code=$(echo "${out}" | tail -1)
    answer=$(echo "${out}" | sed '$d' | sed -e 's/^data: \{0,1\}//' | tr -d '\n')
    if [ "${code}" = 200 ] && echo "${answer}" | grep -qiE "${regex}"; then
        echo "PASS ${name}"
    else
        echo "FAIL ${name} (HTTP ${code}): $(echo "${answer}" | cut -c1-300)"
        FAILED=1
    fi
}

echo ""
echo "## Testing the agent"
check persona  'travel|expense|trip'          "Hi, I am Alice. What can you help me with? Answer in two sentences."
check memory-1 'Lisbon|noted|remember'        "Please remember that my favourite city is Lisbon."
check memory-2 'Lisbon'                       "What is my favourite city?"
check knowledge '130'                         "What is the maximum hotel rate per night in Europe under our travel policy?"
check trip     'TRP-'                         "Register a business trip for me from Berlin to Paris, departing 2027-03-10 and returning 2027-03-12, purpose customer meeting. Reply with the trip reference."
check expense  'EXP-'                         "Create a MEALS expense of 45 EUR dated 2027-03-11 for a customer dinner, linked to that trip. Reply with the expense reference."
check currency '[0-9]+[.,][0-9]+'             "Use the currency tool to convert 100 EUR to USD. Reply with the amount."
check holidays 'Christmas|New Year'           "Which public holidays does Germany have in 2027?"
check web      'Java'                         "Search the web: which Java version is the latest LTS release? One sentence."
check browser  'Example Domain'               "Use the browser to open https://example.com and tell me the page heading."
check code     '5050'                         "Use the code interpreter to run Python that prints sum(range(1, 101)). Reply with the printed number."
check chart    '!\[|\.png'                    "Use the code interpreter to plot y = x squared for x from 0 to 10 and return the chart image."

## Show access information

UI_DOMAIN=$(aws cloudfront list-distributions --no-cli-pager \
    --query "DistributionList.Items[?Comment=='aiagent UI'].DomainName | [0]" --output text 2>/dev/null)
echo ""
echo "UI: https://${UI_DOMAIN} (users alice and bob, password: IDE password)"
echo ""
if [ "${FAILED}" = 0 ]; then
    echo "All checks passed"
else
    echo "Some checks failed"
fi
exit "${FAILED}"
