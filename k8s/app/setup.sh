#!/usr/bin/env bash
# Platform setup for the Journal API: the namespace, the app's ServiceAccount
# (workload identity) and its Key Vault mapping. Run as a cluster admin once,
# and again whenever identity.yaml changes. Releases (k8s/app/deploy.sh, run
# by CI) depend on these but can't change them.
#
#   bash k8s/app/setup.sh
#
# Needs: az (signed in), terraform (infra/terraform initialized), kubectl,
# kubelogin. Safe to re-run.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

tf_out() { terraform -chdir="$ROOT/infra/terraform" output -raw "$1"; }
RG="$(tf_out resource_group)"
AKS="$(tf_out aks_name)"
APP_CLIENT_ID="$(tf_out app_identity_client_id)"
KEY_VAULT="$(tf_out key_vault_name)"
TENANT_ID="$(tf_out tenant_id)"

echo "==> kubectl context ${AKS}"
az aks get-credentials --resource-group "$RG" --name "$AKS" --overwrite-existing --only-show-errors
kubelogin convert-kubeconfig -l azurecli
k() { kubectl --context "$AKS" "$@"; }

echo "==> Namespace, ServiceAccount and Key Vault mapping"
k apply -f "$ROOT/k8s/namespace.yaml"
sed -e "s|__APP_CLIENT_ID__|${APP_CLIENT_ID}|g" \
    -e "s|__KEY_VAULT__|${KEY_VAULT}|g" \
    -e "s|__TENANT_ID__|${TENANT_ID}|g" \
    "$ROOT/k8s/app/identity.yaml" | k apply -f -
