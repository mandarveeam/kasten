#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Tear down.
#   ./scripts/cleanup.sh k8s   -> remove policy, binding, blueprint, namespace 'dummy', Kasten
#   ./scripts/cleanup.sh all   -> the above + delete the whole Azure resource group
#                                 (AKS, MySQL server, storage account with all backups)
# ---------------------------------------------------------------------------
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/env.sh"

mode="${1:-}"
[[ "$mode" == "k8s" || "$mode" == "all" ]] || { echo "Usage: $0 k8s|all"; exit 1; }

echo "==> Removing Kasten objects and namespace ${APP_NAMESPACE}"
kubectl -n "$K10_NAMESPACE" delete policies.config.kio.kasten.io "$POLICY_NAME" --ignore-not-found
kubectl -n "$K10_NAMESPACE" delete blueprintbindings.config.kio.kasten.io "$BINDING_NAME" --ignore-not-found
kubectl -n "$K10_NAMESPACE" delete blueprints.cr.kanister.io "$BLUEPRINT_NAME" --ignore-not-found
kubectl delete namespace "$APP_NAMESPACE" --ignore-not-found
helm uninstall "$K10_RELEASE" -n "$K10_NAMESPACE" 2>/dev/null || true
kubectl delete namespace "$K10_NAMESPACE" --ignore-not-found
kubectl delete clusterrolebinding "${K10_SA_NAME}-k10-admin" "${K10_SA_NAME}-cluster-admin" --ignore-not-found

if [[ "$mode" == "all" ]]; then
  read -rp "Delete resource group '${RG_NAME}' and EVERYTHING in it (incl. backups)? Type the RG name to confirm: " ans
  [[ "$ans" == "$RG_NAME" ]] || { echo "Aborted."; exit 1; }
  az group delete -n "$RG_NAME" --yes --no-wait
  echo "Resource group deletion started (runs in the background in Azure)."
fi
