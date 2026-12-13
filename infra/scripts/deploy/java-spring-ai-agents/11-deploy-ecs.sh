#!/usr/bin/env bash
# Deploys the AI agent to the precreated Amazon ECS Express Mode service the way the "Amazon ECS"
# deploy page does: adds the Jib plugin to ~/environment/aiagent/pom.xml when missing, builds and
# pushes aiagent:latest, sets the fast deployment configuration, updates the primary container
# (image by digest, MCP URL and Cognito issuer; port, logs and secrets kept), and waits for the
# deployment and /actuator/health.
# Arguments: none.
# Side effects: edits ~/environment/aiagent/pom.xml (Jib plugin), pushes to ECR, updates the ECS
# service aiagent (never deletes it), saves the original deployment configuration and primary
# container for 99-cleanup.sh, records the endpoint in the suite state file.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_suite-lib.sh
source "${SCRIPT_DIR}/_suite-lib.sh"

print_prerequisites "docker, Maven, GNU sed, and the precreated aiagent ECS Express service"
init_context
load_state
require_state MCP_URL COGNITO_ISSUER_URI
[[ -f "${AIAGENT_DIR}/pom.xml" ]] || die "AI-agent source not found. Run 01-setup.sh first."

# Building the container image (the same guarded sed as the page)
add_jib_plugin "${AIAGENT_DIR}"
build_and_push_jib "${AIAGENT_DIR}" aiagent latest

AI_SERVICE_ARN=$(aws_cli ecs describe-services --cluster aiagent --services aiagent \
  --query 'services[0].serviceArn' --output text)
is_none "${AI_SERVICE_ARN}" && die "Precreated ECS service aiagent was not found"

# Restore snapshots for 99-cleanup.sh, taken before the first change.
if [[ -z "${ECS_ORIGINAL_DEPLOYMENT_CONFIG_B64:-}" ]]; then
  state_set ECS_ORIGINAL_DEPLOYMENT_CONFIG_B64 "$(encode_b64 "$(aws_cli ecs describe-services --cluster aiagent \
    --services aiagent --query 'services[0].deploymentConfiguration' --output json | jq -c .)")"
fi
if [[ -z "${ECS_ORIGINAL_PRIMARY_CONTAINER_PATH:-}" ]]; then
  backup_dir="${WORK_DIR}/ecs-backups"
  mkdir -p "${backup_dir}"
  chmod 700 "${backup_dir}"
  backup_file="${backup_dir}/original-primary-container.json"
  if [[ -n "${ECS_ORIGINAL_PRIMARY_CONTAINER_B64:-}" ]]; then
    decode_b64 "${ECS_ORIGINAL_PRIMARY_CONTAINER_B64}" > "${backup_file}"
  else
    aws_cli ecs describe-express-gateway-service --service-arn "${AI_SERVICE_ARN}" \
      --query 'service.activeConfigurations[0].primaryContainer' --output json \
      | jq -c '{image,containerPort,awsLogsConfiguration,repositoryCredentials,command,environment,secrets} | with_entries(select(.value != null))' \
      > "${backup_file}"
  fi
  chmod 600 "${backup_file}"
  state_set ECS_ORIGINAL_PRIMARY_CONTAINER_PATH "${backup_file}"
  state_unset ECS_ORIGINAL_PRIMARY_CONTAINER_B64
elif [[ ! -f "${ECS_ORIGINAL_PRIMARY_CONTAINER_PATH}" ]]; then
  die "ECS restore snapshot is missing: ${ECS_ORIGINAL_PRIMARY_CONTAINER_PATH}"
fi

# Deploying the AI Agent, step 1: speed up deployment for the workshop
APP_NAME=aiagent
aws_cli ecs update-service \
  --cluster ${APP_NAME} \
  --service ${APP_NAME} \
  --deployment-configuration '{
    "maximumPercent": 200,
    "minimumHealthyPercent": 0,
    "bakeTimeInMinutes": 0,
    "canaryConfiguration": {"canaryPercent": 100, "canaryBakeTimeInMinutes": 0}
  }' >/dev/null

# Step 2: update the container configuration (the page's jq filter, verbatim)
IMAGE_DIGEST=$(aws_cli ecr describe-images --repository-name aiagent --image-ids imageTag=latest \
  --query 'imageDetails[0].imageDigest' --output text)
is_none "${IMAGE_DIGEST}" && die "aiagent:latest was not found in ECR"
IMAGE=${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com/aiagent@${IMAGE_DIGEST}
PRIMARY_CONTAINER=$(aws_cli ecs describe-express-gateway-service --service-arn "${AI_SERVICE_ARN}" \
  --query 'service.activeConfigurations[0].primaryContainer' --output json \
  | jq -c --arg image "${IMAGE}" --arg mcp "${MCP_URL}" --arg issuer "${COGNITO_ISSUER_URI}" '
    {image, containerPort, awsLogsConfiguration, repositoryCredentials, command, environment, secrets}
    | with_entries(select(.value != null))
    | .image = $image
    | .environment = [(.environment // [])[]
        | select(.name != "SPRING_AI_MCP_CLIENT_STREAMABLEHTTP_CONNECTIONS_SERVER1_URL"
          and .name != "SPRING_SECURITY_OAUTH2_RESOURCESERVER_JWT_ISSUER_URI")]
      + [{name: "SPRING_AI_MCP_CLIENT_STREAMABLEHTTP_CONNECTIONS_SERVER1_URL", value: $mcp},
         {name: "SPRING_SECURITY_OAUTH2_RESOURCESERVER_JWT_ISSUER_URI", value: $issuer}]')
jq -e '.containerPort and .awsLogsConfiguration and ((.secrets // []) | length > 0)' >/dev/null <<<"${PRIMARY_CONTAINER}" || \
  die "Current ECS container configuration lacks containerPort, awsLogsConfiguration or secrets: refusing to update"
aws_cli ecs update-express-gateway-service \
  --service-arn "${AI_SERVICE_ARN}" \
  --primary-container "${PRIMARY_CONTAINER}" >/dev/null

# Step 3: wait for deployment to complete
stable=false
for i in {1..40}; do
  read -r DEPLOYMENTS RUNNING DESIRED <<< "$(aws_cli ecs describe-services --cluster aiagent --services aiagent \
    --query 'services[0].[length(deployments), runningCount, desiredCount]' --output text)"
  ACTIVE_IMAGE=$(aws_cli ecs describe-express-gateway-service --service-arn "${AI_SERVICE_ARN}" \
    --query 'service.activeConfigurations[0].primaryContainer.image' --output text)
  if [[ "${DEPLOYMENTS}" == "1" && "${RUNNING}" == "${DESIRED}" && "${ACTIVE_IMAGE}" == "${IMAGE}" ]]; then
    stable=true
    break
  fi
  log "Waiting for ECS deployment (${i}/40): deployments=${DEPLOYMENTS}, running=${RUNNING}/${DESIRED}"
  ((i == 40)) || sleep 15
done
[[ "${stable}" == true ]] || die "ECS deployment did not complete on image ${IMAGE} after 600 seconds"
active_container=$(aws_cli ecs describe-express-gateway-service --service-arn "${AI_SERVICE_ARN}" \
  --query 'service.activeConfigurations[0].primaryContainer' --output json)
jq -e '.containerPort == 8080 and .awsLogsConfiguration != null and ((.secrets // []) | length > 0)' >/dev/null <<<"${active_container}" || \
  die "Active ECS container configuration lost containerPort, awsLogsConfiguration or secrets after the update"

# Testing the AI Agent
SVC_HOST=$(aws_cli ecs describe-express-gateway-service --service-arn "${AI_SERVICE_ARN}" \
  --query 'service.activeConfigurations[0].ingressPaths[0].endpoint' --output text)
is_none "${SVC_HOST}" && die "ECS Express endpoint is unavailable"
AIAGENT_ENDPOINT="https://${SVC_HOST#https://}"
wait_for_http_status "ECS AI-agent health" "${AIAGENT_ENDPOINT}/actuator/health" '^(200)$' 30 10
state_set ECS_SERVICE_ARN "${AI_SERVICE_ARN}"
state_set ECS_IMAGE_URI "${IMAGE}"
state_set ACTIVE_TARGET ecs
state_set ECS_ENDPOINT "${AIAGENT_ENDPOINT}"
state_set AIAGENT_ENDPOINT "${AIAGENT_ENDPOINT}"
log "AI agent updated on the precreated ECS service: ${AIAGENT_ENDPOINT}. The service is never deleted by this suite."
