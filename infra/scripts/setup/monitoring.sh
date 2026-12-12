#!/bin/bash

# =============================================================================
# Monitoring Stack Setup (Prometheus + Grafana)
# =============================================================================

# Source common utilities
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
source "$SCRIPT_DIR/../lib/retry.sh"
LOG="${WORKSHOP_LOG_DIR}/monitoring.log"

log_info "Starting monitoring stack setup..."

# Source environment variables
source /etc/profile.d/workshop.sh

PREFIX="${PREFIX:-workshop}"
NAMESPACE="monitoring"
GRAFANA_SECRET_NAME="grafana-admin"
GRAFANA_USER="admin"

# Get password from Secrets Manager
SECRET_NAME="${PREFIX}-ide-password"
SECRET_VALUE=$(aws secretsmanager get-secret-value \
    --secret-id "$SECRET_NAME" \
    --query 'SecretString' \
    --output text)

GRAFANA_PASSWORD=$(echo "$SECRET_VALUE" | jq -r '.password')

if [[ -z "$GRAFANA_PASSWORD" || "$GRAFANA_PASSWORD" == "null" ]]; then
    log "❌ Failed to retrieve password from $SECRET_NAME"
    exit 1
fi

VALUES_FILE="prometheus-values.yaml"
DATASOURCE_FILE="grafana-datasource.yaml"
GRAFANA_VALUES_FILE="grafana-values.yaml"

WORK=""
CHARTS=""

# Chart versions, downloaded once with retries before any install
# renovate: datasource=helm depName=prometheus registryUrl=https://prometheus-community.github.io/helm-charts
PROMETHEUS_CHART_VERSION="31.0.2"
# renovate: datasource=helm depName=pyroscope registryUrl=https://grafana.github.io/helm-charts
PYROSCOPE_CHART_VERSION="2.5.1"
# renovate: datasource=helm depName=grafana registryUrl=https://grafana-community.github.io/helm-charts
GRAFANA_CHART_VERSION="14.8.0"

# Optional NodePool for the stack: MONITORING_NODEPOOL, set by a workshop template that keeps
# the platform off its app's node (java-performance). Applied at install, so the PVCs of
# Prometheus, Pyroscope and Grafana bind in that pool's zone from the start. Unset: no
# selector, the charts install as before.
PROM_POOL=(); PYRO_POOL=(); GRAFANA_POOL=()
if [ -n "${MONITORING_NODEPOOL:-}" ]; then
    PROM_POOL=(--set-string "server.nodeSelector.karpenter\\.sh/nodepool=${MONITORING_NODEPOOL}")
    PYRO_POOL=(--set-string "pyroscope.nodeSelector.karpenter\\.sh/nodepool=${MONITORING_NODEPOOL}")
    GRAFANA_POOL=(--set-string "nodeSelector.karpenter\\.sh/nodepool=${MONITORING_NODEPOOL}")
fi
cleanup() {
  rm -f "$VALUES_FILE" "$DATASOURCE_FILE" "$GRAFANA_VALUES_FILE"
  [[ -n "$WORK" ]] && rm -rf "$WORK"
  [[ -n "$CHARTS" ]] && rm -rf "$CHARTS"
}
trap cleanup EXIT

# Setup
kubectl create namespace "$NAMESPACE" 2>/dev/null || true
retry_command 5 5 LOG "helm repos" \
  "helm repo add --force-update prometheus-community https://prometheus-community.github.io/helm-charts >>'$LOG' 2>&1 \
   && helm repo add --force-update grafana-community https://grafana-community.github.io/helm-charts >>'$LOG' 2>&1 \
   && helm repo add --force-update grafana https://grafana.github.io/helm-charts >>'$LOG' 2>&1" \
  || { log_error "helm repo add failed — see $LOG"; tail -n 40 "$LOG"; exit 1; }

# pull_chart <repo/chart> <version>: download the chart into $CHARTS, retried
pull_chart() {
  retry_command 5 5 LOG "chart $1 $2" "helm pull $1 --version $2 --destination '$CHARTS' >>'$LOG' 2>&1" \
    || { log_error "Download of chart $1 $2 failed — last 40 lines of $LOG:"; tail -n 40 "$LOG"; exit 1; }
}
CHARTS=$(mktemp -d)
pull_chart prometheus-community/prometheus "$PROMETHEUS_CHART_VERSION"
pull_chart grafana/pyroscope "$PYROSCOPE_CHART_VERSION"
pull_chart grafana-community/grafana "$GRAFANA_CHART_VERSION"

# Grafana secret
kubectl delete secret "$GRAFANA_SECRET_NAME" -n "$NAMESPACE" 2>/dev/null || true
kubectl create secret generic "$GRAFANA_SECRET_NAME" \
  --from-literal=username="$GRAFANA_USER" \
  --from-literal=password="$GRAFANA_PASSWORD" \
  -n "$NAMESPACE"

# Prometheus values - ClusterIP only (no external access needed)
cat > "$VALUES_FILE" <<EOF
alertmanager:
  enabled: false
server:
  service:
    type: ClusterIP
  retention: 24h
  global:
    scrape_interval: 15s
  resources:
    requests:
      cpu: 200m
      memory: 1Gi
    limits:
      cpu: 500m
      memory: 2Gi
EOF

log_info "Deploying Prometheus..."
helm upgrade --install prometheus "$CHARTS/prometheus-${PROMETHEUS_CHART_VERSION}.tgz" \
  --namespace "$NAMESPACE" ${PROM_POOL[@]+"${PROM_POOL[@]}"} \
  --values "$VALUES_FILE" >>"$LOG" 2>&1 \
  || { log_error "Prometheus helm install failed — last 40 lines of $LOG:"; tail -n 40 "$LOG"; exit 1; }

# Wait for Prometheus to be ready
log_info "Waiting for Prometheus to be ready..."
kubectl wait --for=condition=available --timeout=300s deployment/prometheus-server -n "$NAMESPACE"

# Verify Prometheus is responding
kubectl port-forward -n "$NAMESPACE" svc/prometheus-server 9090:80 &
PF_PID=$!
# Ensure port-forward is killed on exit (alongside the temp-file cleanup)
trap 'kill $PF_PID 2>/dev/null || true; cleanup' EXIT
sleep 5
if curl -s http://localhost:9090/-/healthy > /dev/null 2>&1; then
    log_success "Prometheus is healthy"
else
    log_error "Prometheus health check failed"
    kubectl logs -n "$NAMESPACE" deployment/prometheus-server -c prometheus-server --tail=10
    exit 1
fi
kill $PF_PID 2>/dev/null || true
trap cleanup EXIT

# =============================================================================
# Pyroscope (S3-backed). Shared by both workshops (java-on-aws and
# java-on-amazon-eks). Installed BEFORE Grafana and without --wait: Pyroscope
# does not depend on Grafana, and its start-up overlaps the Grafana LoadBalancer
# provisioning below (the longest wait in this script). Readiness is checked
# after Grafana is up, before its datasource is provisioned.
# =============================================================================

CLUSTER_NAME="${PREFIX}-eks"
WORKSHOP_BUCKET=$(aws ssm get-parameter --name workshop-bucket-name \
    --query 'Parameter.Value' --output text --no-cli-pager)
if [[ -z "${WORKSHOP_BUCKET}" || "${WORKSHOP_BUCKET}" == "None" ]]; then
    log_error "SSM parameter workshop-bucket-name is not set. Aborting."
    exit 1
fi

WORK=$(mktemp -d)

# -----------------------------------------------------------------------------
# Pyroscope Pod Identity — bind the Pyroscope ServiceAccount to the CDK-managed
# pyroscope-eks-pod-role BEFORE installing Pyroscope, so the very first pod boot
# has S3 creds. Pyroscope writes blocks to S3 from boot, so it cannot follow the
# Grafana pattern (install first, attach identity, restart) — it would fail
# health checks before the restart.
# -----------------------------------------------------------------------------
log_info "Binding Pyroscope ServiceAccount to pyroscope-eks-pod-role..."
# Pre-create the SA with Helm adoption metadata so `helm install pyroscope`
# adopts it instead of erroring on missing app.kubernetes.io/managed-by.
kubectl apply -f - <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pyroscope
  namespace: ${NAMESPACE}
  labels:
    app.kubernetes.io/name: pyroscope
    app.kubernetes.io/managed-by: Helm
  annotations:
    meta.helm.sh/release-name: pyroscope
    meta.helm.sh/release-namespace: ${NAMESPACE}
EOF

if ! aws eks list-pod-identity-associations --cluster-name "${CLUSTER_NAME}" \
        --query "associations[?serviceAccount=='pyroscope' && namespace=='${NAMESPACE}']" \
        --output text --no-cli-pager | grep -q .; then
    aws eks create-pod-identity-association \
        --cluster-name "${CLUSTER_NAME}" \
        --namespace "${NAMESPACE}" \
        --service-account pyroscope \
        --role-arn "$(aws iam get-role --role-name pyroscope-eks-pod-role \
            --query 'Role.Arn' --output text --no-cli-pager)" \
        --no-cli-pager
    log_success "Pyroscope pod identity association created"
    sleep 10
else
    log_info "Pyroscope pod identity association already exists"
fi

# -----------------------------------------------------------------------------
# Pyroscope install (S3-backed single-binary; blocks under s3://<bucket>/pyroscope/)
# -----------------------------------------------------------------------------
log_info "Installing Pyroscope (no wait)..."
cat > "${WORK}/pyroscope-values.yaml" <<EOF
pyroscope:
  service:
    type: ClusterIP
    port: 4040
    annotations:
      prometheus.io/scrape: "true"
      prometheus.io/port: "4040"
      prometheus.io/path: /metrics
  # The metastore (the index of the blocks in S3) lives on the data volume: on an emptyDir
  # a rescheduled pod starts with an empty index and every earlier profile, still in S3,
  # becomes unqueryable. A PVC (the default gp3 class from eks.sh) keeps it across moves,
  # like Prometheus and Grafana.
  persistence:
    enabled: true
    size: 10Gi
  resources:
    requests:
      cpu: 200m
      memory: 512Mi
    limits:
      cpu: 1
      memory: 2Gi
  # Pyroscope 2.x top-level keys only (1.x auth_enabled/recording_rules removed).
  structuredConfig:
    storage:
      backend: s3
      prefix: pyroscope
      s3:
        bucket_name: ${WORKSHOP_BUCKET}
        region: ${AWS_REGION}
        endpoint: s3.${AWS_REGION}.amazonaws.com
        native_aws_auth_enabled: true
    limits:
      retention_period: 168h
EOF

helm upgrade --install pyroscope "$CHARTS/pyroscope-${PYROSCOPE_CHART_VERSION}.tgz" \
    --namespace "${NAMESPACE}" ${PYRO_POOL[@]+"${PYRO_POOL[@]}"} \
    --values "${WORK}/pyroscope-values.yaml" >>"$LOG" 2>&1 \
    || { log_error "Pyroscope helm install failed — last 40 lines of $LOG:"; tail -n 40 "$LOG"; exit 1; }
log_info "Pyroscope install submitted (readiness checked after Grafana)"

# Grafana values
cat > "$GRAFANA_VALUES_FILE" <<EOF
# Pin Grafana to 12.x (React 18). Grafana 13 moved to React 19, which breaks
# the grafana-pyroscope-app 1.x plugin (it reads a React 18 internal removed
# in React 19). We must stay on the 1.x plugin because the 2.x line calls
# crypto.randomUUID(), unavailable over plain HTTP (the workshop serves
# Grafana over HTTP, not a browser secure context). Grafana 12.x + plugin
# 1.17.0 is the combination that loads over HTTP.
image:
  # renovate: datasource=docker depName=grafana/grafana
  tag: "12.3.11"

# Profiles Drilldown, pinned to 1.17.0: the 2.x line calls crypto.randomUUID()
# at load, which browsers expose only over HTTPS/localhost, so it fails over the
# workshop's plain-HTTP Grafana. Installed with the chart so Grafana starts once.
plugins:
  - grafana-pyroscope-app@1.17.0

admin:
  existingSecret: grafana-admin
  userKey: username
  passwordKey: password

service:
  enabled: true
  type: LoadBalancer
  annotations:
    service.beta.kubernetes.io/aws-load-balancer-scheme: internet-facing
    # Every NLB zone forwards to the one Grafana pod, also the zones without a target
    service.beta.kubernetes.io/aws-load-balancer-attributes: load_balancing.cross_zone.enabled=true

persistence:
  enabled: true
  storageClassName: gp3
  size: 10Gi

# The PVC above is ReadWriteOnce (EBS). RollingUpdate (the chart default)
# starts the new pod before the old one is deleted, so the new pod cannot
# attach the volume still held by the old pod and the upgrade deadlocks.
# Recreate terminates the old pod first, releasing the volume.
deploymentStrategy:
  type: Recreate

resources:
  requests:
    cpu: 100m
    memory: 512Mi
  limits:
    cpu: 500m
    memory: 1Gi

sidecar:
  resources:
    requests:
      cpu: 50m
      memory: 256Mi
    limits:
      cpu: 200m
      memory: 512Mi
  dashboards:
    enabled: true
    label: grafana_dashboard
    searchNamespace: ALL
    # Let a ConfigMap choose its Grafana folder via the grafana_folder annotation
    # (perf-sensor.sh ships the Sensor dashboard into "Workshop Dashboards").
    # foldersFromFilesStructure makes the sidecar create/route by that folder name.
    folderAnnotation: grafana_folder
    provider:
      foldersFromFilesStructure: true
    env:
      HEALTH_PORT: "8081"
  datasources:
    enabled: true
    label: grafana_datasource
    searchNamespace: ALL
    env:
      HEALTH_PORT: "8082"

grafana.ini:
  unified_alerting:
    min_interval: 20s
    evaluation_timeout: 10s
EOF

log_info "Deploying Grafana..."
helm upgrade --install grafana "$CHARTS/grafana-${GRAFANA_CHART_VERSION}.tgz" \
  --namespace "$NAMESPACE" ${GRAFANA_POOL[@]+"${GRAFANA_POOL[@]}"} \
  --values "$GRAFANA_VALUES_FILE" >>"$LOG" 2>&1 \
  || { log_error "Grafana helm install failed — last 40 lines of $LOG:"; tail -n 40 "$LOG"; exit 1; }

# Wait for Grafana LB
for i in {1..30}; do
  GRAFANA_LB=$(kubectl get svc grafana -n "$NAMESPACE" -o jsonpath="{.status.loadBalancer.ingress[0].hostname}" 2>/dev/null || true)
  if [[ -n "$GRAFANA_LB" && "$GRAFANA_LB" != "<no value>" ]]; then
    if dig +short "$GRAFANA_LB" | grep -qE "^[0-9.]+$"; then
      break
    fi
  fi
  log_info "Waiting for Grafana LB... ($i/30)"
  sleep 10
done

# Prometheus datasource
cat > "$DATASOURCE_FILE" <<EOF
apiVersion: 1
datasources:
  - uid: promds
    name: Prometheus
    type: prometheus
    access: proxy
    url: http://prometheus-server.monitoring.svc.cluster.local
    isDefault: true
    editable: true
EOF

kubectl create configmap prometheus-datasource --from-file="$DATASOURCE_FILE" -n "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -
kubectl label configmap prometheus-datasource -n "$NAMESPACE" grafana_datasource=1 --overwrite

# Wait for Grafana health. A freshly provisioned LoadBalancer can take several
# minutes to start accepting traffic, so poll up to ~5 min with per-request
# timeouts (so a not-yet-ready endpoint fails fast instead of hanging), and gate:
# abort clearly if Grafana never comes up rather than pressing on into a hang.
GRAFANA_URL="http://$GRAFANA_LB"
STATUS=""
for i in {1..60}; do
  STATUS=$(curl -s --connect-timeout 5 --max-time 10 -u "$GRAFANA_USER:$GRAFANA_PASSWORD" "$GRAFANA_URL/api/health" | jq -r .database 2>/dev/null || true)
  if [[ "$STATUS" == "ok" ]]; then
    break
  fi
  log_info "Waiting for Grafana... ($i/60)"
  sleep 5
done
if [[ "$STATUS" != "ok" ]]; then
  log_error "Grafana API not reachable at $GRAFANA_URL after ~5 minutes"
  exit 1
fi

# Shared "Workshop Dashboards" Grafana folder. All analysis modules
# (analysis.sh, perf-platform.sh) drop their dashboards and alert rules
# here. Created once, here, so each downstream script can simply look
# up the UID by title — no SSM, no env file. Retried with per-request timeouts
# so a transient LB/API hiccup doesn't abort the bootstrap.
log_info "Creating shared Grafana folder 'Workshop Dashboards'..."
FOLDER_UID=""
for i in {1..12}; do
  FOLDER_RESPONSE=$(curl -s --connect-timeout 5 --max-time 15 -X POST -H "Content-Type: application/json" \
    -u "$GRAFANA_USER:$GRAFANA_PASSWORD" \
    -d '{"title": "Workshop Dashboards"}' \
    "$GRAFANA_URL/api/folders" || true)
  FOLDER_UID=$(echo "$FOLDER_RESPONSE" | jq -r '.uid // empty' 2>/dev/null)
  if [[ -z "$FOLDER_UID" ]]; then
    # Already exists (409) or transient — look it up by title.
    FOLDER_UID=$(curl -s --connect-timeout 5 --max-time 15 -u "$GRAFANA_USER:$GRAFANA_PASSWORD" "$GRAFANA_URL/api/folders" 2>/dev/null \
      | jq -r '.[] | select(.title == "Workshop Dashboards") | .uid' 2>/dev/null || true)
  fi
  [[ -n "$FOLDER_UID" ]] && break
  log_info "Grafana folder not ready, retrying... ($i/12)"
  sleep 5
done
if [[ -z "$FOLDER_UID" ]]; then
  log_error "Failed to create or look up 'Workshop Dashboards' folder"
  exit 1
fi
log_success "Workshop Dashboards folder ready: $FOLDER_UID"

# -----------------------------------------------------------------------------
# Pyroscope readiness (installed above, before Grafana) + its Grafana datasource
# -----------------------------------------------------------------------------
log_info "Waiting for Pyroscope to be ready..."
kubectl wait --for=condition=ready pod \
    -l app.kubernetes.io/name=pyroscope \
    -n "${NAMESPACE}" --timeout=600s >>"$LOG" 2>&1 \
    || { log_error "Pyroscope not ready — last 40 lines of $LOG:"; tail -n 40 "$LOG"; exit 1; }
log_success "Pyroscope installed"

log_info "Provisioning Grafana Pyroscope datasource..."
cat > "${WORK}/pyroscope-datasource.yaml" <<EOF
apiVersion: 1
datasources:
  - uid: pyroscope
    name: Pyroscope
    type: grafana-pyroscope-datasource
    access: proxy
    url: http://pyroscope.${NAMESPACE}.svc.cluster.local:4040
    isDefault: false
    editable: true
EOF
kubectl create configmap monitoring-pyroscope-datasource \
    --from-file="${WORK}/pyroscope-datasource.yaml" -n "${NAMESPACE}" \
    --dry-run=client -o yaml | kubectl apply -f -
kubectl label configmap monitoring-pyroscope-datasource \
    -n "${NAMESPACE}" grafana_datasource=1 --overwrite
log_success "Grafana Pyroscope datasource provisioned"


log_success "Monitoring stack deployed"
log_info "Grafana: http://$GRAFANA_LB"
log_info "Username: $GRAFANA_USER (password: Secrets Manager ${SECRET_NAME}, or kubectl -n ${NAMESPACE} get secret ${GRAFANA_SECRET_NAME})"
log_info "Prometheus: http://prometheus-server.monitoring.svc.cluster.local (internal)"
log_info "Pyroscope: http://pyroscope.monitoring.svc.cluster.local:4040 (S3-backed, prefix s3://${WORKSHOP_BUCKET}/pyroscope/)"
log_info "Grafana datasources: Prometheus (promds), Pyroscope"

# Emit for bootstrap summary
echo "✅ Success: Monitoring (Prometheus + Grafana + Pyroscope)"
