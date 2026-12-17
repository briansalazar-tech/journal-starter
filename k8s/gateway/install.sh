#!/usr/bin/env bash
# Install the public entry point: Envoy Gateway, cert-manager, the Gateway
# with a Let's Encrypt certificate, and the routes that decide what's public.
#
#   bash k8s/gateway/install.sh
#
# Needs: az (signed in), terraform (infra/terraform initialized), kubectl,
# kubelogin, helm. Run as a cluster admin; CI doesn't (and can't) run this.
# Safe to re-run.

set -euo pipefail

ENVOY_GATEWAY_VERSION=1.10.1
CERT_MANAGER_VERSION=v1.21.3

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HERE="$ROOT/k8s/gateway"

tf_out() { terraform -chdir="$ROOT/infra/terraform" output -raw "$1"; }
RG="$(tf_out resource_group)"
AKS="$(tf_out aks_name)"
PUBLIC_IP_NAME="$(tf_out gateway_public_ip_name)"
PUBLIC_IP="$(tf_out gateway_ip)"
URL="$(tf_out production_url)"
HOSTNAME="${URL#https://}"

echo "==> kubectl context ${AKS}"
az aks get-credentials --resource-group "$RG" --name "$AKS" --overwrite-existing --only-show-errors
kubelogin convert-kubeconfig -l azurecli
export KUBECONTEXT="$AKS" HELM_KUBECONTEXT="$AKS"
k() { kubectl --context "$AKS" "$@"; }

render() {
  sed -e "s|__RESOURCE_GROUP__|${RG}|g" \
      -e "s|__PUBLIC_IP_NAME__|${PUBLIC_IP_NAME}|g" \
      -e "s|__HOSTNAME__|${HOSTNAME}|g" \
      "$1"
}

# Envoy Gateway first: its chart installs the Gateway API CRDs, which
# cert-manager looks for when it starts.
echo "==> Envoy Gateway ${ENVOY_GATEWAY_VERSION}"
helm upgrade --install eg oci://docker.io/envoyproxy/gateway-helm \
  --version "$ENVOY_GATEWAY_VERSION" \
  --namespace envoy-gateway-system --create-namespace --wait --timeout 10m

echo "==> cert-manager ${CERT_MANAGER_VERSION}"
helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager \
  --version "$CERT_MANAGER_VERSION" \
  --namespace cert-manager --create-namespace \
  --values "$HERE/cert-manager-values.yaml" --wait --timeout 10m

echo "==> Gateway, Issuer, Certificate and routes for ${HOSTNAME}"
render "$HERE/gateway.yaml" | k apply -f -
render "$HERE/routes.yaml" | k apply -f -

echo "==> Waiting for the Gateway to get ${PUBLIC_IP}"
k -n gateway wait gateway/journal --for=condition=Programmed --timeout=10m
address="$(k -n gateway get gateway journal -o jsonpath='{.status.addresses[0].value}')"
if [[ $address != "$PUBLIC_IP" ]]; then
  echo "Gateway has address ${address:-<none>}, expected ${PUBLIC_IP}." >&2
  exit 1
fi

echo "==> Waiting for the Let's Encrypt certificate (usually 1-2 minutes)"
if ! k -n gateway wait certificate/journal-tls --for=condition=Ready --timeout=10m; then
  k -n gateway describe certificate journal-tls >&2
  k -n gateway get challenges -o wide >&2 || true
  exit 1
fi

echo "==> Checking from the internet"
check() { # <expected-status> <method> <url>
  local got
  got="$(curl -s -o /dev/null -w '%{http_code}' -X "$2" "$3")"
  printf '  %-6s %-45s %s (expected %s)\n' "$2" "${3#https://"$HOSTNAME"}" "$got" "$1"
  [[ $got == "$1" ]]
}
ok=1
for _ in $(seq 1 12); do # the proxy can take a moment to load the certificate
  curl -sf -o /dev/null "${URL}/version" && break
  sleep 5
done
check 200 GET    "${URL}/version"          || ok=0
check 404 GET    "${URL}/entries"          || ok=0
check 404 POST   "${URL}/entries"          || ok=0
check 404 DELETE "${URL}/entries"          || ok=0
check 404 GET    "${URL}/docs"             || ok=0
check 404 POST   "${URL}/version"          || ok=0
check 301 GET    "http://${HOSTNAME}/version" || ok=0
echo "  /version body: $(curl -s "${URL}/version")"
(( ok )) || { echo "Unexpected responses above." >&2; exit 1; }
echo
echo "Public entry point ready: ${URL}"
