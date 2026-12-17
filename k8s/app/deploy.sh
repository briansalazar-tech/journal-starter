#!/usr/bin/env bash
# Deploy the Journal API to AKS and wait for the rollout.
#
#   bash k8s/app/deploy.sh <git-commit-sha>
#
# The image <ACR>/journal-api:<sha> must already be in the registry. Exits
# non-zero if the rollout doesn't complete, so CI's deploy job fails with it.
#
# Settings come from environment variables. Any that are unset are read from
# Terraform outputs, so a local run needs no setup; CI sets them from
# repository variables instead:
#   ACR_LOGIN_SERVER  APP_CLIENT_ID  KEY_VAULT  TENANT_ID
#   OPENAI_BASE_URL   OPENAI_MODEL   KUBE_CONTEXT (optional)

set -euo pipefail

GIT_COMMIT="${1:?usage: deploy.sh <git-commit-sha>}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NS=journal

tf_out() { terraform -chdir="$ROOT/infra/terraform" output -raw "$1"; }
: "${ACR_LOGIN_SERVER:=$(tf_out acr_login_server)}"
: "${APP_CLIENT_ID:=$(tf_out app_identity_client_id)}"
: "${KEY_VAULT:=$(tf_out key_vault_name)}"
: "${TENANT_ID:=$(tf_out tenant_id)}"
: "${OPENAI_BASE_URL:=https://api.openai.com/v1}"
: "${OPENAI_MODEL:=gpt-6-luna}"

IMAGE="${ACR_LOGIN_SERVER}/journal-api:${GIT_COMMIT}"

k() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }

render() {
  sed -e "s|__APP_CLIENT_ID__|${APP_CLIENT_ID}|g" \
      -e "s|__KEY_VAULT__|${KEY_VAULT}|g" \
      -e "s|__TENANT_ID__|${TENANT_ID}|g" \
      -e "s|__IMAGE__|${IMAGE}|g" \
      -e "s|__GIT_COMMIT__|${GIT_COMMIT}|g" \
      -e "s|__OPENAI_BASE_URL__|${OPENAI_BASE_URL}|g" \
      -e "s|__OPENAI_MODEL__|${OPENAI_MODEL}|g" \
      "$1"
}

echo "==> Deploying ${IMAGE}"
k apply -f "$ROOT/k8s/namespace.yaml"
render "$ROOT/k8s/app/app.yaml" | k apply -f -

echo "==> Waiting for the rollout"
if ! k -n "$NS" rollout status deployment/journal-api --timeout=330s; then
  echo "Rollout failed. Recent state:" >&2
  k -n "$NS" get pods -l app=journal-api -o wide >&2 || true
  k -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -20 >&2 || true
  exit 1
fi

# Every running Pod must be on the image we just deployed. Old Pods that are
# still shutting down (deletionTimestamp set) are skipped.
images="$(k -n "$NS" get pods -l app=journal-api -o json | jq -r '
  .items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running")
  | .spec.containers[0].image' | sort -u)"
if [[ $images != "$IMAGE" ]]; then
  echo "Pods are running unexpected images:" >&2
  echo "$images" >&2
  exit 1
fi
echo "==> Rolled out ${GIT_COMMIT}"
