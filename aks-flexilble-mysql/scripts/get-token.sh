#!/usr/bin/env bash
# Print the Kasten dashboard URL and the long-lived login token.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/env.sh"

ip="$(kubectl -n "$K10_NAMESPACE" get svc gateway-ext -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
echo "Dashboard: http://${ip}/k10/"
echo "Token:"
kubectl -n "$K10_NAMESPACE" get secret "${K10_SA_NAME}-token" -o jsonpath='{.data.token}' | base64 --decode
echo
