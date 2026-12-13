#!/usr/bin/env bash
# Deploys the AI agent to Amazon Bedrock AgentCore Runtime and its chat UI to S3 and CloudFront
# the way the "Amazon Bedrock AgentCore" deploy page does: copies ~/environment/aiagent to
# ~/environment/aiagent-agentcore, adds the AgentCore BOM and Runtime starter, writes
# InvocationService.java and the Dockerfile there, builds and pushes aiagent:agentcore (arm64)
# with buildx, creates or updates the aiagent runtime (VPC mode, Cognito JWT authorizer), and
# uploads the UI with an AgentCore config.json written into the copy only.
# Arguments: none.
# Side effects: replaces ~/environment/aiagent-agentcore, installs arm64 binfmt emulation, creates
# or selects the buildx builder arm64builder, pushes aiagent:agentcore to ECR, creates or updates
# the AgentCore runtime aiagent, creates the S3 bucket aiagent-ui-<account>-<region>, the
# CloudFront OAI "OAI for aiagent UI" and distribution "aiagent UI" when missing, and records
# ownership and endpoints in the suite state file for 99-cleanup.sh.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_suite-lib.sh
source "${SCRIPT_DIR}/_suite-lib.sh"

print_prerequisites "docker with buildx, rsync, GNU sed, ECR, AgentCore control-plane, S3, and CloudFront access"
init_context
load_state
require_cmd docker
require_cmd rsync
docker buildx version >/dev/null 2>&1 || die "docker buildx is not installed"
require_state MCP_URL COGNITO_USER_POOL_ID COGNITO_CLIENT_ID DB_PARAMETER_NAME DB_SECRET_ID
require_workshop_role aiagent-agentcore-runtime-role
ensure_ecr_repository aiagent
[[ -f "${AIAGENT_DIR}/pom.xml" ]] || die "AI-agent source not found. Run 01-setup.sh first."
AGENTCORE_DIR="${ENVIRONMENT_DIR}/aiagent-agentcore"

# Preparing the build directory
rsync -aq --delete "${AIAGENT_DIR}/" "${AGENTCORE_DIR}/" \
  --exclude target --exclude .git

# Adding dependencies (the page's guarded seds)
grep -q 'spring-ai-agentcore-bom' "${AGENTCORE_DIR}/pom.xml" || \
sed -i '/<dependencyManagement>/,/<\/dependencyManagement>/ {
    /<dependencies>/a\
            <dependency>\
                <groupId>org.springaicommunity</groupId>\
                <artifactId>spring-ai-agentcore-bom</artifactId>\
                <version>2.4.1</version>\
                <type>pom</type>\
                <scope>import</scope>\
            </dependency>
}' "${AGENTCORE_DIR}/pom.xml"
grep -q 'spring-ai-agentcore-runtime-starter' "${AGENTCORE_DIR}/pom.xml" || \
sed -i '0,/<dependencies>/{/<dependencies>/a\
        <!-- AgentCore dependencies -->\
        <dependency>\
            <groupId>org.springaicommunity</groupId>\
            <artifactId>spring-ai-agentcore-runtime-starter</artifactId>\
        </dependency>
}' "${AGENTCORE_DIR}/pom.xml"
if ! grep -q 'spring-ai-agentcore-bom' "${AGENTCORE_DIR}/pom.xml" || \
  ! grep -q 'spring-ai-agentcore-runtime-starter' "${AGENTCORE_DIR}/pom.xml"; then
  die "Could not add the AgentCore BOM and Runtime starter to ${AGENTCORE_DIR}/pom.xml"
fi

# Creating the invocation service
cat <<'EOF' > "${AGENTCORE_DIR}/src/main/java/com/example/agent/InvocationService.java"
package com.example.agent;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.util.Base64;
import org.springaicommunity.agentcore.context.AgentCoreHeaders;
import org.springaicommunity.agentcore.annotation.AgentCoreInvocation;
import org.springaicommunity.agentcore.context.AgentCoreContext;
import org.springframework.stereotype.Service;
import reactor.core.publisher.Flux;

@Service
public class InvocationService {
    private final ChatService chatService;
    private final ObjectMapper objectMapper = new ObjectMapper();

    public InvocationService(ChatService chatService) {
        this.chatService = chatService;
    }

    @AgentCoreInvocation
    public Flux<String> handleInvocation(InvocationRequest request, AgentCoreContext context) throws Exception {
        String jwt = context.getHeader(AgentCoreHeaders.AUTHORIZATION).replace("Bearer ", "");
        String payload = new String(Base64.getUrlDecoder().decode(jwt.split("\\.")[1]));
        JsonNode claims = objectMapper.readTree(payload);
        String visitorId = claims.get("sub").asText().replace("-", "").substring(0, 25);
        String authTime = claims.get("auth_time").asText();
        String sessionId = visitorId + ":" + authTime;
        return chatService.chat(request.prompt(), sessionId);
    }
}
EOF

# Building the container image
cat <<'EOF' > "${AGENTCORE_DIR}/Dockerfile"
FROM public.ecr.aws/docker/library/maven:3-amazoncorretto-25-al2023 AS builder

COPY ./pom.xml ./pom.xml
COPY src ./src/

RUN rm -rf src/main/resources/static
RUN mvn clean package -DskipTests -ntp && mv target/*.jar app.jar

FROM public.ecr.aws/docker/library/amazoncorretto:25-al2023

RUN yum install -y shadow-utils

RUN groupadd --system spring -g 1000
RUN adduser spring -u 1000 -g 1000

COPY --from=builder app.jar app.jar

USER 1000:1000
EXPOSE 8080

ENTRYPOINT ["java", "-jar", "/app.jar"]
EOF

ECR_URI="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com/aiagent"
aws_cli ecr get-login-password | docker login --username AWS --password-stdin "${ECR_URI}"
BUILDX_LOG="${SUITE_LOG_DIR}/agentcore-buildx.log"
log "Building + pushing aiagent:agentcore (arm64) via buildx (full log: ${BUILDX_LOG})"
(
  docker run --privileged --rm tonistiigi/binfmt --install arm64 &&
  { docker buildx create --name arm64builder --use || docker buildx use arm64builder; } &&
  docker buildx inspect --bootstrap &&
  cd "${AGENTCORE_DIR}" &&
  docker buildx build --platform linux/arm64 -t "${ECR_URI}:agentcore" --push .
) >>"${BUILDX_LOG}" 2>&1 \
  || { warn "buildx build failed — last 40 lines of ${BUILDX_LOG}:"; tail -n 40 "${BUILDX_LOG}" >&2; die "agentcore buildx build failed"; }
CONTAINER_URI="${ECR_URI}:agentcore"
state_set AGENTCORE_IMAGE_URI "${CONTAINER_URI}"

# Deploying the application, step 1: VPC and network resources
VPC_ID=$(aws_cli ec2 describe-vpcs \
  --filters "Name=tag:Name,Values=workshop-vpc" \
  --query 'Vpcs[0].VpcId' --output text)
is_none "${VPC_ID}" && die "VPC workshop-vpc was not found"
case "${AWS_REGION}" in
  us-east-1) AZ_IDS="use1-az1,use1-az2,use1-az4" ;;
  us-west-2) AZ_IDS="usw2-az1,usw2-az2,usw2-az3" ;;
  *) AZ_IDS="*" ;;
esac
SUBNET_IDS=$(aws_cli ec2 describe-subnets \
  --filters "Name=vpc-id,Values=${VPC_ID}" \
            "Name=tag:aws-cdk:subnet-type,Values=Private" \
            "Name=availability-zone-id,Values=${AZ_IDS}" \
  --query 'Subnets[*].SubnetId' --output json)
[[ "$(jq length <<<"${SUBNET_IDS}")" -gt 0 ]] || die "No private subnets in AgentCore-supported Availability Zones (${AZ_IDS})"
SG_ID=$(aws_cli ec2 describe-security-groups \
  --filters "Name=group-name,Values=workshop-db-sg" \
  --query 'SecurityGroups[0].GroupId' --output text)
is_none "${SG_ID}" && die "Required workshop-db-sg was not found"

# Step 2: database credentials and MCP Server URL
DB_URL=$(aws_cli ssm get-parameter --name "${DB_PARAMETER_NAME}" --query Parameter.Value --output text)
DB_JSON=$(aws_cli secretsmanager get-secret-value --secret-id "${DB_SECRET_ID}" --query SecretString --output text)
DB_USER=$(jq -r .username <<<"${DB_JSON}")
DB_PASS=$(jq -r .password <<<"${DB_JSON}")

# Step 3: create or update the runtime
USER_POOL_ID="${COGNITO_USER_POOL_ID}"
CLIENT_ID="${COGNITO_CLIENT_ID}"
COGNITO_DISCOVERY="https://cognito-idp.${AWS_REGION}.amazonaws.com/${USER_POOL_ID}/.well-known/openid-configuration"
ENV_VARS=$(jq -n \
  --arg db_url "${DB_URL}" \
  --arg db_user "${DB_USER}" \
  --arg db_pass "${DB_PASS}" \
  --arg mcp_url "${MCP_URL}" \
  '{SPRING_DATASOURCE_URL: $db_url, SPRING_DATASOURCE_USERNAME: $db_user, SPRING_DATASOURCE_PASSWORD: $db_pass, SPRING_AI_MCP_CLIENT_STREAMABLEHTTP_CONNECTIONS_SERVER1_URL: $mcp_url}')
unset DB_JSON DB_USER DB_PASS
ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/aiagent-agentcore-runtime-role"
ARTIFACT="{\"containerConfiguration\":{\"containerUri\":\"${CONTAINER_URI}\"}}"
NETWORK="{\"networkMode\":\"VPC\",\"networkModeConfig\":{\"subnets\":${SUBNET_IDS},\"securityGroups\":[\"${SG_ID}\"]}}"
AUTHORIZER="{\"customJWTAuthorizer\":{\"discoveryUrl\":\"${COGNITO_DISCOVERY}\",\"allowedClients\":[\"${CLIENT_ID}\"]}}"
HEADERS='{"requestHeaderAllowlist":["Authorization"]}'

RUNTIME_ID=$(aws_cli bedrock-agentcore-control list-agent-runtimes \
  --query "agentRuntimes[?agentRuntimeName=='aiagent'].agentRuntimeId | [0]" --output text)
if is_none "${RUNTIME_ID}"; then
  RUNTIME_RESPONSE=$(aws_cli bedrock-agentcore-control create-agent-runtime \
    --agent-runtime-name aiagent \
    --role-arn "${ROLE_ARN}" \
    --agent-runtime-artifact "${ARTIFACT}" \
    --network-configuration "${NETWORK}" \
    --authorizer-configuration "${AUTHORIZER}" \
    --request-header-configuration "${HEADERS}" \
    --environment-variables "${ENV_VARS}" \
    --tags "suite=${SUITE_OWNER}")
  state_set AGENTCORE_RUNTIME_CREATED true
else
  [[ "${AGENTCORE_RUNTIME_CREATED:-}" == true ]] || \
    die "Runtime aiagent exists but is not recorded as suite-created in ${STATE_FILE}; refusing to update it"
  RUNTIME_RESPONSE=$(aws_cli bedrock-agentcore-control update-agent-runtime \
    --agent-runtime-id "${RUNTIME_ID}" \
    --role-arn "${ROLE_ARN}" \
    --agent-runtime-artifact "${ARTIFACT}" \
    --network-configuration "${NETWORK}" \
    --authorizer-configuration "${AUTHORIZER}" \
    --request-header-configuration "${HEADERS}" \
    --environment-variables "${ENV_VARS}")
fi
unset ENV_VARS
RUNTIME_ID=$(jq -r '.agentRuntimeId' <<<"${RUNTIME_RESPONSE}")
RUNTIME_VERSION=$(jq -r '.agentRuntimeVersion' <<<"${RUNTIME_RESPONSE}")
unset RUNTIME_RESPONSE
is_none "${RUNTIME_ID}" && die "AgentCore did not return a runtime ID"
state_set AGENTCORE_RUNTIME_ID "${RUNTIME_ID}"

# Step 4: wait for the runtime to be ready
version_args=()
is_none "${RUNTIME_VERSION}" || version_args=(--agent-runtime-version "${RUNTIME_VERSION}")
STATUS=""
for i in {1..40}; do
  STATUS=$(aws_cli bedrock-agentcore-control get-agent-runtime --agent-runtime-id "${RUNTIME_ID}" \
    "${version_args[@]}" --query status --output text)
  [[ "${STATUS}" == READY ]] && break
  [[ "${STATUS}" == CREATE_FAILED || "${STATUS}" == UPDATE_FAILED ]] && die "AgentCore Runtime entered ${STATUS}"
  log "Waiting for AgentCore Runtime version ${RUNTIME_VERSION}: ${STATUS} (${i}/40)"
  ((i == 40)) || sleep 15
done
[[ "${STATUS}" == READY ]] || die "AgentCore Runtime did not become READY after 600 seconds"

# Testing the AI Agent: the invocation endpoint
RUNTIME_ARN="arn:aws:bedrock-agentcore:${AWS_REGION}:${ACCOUNT_ID}:runtime/${RUNTIME_ID}"
RUNTIME_ARN_ENCODED=$(printf '%s' "${RUNTIME_ARN}" | jq -sRr @uri)
API_ENDPOINT="https://bedrock-agentcore.${AWS_REGION}.amazonaws.com/runtimes/${RUNTIME_ARN_ENCODED}/invocations?qualifier=DEFAULT"
state_set AGENTCORE_LOG_GROUP "/aws/bedrock-agentcore/runtimes/${RUNTIME_ID}-DEFAULT"

# Deploying the UI, step 1: S3 bucket
UI_BUCKET="aiagent-ui-${ACCOUNT_ID}-${AWS_REGION}"
if aws_cli s3api head-bucket --bucket "${UI_BUCKET}" >/dev/null 2>&1; then
  if [[ "${AGENTCORE_UI_BUCKET_CREATED:-}" != true ]]; then
    tags=$(aws_cli s3api get-bucket-tagging --bucket "${UI_BUCKET}" --query 'TagSet' --output json 2>/dev/null || printf '[]')
    if jq -e --arg owner "${SUITE_OWNER}" '.[] | select(.Key == "suite" and .Value == $owner)' >/dev/null <<<"${tags}"; then
      state_set AGENTCORE_UI_BUCKET_CREATED true
    else
      warn "UI bucket ${UI_BUCKET} was not created by this suite; using it without taking ownership"
      state_set AGENTCORE_UI_BUCKET_CREATED false
    fi
  fi
else
  if [[ "${AWS_REGION}" == "us-east-1" ]]; then
    aws_cli s3api create-bucket --bucket "${UI_BUCKET}" >/dev/null
  else
    aws_cli s3api create-bucket --bucket "${UI_BUCKET}" \
      --create-bucket-configuration LocationConstraint="${AWS_REGION}" >/dev/null
  fi
  aws_cli s3api put-bucket-tagging --bucket "${UI_BUCKET}" --tagging "TagSet=[{Key=suite,Value=${SUITE_OWNER}}]" >/dev/null
  state_set AGENTCORE_UI_BUCKET_CREATED true
fi
state_set AGENTCORE_UI_BUCKET "${UI_BUCKET}"
aws_cli s3api get-public-access-block --bucket "${UI_BUCKET}" --query PublicAccessBlockConfiguration --output json \
  | jq -e 'all(.[]; . == true)' >/dev/null || die "UI bucket ${UI_BUCKET} does not block all public access"

# Step 2: CloudFront origin access identity (reused when the state or the page's comment finds one)
OAI_COMMENT="OAI for aiagent UI"
OAI_ID=""
if [[ -n "${AGENTCORE_OAI_ID:-}" ]] && aws_cli cloudfront get-cloud-front-origin-access-identity --id "${AGENTCORE_OAI_ID}" >/dev/null 2>&1; then
  OAI_ID="${AGENTCORE_OAI_ID}"
else
  OAI_ID=$(aws_cli cloudfront list-cloud-front-origin-access-identities \
    --query "CloudFrontOriginAccessIdentityList.Items[?Comment=='${OAI_COMMENT}'].Id | [0]" --output text)
  if is_none "${OAI_ID}"; then
    OAI_ID=$(aws_cli cloudfront create-cloud-front-origin-access-identity \
      --cloud-front-origin-access-identity-config \
        "{\"CallerReference\":\"aiagent-$(date +%s)\",\"Comment\":\"${OAI_COMMENT}\"}" \
      --query CloudFrontOriginAccessIdentity.Id --output text)
    state_set AGENTCORE_OAI_CREATED true
  else
    warn "CloudFront OAI ${OAI_ID} was not created by this suite; using it without taking ownership"
    state_set AGENTCORE_OAI_CREATED false
  fi
fi
state_set AGENTCORE_OAI_ID "${OAI_ID}"
OAI_CANONICAL=$(aws_cli cloudfront get-cloud-front-origin-access-identity --id "${OAI_ID}" \
  --query 'CloudFrontOriginAccessIdentity.S3CanonicalUserId' --output text)

# Step 3: bucket policy for the OAI
aws_cli s3api put-bucket-policy --bucket "${UI_BUCKET}" --policy "{
  \"Version\": \"2012-10-17\",
  \"Statement\": [{
    \"Effect\": \"Allow\",
    \"Principal\": {\"CanonicalUser\": \"${OAI_CANONICAL}\"},
    \"Action\": \"s3:GetObject\",
    \"Resource\": \"arn:aws:s3:::${UI_BUCKET}/*\"
  }]
}"

# Step 4: CloudFront distribution (the page's configuration)
DIST_COMMENT="aiagent UI"
CF_DIST_ID=""
if [[ -n "${AGENTCORE_DISTRIBUTION_ID:-}" ]] && aws_cli cloudfront get-distribution --id "${AGENTCORE_DISTRIBUTION_ID}" >/dev/null 2>&1; then
  CF_DIST_ID="${AGENTCORE_DISTRIBUTION_ID}"
else
  CF_DIST_ID=$(aws_cli cloudfront list-distributions \
    --query "DistributionList.Items[?Comment=='${DIST_COMMENT}'].Id | [0]" --output text)
  if is_none "${CF_DIST_ID}"; then
    DIST_FILE="${WORK_DIR}/cloudfront-create.json"
    jq -n --arg caller "aiagent-$(date +%s)" --arg comment "${DIST_COMMENT}" --arg bucket "${UI_BUCKET}" \
      --arg domain "${UI_BUCKET}.s3.${AWS_REGION}.amazonaws.com" --arg oai "origin-access-identity/cloudfront/${OAI_ID}" '{
        CallerReference: $caller, Comment: $comment, Enabled: true, DefaultRootObject: "index.html",
        Origins: {Quantity: 1, Items: [{Id: ("S3-" + $bucket), DomainName: $domain, S3OriginConfig: {OriginAccessIdentity: $oai}}]},
        DefaultCacheBehavior: {
          TargetOriginId: ("S3-" + $bucket), ViewerProtocolPolicy: "redirect-to-https",
          AllowedMethods: {Quantity: 2, Items: ["GET", "HEAD"], CachedMethods: {Quantity: 2, Items: ["GET", "HEAD"]}},
          ForwardedValues: {QueryString: false, Cookies: {Forward: "none"}},
          MinTTL: 0, DefaultTTL: 86400, MaxTTL: 31536000, Compress: true},
        CustomErrorResponses: {Quantity: 1, Items: [{ErrorCode: 403, ResponsePagePath: "/index.html", ResponseCode: "200", ErrorCachingMinTTL: 300}]},
        PriceClass: "PriceClass_100"}' > "${DIST_FILE}"
    CF_DIST_ID=$(aws_cli cloudfront create-distribution --distribution-config "file://${DIST_FILE}" \
      --query 'Distribution.Id' --output text)
    state_set AGENTCORE_DISTRIBUTION_CREATED true
  else
    warn "CloudFront distribution ${CF_DIST_ID} was not created by this suite; using it without taking ownership"
    state_set AGENTCORE_DISTRIBUTION_CREATED false
  fi
fi
state_set AGENTCORE_DISTRIBUTION_ID "${CF_DIST_ID}"

# Step 5: UI configuration in the build directory copy, upload, invalidation (the page's loop)
UI_DIR="${AGENTCORE_DIR}/src/main/resources/static"
cat > "${UI_DIR}/config.json" << EOF
{
  "userPoolId": "${USER_POOL_ID}",
  "clientId": "${CLIENT_ID}",
  "region": "${AWS_REGION}",
  "apiEndpoint": "${API_ENDPOINT}"
}
EOF
for file in "${UI_DIR}"/*.html "${UI_DIR}"/*.js "${UI_DIR}"/*.css "${UI_DIR}"/*.json "${UI_DIR}"/*.svg; do
  if [ -f "${file}" ]; then
    filename=$(basename "${file}")
    case "${filename}" in
      *.html) CONTENT_TYPE="text/html" ;;
      *.js) CONTENT_TYPE="application/javascript" ;;
      *.css) CONTENT_TYPE="text/css" ;;
      *.json) CONTENT_TYPE="application/json" ;;
      *.svg) CONTENT_TYPE="image/svg+xml" ;;
    esac
    aws_cli s3 cp "${file}" "s3://${UI_BUCKET}/${filename}" \
      --content-type "${CONTENT_TYPE}" --only-show-errors
  fi
done
aws_cli cloudfront create-invalidation \
  --distribution-id "${CF_DIST_ID}" \
  --paths "/*" >/dev/null

# Step 6: wait for CloudFront
cf_status=""
for i in {1..60}; do
  cf_status=$(aws_cli cloudfront get-distribution --id "${CF_DIST_ID}" --query Distribution.Status --output text)
  [[ "${cf_status}" == "Deployed" ]] && break
  log "Waiting for CloudFront distribution: ${cf_status} (${i}/60)"
  ((i == 60)) || sleep 15
done
[[ "${cf_status}" == "Deployed" ]] || die "CloudFront distribution did not deploy"
CF_DOMAIN=$(aws_cli cloudfront get-distribution --id "${CF_DIST_ID}" --query 'Distribution.DomainName' --output text)
wait_for_http_status "AgentCore UI" "https://${CF_DOMAIN}" '^(200)$' 40 15
ui_config=$(curl --fail-with-body -sS --connect-timeout 10 --max-time 30 "https://${CF_DOMAIN}/config.json")
[[ "$(jq -r '.apiEndpoint' <<<"${ui_config}")" == "${API_ENDPOINT}" ]] || die "The UI config.json does not point to the AgentCore endpoint"
if grep -q 'bedrock-agentcore' "${AIAGENT_DIR}/src/main/resources/static/config.json"; then
  die "${AIAGENT_DIR}/src/main/resources/static/config.json points to AgentCore; it must stay unchanged"
fi

state_set AGENTCORE_UI_ENDPOINT "https://${CF_DOMAIN}"
state_set ACTIVE_TARGET agentcore
state_set AGENTCORE_ENDPOINT "${API_ENDPOINT}"
state_set AIAGENT_ENDPOINT "${API_ENDPOINT}"
log "AgentCore Runtime created or updated: ${RUNTIME_ID} (version ${RUNTIME_VERSION})"
log "AgentCore UI created or updated: https://${CF_DOMAIN}"
