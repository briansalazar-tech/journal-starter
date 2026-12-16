#!/usr/bin/env bash
# Phase 6b: the app tier on Azure Kubernetes Service (option B; option A is
# phase 6a, Container Apps).
#
# Creates:
#   - snet-aks (10.20.4.0/24) with its own NSG, which admits only HTTP on port 80
#     from the internet; and a rule on the database NSG that admits snet-aks on 5432
#   - an AKS cluster (Free tier, one B2s node) in snet-aks, with Azure CNI Overlay,
#     no SSH to the node, Entra sign-in only (local accounts off) and Azure RBAC
#     for Kubernetes, workload identity, and the Key Vault CSI driver add-on
#   - "Azure Kubernetes Service RBAC Cluster Admin" for you, on this cluster only
#   - "AcrPull" for the cluster's kubelet identity, on this registry only
#   - a federated credential that lets the journal-api ServiceAccount sign in
#     as the app identity, and that identity's read access to exactly two
#     secrets (database-url, openai-api-key), as in phase 6a
# Then applies infra/legacy/templates/aks-app.yaml: a namespace, the ServiceAccount, a
# SecretProviderClass, the API Deployment, and a LoadBalancer Service with a
# public DNS name, and checks the API from the internet.
#
# Requirement #1: public, but plain HTTP on <label>.<region>.cloudapp.azure.com.
#                 HTTPS needs an ingress controller and a certificate, which this
#                 phase doesn't add (see infra/legacy/README.md, phase 6b).
# Requirement #2: the node runs in snet-aks; pods reach the VNet through the
#                 node's IP, which the database NSG admits on 5432.
# Requirement #3: no secret value passes through this script or the manifest;
#                 the pods read Key Vault with the app's managed identity. The
#                 cluster has no local accounts and its node has no SSH.
# Requirement #4: two always-on replicas; journal data lives in PostgreSQL.
# Requirement #5: the phase 5 image, with a live database and the AI provider
#                 settings it needs for /analyze.
#
# Image: the newest tag in the registry, or set IMAGE_TAG=<tag>.
# RENDER_ONLY=1 prints the manifest this would apply and changes nothing.
# Cost: ~$67/month while the cluster exists: ~$36 node VM, ~$5 OS disk, ~$18
# load balancer and ~$7 for two public IPs (ingress and outbound), all in the
# rg-journal-dev-aks-nodes group, outside the rg-journal-dev budget.
# Safe to re-run; re-running with a new image tag rolls out the new image.

# shellcheck source=config.sh
source "$(dirname "$0")/config.sh"

TEMPLATE="$(dirname "$0")/templates/aks-app.yaml"
RENDER_ONLY="${RENDER_ONLY:-0}"
FQDN="${AKS_DNS_LABEL}.${LOCATION}.cloudapp.azure.com"

# ---------------------------------------------------------------------------
# Prerequisites from phases 1-5, and local tools
for tool in kubectl kubelogin; do
  [[ $RENDER_ONLY == 1 ]] && break
  command -v "$tool" >/dev/null 2>&1 && continue
  echo "${tool} not found. Install kubectl and kubelogin with 'az aks install-cli'" >&2
  echo "(or on macOS: brew install kubectl Azure/kubelogin/kubelogin), then re-run." >&2
  exit 1
done
az network vnet show --resource-group "$RG" --name "$VNET" -o none 2>/dev/null \
  || { echo "VNet ${VNET} not found. Run ./infra/legacy/01-foundation.sh first." >&2; exit 1; }
VNET_ID="$(az_tsv network vnet show --resource-group "$RG" --name "$VNET" --query id)"
CLIENT_ID="$(az_tsv identity show --resource-group "$RG" --name "$APP_IDENTITY" --query clientId 2>/dev/null)" \
  || { echo "Identity ${APP_IDENTITY} not found. Run ./infra/legacy/02-secrets.sh first." >&2; exit 1; }
APP_PRINCIPAL_ID="$(az_tsv identity show --resource-group "$RG" --name "$APP_IDENTITY" --query principalId)"
TENANT_ID="$(az_tsv account show --query tenantId)"
KV_ID="$(az_tsv keyvault show --name "$KEY_VAULT" --query id)"
if [[ $RENDER_ONLY != 1 ]]; then
  for name in "$SECRET_DATABASE_URL" "$SECRET_OPENAI_API_KEY"; do
    if ! secret_exists "$name"; then
      case $name in
        "$SECRET_DATABASE_URL")   echo "Secret ${name} not found. Run ./infra/legacy/04-admin.sh first." >&2 ;;
        "$SECRET_OPENAI_API_KEY") echo "Secret ${name} not found. Run ./infra/legacy/02-secrets.sh and paste your AI provider key." >&2 ;;
      esac
      exit 1
    fi
  done
  [[ $(az_tsv postgres flexible-server show --resource-group "$RG" --name "$PG_SERVER" --query state 2>/dev/null) == Ready ]] \
    || { echo "PostgreSQL server ${PG_SERVER} isn't Ready. Run ./infra/legacy/03-database.sh and ./infra/legacy/04-admin.sh first." >&2; exit 1; }
fi
ACR_ID="$(az_tsv acr show --name "$ACR" --query id 2>/dev/null)" \
  || { echo "Registry ${ACR} not found. Run ./infra/legacy/05-registry.sh first." >&2; exit 1; }
LOGIN_SERVER="$(az_tsv acr show --name "$ACR" --query loginServer)"
IMAGE_TAG="${IMAGE_TAG:-$(az_tsv acr repository show-tags --name "$ACR" --repository "$IMAGE_REPO" \
  --orderby time_desc --top 1 2>/dev/null || true)}"
if [[ -z $IMAGE_TAG ]] || ! az acr repository show --name "$ACR" --image "${IMAGE_REPO}:${IMAGE_TAG}" -o none 2>/dev/null; then
  echo "Image ${IMAGE_REPO}:${IMAGE_TAG:-<none>} not found in ${ACR}. Run ./infra/legacy/05-registry.sh first." >&2
  exit 1
fi
IMAGE="${LOGIN_SERVER}/${IMAGE_REPO}:${IMAGE_TAG}"

WORK_TMP="$(mktemp -d)"
trap 'rm -rf "$WORK_TMP"' EXIT

# Fill in the manifest template. Values are escaped for sed's replacement text.
render() { # <output file>
  local args=() key value
  while IFS='=' read -r key value; do
    value="$(printf '%s' "$value" | sed 's/[&|\\]/\\&/g')"
    args+=(-e "s|__${key}__|${value}|g")
  done <<EOF
NAMESPACE=${K8S_NAMESPACE}
SERVICE_ACCOUNT=${K8S_SERVICE_ACCOUNT}
CLIENT_ID=${CLIENT_ID}
TENANT_ID=${TENANT_ID}
KEY_VAULT=${KEY_VAULT}
SECRET_DATABASE_URL=${SECRET_DATABASE_URL}
SECRET_OPENAI_API_KEY=${SECRET_OPENAI_API_KEY}
IMAGE=${IMAGE}
OPENAI_BASE_URL=${OPENAI_BASE_URL}
OPENAI_MODEL=${OPENAI_MODEL}
REPLICAS=${K8S_REPLICAS}
DNS_LABEL=${AKS_DNS_LABEL}
EOF
  sed "${args[@]}" "$TEMPLATE" >"$1"
  if grep -q '__[A-Z_]*__' "$1"; then
    echo "Unfilled placeholders in the manifest: $(grep -o '__[A-Z_]*__' "$1" | sort -u | paste -sd' ')" >&2
    exit 1
  fi
}
render "$WORK_TMP/aks-app.yaml"

if [[ $RENDER_ONLY == 1 ]]; then
  cat "$WORK_TMP/aks-app.yaml"
  exit 0
fi

echo "Cluster      : ${AKS_CLUSTER} (Free tier, ${AKS_NODE_COUNT} x ${AKS_NODE_SIZE}, subnet ${SNET_AKS} ${SNET_AKS_CIDR})"
echo "Nodes group  : ${AKS_NODE_RG}"
echo "App          : ${K8S_REPLICAS} replicas in namespace ${K8S_NAMESPACE}, http://${FQDN}"
echo "Image        : ${IMAGE}"
echo "Secrets      : ${SECRET_DATABASE_URL}, ${SECRET_OPENAI_API_KEY} (Key Vault CSI driver, workload identity)"
echo "AI provider  : ${OPENAI_BASE_URL}, model ${OPENAI_MODEL}"
echo "Cost         : ~\$67/month while the cluster exists, billed in ${AKS_NODE_RG} (outside this group's budget)"
confirm "create the AKS cluster and deploy the API in ${RG} (takes 10-15 minutes)"

# HTTP status of a request; the body lands in $WORK_TMP/body. (Git Bash's curl
# is a Windows program and can't write to /dev/null, hence the real file.)
http() { # <curl args>...
  curl -s -o "$(native_path "$WORK_TMP/body")" -w '%{http_code}' "$@" || true
}

# ---------------------------------------------------------------------------
log "Network: ${SNET_AKS} and its NSG"
if az network nsg show --resource-group "$RG" --name "$NSG_AKS" -o none 2>/dev/null; then
  echo "  ${NSG_AKS}: exists"
else
  az network nsg create --resource-group "$RG" --name "$NSG_AKS" --location "$LOCATION" \
    --tags "${TAGS[@]}" -o none
  echo "  ${NSG_AKS}: created"
fi
# Requirement #1: HTTP to the API from the internet. The destination is '*'
# because the load balancer keeps the packet's destination as its own public
# IP, which isn't inside snet-aks. Azure's default rules already allow the load
# balancer's health probes and traffic within the VNet.
az network nsg rule create --resource-group "$RG" --nsg-name "$NSG_AKS" \
  --name Allow-Http-From-Internet --priority 100 --direction Inbound --access Allow \
  --protocol Tcp --source-address-prefixes Internet --source-port-ranges '*' \
  --destination-address-prefixes '*' --destination-port-ranges 80 -o none
echo "  ${NSG_AKS}: 100 Allow Allow-Http-From-Internet (port 80)"

if az network vnet subnet show --resource-group "$RG" --vnet-name "$VNET" --name "$SNET_AKS" -o none 2>/dev/null; then
  echo "  ${SNET_AKS}: exists, ensuring NSG ${NSG_AKS}"
  az network vnet subnet update --resource-group "$RG" --vnet-name "$VNET" --name "$SNET_AKS" \
    --network-security-group "$NSG_AKS" -o none
else
  # No delegation: AKS nodes are ordinary VMs. Outbound traffic (ACR, Entra ID,
  # the AI API) leaves through the cluster's load balancer.
  az network vnet subnet create --resource-group "$RG" --vnet-name "$VNET" --name "$SNET_AKS" \
    --address-prefixes "$SNET_AKS_CIDR" --network-security-group "$NSG_AKS" -o none
  echo "  ${SNET_AKS}: created (${SNET_AKS_CIDR})"
fi
SNET_AKS_ID="$(az_tsv network vnet subnet show --resource-group "$RG" --vnet-name "$VNET" \
  --name "$SNET_AKS" --query id)"

# Requirement #2: PostgreSQL from the AKS nodes, ahead of the database NSG's
# deny at 4000. With CNI Overlay, pod traffic to the VNet carries its node's IP.
az network nsg rule create --resource-group "$RG" --nsg-name "$NSG_DB" \
  --name Allow-Postgres-From-AKS --priority 105 --direction Inbound --access Allow \
  --protocol Tcp --source-address-prefixes "$SNET_AKS_CIDR" --source-port-ranges '*' \
  --destination-address-prefixes "$SNET_DB_CIDR" --destination-port-ranges 5432 -o none
echo "  ${NSG_DB}: 105 Allow Allow-Postgres-From-AKS (5432 from ${SNET_AKS_CIDR})"

# ---------------------------------------------------------------------------
log "Key Vault access for ${APP_IDENTITY} (two secrets only)"
granted=0
for name in "$SECRET_DATABASE_URL" "$SECRET_OPENAI_API_KEY"; do
  scope="${KV_ID}/secrets/${name}"
  if [[ $(az_tsv role assignment list --scope "$scope" \
        --query "[?principalId=='${APP_PRINCIPAL_ID}' && roleDefinitionName=='Key Vault Secrets User'] | length(@)") -eq 0 ]]; then
    granted=1
  fi
  assign_role "$APP_PRINCIPAL_ID" ServicePrincipal "Key Vault Secrets User" "$scope" "${APP_IDENTITY} -> ${name}"
done

# ---------------------------------------------------------------------------
log "AKS cluster ${AKS_CLUSTER}"
if az aks show --resource-group "$RG" --name "$AKS_CLUSTER" -o none 2>/dev/null; then
  echo "  exists"
  if [[ $(az_tsv aks show --resource-group "$RG" --name "$AKS_CLUSTER" --query powerState.code) == Stopped ]]; then
    echo "  stopped; starting it (a few minutes)"
    az aks start --resource-group "$RG" --name "$AKS_CLUSTER" -o none
  fi
else
  echo "  creating (10-15 minutes; watch: portal > ${RG} > ${AKS_CLUSTER})"
  # Azure CLI also gives the cluster's identity Network Contributor on
  # snet-aks, so it can place the node and load balancer there.
  az aks create --resource-group "$RG" --name "$AKS_CLUSTER" --location "$LOCATION" \
    --tier free --node-resource-group "$AKS_NODE_RG" \
    --nodepool-name system --node-count "$AKS_NODE_COUNT" --node-vm-size "$AKS_NODE_SIZE" \
    --node-osdisk-type Managed --node-osdisk-size "$AKS_NODE_DISK_GB" \
    --network-plugin azure --network-plugin-mode overlay --pod-cidr "$AKS_POD_CIDR" \
    --vnet-subnet-id "$SNET_AKS_ID" \
    --ssh-access disabled \
    --enable-aad --enable-azure-rbac --disable-local-accounts \
    --enable-oidc-issuer --enable-workload-identity \
    --enable-addons azure-keyvault-secrets-provider \
    --tags "${TAGS[@]}" -o none
  echo "  created"
fi
AKS_ID="$(az_tsv aks show --resource-group "$RG" --name "$AKS_CLUSTER" --query id)"
OIDC_ISSUER="$(az_tsv aks show --resource-group "$RG" --name "$AKS_CLUSTER" --query oidcIssuerProfile.issuerUrl)"
KUBELET_ID="$(az_tsv aks show --resource-group "$RG" --name "$AKS_CLUSTER" \
  --query identityProfile.kubeletidentity.objectId)"

# ---------------------------------------------------------------------------
log "Access"
# You manage the cluster through Entra ID and Azure RBAC; it has no local
# admin account to fall back on.
ME_ID="$(az_tsv ad signed-in-user show --query id)"
assign_role "$ME_ID" User "Azure Kubernetes Service RBAC Cluster Admin" "$AKS_ID" "you -> ${AKS_CLUSTER}"
# The node pulls images with the kubelet identity; no registry password.
assign_role "$KUBELET_ID" ServicePrincipal AcrPull "$ACR_ID" "kubelet identity -> ${ACR}"

# Workload identity: tokens this cluster issues to the journal-api
# ServiceAccount are accepted by Entra ID as the app identity.
subject="system:serviceaccount:${K8S_NAMESPACE}:${K8S_SERVICE_ACCOUNT}"
current_issuer="$(az_tsv identity federated-credential show --resource-group "$RG" \
  --identity-name "$APP_IDENTITY" --name "$AKS_FEDERATED_CREDENTIAL" --query issuer 2>/dev/null || true)"
if [[ $current_issuer == "$OIDC_ISSUER" ]]; then
  echo "  federated credential ${AKS_FEDERATED_CREDENTIAL}: exists"
else
  # "create" also replaces one left over from an earlier cluster.
  az identity federated-credential create --resource-group "$RG" --identity-name "$APP_IDENTITY" \
    --name "$AKS_FEDERATED_CREDENTIAL" --issuer "$OIDC_ISSUER" --subject "$subject" \
    --audiences api://AzureADTokenExchange -o none
  echo "  federated credential ${AKS_FEDERATED_CREDENTIAL}: ${subject}"
  granted=1
fi

# ---------------------------------------------------------------------------
log "kubectl context ${AKS_CLUSTER}"
PREVIOUS_CONTEXT="$(kubectl config current-context 2>/dev/null || true)"
az aks get-credentials --resource-group "$RG" --name "$AKS_CLUSTER" --overwrite-existing -o none
# Sign in to the cluster with the Azure CLI's Entra token, not a stored password.
kubelogin convert-kubeconfig -l azurecli --context "$AKS_CLUSTER"
k() { kubectl --context "$AKS_CLUSTER" "$@"; }
for attempt in $(seq 1 30); do
  [[ $(k auth can-i create deployments --all-namespaces 2>/dev/null) == yes ]] && break
  if (( attempt == 30 )); then
    echo "  Your cluster admin role hasn't taken effect after 5 minutes; re-run the script." >&2
    exit 1
  fi
  (( attempt == 1 )) && echo "  waiting for your cluster admin role to take effect"
  sleep 10
done
echo "  signed in as cluster admin (Entra ID)"
if [[ $granted == 1 ]]; then
  # The CSI driver reads Key Vault as soon as the pods start; give new role
  # assignments and the federated credential time to take effect first.
  echo "  waiting 60 seconds for the new Key Vault access to take effect"
  sleep 60
fi

# ---------------------------------------------------------------------------
log "Deploying the API (${IMAGE_REPO}:${IMAGE_TAG})"
k apply -f "$(native_path "$WORK_TMP/aks-app.yaml")" | sed 's/^/  /'
if ! k rollout status deployment/journal-api --namespace "$K8S_NAMESPACE" --timeout=5m; then
  echo >&2
  echo "The API didn't become ready. Pods and recent events:" >&2
  k get pods --namespace "$K8S_NAMESPACE" -o wide >&2 || true
  k get events --namespace "$K8S_NAMESPACE" --sort-by=.lastTimestamp 2>/dev/null | tail -15 >&2 || true
  echo "Logs:" >&2
  k logs deployment/journal-api --namespace "$K8S_NAMESPACE" --tail 30 2>&1 | sed 's/^/    /' >&2 || true
  exit 1
fi

# ---------------------------------------------------------------------------
log "Public IP for the journal-api Service"
for attempt in $(seq 1 30); do
  PUBLIC_IP="$(k get service journal-api --namespace "$K8S_NAMESPACE" \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  [[ -n $PUBLIC_IP ]] && break
  if (( attempt == 30 )); then
    echo "  No public IP after 5 minutes. Check: kubectl describe service journal-api -n ${K8S_NAMESPACE}" >&2
    exit 1
  fi
  sleep 10
done
echo "  ${PUBLIC_IP} (${FQDN})"

# ---------------------------------------------------------------------------
log "Checking http://${FQDN} from the internet"
for attempt in $(seq 1 30); do
  [[ $(http "http://${FQDN}/docs") == 200 ]] && break
  if (( attempt == 30 )); then
    echo "  The API didn't answer within 5 minutes. Direct to the IP: $(http "http://${PUBLIC_IP}/docs")" >&2
    echo "  If the IP answers, the DNS name is still propagating; try again shortly." >&2
    exit 1
  fi
  sleep 10
done
echo "  /docs: 200"
status="$(http "http://${FQDN}/entries")"
if [[ $status == 200 ]]; then
  echo "  GET /entries: 200 ($(grep -o '"count":[0-9]*' "$WORK_TMP/body" | cut -d: -f2) entries, read from PostgreSQL over the private network)"
else
  echo "  GET /entries returned ${status}; check: kubectl logs deployment/journal-api -n ${K8S_NAMESPACE}" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
log "Done"
echo "API:  http://${FQDN}"
echo "Docs: http://${FQDN}/docs"
echo
echo "kubectl now points at ${AKS_CLUSTER}."
[[ -n $PREVIOUS_CONTEXT && $PREVIOUS_CONTEXT != "$AKS_CLUSTER" ]] && \
  echo "Switch back with: kubectl config use-context ${PREVIOUS_CONTEXT}"
echo "Stop the cluster when you're not using it: az aks stop -g ${RG} -n ${AKS_CLUSTER}"
echo
echo "Next: infra/legacy/README.md, 'Verify phase 6b'."
