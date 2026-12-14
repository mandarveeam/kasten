#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# End-to-end automation:
#   AKS (se-aks) + Azure Database for MySQL Flexible Server + Veeam Kasten
#   + Kanister blueprint (logical mysqldump) + backup policy for namespace "dummy"
#
# Usage:
#   ./scripts/deploy-all.sh                # run every step in order
#   ./scripts/deploy-all.sh kasten policy  # run only the named steps
#
# Steps (in order):
#   preflight rg aks mysql firewall storage kasten lbwhitelist token profile
#   app blueprint policy runonce summary
#
# Safe to re-run: each step checks whether its resource already exists.
# Run from Azure Cloud Shell (Bash) or any shell with az, kubectl, helm, openssl.
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=./env.sh
source "${SCRIPT_DIR}/env.sh"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '    \033[32m%s\033[0m\n' "$*"; }
warn() { printf '    \033[33mWARN: %s\033[0m\n' "$*"; }
die()  { printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

ensure_password() {
  if [[ -z "${MYSQL_ADMIN_PASSWORD:-}" ]]; then
    read -rsp "Enter a strong MySQL admin password (8-128 chars, 3 of: upper/lower/digit/symbol): " MYSQL_ADMIN_PASSWORD
    echo
    export MYSQL_ADMIN_PASSWORD
  fi
  [[ ${#MYSQL_ADMIN_PASSWORD} -ge 8 ]] || die "Password too short"
}

mysql_fqdn() {
  az mysql flexible-server show -g "$RG_NAME" -n "$MYSQL_SERVER_NAME" \
    --query fullyQualifiedDomainName -o tsv
}

aks_egress_ip() {
  local ip_id
  ip_id="$(az aks show -g "$RG_NAME" -n "$AKS_CLUSTER_NAME" \
    --query 'networkProfile.loadBalancerProfile.effectiveOutboundIPs[0].id' -o tsv)"
  [[ -n "$ip_id" ]] || die "Could not find the AKS outbound load balancer IP"
  az network public-ip show --ids "$ip_id" --query ipAddress -o tsv
}

# ------------------------------------------------------------------ steps ---

step_preflight() {
  log "Preflight: tools, login, subscription, resource providers"
  for t in az kubectl helm openssl; do
    command -v "$t" >/dev/null || die "'$t' not found in PATH"
  done
  az account show >/dev/null 2>&1 || die "Run 'az login' first"
  if [[ -n "$AZ_SUBSCRIPTION_ID" ]]; then
    az account set --subscription "$AZ_SUBSCRIPTION_ID"
  fi
  ok "Subscription: $(az account show --query '[name,id]' -o tsv | tr '\t' ' ')"
  for p in Microsoft.ContainerService Microsoft.DBforMySQL Microsoft.Storage Microsoft.Network; do
    az provider register --namespace "$p" --wait >/dev/null
  done
  ok "Resource providers registered"
}

step_rg() {
  log "Resource group $RG_NAME ($AZ_LOCATION)"
  az group create -n "$RG_NAME" -l "$AZ_LOCATION" -o none
  ok "Ready"
}

step_aks() {
  log "AKS cluster $AKS_CLUSTER_NAME"
  if az aks show -g "$RG_NAME" -n "$AKS_CLUSTER_NAME" -o none 2>/dev/null; then
    ok "Already exists - skipping create"
  else
    az aks create \
      -g "$RG_NAME" -n "$AKS_CLUSTER_NAME" -l "$AZ_LOCATION" \
      --node-count "$AKS_NODE_COUNT" \
      --node-vm-size "$AKS_NODE_VM_SIZE" \
      --network-plugin azure \
      --enable-managed-identity \
      --outbound-type loadBalancer \
      --load-balancer-sku standard \
      --tier free \
      --generate-ssh-keys \
      -o none
    ok "Created"
  fi
  az aks get-credentials -g "$RG_NAME" -n "$AKS_CLUSTER_NAME" --overwrite-existing -o none
  kubectl get nodes -o wide
}

step_mysql() {
  ensure_password
  log "Azure Database for MySQL Flexible Server $MYSQL_SERVER_NAME"
  if az mysql flexible-server show -g "$RG_NAME" -n "$MYSQL_SERVER_NAME" -o none 2>/dev/null; then
    ok "Server already exists - skipping create"
  else
    # Public access with NO firewall rules; step 'firewall' then allows only the AKS egress IP.
    az mysql flexible-server create \
      -g "$RG_NAME" -n "$MYSQL_SERVER_NAME" -l "$AZ_LOCATION" \
      --admin-user "$MYSQL_ADMIN_USER" \
      --admin-password "$MYSQL_ADMIN_PASSWORD" \
      --version "$MYSQL_VERSION" \
      --tier "$MYSQL_TIER" \
      --sku-name "$MYSQL_SKU" \
      --storage-size "$MYSQL_STORAGE_GB" \
      --public-access None \
      --high-availability Disabled \
      --backup-retention 1 \
      --yes -o none
    ok "Server created"
  fi
  if az mysql flexible-server db show -g "$RG_NAME" -s "$MYSQL_SERVER_NAME" -d "$MYSQL_DB_NAME" -o none 2>/dev/null; then
    ok "Database $MYSQL_DB_NAME already exists"
  else
    az mysql flexible-server db create -g "$RG_NAME" -s "$MYSQL_SERVER_NAME" -d "$MYSQL_DB_NAME" -o none
    ok "Database $MYSQL_DB_NAME created"
  fi
  ok "Endpoint: $(mysql_fqdn)"
}

step_firewall() {
  log "Whitelist the AKS outbound load balancer IP on the MySQL firewall"
  local ip
  ip="$(aks_egress_ip)"
  az mysql flexible-server firewall-rule create \
    -g "$RG_NAME" -n "$MYSQL_SERVER_NAME" \
    --rule-name allow-aks-egress-lb \
    --start-ip-address "$ip" --end-ip-address "$ip" -o none
  ok "Allowed $ip (AKS egress LB) -> $MYSQL_SERVER_NAME:3306"
}

step_storage() {
  log "Storage account $STORAGE_ACCOUNT / container $STORAGE_CONTAINER (Kasten location profile)"
  if ! az storage account show -g "$RG_NAME" -n "$STORAGE_ACCOUNT" -o none 2>/dev/null; then
    az storage account create -g "$RG_NAME" -n "$STORAGE_ACCOUNT" -l "$AZ_LOCATION" \
      --sku Standard_LRS --kind StorageV2 --min-tls-version TLS1_2 \
      --allow-blob-public-access false -o none
    ok "Storage account created"
  fi
  STORAGE_KEY="$(az storage account keys list -g "$RG_NAME" -n "$STORAGE_ACCOUNT" --query '[0].value' -o tsv)"
  export STORAGE_KEY
  az storage container create --name "$STORAGE_CONTAINER" \
    --account-name "$STORAGE_ACCOUNT" --account-key "$STORAGE_KEY" -o none
  ok "Container ready"
}

step_kasten() {
  log "Install Veeam Kasten (token auth + LoadBalancer gateway)"
  helm repo add kasten https://charts.kasten.io/ >/dev/null 2>&1 || true
  helm repo update kasten >/dev/null
  kubectl create namespace "$K10_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

  local version_flag=()
  [[ -n "$K10_CHART_VERSION" ]] && version_flag=(--version "$K10_CHART_VERSION")

  helm upgrade --install "$K10_RELEASE" kasten/k10 \
    --namespace "$K10_NAMESPACE" \
    ${version_flag[@]+"${version_flag[@]}"} \
    --set auth.tokenAuth.enabled=true \
    --set externalGateway.create=true \
    --set global.persistence.storageClass="$K10_STORAGE_CLASS"

  # Kasten needs a VolumeSnapshotClass marked for it (AKS ships csi-azuredisk-vsc).
  if kubectl get volumesnapshotclass csi-azuredisk-vsc >/dev/null 2>&1; then
    kubectl annotate volumesnapshotclass csi-azuredisk-vsc k10.kasten.io/is-snapshot-class=true --overwrite
  else
    kubectl apply -f - <<'EOF'
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata:
  name: csi-azuredisk-vsc
  annotations:
    k10.kasten.io/is-snapshot-class: "true"
driver: disk.csi.azure.com
deletionPolicy: Delete
parameters:
  incremental: "true"
EOF
  fi

  log "Waiting for Kasten deployments (up to 15 min)"
  kubectl -n "$K10_NAMESPACE" wait --for=condition=Available deploy --all --timeout=900s
  kubectl -n "$K10_NAMESPACE" get pods
}

step_lbwhitelist() {
  log "Kasten gateway LoadBalancer (gateway-ext)"
  local ip=""
  for _ in $(seq 1 60); do
    ip="$(kubectl -n "$K10_NAMESPACE" get svc gateway-ext -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
    [[ -n "$ip" ]] && break
    sleep 10
  done
  [[ -n "$ip" ]] || die "gateway-ext has no external IP yet"
  export K10_LB_IP="$ip"
  ok "Dashboard: http://${K10_LB_IP}/k10/"

  if [[ -n "$K10_ALLOWED_CIDRS" ]]; then
    local json
    json="$(printf '"%s",' ${K10_ALLOWED_CIDRS//,/ })"
    kubectl -n "$K10_NAMESPACE" patch svc gateway-ext --type merge \
      -p "{\"spec\":{\"loadBalancerSourceRanges\":[${json%,}]}}"
    ok "gateway-ext restricted to: $K10_ALLOWED_CIDRS"
  else
    warn "K10_ALLOWED_CIDRS is empty: the dashboard LB is open to the internet (token login still required)."
    warn "Set e.g. K10_ALLOWED_CIDRS=\"\$(curl -s https://ifconfig.me)/32\" and re-run: ./scripts/deploy-all.sh lbwhitelist"
  fi
}

step_token() {
  log "Service account + long-lived token for dashboard login"
  kubectl -n "$K10_NAMESPACE" create serviceaccount "$K10_SA_NAME" --dry-run=client -o yaml | kubectl apply -f -
  kubectl create clusterrolebinding "${K10_SA_NAME}-k10-admin" \
    --clusterrole=k10-admin --serviceaccount="${K10_NAMESPACE}:${K10_SA_NAME}" \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl create clusterrolebinding "${K10_SA_NAME}-cluster-admin" \
    --clusterrole=cluster-admin --serviceaccount="${K10_NAMESPACE}:${K10_SA_NAME}" \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: ${K10_SA_NAME}-token
  namespace: ${K10_NAMESPACE}
  annotations:
    kubernetes.io/service-account.name: "${K10_SA_NAME}"
type: kubernetes.io/service-account-token
EOF
  sleep 3
  ok "Token stored in secret ${K10_NAMESPACE}/${K10_SA_NAME}-token (print it with: ./scripts/get-token.sh)"
}

step_profile() {
  log "Kasten location profile '$K10_PROFILE_NAME' -> Azure Blob $STORAGE_ACCOUNT/$STORAGE_CONTAINER"
  [[ -n "${STORAGE_KEY:-}" ]] || STORAGE_KEY="$(az storage account keys list -g "$RG_NAME" -n "$STORAGE_ACCOUNT" --query '[0].value' -o tsv)"
  kubectl -n "$K10_NAMESPACE" create secret generic k10-azure-blob-secret \
    --type secrets.kanister.io/azure \
    --from-literal=azure_storage_account_id="$STORAGE_ACCOUNT" \
    --from-literal=azure_storage_key="$STORAGE_KEY" \
    --from-literal=azure_storage_environment=AzureCloud \
    --dry-run=client -o yaml | kubectl apply -f -

  kubectl apply -f - <<EOF
apiVersion: config.kio.kasten.io/v1alpha1
kind: Profile
metadata:
  name: ${K10_PROFILE_NAME}
  namespace: ${K10_NAMESPACE}
spec:
  type: Location
  locationSpec:
    type: ObjectStore
    objectStore:
      objectStoreType: AZ
      name: ${STORAGE_CONTAINER}
      region: ${AZ_LOCATION}
    credential:
      secretType: AzStorageAccount
      secret:
        apiVersion: v1
        kind: Secret
        name: k10-azure-blob-secret
        namespace: ${K10_NAMESPACE}
EOF
  for _ in $(seq 1 30); do
    state="$(kubectl -n "$K10_NAMESPACE" get profiles.config.kio.kasten.io "$K10_PROFILE_NAME" -o jsonpath='{.status.validation}' 2>/dev/null || true)"
    [[ "$state" == "Success" ]] && break
    sleep 5
  done
  kubectl -n "$K10_NAMESPACE" get profiles.config.kio.kasten.io "$K10_PROFILE_NAME"
}

step_app() {
  ensure_password
  local fqdn
  fqdn="$(mysql_fqdn)"
  log "Namespace '$APP_NAMESPACE' + Secret + labelled ConfigMap + client pod"

  kubectl create namespace "$APP_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -
  kubectl label namespace "$APP_NAMESPACE" \
    "${NAMESPACE_LABEL_KEY}=${NAMESPACE_LABEL_VALUE}" --overwrite

  # Credentials (read by the blueprint and the client pod)
  kubectl -n "$APP_NAMESPACE" create secret generic "$DB_SECRET_NAME" \
    --from-literal=username="$MYSQL_ADMIN_USER" \
    --from-literal=password="$MYSQL_ADMIN_PASSWORD" \
    --dry-run=client -o yaml | kubectl apply -f -

  # Connection info. The LABEL is what the BlueprintBinding selects.
  kubectl apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${DB_CONFIGMAP_NAME}
  namespace: ${APP_NAMESPACE}
  labels:
    ${BINDING_LABEL_KEY}: ${BINDING_LABEL_VALUE}
  annotations:
    kanister.kasten.io/blueprint: ${BLUEPRINT_NAME}
data:
  mysql.host: "${fqdn}"
  mysql.port: "${MYSQL_PORT}"
  mysql.databases: "${MYSQL_DB_NAME}"
  mysql.secret: "${DB_SECRET_NAME}"
EOF

  kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${CLIENT_POD}
  namespace: ${APP_NAMESPACE}
  labels:
    app: mysql-client
spec:
  containers:
    - name: mysql-client
      image: mysql:8.0
      command: ["sh", "-c", "sleep infinity"]
      env:
        - name: MYSQL_HOST
          value: "${fqdn}"
        - name: MYSQL_DATABASE
          value: "${MYSQL_DB_NAME}"
        - name: MYSQL_USER
          valueFrom: { secretKeyRef: { name: ${DB_SECRET_NAME}, key: username } }
        - name: MYSQL_PWD
          valueFrom: { secretKeyRef: { name: ${DB_SECRET_NAME}, key: password } }
  restartPolicy: Always
EOF
  kubectl -n "$APP_NAMESPACE" wait --for=condition=Ready "pod/${CLIENT_POD}" --timeout=180s

  log "Seed sample data"
  kubectl -n "$APP_NAMESPACE" exec "$CLIENT_POD" -- sh -c \
    'mysql -h "$MYSQL_HOST" -u "$MYSQL_USER" --ssl-mode=REQUIRED "$MYSQL_DATABASE" -e "
      CREATE TABLE IF NOT EXISTS customers (
        id INT AUTO_INCREMENT PRIMARY KEY,
        name VARCHAR(64) NOT NULL,
        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP);
      INSERT INTO customers(name) VALUES (\"alpha\"),(\"bravo\"),(\"charlie\");
      SELECT VERSION() AS server_version; SELECT COUNT(*) AS customer_rows FROM customers;"'
}

step_blueprint() {
  log "Blueprint '$BLUEPRINT_NAME' (Kanister $KANISTER_VERSION) + BlueprintBinding on label ${BINDING_LABEL_KEY}=${BINDING_LABEL_VALUE}"
  sed "s#ghcr.io/kanisterio/mysql-sidecar:[0-9.]*#ghcr.io/kanisterio/mysql-sidecar:${KANISTER_VERSION}#g; s#name: azure-mysql-flex-bp#name: ${BLUEPRINT_NAME}#" \
    "${ROOT_DIR}/manifests/azure-mysql-blueprint.yaml" \
    | kubectl apply -n "$K10_NAMESPACE" -f -

  kubectl apply -f - <<EOF
apiVersion: config.kio.kasten.io/v1alpha1
kind: BlueprintBinding
metadata:
  name: ${BINDING_NAME}
  namespace: ${K10_NAMESPACE}
spec:
  blueprintRef:
    name: ${BLUEPRINT_NAME}
    namespace: ${K10_NAMESPACE}
  resources:
    matchAll:
      - labels:
          key: ${BINDING_LABEL_KEY}
          operator: In
          values:
            - ${BINDING_LABEL_VALUE}
EOF
  sleep 5
  kubectl -n "$K10_NAMESPACE" get blueprints.cr.kanister.io "$BLUEPRINT_NAME"
  kubectl -n "$K10_NAMESPACE" get blueprintbindings.config.kio.kasten.io "$BINDING_NAME"
}

step_policy() {
  log "Backup policy '$POLICY_NAME' for namespace '$APP_NAMESPACE'"
  kubectl apply -f - <<EOF
apiVersion: config.kio.kasten.io/v1alpha1
kind: Policy
metadata:
  name: ${POLICY_NAME}
  namespace: ${K10_NAMESPACE}
spec:
  comment: Logical backup of Azure MySQL Flexible Server ${MYSQL_SERVER_NAME} via blueprint ${BLUEPRINT_NAME}
  frequency: "@daily"
  retention:
    daily: 7
    weekly: 4
    monthly: 3
  selector:
    matchExpressions:
      - key: k10.kasten.io/appNamespace
        operator: In
        values:
          - ${APP_NAMESPACE}
  actions:
    - action: backup
      backupParameters:
        profile:
          name: ${K10_PROFILE_NAME}
          namespace: ${K10_NAMESPACE}
    - action: export
      exportParameters:
        frequency: "@daily"
        profile:
          name: ${K10_PROFILE_NAME}
          namespace: ${K10_NAMESPACE}
        exportData:
          enabled: true
EOF
  sleep 5
  kubectl -n "$K10_NAMESPACE" get policies.config.kio.kasten.io "$POLICY_NAME"
}

step_runonce() {
  log "Run the policy once"
  kubectl create -f - <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RunAction
metadata:
  generateName: run-${POLICY_NAME}-
spec:
  subject:
    kind: Policy
    name: ${POLICY_NAME}
    namespace: ${K10_NAMESPACE}
EOF
  ok "Watch progress with:"
  echo "    kubectl get runactions.actions.kio.kasten.io"
  echo "    kubectl get backupactions.actions.kio.kasten.io -n ${APP_NAMESPACE}"
  echo "    kubectl get actionsets.cr.kanister.io -n ${K10_NAMESPACE}"
  echo "    kubectl get restorepoints.apps.kio.kasten.io -n ${APP_NAMESPACE}"
}

step_summary() {
  log "Summary"
  local ip
  ip="$(kubectl -n "$K10_NAMESPACE" get svc gateway-ext -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  cat <<EOF
    Resource group      : ${RG_NAME}
    AKS cluster         : ${AKS_CLUSTER_NAME}
    MySQL server        : $(mysql_fqdn 2>/dev/null || echo "${MYSQL_SERVER_NAME}")
    MySQL database      : ${MYSQL_DB_NAME}
    AKS egress IP (fw)  : $(aks_egress_ip 2>/dev/null || echo "?")
    Kasten dashboard    : http://${ip:-<pending>}/k10/
    Dashboard token     : ./scripts/get-token.sh
    Location profile    : ${K10_PROFILE_NAME} -> ${STORAGE_ACCOUNT}/${STORAGE_CONTAINER}
    Blueprint / binding : ${BLUEPRINT_NAME} / ${BINDING_NAME} (label ${BINDING_LABEL_KEY}=${BINDING_LABEL_VALUE})
    Policy              : ${POLICY_NAME} (namespace ${APP_NAMESPACE})
EOF
}

ALL_STEPS=(preflight rg aks mysql firewall storage kasten lbwhitelist token profile app blueprint policy runonce summary)
STEPS=("$@")
[[ ${#STEPS[@]} -eq 0 ]] && STEPS=("${ALL_STEPS[@]}")

for s in "${STEPS[@]}"; do
  declare -F "step_${s}" >/dev/null || die "Unknown step '$s'. Valid: ${ALL_STEPS[*]}"
  "step_${s}"
done
