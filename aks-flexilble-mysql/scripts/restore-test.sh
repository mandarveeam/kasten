#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Prove the backup works:
#   1. show current rows   2. drop the table   3. restore latest restore point
#   4. wait for RestoreAction   5. show rows again
# ---------------------------------------------------------------------------
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/env.sh"

sql() {
  kubectl -n "$APP_NAMESPACE" exec "$CLIENT_POD" -- sh -c \
    "mysql -h \"\$MYSQL_HOST\" -u \"\$MYSQL_USER\" --ssl-mode=REQUIRED \"\$MYSQL_DATABASE\" -e \"$1\""
}

echo "==> Before:"
sql "SELECT COUNT(*) AS customer_rows FROM customers;"

RP="$(kubectl -n "$APP_NAMESPACE" get restorepoints.apps.kio.kasten.io \
  --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}')"
[[ -n "$RP" ]] || { echo "No restore point in namespace $APP_NAMESPACE yet - run the policy first."; exit 1; }
echo "==> Latest restore point: $RP"

echo "==> Simulating data loss: DROP TABLE customers"
sql "DROP TABLE customers;"
sql "SHOW TABLES;"

echo "==> Restoring"
RA="$(kubectl create -o jsonpath='{.metadata.name}' -f - <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RestoreAction
metadata:
  generateName: restore-${APP_NAMESPACE}-
  namespace: ${APP_NAMESPACE}
spec:
  subject:
    kind: RestorePoint
    name: ${RP}
    namespace: ${APP_NAMESPACE}
  targetNamespace: ${APP_NAMESPACE}
EOF
)"
echo "    RestoreAction: $RA"

for _ in $(seq 1 60); do
  state="$(kubectl -n "$APP_NAMESPACE" get restoreactions.actions.kio.kasten.io "$RA" -o jsonpath='{.status.state}')"
  echo "    state: ${state:-Pending}"
  [[ "$state" == "Complete" || "$state" == "Failed" ]] && break
  sleep 10
done

# The restore re-creates the client pod from the restore point; wait for it.
kubectl -n "$APP_NAMESPACE" wait --for=condition=Ready "pod/${CLIENT_POD}" --timeout=180s

echo "==> After:"
sql "SELECT COUNT(*) AS customer_rows FROM customers;"
