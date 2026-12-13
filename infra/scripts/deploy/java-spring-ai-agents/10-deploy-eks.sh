#!/usr/bin/env bash
# Deploys the AI agent to Amazon EKS the way the "Amazon EKS" deploy page does: adds the Jib
# plugin to ~/environment/aiagent/pom.xml when missing, builds and pushes aiagent:latest, creates
# the aiagent namespace, service account and Pod Identity association, writes and applies the
# page's manifests to ~/environment/aiagent/k8s, and waits for the rollout, the internet-facing
# ALB and /actuator/health.
# Arguments: none.
# Side effects: edits ~/environment/aiagent/pom.xml (Jib plugin), pushes to ECR, changes
# Kubernetes resources in namespace aiagent (labelled app.kubernetes.io/managed-by=
# java-spring-ai-agents-suite), creates or updates the Pod Identity association, records
# ownership, backups and the endpoint in the suite state file.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_suite-lib.sh
source "${SCRIPT_DIR}/_suite-lib.sh"

print_prerequisites "kubectl, docker, Maven, GNU sed, and the shared 02-05 stages"
init_context
load_state
require_state MCP_URL COGNITO_ISSUER_URI DB_PARAMETER_NAME DB_SECRET_ID
ensure_eks_context
require_workshop_role aiagent-eks-pod-role
[[ -f "${AIAGENT_DIR}/pom.xml" ]] || die "AI-agent source not found. Run 01-setup.sh first."

# Building the container image (the same guarded sed as the page)
add_jib_plugin "${AIAGENT_DIR}"
build_and_push_jib "${AIAGENT_DIR}" aiagent latest

# Setting up the namespace and service account
if kubectl get namespace aiagent >/dev/null 2>&1; then
  [[ -n "${EKS_NAMESPACE_CREATED:-}" ]] || state_set EKS_NAMESPACE_CREATED false
else
  kubectl create namespace aiagent
  state_set EKS_NAMESPACE_CREATED true
  kubectl label namespace aiagent "app.kubernetes.io/managed-by=${SUITE_OWNER}" --overwrite
fi
if kubectl get serviceaccount aiagent -n aiagent >/dev/null 2>&1; then
  [[ -n "${EKS_SERVICE_ACCOUNT_CREATED:-}" ]] || state_set EKS_SERVICE_ACCOUNT_CREATED false
else
  kubectl create serviceaccount aiagent -n aiagent
  state_set EKS_SERVICE_ACCOUNT_CREATED true
  kubectl label serviceaccount aiagent -n aiagent "app.kubernetes.io/managed-by=${SUITE_OWNER}" --overwrite
fi

# Configuring EKS Pod Identity
upsert_pod_identity aiagent aiagent "arn:aws:iam::${ACCOUNT_ID}:role/aiagent-eks-pod-role" EKS

# Configuring secrets access and deploying the application: the manifests are the page's, verbatim.
mkdir -p "${AIAGENT_DIR}/k8s"
backup_k8s_resource aiagent secretproviderclass aiagent-secrets EKS_SPC_BACKUP_PATH
backup_k8s_resource aiagent deployment aiagent EKS_DEPLOYMENT_BACKUP_PATH
backup_k8s_resource aiagent service aiagent EKS_SERVICE_BACKUP_PATH
backup_k8s_resource aiagent ingress aiagent EKS_INGRESS_BACKUP_PATH
deployment_existed=false
kubectl get deployment aiagent -n aiagent >/dev/null 2>&1 && deployment_existed=true

cat <<EOF > "${AIAGENT_DIR}/k8s/secret-provider-class.yaml"
apiVersion: secrets-store.csi.x-k8s.io/v1
kind: SecretProviderClass
metadata:
  name: aiagent-secrets
  namespace: aiagent
spec:
  provider: aws
  parameters:
    usePodIdentity: "true"
    objects: |
      - objectName: "workshop-db-secret"
        objectType: "secretsmanager"
        jmesPath:
          - path: "password"
            objectAlias: "spring.datasource.password"
          - path: "username"
            objectAlias: "spring.datasource.username"
      - objectName: "workshop-db-connection-string"
        objectType: "ssmparameter"
        objectAlias: "spring.datasource.url"
EOF
kubectl apply -f "${AIAGENT_DIR}/k8s/secret-provider-class.yaml"

ECR_URI=${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com/aiagent
cat <<EOF > "${AIAGENT_DIR}/k8s/deployment.yaml"
apiVersion: apps/v1
kind: Deployment
metadata:
  name: aiagent
  namespace: aiagent
  labels:
    app: aiagent
spec:
  replicas: 1
  selector:
    matchLabels:
      app: aiagent
  template:
    metadata:
      labels:
        app: aiagent
    spec:
      serviceAccountName: aiagent
      nodeSelector:
        karpenter.sh/nodepool: workshop
      containers:
        - name: aiagent
          image: ${ECR_URI}:latest
          imagePullPolicy: Always
          ports:
            - containerPort: 8080
          env:
            - name: SPRING_CONFIG_IMPORT
              value: "optional:configtree:/mnt/secrets-store/"
            - name: SPRING_AI_MCP_CLIENT_STREAMABLEHTTP_CONNECTIONS_SERVER1_URL
              value: "${MCP_URL}"
            - name: SPRING_SECURITY_OAUTH2_RESOURCESERVER_JWT_ISSUER_URI
              value: "${COGNITO_ISSUER_URI}"
          resources:
            requests:
              cpu: "1"
              memory: "2Gi"
            limits:
              cpu: "1"
              memory: "2Gi"
          livenessProbe:
            httpGet:
              path: /actuator/health/liveness
              port: 8080
            failureThreshold: 6
            periodSeconds: 5
          readinessProbe:
            httpGet:
              path: /actuator/health/readiness
              port: 8080
            failureThreshold: 6
            periodSeconds: 5
            initialDelaySeconds: 10
          startupProbe:
            httpGet:
              path: /actuator/health/liveness
              port: 8080
            failureThreshold: 20
            periodSeconds: 5
          volumeMounts:
            - name: secrets-store
              mountPath: "/mnt/secrets-store"
              readOnly: true
          securityContext:
            runAsNonRoot: true
            runAsUser: 1000
            allowPrivilegeEscalation: false
          lifecycle:
            preStop:
              exec:
                command: ["sh", "-c", "sleep 10"]
      volumes:
        - name: secrets-store
          csi:
            driver: secrets-store.csi.k8s.io
            readOnly: true
            volumeAttributes:
              secretProviderClass: aiagent-secrets
EOF
kubectl apply -f "${AIAGENT_DIR}/k8s/deployment.yaml"

cat <<EOF > "${AIAGENT_DIR}/k8s/service.yaml"
apiVersion: v1
kind: Service
metadata:
  name: aiagent
  namespace: aiagent
  labels:
    app: aiagent
spec:
  type: ClusterIP
  selector:
    app: aiagent
  ports:
    - port: 80
      targetPort: 8080
      protocol: TCP
EOF
kubectl apply -f "${AIAGENT_DIR}/k8s/service.yaml"

cat <<EOF > "${AIAGENT_DIR}/k8s/ingress.yaml"
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: aiagent
  namespace: aiagent
  annotations:
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/healthcheck-path: /actuator/health
  labels:
    app: aiagent
spec:
  ingressClassName: alb
  rules:
    - http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: aiagent
                port:
                  number: 80
EOF
kubectl apply -f "${AIAGENT_DIR}/k8s/ingress.yaml"

kubectl label -n aiagent secretproviderclass/aiagent-secrets deployment/aiagent service/aiagent ingress/aiagent \
  "app.kubernetes.io/managed-by=${SUITE_OWNER}" --overwrite >/dev/null
# The page's "Redeploy after changes" step, for a deployment that already existed.
if [[ "${deployment_existed}" == true ]]; then
  kubectl rollout restart deployment aiagent -n aiagent
fi

# Testing the AI Agent
kubectl rollout status deployment aiagent -n aiagent --timeout=300s
wait_for_ingress_hostname "AI-agent ingress hostname" aiagent aiagent 40 15
AIAGENT_ENDPOINT="http://${INGRESS_HOST}"
wait_for_dns "AI-agent ingress" "${INGRESS_HOST}" 30 10
wait_for_http_status "EKS AI-agent health" "${AIAGENT_ENDPOINT}/actuator/health" '^(200)$' 60 10
state_set ACTIVE_TARGET eks
state_set EKS_ENDPOINT "${AIAGENT_ENDPOINT}"
state_set AIAGENT_ENDPOINT "${AIAGENT_ENDPOINT}"
log "AI agent reconciled on EKS: ${AIAGENT_ENDPOINT}"
