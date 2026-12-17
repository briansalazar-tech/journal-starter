#!/usr/bin/env bash
# Initialize the database schema and the journal_app role from inside AKS.
#
#   bash k8s/db-init/run.sh
#
# Needs: az (signed in), terraform (infra/terraform initialized), kubectl,
# kubelogin. Safe to re-run: the SQL is idempotent, and re-running re-applies
# the app role's password from Key Vault (do that after bumping
# secrets_version in Terraform).

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HERE="$ROOT/k8s/db-init"
TF_DIR="$ROOT/infra/terraform"
NS=journal
JOB=journal-db-init

out() { terraform -chdir="$TF_DIR" output -raw "$1"; }

echo "==> Reading Terraform outputs"
RG="$(out resource_group)"
AKS="$(out aks_name)"
TENANT_ID="$(out tenant_id)"
KEY_VAULT="$(out key_vault_name)"
DB_INIT_CLIENT_ID="$(out db_init_identity_client_id)"
PG_HOST="$(out postgres_fqdn)"
PG_DATABASE="$(out postgres_database)"
# Same values as local.pg_admin and local.pg_app_user in infra/terraform/main.tf.
PG_ADMIN=journaladmin
PG_APP_USER=journal_app

echo "==> kubectl context ${AKS}"
az aks get-credentials --resource-group "$RG" --name "$AKS" --overwrite-existing --only-show-errors
kubelogin convert-kubeconfig -l azurecli
k() { kubectl --context "$AKS" "$@"; }

render() {
  sed -e "s|__DB_INIT_CLIENT_ID__|${DB_INIT_CLIENT_ID}|g" \
      -e "s|__KEY_VAULT__|${KEY_VAULT}|g" \
      -e "s|__TENANT_ID__|${TENANT_ID}|g" \
      -e "s|__PG_HOST__|${PG_HOST}|g" \
      -e "s|__PG_DATABASE__|${PG_DATABASE}|g" \
      -e "s|__PG_ADMIN__|${PG_ADMIN}|g" \
      -e "s|__PG_APP_USER__|${PG_APP_USER}|g" \
      "$1"
}

echo "==> Namespace, ServiceAccount, Key Vault mapping, schema ConfigMap"
k apply -f "$ROOT/k8s/namespace.yaml"
k -n "$NS" create configmap journal-schema \
  --from-file=database_setup.sql="$ROOT/database_setup.sql" \
  --dry-run=client -o yaml | k apply -f -

echo "==> Job ${JOB}"
# A Job's Pod template can't be changed in place; replace it.
k -n "$NS" delete job "$JOB" --ignore-not-found --wait
render "$HERE/db-init.yaml" | k apply -f -

echo "==> Waiting for the Job (up to 10 minutes)"
for _ in $(seq 1 120); do
  succeeded="$(k -n "$NS" get job "$JOB" -o jsonpath='{.status.succeeded}')"
  failed="$(k -n "$NS" get job "$JOB" -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}')"
  [[ $succeeded == 1 || $failed == True ]] && break
  sleep 5
done

echo "==> Logs"
k -n "$NS" logs "job/$JOB" --all-containers --prefix || true

if [[ ${succeeded:-} == 1 ]]; then
  echo
  echo "Schema initialized. The Job and its Pod are removed automatically after an hour."
else
  echo
  echo "The Job did not succeed. Look at:" >&2
  echo "  kubectl -n ${NS} describe job ${JOB}" >&2
  echo "  kubectl -n ${NS} get events --sort-by=.lastTimestamp" >&2
  exit 1
fi
