# AKS + Veeam Kasten + Azure Database for MySQL Flexible Server (blueprint-based backup)

This is the Azure version of `aws-rds-mysql`. The AWS guide creates a managed MySQL database and reaches it from a client pod. This guide does the same on Azure and then protects the database with **Veeam Kasten** using a **Kanister blueprint** (logical `mysqldump`).

Everything can be created with one script (`scripts/deploy-all.sh`), or by hand using the numbered steps below.

| Component | Name / value |
|---|---|
| Resource group | `se-aks-rg` |
| AKS cluster | `se-aks` |
| MySQL Flexible Server | `se-aks-mysql-<you>` (8.0.21, Burstable B1ms) |
| Database | `selabdb` |
| Kasten | Helm release `k10` in `kasten-io`, token auth, `gateway-ext` LoadBalancer |
| Location profile | `azure-blob` → Storage account `seaksk10<you>` / container `k10-backups` |
| App namespace | `dummy` |
| Secret / ConfigMap | `azure-mysql-credentials` / `azure-mysql-config` (labelled) |
| Blueprint / binding | `azure-mysql-flex-bp` / `azure-mysql-flex-binding` |
| Policy | `dummy-azure-mysql-backup` |

---

## How it works

A managed database has no pod and no PVC in the cluster, so Kasten has nothing to snapshot. The trick is to put a small **Kubernetes "pointer" to the database** in a namespace, then teach Kasten what to do when it backs that pointer up.

```
 namespace: dummy  (label kasten.io/protect=azure-mysql)
 ┌───────────────────────────────────────────────────────────┐
 │ Secret    azure-mysql-credentials  (username, password)   │
 │ ConfigMap azure-mysql-config       (host, port, dbs,      │◄── label kasten.io/blueprint-profile=azure-mysql-flex
 │                                     secret name)          │        │
 │ Pod       mysql-client             (testing only)         │        │ BlueprintBinding matches the label
 └───────────────────────────────────────────────────────────┘        ▼
                                                    Blueprint azure-mysql-flex-bp  (kasten-io)
 Policy dummy-azure-mysql-backup ──selects──► dummy     backup : mysqldump --ssl | kando push ─► Azure Blob (Kopia)
   backup + export to profile azure-blob                 restore: kando pull | mysql          ◄─ Azure Blob
                                                         delete : kando delete (on retention)
                     ┌──────────────────────────┐
 AKS egress LB IP ──►│ MySQL Flexible firewall   │──► se-aks-mysql-<you>.mysql.database.azure.com:3306 (TLS)
                     └──────────────────────────┘
```

1. The **Secret** holds credentials. The **ConfigMap** holds the server FQDN, port, list of databases, and the name of the Secret.
2. The ConfigMap carries the label `kasten.io/blueprint-profile=azure-mysql-flex`. A **BlueprintBinding** in `kasten-io` says "any resource with this label uses blueprint `azure-mysql-flex-bp`". Any future namespace that gets a ConfigMap with this label is protected automatically.
3. When the **policy** backs up namespace `dummy`, Kasten captures the Secret, ConfigMap and pod specs. For the ConfigMap it runs the blueprint's `backup` action. That action starts a short-lived pod (`ghcr.io/kanisterio/mysql-sidecar`, which has the MySQL 8.0 client and `kando`) in `dummy`. The pod runs `mysqldump` over TLS against Azure and streams the output into the location profile as a Kopia snapshot. The snapshot ID is saved in the restore point.
4. On **restore**, Kasten recreates the Secret and ConfigMap and runs the `restore` action. That action pulls the dump with the saved snapshot ID and pipes it into `mysql`. When a restore point expires, the `delete` action removes the Kopia snapshot.
5. **Networking:** pods leave AKS through the cluster's outbound **load balancer public IP**. The MySQL server is created with public access but **no** firewall rules, and only that IP is then added (whitelisted). The Kasten dashboard's own LoadBalancer (`gateway-ext`) can be limited to your IP with `loadBalancerSourceRanges`.

> The dump uses `--databases`, so it includes `CREATE DATABASE IF NOT EXISTS` and `USE`. A restore replays it into the same server, and `DROP TABLE IF EXISTS` and `CREATE TABLE` bring the tables back to the backed-up state.

---

## Folder layout

```
aks-azure-mysql-flexible/
├── readme.md
├── manifests/
│   └── azure-mysql-blueprint.yaml   # static blueprint (reads everything from the ConfigMap)
└── scripts/
    ├── env.sh            # all names and settings — edit first
    ├── deploy-all.sh     # end-to-end automation (re-runnable, per-step)
    ├── get-token.sh      # dashboard URL + login token
    ├── restore-test.sh   # drop table → restore → verify
    └── cleanup.sh        # k8s-only or full RG teardown
```

---

## Quick start (automation)

Run from **Azure Cloud Shell (Bash)**. It already has `az`, `kubectl`, `helm` and `openssl`.

```bash
cd aks-azure-mysql-flexible
chmod +x scripts/*.sh

# Optional overrides (defaults are in scripts/env.sh)
export AZ_LOCATION="centralindia"
export K10_ALLOWED_CIDRS="$(curl -s https://ifconfig.me)/32"   # your browser's public IP; Cloud Shell's IP differs — set yours explicitly

./scripts/deploy-all.sh              # prompts once for the MySQL admin password
./scripts/get-token.sh               # dashboard URL + token
./scripts/restore-test.sh            # after the first backup completes
```

You can run single steps again, in any order you need:

```bash
./scripts/deploy-all.sh firewall lbwhitelist
./scripts/deploy-all.sh blueprint policy runonce
```

Steps: `preflight rg aks mysql firewall storage kasten lbwhitelist token profile app blueprint policy runonce summary`

---

## Manual step-by-step

### 1. Set environment variables

```bash
source scripts/env.sh          # or export the variables in it by hand
env | grep -E '^(AZ_|RG_|AKS_|MYSQL_|K10_|STORAGE_|APP_|BLUEPRINT_|BINDING_|POLICY_)' | sort
```

### 2. Verify Azure access and register providers

```bash
az login                        # not needed in Cloud Shell
az account show --query '[name,id]' -o tsv
# az account set --subscription "<subscription-id>"

for p in Microsoft.ContainerService Microsoft.DBforMySQL Microsoft.Storage Microsoft.Network; do
  az provider register --namespace "$p" --wait
done
```

### 3. Set the database password

```bash
read -rsp "Enter a strong MySQL admin password: " MYSQL_ADMIN_PASSWORD; echo
export MYSQL_ADMIN_PASSWORD
```

Azure requires 8–128 characters from at least three of: uppercase, lowercase, digits, symbols. Keep this terminal open while you use the variable.

### 4. Create the resource group and the AKS cluster `se-aks`

```bash
az group create -n "$RG_NAME" -l "$AZ_LOCATION"

az aks create \
  -g "$RG_NAME" -n "$AKS_CLUSTER_NAME" -l "$AZ_LOCATION" \
  --node-count "$AKS_NODE_COUNT" \
  --node-vm-size "$AKS_NODE_VM_SIZE" \
  --network-plugin azure \
  --enable-managed-identity \
  --outbound-type loadBalancer \
  --load-balancer-sku standard \
  --tier free \
  --generate-ssh-keys

az aks get-credentials -g "$RG_NAME" -n "$AKS_CLUSTER_NAME" --overwrite-existing
kubectl get nodes
```

AKS enables the Azure Disk CSI driver and the snapshot controller by default, and ships the `managed-csi` StorageClass and the `csi-azuredisk-vsc` VolumeSnapshotClass.

### 5. Create the MySQL Flexible Server and database

```bash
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
  --yes

az mysql flexible-server db create -g "$RG_NAME" -s "$MYSQL_SERVER_NAME" -d "$MYSQL_DB_NAME"

export MYSQL_FQDN="$(az mysql flexible-server show -g "$RG_NAME" -n "$MYSQL_SERVER_NAME" \
  --query fullyQualifiedDomainName -o tsv)"
echo "MySQL endpoint: $MYSQL_FQDN"
```

`--public-access None` gives a public endpoint with **no** firewall rules, so nothing can connect yet. TLS is enforced by default (`require_secure_transport=ON`).

> Azure charges apply. If `Standard_B1ms` is not offered in your region, run `az mysql flexible-server list-skus -l "$AZ_LOCATION" -o table` and choose another SKU.

### 6. Whitelist the AKS load balancer IP on the MySQL firewall

All pod traffic leaves AKS from the outbound load balancer's public IP:

```bash
AKS_EGRESS_IP_ID="$(az aks show -g "$RG_NAME" -n "$AKS_CLUSTER_NAME" \
  --query 'networkProfile.loadBalancerProfile.effectiveOutboundIPs[0].id' -o tsv)"
export AKS_EGRESS_IP="$(az network public-ip show --ids "$AKS_EGRESS_IP_ID" --query ipAddress -o tsv)"
echo "AKS egress IP: $AKS_EGRESS_IP"

az mysql flexible-server firewall-rule create \
  -g "$RG_NAME" -n "$MYSQL_SERVER_NAME" \
  --rule-name allow-aks-egress-lb \
  --start-ip-address "$AKS_EGRESS_IP" --end-ip-address "$AKS_EGRESS_IP"
```

### 7. Create the storage account for the Kasten location profile

```bash
az storage account create -g "$RG_NAME" -n "$STORAGE_ACCOUNT" -l "$AZ_LOCATION" \
  --sku Standard_LRS --kind StorageV2 --min-tls-version TLS1_2 --allow-blob-public-access false

export STORAGE_KEY="$(az storage account keys list -g "$RG_NAME" -n "$STORAGE_ACCOUNT" --query '[0].value' -o tsv)"

az storage container create --name "$STORAGE_CONTAINER" \
  --account-name "$STORAGE_ACCOUNT" --account-key "$STORAGE_KEY"
```

### 8. Install Kasten with Helm (token auth + LoadBalancer gateway)

```bash
helm repo add kasten https://charts.kasten.io/
helm repo update

kubectl create namespace kasten-io

helm install k10 kasten/k10 \
  --namespace kasten-io \
  --set auth.tokenAuth.enabled=true \
  --set externalGateway.create=true \
  --set global.persistence.storageClass=managed-csi

# Mark the AKS VolumeSnapshotClass for Kasten
kubectl annotate volumesnapshotclass csi-azuredisk-vsc k10.kasten.io/is-snapshot-class=true --overwrite
# (if it doesn't exist: kubectl apply -f ../azurevolumesnapshotclass.yaml)

kubectl -n kasten-io wait --for=condition=Available deploy --all --timeout=900s
kubectl -n kasten-io get pods
```

You can optionally check the cluster first with the Kasten primer (`k10_primer.sh`) for your Kasten version.

### 9. Get the gateway LoadBalancer IP and whitelist your client

```bash
kubectl -n kasten-io get svc gateway-ext -w      # wait for EXTERNAL-IP, then Ctrl-C
export K10_LB_IP="$(kubectl -n kasten-io get svc gateway-ext -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
echo "Dashboard: http://${K10_LB_IP}/k10/"

# Allow only your workstation's public IP(s) to reach the dashboard
export K10_ALLOWED_CIDRS="<your-public-ip>/32"
kubectl -n kasten-io patch svc gateway-ext --type merge \
  -p "{\"spec\":{\"loadBalancerSourceRanges\":[\"${K10_ALLOWED_CIDRS}\"]}}"
```

AKS turns `loadBalancerSourceRanges` into NSG rules on the node subnet. A later `helm upgrade` may reset the Service, so run the patch again after upgrades, or use `./scripts/deploy-all.sh lbwhitelist`.

### 10. Create the login token (service account)

This follows the same pattern as `k10-serviceaccount-setup.md` in this repo.

```bash
kubectl -n kasten-io create serviceaccount k10-admin-sa
kubectl create clusterrolebinding k10-admin-sa-k10-admin     --clusterrole=k10-admin     --serviceaccount=kasten-io:k10-admin-sa
kubectl create clusterrolebinding k10-admin-sa-cluster-admin --clusterrole=cluster-admin --serviceaccount=kasten-io:k10-admin-sa

cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Secret
metadata:
  name: k10-admin-sa-token
  namespace: kasten-io
  annotations:
    kubernetes.io/service-account.name: "k10-admin-sa"
type: kubernetes.io/service-account-token
EOF

kubectl -n kasten-io get secret k10-admin-sa-token -o jsonpath='{.data.token}' | base64 --decode; echo
```

Open `http://<K10_LB_IP>/k10/` and paste the token.

### 11. Create the location profile (Azure Blob)

```bash
kubectl -n kasten-io create secret generic k10-azure-blob-secret \
  --type secrets.kanister.io/azure \
  --from-literal=azure_storage_account_id="$STORAGE_ACCOUNT" \
  --from-literal=azure_storage_key="$STORAGE_KEY" \
  --from-literal=azure_storage_environment=AzureCloud

cat <<EOF | kubectl apply -f -
apiVersion: config.kio.kasten.io/v1alpha1
kind: Profile
metadata:
  name: azure-blob
  namespace: kasten-io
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
        namespace: kasten-io
EOF

kubectl -n kasten-io get profiles.config.kio.kasten.io azure-blob    # STATUS should be Success
```

### 12. Create namespace `dummy`, its label, the Secret and the labelled ConfigMap

```bash
kubectl create namespace dummy
kubectl label namespace dummy kasten.io/protect=azure-mysql

kubectl -n dummy create secret generic azure-mysql-credentials \
  --from-literal=username="$MYSQL_ADMIN_USER" \
  --from-literal=password="$MYSQL_ADMIN_PASSWORD"

cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: azure-mysql-config
  namespace: dummy
  labels:
    kasten.io/blueprint-profile: azure-mysql-flex      # <- selected by the BlueprintBinding
  annotations:
    kanister.kasten.io/blueprint: azure-mysql-flex-bp  # fallback; the binding wins if both exist
data:
  mysql.host: "${MYSQL_FQDN}"
  mysql.port: "3306"
  mysql.databases: "${MYSQL_DB_NAME}"                 # space-separated list for several DBs
  mysql.secret: "azure-mysql-credentials"
EOF
```

### 13. Create the MySQL client pod and seed test data

```bash
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: mysql-client
  namespace: dummy
  labels:
    app: mysql-client
spec:
  containers:
    - name: mysql-client
      image: mysql:8.0
      command: ["sh", "-c", "sleep infinity"]
      env:
        - name: MYSQL_HOST
          value: "${MYSQL_FQDN}"
        - name: MYSQL_DATABASE
          value: "${MYSQL_DB_NAME}"
        - name: MYSQL_USER
          valueFrom: { secretKeyRef: { name: azure-mysql-credentials, key: username } }
        - name: MYSQL_PWD
          valueFrom: { secretKeyRef: { name: azure-mysql-credentials, key: password } }
  restartPolicy: Always
EOF

kubectl -n dummy wait --for=condition=Ready pod/mysql-client --timeout=180s

kubectl -n dummy exec -it mysql-client -- sh -c \
  'mysql -h "$MYSQL_HOST" -u "$MYSQL_USER" --ssl-mode=REQUIRED "$MYSQL_DATABASE"'
```

Inside MySQL:

```sql
SELECT VERSION();
CREATE TABLE customers (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(64) NOT NULL,
                        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP);
INSERT INTO customers(name) VALUES ('alpha'),('bravo'),('charlie');
SELECT * FROM customers;
```

### 14. Create the blueprint and the BlueprintBinding

```bash
kubectl apply -n kasten-io -f manifests/azure-mysql-blueprint.yaml

cat <<EOF | kubectl apply -f -
apiVersion: config.kio.kasten.io/v1alpha1
kind: BlueprintBinding
metadata:
  name: azure-mysql-flex-binding
  namespace: kasten-io
spec:
  blueprintRef:
    name: azure-mysql-flex-bp
    namespace: kasten-io
  resources:
    matchAll:
      - labels:
          key: kasten.io/blueprint-profile
          operator: In
          values:
            - azure-mysql-flex
EOF

kubectl -n kasten-io get blueprints.cr.kanister.io azure-mysql-flex-bp
kubectl -n kasten-io get blueprintbindings.config.kio.kasten.io azure-mysql-flex-binding   # STATUS Success
```

The blueprint's key logic (full file in `manifests/azure-mysql-blueprint.yaml`):

```yaml
# backup phase — values come from the bound ConfigMap (.Object) and the Secret it names
objects:
  dbSecret:
    kind: Secret
    name: '{{ index .Object.data "mysql.secret" }}'
    namespace: '{{ .Object.metadata.namespace }}'
...
mysqldump -h "${db_host}" -P "${db_port}" -u "${db_user}" --ssl-mode=REQUIRED \
  --single-transaction --quick --set-gtid-purged=OFF --no-tablespaces --column-statistics=0 \
  --routines --triggers --databases ${db_list} \
| kando location push --profile '{{ toJson .Profile }}' --path "${backup_file_path}" --output-name "kopiaOutput" -
```

Why these flags matter on Azure:
- `--ssl-mode=REQUIRED` is needed because Flexible Server enforces TLS.
- `--set-gtid-purged=OFF` and `--no-tablespaces` avoid privileges the Azure admin user doesn't have (SUPER, PROCESS).
- `--single-transaction` gives a consistent InnoDB snapshot without locking.

### 15. Create the backup policy for namespace `dummy`

```bash
cat <<EOF | kubectl apply -f -
apiVersion: config.kio.kasten.io/v1alpha1
kind: Policy
metadata:
  name: dummy-azure-mysql-backup
  namespace: kasten-io
spec:
  comment: Logical backup of Azure MySQL Flexible Server via blueprint azure-mysql-flex-bp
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
          - dummy
  actions:
    - action: backup
      backupParameters:
        profile:                    # where Kanister (kando) writes the dump
          name: azure-blob
          namespace: kasten-io
    - action: export
      exportParameters:
        frequency: "@daily"
        profile:
          name: azure-blob
          namespace: kasten-io
        exportData:
          enabled: true
EOF

kubectl -n kasten-io get policies.config.kio.kasten.io dummy-azure-mysql-backup
```

The blueprint is "included" in the policy through the binding. Any ConfigMap in the selected namespace that carries the label runs the blueprint during backup and restore. To protect more databases, add another labelled ConfigMap and Secret, either in `dummy` or in a new namespace that you add to the policy selector.

### 16. Run the policy and watch it

```bash
cat <<EOF | kubectl create -f -
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RunAction
metadata:
  generateName: run-dummy-azure-mysql-backup-
spec:
  subject:
    kind: Policy
    name: dummy-azure-mysql-backup
    namespace: kasten-io
EOF

kubectl get runactions.actions.kio.kasten.io
kubectl -n dummy get backupactions.actions.kio.kasten.io
kubectl -n kasten-io get actionsets.cr.kanister.io          # the blueprint's backup action
kubectl -n dummy get pods -w                                # short-lived kanister-job-* pod runs mysqldump
kubectl -n dummy get restorepoints.apps.kio.kasten.io
```

In the dashboard: **Policies → dummy-azure-mysql-backup → Run Once**, then **Dashboard → Actions**.

### 17. Test a restore

```bash
./scripts/restore-test.sh
```

It counts rows, runs `DROP TABLE customers`, creates a `RestoreAction` from the latest restore point, waits, and counts rows again. To do this from the dashboard: **Applications → dummy → Restore → pick a restore point → Restore**.

---

## Versions

| Item | Default | Note |
|---|---|---|
| Blueprint image | `ghcr.io/kanisterio/mysql-sidecar:0.121.0` | Contains a MySQL 8.0 client and `kando`. Set `KANISTER_VERSION` to the Kanister version that your Kasten release documents (shown in the Kasten docs under *Logical MySQL Backup* for that version). |
| MySQL server | `8.0.21` | Matches the 8.0 client. If you use `8.4`, test the dump and restore first. |
| Kasten chart | latest | Pin with `export K10_CHART_VERSION=<x.y.z>`. |

---

## Troubleshooting

| Symptom | Check |
|---|---|
| `ERROR 2003 (HY000): Can't connect` / timeout from the pod | The firewall rule must match the **current** AKS egress IP (step 6). If you changed outbound IPs, run `./scripts/deploy-all.sh firewall` again. |
| `Access denied ... SUPER/PROCESS` during dump | Keep `--set-gtid-purged=OFF --no-tablespaces` in the blueprint. |
| `Connections using insecure transport are prohibited` | The client must use TLS (`--ssl-mode=REQUIRED`). |
| Backup succeeds but no `kanister-job` pod appears | Check the BlueprintBinding status (`kubectl -n kasten-io get blueprintbindings.config.kio.kasten.io`), and that the ConfigMap label exactly matches the binding. |
| Blueprint phase fails | `kubectl -n kasten-io describe actionsets.cr.kanister.io <name>` and `kubectl -n kasten-io logs deploy/executor-svc` (look for `azure-mysql-flex-bp`). |
| Profile not `Success` | The storage account name or key is wrong, or the container doesn't exist (step 7). |
| Dashboard unreachable | `K10_ALLOWED_CIDRS` must be **your browser's** public IP, not Cloud Shell's. |

---

## Cleanup

```bash
./scripts/cleanup.sh k8s     # policy, binding, blueprint, namespace dummy, Kasten
./scripts/cleanup.sh all     # + delete resource group (AKS, MySQL, storage account and ALL backups)
```

Manual equivalent for the Azure side:

```bash
az group delete -n "$RG_NAME" --yes --no-wait
```
