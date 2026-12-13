#!/bin/bash
set -e

echo "=============================================="
echo "10-mcp-runtime-redeploy.sh - MCP Server Redeploy"
echo "=============================================="

# Check if .envrc exists
if [ ! -f ~/environment/.envrc ]; then
    echo "Error: ~/environment/.envrc not found. Run previous scripts first."
    exit 1
fi

# Source existing environment
source ~/environment/.envrc 2>/dev/null || true

# Verify required variables
if [ -z "${MCP_RUNTIME_ID}" ] || [ -z "${GATEWAY_ID}" ]; then
    echo "Error: Missing required variables. Run 05-mcp-runtime.sh and 06-mcp-gateway.sh first."
    exit 1
fi

# Get account ID and region
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text --no-cli-pager)
AWS_REGION=$(aws configure get region)

echo "Account: ${ACCOUNT_ID}"
echo "Region: ${AWS_REGION}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

## Adding expense tools to the MCP server

echo ""
echo "## Adding expense tools to the MCP server"
BACKOFFICE_SRC=~/environment/backoffice/src/main/java/com/example/backoffice

if [ -f "${BACKOFFICE_SRC}/expense/ExpenseTools.java" ]; then
    echo "Expense tools already exist in ~/environment/backoffice"
else
    echo "1. Copy the expense package"
    cp -r "${SCRIPT_DIR}/../backoffice/expense" "${BACKOFFICE_SRC}/expense"
    echo "2. Add ExpenseTools.java"
    cp "${SCRIPT_DIR}/../backoffice/tools/expense/ExpenseTools.java" "${BACKOFFICE_SRC}/expense/ExpenseTools.java"
    echo "3. Register expenseTools in BackofficeApplication.java"
    cp "${SCRIPT_DIR}/../backoffice/tools/expense/BackofficeApplication.java" "${BACKOFFICE_SRC}/BackofficeApplication.java"
    (cd ~/environment/backoffice && git add . && git commit -q -m "Add expense tools")
fi

echo "4. Create the DynamoDB table for expenses"
if aws dynamodb describe-table --table-name "backoffice-expense" --region ${AWS_REGION} --no-cli-pager >/dev/null 2>&1; then
    echo "DynamoDB table backoffice-expense already exists"
else
    aws dynamodb create-table \
        --table-name "backoffice-expense" \
        --attribute-definitions \
            AttributeName=pk,AttributeType=S \
            AttributeName=sk,AttributeType=S \
            AttributeName=expenseReference,AttributeType=S \
            AttributeName=tripReference,AttributeType=S \
        --key-schema AttributeName=pk,KeyType=HASH AttributeName=sk,KeyType=RANGE \
        --global-secondary-indexes \
            "IndexName=expenseReference-index,KeySchema=[{AttributeName=expenseReference,KeyType=HASH}],Projection={ProjectionType=ALL}" \
            "IndexName=tripReference-index,KeySchema=[{AttributeName=tripReference,KeyType=HASH}],Projection={ProjectionType=ALL}" \
        --billing-mode PAY_PER_REQUEST \
        --region ${AWS_REGION} \
        --no-cli-pager
    aws dynamodb wait table-exists --table-name "backoffice-expense" --region ${AWS_REGION}
    echo "Table created: backoffice-expense"
fi

## Building and pushing the container image

echo ""
echo "## Redeploying the MCP server"
echo "1. Build and push the container image"

ECR_URI="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com/backoffice"

aws ecr get-login-password --region ${AWS_REGION} --no-cli-pager | \
    docker login --username AWS --password-stdin "${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"

cd ~/environment/backoffice
echo "Building container image (this may take a few minutes)..."
mvn -ntp spring-boot:build-image \
    -DskipTests \
    -Dspring-boot.build-image.imageName="${ECR_URI}:latest" \
    -Dspring-boot.build-image.imagePlatform=linux/arm64 \
    -Dspring-boot.build-image.builder=paketobuildpacks/builder-noble-java-tiny

echo "Pushing container image to ECR..."
docker push "${ECR_URI}:latest"

## Updating the AgentCore Runtime

echo ""
echo "2. Update the AgentCore Runtime"

aws bedrock-agentcore-control update-agent-runtime \
    --agent-runtime-id "${MCP_RUNTIME_ID}" \
    --role-arn "arn:aws:iam::${ACCOUNT_ID}:role/backoffice-role" \
    --agent-runtime-artifact "{\"containerConfiguration\":{\"containerUri\":\"${ECR_URI}:latest\"}}" \
    --protocol-configuration '{"serverProtocol":"MCP"}' \
    --network-configuration "{\"networkMode\":\"VPC\",\"networkModeConfig\":{\"subnets\":[\"${SUBNET_ID}\"],\"securityGroups\":[\"${SG_ID}\"]}}" \
    --authorizer-configuration "{\"customJWTAuthorizer\":{\"discoveryUrl\":\"${GATEWAY_DISCOVERY_URL}\",\"allowedClients\":[\"${GATEWAY_CLIENT_ID}\"]}}" \
    --region ${AWS_REGION} \
    --no-cli-pager

echo -n "Waiting for runtime"
while true; do
    STATUS=$(aws bedrock-agentcore-control get-agent-runtime \
    --agent-runtime-id "${MCP_RUNTIME_ID}" --region ${AWS_REGION} \
    --no-cli-pager --query 'status' --output text)
    case "${STATUS}" in READY) break ;; *FAILED|*UNSUCCESSFUL) echo " ${STATUS}"; exit 1 ;; esac
    echo -n "."; sleep 5
done; echo " READY"

## Synchronizing the Gateway target

echo ""
echo "3. Synchronize the Gateway target"

BACKOFFICE_TARGET_ID=$(aws bedrock-agentcore-control list-gateway-targets \
    --gateway-identifier "${GATEWAY_ID}" --region ${AWS_REGION} --no-cli-pager \
    --query "items[?name=='backoffice'].targetId | [0]" --output text)

aws bedrock-agentcore-control synchronize-gateway-targets \
    --gateway-identifier "${GATEWAY_ID}" \
    --target-id-list "${BACKOFFICE_TARGET_ID}" \
    --region ${AWS_REGION} \
    --no-cli-pager

echo "Gateway target synchronized"

echo ""
echo "=============================================="
echo "MCP Server redeploy complete!"
echo "=============================================="
