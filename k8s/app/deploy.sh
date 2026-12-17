#!/usr/bin/env bash
# Release the Journal API to AKS and wait for the rollout.
#
#   bash k8s/app/deploy.sh <git-commit-sha>
#
# The image <ACR>/journal-api:<sha> must already be in the registry, and the
# platform setup (k8s/app/setup.sh) must have run. Exits non-zero if the
# rollout doesn't complete, so CI's deploy job fails with it.
#
# Applies only k8s/app/app.yaml (Deployment, PodDisruptionBudget, Service),
# which is all CI's namespace-scoped role allows.
#
# Settings come from environment variables; ACR_LOGIN_SERVER falls back to
# Terraform's output for local runs:
#   ACR_LOGIN_SERVER  OPENAI_BASE_URL  OPENAI_MODEL  KUBE_CONTEXT (optional)

set -euo pipefail

GIT_COMMIT="${1:?usage: deploy.sh <git-commit-sha>}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NS=journal

if [[ -z ${ACR_LOGIN_SERVER:-} ]]; then
  ACR_LOGIN_SERVER="$(terraform -chdir="$ROOT/infra/terraform" output -raw acr_login_server)"
fi
: "${OPENAI_BASE_URL:=https://api.openai.com/v1}"
: "${OPENAI_MODEL:=gpt-6-luna}"

IMAGE="${ACR_LOGIN_SERVER}/journal-api:${GIT_COMMIT}"

k() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }

echo "==> Deploying ${IMAGE}"
sed -e "s|__IMAGE__|${IMAGE}|g" \
    -e "s|__GIT_COMMIT__|${GIT_COMMIT}|g" \
    -e "s|__OPENAI_BASE_URL__|${OPENAI_BASE_URL}|g" \
    -e "s|__OPENAI_MODEL__|${OPENAI_MODEL}|g" \
    "$ROOT/k8s/app/app.yaml" | k apply -f -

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
