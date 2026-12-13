#!/usr/bin/env bash
# Deletes what the java-spring-ai-agents workshop pages (and the deployment suite) create on
# top of workshop-stack, so that the stack deletes cleanly afterwards:
#   - AgentCore Runtime aiagent and its /aws/bedrock-agentcore/runtimes/<id>-DEFAULT log group
#   - the AgentCore chat UI: every CloudFront distribution and origin access identity (OAI)
#     whose comment names the aiagent UI or whose origin is an aiagent-ui-<account>-* bucket,
#     and every aiagent-ui-<account>-* S3 bucket
#   - Lambda function aiagent, its /aws/lambda/aiagent log group and the aiagent-lambda-sg
#     security group (after the function's network interfaces are gone)
#   - the aiagent and mcpserver EKS namespaces (with their ingress load balancers) and their
#     Pod Identity associations on workshop-eks
#   - Cognito user pool aiagent-user-pool
#   - the Bedrock model invocation logging configuration when it writes to
#     /aws/bedrock/model-invocations, and that log group
#   - ECR repositories aiagent and mcpserver with all their images
#   - ~/environment/aiagent and ~/environment/mcpserver
# Arguments: none.
# Side effects: deletes the resources above in the current account and Region. It never
# deletes workshop-stack or a resource the stack owns. Every wait is bounded. When a step
# fails, the script continues with the next one, lists what is left at the end and exits 1;
# running it again is safe.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/common.sh
source "${SCRIPT_DIR}/../../lib/common.sh"
# common.sh turns on errexit and an ERR trap; this script records failures and continues.
set +e
trap - ERR
set -uo pipefail

if [[ -r /etc/profile.d/workshop.sh ]]; then
    set +u
    # shellcheck disable=SC1091
    source /etc/profile.d/workshop.sh
    set -u
fi
command -v aws >/dev/null 2>&1 || { log_error "aws CLI not found"; exit 1; }
command -v jq >/dev/null 2>&1 || { log_error "jq not found"; exit 1; }

ACCOUNT_ID="${ACCOUNT_ID:-$(aws sts get-caller-identity --query Account --output text --no-cli-pager)}"
AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-$(aws configure get region 2>/dev/null)}}"
[[ -n "${ACCOUNT_ID}" && -n "${AWS_REGION}" ]] || { log_error "AWS account or Region is not set"; exit 1; }
export AWS_REGION AWS_DEFAULT_REGION="${AWS_REGION}"

CLUSTER_NAME="workshop-eks"
RUNTIME_NAME="aiagent"
UI_BUCKET_PREFIX="aiagent-ui-${ACCOUNT_ID}"
UI_COMMENT_REGEX='aiagent[ -]ui'
LAMBDA_NAME="aiagent"
LAMBDA_SG_NAME="aiagent-lambda-sg"
USER_POOL_NAME="aiagent-user-pool"
BEDROCK_LOG_GROUP="/aws/bedrock/model-invocations"
ECR_REPOSITORIES=(aiagent mcpserver)
K8S_NAMESPACES=(aiagent mcpserver)
RUNTIME_WAIT_SECONDS=600
CLOUDFRONT_WAIT_SECONDS=1200
OAI_WAIT_SECONDS=300
ENI_WAIT_SECONDS=1200
K8S_WAIT_SECONDS=300
POLL_SECONDS=15

FAILURES=()
fail() {
    FAILURES+=("$1")
    log_error "$1"
}

awsr() {
    aws --region "${AWS_REGION}" --no-cli-pager "$@"
}

# probe <cmd...>: 0 when the command succeeds, 1 when AWS reports the resource as not found,
# 2 for any other error. The command's output is in PROBE_OUTPUT.
PROBE_OUTPUT=""
probe() {
    if PROBE_OUTPUT=$("$@" 2>&1); then
        return 0
    fi
    if grep -Eq '\([A-Za-z.]*(NotFound|NoSuch)[A-Za-z.]*\)|\(404\)' <<<"${PROBE_OUTPUT}"; then
        return 1
    fi
    return 2
}

# wait_until <seconds> <description> <cmd...>: runs cmd every POLL_SECONDS until it succeeds.
wait_until() {
    local seconds="$1" description="$2" waited=0
    shift 2
    until "$@"; do
        if ((waited >= seconds)); then
            return 1
        fi
        log_info "Waiting for ${description} (${waited}s of ${seconds}s)"
        sleep "${POLL_SECONDS}"
        waited=$((waited + POLL_SECONDS))
    done
}

delete_log_group() {
    local log_group="$1" status=0
    probe awsr logs describe-log-groups --log-group-name-prefix "${log_group}" \
        --query "logGroups[?logGroupName=='${log_group}'].logGroupName" --output text || status=$?
    if ((status != 0)); then
        fail "Could not read log group ${log_group}: ${PROBE_OUTPUT}"
        return
    fi
    [[ "${PROBE_OUTPUT}" == "${log_group}" ]] || return 0
    if awsr logs delete-log-group --log-group-name "${log_group}"; then
        log_success "Log group ${log_group} deleted"
    else
        fail "Could not delete log group ${log_group}"
    fi
}

log_info "Cleaning up java-spring-ai-agents workshop resources in account ${ACCOUNT_ID}, Region ${AWS_REGION}"

# ============================================================================
# AgentCore Runtime
# ============================================================================
log_info "Cleaning up the AgentCore Runtime..."
runtime_gone() {
    local status=0
    probe awsr bedrock-agentcore-control get-agent-runtime --agent-runtime-id "$1" || status=$?
    ((status == 1))
}
REMAINING_RUNTIME_IDS=""
if RUNTIMES_JSON=$(awsr bedrock-agentcore-control list-agent-runtimes --output json); then
    RUNTIMES_LISTED=true
    RUNTIME_IDS=$(jq -r --arg name "${RUNTIME_NAME}" '.agentRuntimes[]? | select(.agentRuntimeName == $name) | .agentRuntimeId' <<<"${RUNTIMES_JSON}")
    for runtime_id in ${RUNTIME_IDS}; do
        log_info "Deleting AgentCore Runtime ${runtime_id}"
        if ! awsr bedrock-agentcore-control delete-agent-runtime --agent-runtime-id "${runtime_id}" >/dev/null; then
            fail "Could not delete AgentCore Runtime ${runtime_id}"
            REMAINING_RUNTIME_IDS="${REMAINING_RUNTIME_IDS} ${runtime_id}"
            continue
        fi
        if wait_until "${RUNTIME_WAIT_SECONDS}" "AgentCore Runtime ${runtime_id} to be deleted" runtime_gone "${runtime_id}"; then
            log_success "AgentCore Runtime ${runtime_id} deleted"
            delete_log_group "/aws/bedrock-agentcore/runtimes/${runtime_id}-DEFAULT"
        else
            fail "AgentCore Runtime ${runtime_id} was still present after ${RUNTIME_WAIT_SECONDS}s"
            REMAINING_RUNTIME_IDS="${REMAINING_RUNTIME_IDS} ${runtime_id}"
        fi
    done
else
    RUNTIMES_LISTED=false
    fail "Could not list AgentCore Runtimes"
fi
if [[ "${RUNTIMES_LISTED}" == true ]]; then
    if RUNTIME_LOG_GROUPS=$(awsr logs describe-log-groups --log-group-name-prefix "/aws/bedrock-agentcore/runtimes/${RUNTIME_NAME}-" \
        --query 'logGroups[].logGroupName' --output text); then
        for log_group in ${RUNTIME_LOG_GROUPS}; do
            [[ "${log_group}" == "None" ]] && continue
            runtime_id="${log_group#/aws/bedrock-agentcore/runtimes/}"
            runtime_id="${runtime_id%-DEFAULT}"
            [[ " ${REMAINING_RUNTIME_IDS} " == *" ${runtime_id} "* ]] || delete_log_group "${log_group}"
        done
    else
        fail "Could not list AgentCore Runtime log groups"
    fi
fi

# ============================================================================
# AgentCore chat UI: CloudFront distributions, OAIs, S3 buckets
# ============================================================================
log_info "Cleaning up the AgentCore chat UI..."
WORK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/aiagent-cleanup.XXXXXX")
trap 'rm -rf "${WORK_TMP}"' EXIT

# list_ui_distributions: prints a JSON array of the UI distributions.
list_ui_distributions() {
    local json
    json=$(awsr cloudfront list-distributions --output json) || return 1
    jq -c --arg prefix "${UI_BUCKET_PREFIX}" --arg comment "${UI_COMMENT_REGEX}" '
        [.DistributionList.Items // [] | .[]
         | select(((.Comment // "") | test($comment; "i"))
                  or any(.Origins.Items[]?; (.DomainName // "") | startswith($prefix)))]' <<<"${json}"
}
ui_distribution_ids() {
    local distributions
    distributions=$(list_ui_distributions) || return 1
    jq -r '.[].Id' <<<"${distributions}"
}
ui_oai_ids_by_comment() {
    local json
    json=$(awsr cloudfront list-cloud-front-origin-access-identities --output json) || return 1
    jq -r --arg comment "${UI_COMMENT_REGEX}" \
        '.CloudFrontOriginAccessIdentityList.Items // [] | .[] | select((.Comment // "") | test($comment; "i")) | .Id' <<<"${json}"
}

DIST_IDS=""
OAI_IDS=""
if UI_DISTRIBUTIONS=$(list_ui_distributions); then
    DIST_IDS=$(jq -r '.[].Id' <<<"${UI_DISTRIBUTIONS}")
    OAI_IDS=$(jq -r '.[].Origins.Items[]?.S3OriginConfig.OriginAccessIdentity // empty | sub("^origin-access-identity/cloudfront/"; "")' <<<"${UI_DISTRIBUTIONS}")
else
    fail "Could not list CloudFront distributions"
fi

distribution_deployed() {
    [[ "$(awsr cloudfront get-distribution --id "$1" --query Distribution.Status --output text 2>/dev/null)" == "Deployed" ]]
}

DISABLED_DIST_IDS=()
for dist_id in ${DIST_IDS}; do
    config_file="${WORK_TMP}/${dist_id}.json"
    if ! awsr cloudfront get-distribution-config --id "${dist_id}" --output json > "${config_file}"; then
        fail "Could not read CloudFront distribution ${dist_id}"
        continue
    fi
    if [[ "$(jq -r .DistributionConfig.Enabled "${config_file}")" == "true" ]]; then
        log_info "Disabling CloudFront distribution ${dist_id}"
        jq '.DistributionConfig | .Enabled = false' "${config_file}" > "${config_file}.disabled"
        if ! awsr cloudfront update-distribution --id "${dist_id}" --if-match "$(jq -r .ETag "${config_file}")" \
            --distribution-config "file://${config_file}.disabled" >/dev/null; then
            fail "Could not disable CloudFront distribution ${dist_id}"
            continue
        fi
    fi
    DISABLED_DIST_IDS+=("${dist_id}")
done
for dist_id in ${DISABLED_DIST_IDS[@]+"${DISABLED_DIST_IDS[@]}"}; do
    if ! wait_until "${CLOUDFRONT_WAIT_SECONDS}" "CloudFront distribution ${dist_id} to finish disabling" distribution_deployed "${dist_id}"; then
        fail "CloudFront distribution ${dist_id} was not Deployed after ${CLOUDFRONT_WAIT_SECONDS}s; it cannot be deleted yet"
        continue
    fi
    etag=$(awsr cloudfront get-distribution-config --id "${dist_id}" --query ETag --output text)
    if awsr cloudfront delete-distribution --id "${dist_id}" --if-match "${etag}"; then
        log_success "CloudFront distribution ${dist_id} deleted"
    else
        fail "Could not delete CloudFront distribution ${dist_id}"
    fi
done

if COMMENT_OAI_IDS=$(ui_oai_ids_by_comment); then
    OAI_IDS=$(printf '%s\n%s\n' "${OAI_IDS}" "${COMMENT_OAI_IDS}")
else
    fail "Could not list CloudFront origin access identities"
fi
oai_deleted() {
    local etag status=0
    probe awsr cloudfront get-cloud-front-origin-access-identity --id "$1" --query ETag --output text || status=$?
    ((status == 1)) && return 0
    ((status == 0)) || return 1
    etag="${PROBE_OUTPUT}"
    awsr cloudfront delete-cloud-front-origin-access-identity --id "$1" --if-match "${etag}" 2>/dev/null
}
for oai_id in $(printf '%s\n' "${OAI_IDS}" | sort -u); do
    log_info "Deleting CloudFront OAI ${oai_id}"
    if wait_until "${OAI_WAIT_SECONDS}" "CloudFront to release OAI ${oai_id}" oai_deleted "${oai_id}"; then
        log_success "CloudFront OAI ${oai_id} deleted"
    else
        fail "Could not delete CloudFront OAI ${oai_id} within ${OAI_WAIT_SECONDS}s"
    fi
done

if UI_BUCKETS=$(awsr s3api list-buckets --prefix "${UI_BUCKET_PREFIX}" --query 'Buckets[].Name' --output text); then
    for bucket in ${UI_BUCKETS}; do
        [[ "${bucket}" == "None" ]] && continue
        log_info "Deleting S3 bucket ${bucket}"
        if awsr s3 rb "s3://${bucket}" --force >/dev/null; then
            log_success "S3 bucket ${bucket} deleted"
        else
            fail "Could not delete S3 bucket ${bucket}"
        fi
    done
else
    fail "Could not list S3 buckets"
fi

# ============================================================================
# Lambda
# ============================================================================
log_info "Cleaning up the Lambda function..."
LAMBDA_STATUS=0
probe awsr lambda get-function --function-name "${LAMBDA_NAME}" || LAMBDA_STATUS=$?
case "${LAMBDA_STATUS}" in
    0)
        if awsr lambda delete-function --function-name "${LAMBDA_NAME}"; then
            log_success "Lambda function ${LAMBDA_NAME} deleted"
            LAMBDA_STATUS=1
        else
            fail "Could not delete Lambda function ${LAMBDA_NAME}"
        fi
        ;;
    1) ;;
    *) fail "Could not read Lambda function ${LAMBDA_NAME}: ${PROBE_OUTPUT}" ;;
esac
delete_log_group "/aws/lambda/${LAMBDA_NAME}"

VPC_ID=$(awsr ec2 describe-vpcs --filters "Name=tag:Name,Values=workshop-vpc" --query 'Vpcs[0].VpcId' --output text)
LAMBDA_SG_ID=""
if [[ -n "${VPC_ID}" && "${VPC_ID}" != "None" ]]; then
    LAMBDA_SG_ID=$(awsr ec2 describe-security-groups \
        --filters "Name=vpc-id,Values=${VPC_ID}" "Name=group-name,Values=${LAMBDA_SG_NAME}" \
        --query 'SecurityGroups[0].GroupId' --output text)
fi
[[ "${LAMBDA_SG_ID}" == "None" ]] && LAMBDA_SG_ID=""
sg_enis_gone() {
    local enis
    enis=$(awsr ec2 describe-network-interfaces --filters "Name=group-id,Values=$1" \
        --query 'NetworkInterfaces[].NetworkInterfaceId' --output text) || return 1
    [[ -z "${enis}" || "${enis}" == "None" ]]
}
if [[ -n "${LAMBDA_SG_ID}" ]]; then
    if [[ "${LAMBDA_STATUS}" != 1 ]]; then
        fail "Security group ${LAMBDA_SG_NAME} (${LAMBDA_SG_ID}) kept because Lambda function ${LAMBDA_NAME} could not be deleted"
    elif ! wait_until "${ENI_WAIT_SECONDS}" "Lambda to release its network interfaces in ${LAMBDA_SG_ID}" sg_enis_gone "${LAMBDA_SG_ID}"; then
        fail "Network interfaces still use ${LAMBDA_SG_NAME} (${LAMBDA_SG_ID}) after ${ENI_WAIT_SECONDS}s: $(awsr ec2 describe-network-interfaces \
            --filters "Name=group-id,Values=${LAMBDA_SG_ID}" --query 'NetworkInterfaces[].NetworkInterfaceId' --output text | tr '\t' ' ')"
    elif awsr ec2 delete-security-group --group-id "${LAMBDA_SG_ID}"; then
        log_success "Security group ${LAMBDA_SG_NAME} (${LAMBDA_SG_ID}) deleted"
    else
        fail "Could not delete security group ${LAMBDA_SG_NAME} (${LAMBDA_SG_ID})"
    fi
fi

# ============================================================================
# EKS: aiagent and mcpserver namespaces, Pod Identity associations
# ============================================================================
log_info "Cleaning up the EKS namespaces..."
if command -v kubectl >/dev/null 2>&1 && kubectl get namespaces >/dev/null 2>&1; then
    for namespace in "${K8S_NAMESPACES[@]}"; do
        if ! kubectl get namespace "${namespace}" >/dev/null 2>&1; then
            continue
        fi
        log_info "Deleting ingresses (and their load balancers) in namespace ${namespace}"
        kubectl delete ingress --all -n "${namespace}" --wait=true --timeout="${K8S_WAIT_SECONDS}s" || \
            fail "Ingresses in namespace ${namespace} were not deleted within ${K8S_WAIT_SECONDS}s"
        log_info "Deleting namespace ${namespace}"
        if kubectl delete namespace "${namespace}" --ignore-not-found --wait=true --timeout="${K8S_WAIT_SECONDS}s"; then
            log_success "Namespace ${namespace} deleted"
        else
            fail "Namespace ${namespace} was not deleted within ${K8S_WAIT_SECONDS}s"
        fi
    done
else
    fail "kubectl cannot reach ${CLUSTER_NAME}; namespaces ${K8S_NAMESPACES[*]} were not checked"
fi
for namespace in "${K8S_NAMESPACES[@]}"; do
    if ! ASSOCIATION_IDS=$(awsr eks list-pod-identity-associations --cluster-name "${CLUSTER_NAME}" \
        --namespace "${namespace}" --query 'associations[].associationId' --output text); then
        fail "Could not list Pod Identity associations for namespace ${namespace}"
        continue
    fi
    for association_id in ${ASSOCIATION_IDS}; do
        [[ "${association_id}" == "None" ]] && continue
        if awsr eks delete-pod-identity-association --cluster-name "${CLUSTER_NAME}" \
            --association-id "${association_id}" >/dev/null; then
            log_success "Pod Identity association ${association_id} (${namespace}) deleted"
        else
            fail "Could not delete Pod Identity association ${association_id} (${namespace})"
        fi
    done
done

# ============================================================================
# Cognito
# ============================================================================
log_info "Cleaning up the Cognito user pool..."
if USER_POOL_IDS=$(awsr cognito-idp list-user-pools --max-results 60 \
    --query "UserPools[?Name=='${USER_POOL_NAME}'].Id" --output text); then
    for user_pool_id in ${USER_POOL_IDS}; do
        [[ "${user_pool_id}" == "None" ]] && continue
        if awsr cognito-idp delete-user-pool --user-pool-id "${user_pool_id}"; then
            log_success "Cognito user pool ${user_pool_id} deleted"
        else
            fail "Could not delete Cognito user pool ${user_pool_id}"
        fi
    done
else
    fail "Could not list Cognito user pools"
fi

# ============================================================================
# Bedrock model invocation logging
# ============================================================================
log_info "Cleaning up Bedrock model invocation logging..."
# bedrock_logging_group: prints the log group the model invocation logging writes to, if any.
bedrock_logging_group() {
    local json
    json=$(awsr bedrock get-model-invocation-logging-configuration --output json) || return 1
    jq -r '.loggingConfig.cloudWatchConfig.logGroupName // empty' <<<"${json}"
}
if LOGGING_GROUP=$(bedrock_logging_group); then
    if [[ "${LOGGING_GROUP}" == "${BEDROCK_LOG_GROUP}" ]]; then
        if awsr bedrock delete-model-invocation-logging-configuration; then
            log_success "Bedrock model invocation logging configuration deleted"
        else
            fail "Could not delete the Bedrock model invocation logging configuration"
        fi
    fi
else
    fail "Could not read the Bedrock model invocation logging configuration"
fi
delete_log_group "${BEDROCK_LOG_GROUP}"

# ============================================================================
# ECR repositories
# ============================================================================
log_info "Cleaning up the ECR repositories..."
for repository in "${ECR_REPOSITORIES[@]}"; do
    status=0
    probe awsr ecr describe-repositories --repository-names "${repository}" || status=$?
    case "${status}" in
        0)
            if awsr ecr delete-repository --repository-name "${repository}" --force >/dev/null; then
                log_success "ECR repository ${repository} deleted"
            else
                fail "Could not delete ECR repository ${repository}"
            fi
            ;;
        1) ;;
        *) fail "Could not read ECR repository ${repository}: ${PROBE_OUTPUT}" ;;
    esac
done

# ============================================================================
# Local source directories
# ============================================================================
log_info "Cleaning up local directories..."
for dir in "${HOME}/environment/aiagent" "${HOME}/environment/mcpserver"; do
    if [[ -d "${dir}" ]]; then
        if rm -rf "${dir}"; then
            log_success "${dir} removed"
        else
            fail "Could not remove ${dir}"
        fi
    fi
done

# ============================================================================
# Report what is left
# ============================================================================
log_info "Checking for remaining workshop resources..."
LEFT=()
left() { LEFT+=("$1"); }
left_if() {
    local description="$1" value
    shift
    if ! value=$("$@" 2>&1); then
        left "${description}: could not check (${value})"
    elif [[ -n "${value}" && "${value}" != "None" ]]; then
        left "${description}: ${value//$'\n'/ }"
    fi
}
left_if "AgentCore Runtime ${RUNTIME_NAME}" awsr bedrock-agentcore-control list-agent-runtimes \
    --query "agentRuntimes[?agentRuntimeName=='${RUNTIME_NAME}'].agentRuntimeId" --output text
left_if "AgentCore Runtime log groups" awsr logs describe-log-groups \
    --log-group-name-prefix "/aws/bedrock-agentcore/runtimes/${RUNTIME_NAME}-" --query 'logGroups[].logGroupName' --output text
left_if "UI CloudFront distributions" ui_distribution_ids
REMAINING_OAI_CANDIDATES=$(ui_oai_ids_by_comment) || left "UI CloudFront OAIs: could not list them"
for oai_id in $(printf '%s\n%s\n' "${OAI_IDS}" "${REMAINING_OAI_CANDIDATES}" | sort -u); do
    probe awsr cloudfront get-cloud-front-origin-access-identity --id "${oai_id}"
    [[ $? == 1 ]] || left "UI CloudFront OAI ${oai_id}"
done
left_if "UI S3 buckets" awsr s3api list-buckets --prefix "${UI_BUCKET_PREFIX}" --query 'Buckets[].Name' --output text
probe awsr lambda get-function --function-name "${LAMBDA_NAME}"
[[ $? == 1 ]] || left "Lambda function ${LAMBDA_NAME}"
if [[ -n "${VPC_ID}" && "${VPC_ID}" != "None" ]]; then
    left_if "Security group ${LAMBDA_SG_NAME}" awsr ec2 describe-security-groups \
        --filters "Name=vpc-id,Values=${VPC_ID}" "Name=group-name,Values=${LAMBDA_SG_NAME}" --query 'SecurityGroups[].GroupId' --output text
fi
if command -v kubectl >/dev/null 2>&1; then
    for namespace in "${K8S_NAMESPACES[@]}"; do
        kubectl get namespace "${namespace}" >/dev/null 2>&1 && left "Kubernetes namespace ${namespace}"
    done
fi
for namespace in "${K8S_NAMESPACES[@]}"; do
    left_if "Pod Identity associations in ${namespace}" awsr eks list-pod-identity-associations --cluster-name "${CLUSTER_NAME}" \
        --namespace "${namespace}" --query 'associations[].associationId' --output text
done
left_if "Cognito user pool ${USER_POOL_NAME}" awsr cognito-idp list-user-pools --max-results 60 \
    --query "UserPools[?Name=='${USER_POOL_NAME}'].Id" --output text
bedrock_logs_to_workshop_group() {
    local group
    group=$(bedrock_logging_group) || return 1
    [[ "${group}" != "${BEDROCK_LOG_GROUP}" ]] || printf '%s\n' "${group}"
}
left_if "Bedrock model invocation logging to ${BEDROCK_LOG_GROUP}" bedrock_logs_to_workshop_group
for log_group in "/aws/lambda/${LAMBDA_NAME}" "${BEDROCK_LOG_GROUP}"; do
    left_if "Log group ${log_group}" awsr logs describe-log-groups --log-group-name-prefix "${log_group}" \
        --query "logGroups[?logGroupName=='${log_group}'].logGroupName" --output text
done
for repository in "${ECR_REPOSITORIES[@]}"; do
    probe awsr ecr describe-repositories --repository-names "${repository}"
    [[ $? == 1 ]] || left "ECR repository ${repository}"
done

if ((${#FAILURES[@]} > 0 || ${#LEFT[@]} > 0)); then
    log_error "Cleanup is incomplete. Fix the cause and run this script again before deleting workshop-stack."
    for failure in ${FAILURES[@]+"${FAILURES[@]}"}; do
        printf '  - failed: %s\n' "${failure}" >&2
    done
    for item in ${LEFT[@]+"${LEFT[@]}"}; do
        printf '  - left: %s\n' "${item}" >&2
    done
    exit 1
fi
log_success "All java-spring-ai-agents workshop resources are cleaned up. You can now delete workshop-stack."
