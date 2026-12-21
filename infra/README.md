# Azure infrastructure: Terraform, AKS and GitHub Actions

This runbook deploys the Journal API to Azure Kubernetes Service (AKS) behind an HTTPS Gateway. Terraform manages the infrastructure, Kubernetes manifests manage the workload, and a GitHub Actions `deploy` job ships each commit on `main`. Each step ends with a **Verify** block of commands and the results to expect.

It replaces the Azure CLI and Bicep scripts, which are archived in [legacy/](legacy/README.md). Don't use both: two tools managing the same resources will fight over them.

- [Architecture](#architecture)
- [Prerequisites](#prerequisites)
- [Cost](#cost)
- Steps
  1. [Step 1: the Terraform state backend](#step-1-the-terraform-state-backend)
  2. [Step 2: the environment](#step-2-the-environment)
  3. [Step 3: the AI provider key](#step-3-the-ai-provider-key)
  4. [Step 4: platform setup and database schema](#step-4-platform-setup-and-database-schema)
  5. [Step 5: the Gateway, TLS and public routes](#step-5-the-gateway-tls-and-public-routes)
  6. [Step 6: GitHub Actions and the first deploy](#step-6-github-actions-and-the-first-deploy)
  7. [Step 7: observability and the alert](#step-7-observability-and-the-alert)
  8. [Step 8: Phase 5 verification](#step-8-phase-5-verification)
- [Day-to-day operations](#day-to-day-operations)
- [Tear down](#tear-down)
- [How the requirements are met](#how-the-requirements-are-met)
- [Design decisions](#design-decisions)
- [Problems hit along the way](#problems-hit-along-the-way)
- [Questions to be able to answer](#questions-to-be-able-to-answer)

## Architecture

```text
Internet ──HTTPS──▶ Public IP + Azure DNS label (Terraform)
                    journal-dev-<suffix>.centralus.cloudapp.azure.com
                        │
                        ▼
              Envoy Gateway                         (namespace: gateway)
              Let's Encrypt certificate (cert-manager)
              HTTPRoute: only GET /version is routed; everything else → 404
                        │
                        ▼
              Service journal-api, ClusterIP        (namespace: journal)
                        │
                        ▼
              Deployment journal-api, 2 Pods
              workload identity → Entra ID → Key Vault (CSI driver)
                        │  private VNet, TLS verify-full
                        ▼
              PostgreSQL Flexible Server, no public endpoint

GitHub Actions (OIDC) ─▶ ACR (push image) ─▶ AKS (rollout) ─▶ curl /version
OpenTelemetry ─▶ Application Insights ─▶ 5xx alert ─▶ email
```

| Path | What it holds | Applied by |
| --- | --- | --- |
| [terraform/bootstrap/](terraform/bootstrap/) | The protected remote state backend | You, once |
| [terraform/](terraform/) | Every Azure resource: network, database, registry, AKS, Key Vault, identities, monitoring, budget | You |
| [../k8s/db-init/](../k8s/db-init/) | Job that creates the schema and the app's database role | You (cluster admin) |
| [../k8s/app/identity.yaml](../k8s/app/identity.yaml), [setup.sh](../k8s/app/setup.sh) | Namespace, ServiceAccount, Key Vault mapping | You (cluster admin) |
| [../k8s/gateway/](../k8s/gateway/) | Envoy Gateway, cert-manager, Gateway, certificate, routes | You (cluster admin) |
| [../k8s/app/app.yaml](../k8s/app/app.yaml), [deploy.sh](../k8s/app/deploy.sh) | Deployment, PodDisruptionBudget, Service | CI's `deploy` job |
| [../.github/workflows/ci.yml](../.github/workflows/ci.yml) | lint, test, build, deploy | GitHub Actions |

## Prerequisites

- An Azure subscription where you are **Owner** (Terraform creates role assignments).
- Azure CLI, signed in: `az login`, then `az account set --subscription <name>`.
- Terraform 1.11 or later (ephemeral resources and write-only attributes).
- `kubectl`, `kubelogin` and `helm`. On macOS: `brew install hashicorp/tap/terraform kubectl Azure/kubelogin/kubelogin helm`.
- `jq` and `curl`.
- Docker, only to build images locally.
- The GitHub CLI (`gh`), signed in, for the repository settings in step 6.

## Cost

About **$85 a month** if everything runs all the time:

| Resource | Approx. per month |
| --- | --- |
| AKS node (Standard_B2s) and its 32 GB disk | $41 |
| Load balancer and two public IPs | $25 |
| PostgreSQL B1ms and 32 GB storage | $16 |
| Container Registry (Basic) | $5 |
| Server-error alert (log search, every 5 minutes) | $1.50 |
| Key Vault, Log Analytics (daily cap 0.15 GB), App Insights | Cents |

Stopping AKS and PostgreSQL when you aren't working cuts this to a few dollars (see [Day-to-day operations](#day-to-day-operations)). Terraform sets a **$75 budget** across this project's two resource groups (`rg-journal-dev` and `rg-journal-dev-aks-nodes`), with email alerts at 50%, 80% and 100% of actual spending and 100% of forecast.

## Step 1: the Terraform state backend

Terraform records what it manages in a state file. This step creates a protected place to keep it. It is its own configuration with its own resource group, so tearing down the app can never delete the state.

```bash
cd infra/terraform/bootstrap
terraform init
terraform plan -out=bootstrap.tfplan    # 5 to add
terraform apply bootstrap.tfplan
terraform output backend_config
cd -
```

The bootstrap's own small state stays in `infra/terraform/bootstrap/terraform.tfstate`, which git ignores. It holds no data; if it is ever lost, `terraform import` the five resources back.

Copy `storage_account_name` from the output into the `backend "azurerm"` block in [terraform/versions.tf](terraform/versions.tf) if it differs.

### Verify step 1

```bash
SA=$(terraform -chdir=infra/terraform/bootstrap output -json backend_config | jq -r .storage_account_name)

# Signed-in access works (the container is empty until step 2)
az storage blob list --account-name "$SA" -c tfstate --auth-mode login -o table

# Shared-key access is refused
az storage blob list --account-name "$SA" -c tfstate --auth-mode key 2>&1 | grep -i "not permitted"

# Anonymous access from the internet is refused
curl -s -o /dev/null -w '%{http_code}\n' "https://$SA.blob.core.windows.net/tfstate?restype=container&comp=list"

# Protections
az storage account show -n "$SA" --query "{sharedKey:allowSharedKeyAccess, publicBlob:allowBlobPublicAccess, tls:minimumTlsVersion}" -o table
az storage account blob-service-properties show -n "$SA" -g rg-journal-tfstate \
  --query "{versioning:isVersioningEnabled, softDeleteDays:deleteRetentionPolicy.days}" -o table
az lock list -g rg-journal-tfstate --query "[].{name:name, level:level}" -o table
```

**Expected results:**
- The signed-in list succeeds; the shared-key list prints `not permitted`.
- The anonymous request returns `409` (public access not permitted).
- `sharedKey` and `publicBlob` are `False`, and `tls` is `TLS1_2`.
- Versioning is `True`, with soft delete of `30` days.
- The lock `protect-terraform-state` has level `CanNotDelete`.

State locking needs no extra resource: the azurerm backend takes a lease on the state blob for every operation, so two applies can't write at once.

## Step 2: the environment

```bash
cd infra/terraform
cp terraform.tfvars.example terraform.tfvars   # set subscription_id and budget_email
terraform init
terraform plan -out=main.tfplan
terraform apply main.tfplan                    # 15-20 minutes, mostly AKS and PostgreSQL
terraform output
cd -
```

`terraform.tfvars` is git-ignored because the repository is public.

Most variables in [variables.tf](terraform/variables.tf) have defaults. The ones you might change:
- `budget_amount` and `alert_email` (defaults to `budget_email`)
- `aks_node_size` and `aks_node_count`
- `github_oidc_subject_prefix`. This repository uses GitHub's ID-based OIDC subjects. Check yours with `gh api repos/<owner>/<repo>/actions/oidc/customization/sub`.

| File | Creates |
| --- | --- |
| [network.tf](terraform/network.tf) | VNet `10.20.0.0/16`; `snet-aks` (`10.20.4.0/24`) and `snet-db` (`10.20.1.0/28`, delegated to PostgreSQL); NSGs; the private DNS zone; the Gateway's static public IP with an Azure DNS label |
| [database.tf](terraform/database.tf) | PostgreSQL 17, B1ms, public access off, and the `career_journal` database (protected from `destroy`) |
| [registry.tf](terraform/registry.tf) | ACR Basic with the admin user off |
| [aks.tf](terraform/aks.tf) | One B2s node, Azure CNI Overlay, Entra ID sign-in with Azure RBAC, no local accounts, OIDC issuer, workload identity, Key Vault CSI driver |
| [keyvault.tf](terraform/keyvault.tf) | Key Vault in RBAC mode, five secrets, audit logs to Log Analytics |
| [identities.tf](terraform/identities.tf) | Five identities, each with the narrowest role that works (table below) |
| [monitoring.tf](terraform/monitoring.tf) | Log Analytics, App Insights, the action group and the server-error alert |
| [budget.tf](terraform/budget.tf) | The project budget |

| Identity | Can do |
| --- | --- |
| `id-journal-dev-aks` | AKS control plane: place nodes in `snet-aks`, attach the Gateway IP |
| kubelet (created by AKS) | `AcrPull` on the registry |
| `id-journal-dev-app` | Read 3 secrets: `database-url`, `openai-api-key`, `applicationinsights-connection-string` |
| `id-journal-dev-dbinit` | Read 2 secrets: `pg-admin-password`, `pg-app-password` |
| `id-journal-github` | `AcrPush`; download a kubeconfig; write workloads in the `journal` namespace only |
| You | AKS RBAC Cluster Admin; Key Vault Secrets Officer |

**Passwords never reach state.** The PostgreSQL passwords are `ephemeral` resources, and they are written only to write-only (`_wo`) attributes, on the server and in Key Vault. A plan shows `(write-only attribute)` where a value would be. To rotate both, increase `secrets_version`, apply, then re-run the schema Job (step 4).

### Verify step 2

```bash
cd infra/terraform

# Terraform and Azure agree
terraform plan -detailed-exitcode >/dev/null; echo "exit $?"   # 0 means no changes

# The state lives in the backend, not on disk
ls terraform.tfstate 2>/dev/null || echo "no local state file"

# No password values anywhere in the plan
terraform plan -no-color | grep -iE "password|value_wo" | sort -u

cd -

# AKS is running; PostgreSQL is Ready with no public access
az aks show -g rg-journal-dev -n aks-journal-dev --query "{power:powerState.code, k8s:currentKubernetesVersion, localAccounts:disableLocalAccounts}" -o table
az postgres flexible-server list -g rg-journal-dev --query "[].{name:name, state:state, public:network.publicNetworkAccess}" -o table

# The database NSG: 5432 only from the AKS subnet, the rest of the VNet denied
az network nsg rule list -g rg-journal-dev --nsg-name nsg-journal-dev-db \
  --query "sort_by([], &priority)[].{priority:priority, name:name, access:access, from:sourceAddressPrefix, port:destinationPortRange}" -o table

# The Gateway's public IP and hostname
az network public-ip show -g rg-journal-dev -n pip-journal-dev-gateway --query "{ip:ipAddress, fqdn:dnsSettings.fqdn}" -o table
```

**Expected results:**
- The plan exits `0`, and there is no local `terraform.tfstate`.
- The plan shows only attribute names such as `administrator_password_wo = (write-only attribute)`, never a value.
- AKS is `Running` with `localAccounts` `True` (disabled); PostgreSQL is `Ready` with public access `Disabled`.
- The database NSG allows `Allow-Postgres-From-AKS` (`10.20.4.0/24`, port 5432) at priority 100, and denies `VirtualNetwork` at 4000.
- The public IP has an FQDN ending in `.centralus.cloudapp.azure.com`. That is the production URL.

## Step 3: the AI provider key

Terraform creates `openai-api-key` with a placeholder and never reads it back, so your real key never passes through Terraform. Set it yourself; the prompt hides what you paste:

```bash
KV=$(terraform -chdir=infra/terraform output -raw key_vault_name)
read -rs KEY && f=$(mktemp) && printf %s "$KEY" > "$f" && \
  az keyvault secret set --vault-name "$KV" --name openai-api-key --file "$f" -o none; \
  rm -f "$f"; unset KEY
```

### Verify step 3

```bash
# Two versions: Terraform's placeholder, then your key. Prints dates only.
az keyvault secret list-versions --vault-name "$KV" --name openai-api-key --query "[].attributes.created" -o tsv
```

**Expected result:** two creation dates, the newer one being when you ran the command above.

## Step 4: platform setup and database schema

The database has no public endpoint, so the schema is created from inside the cluster, which is the only network allowed to reach it.

```bash
bash k8s/app/setup.sh       # namespace, the API's ServiceAccount and Key Vault mapping
bash k8s/db-init/run.sh     # schema Job
```

Both scripts read their values from Terraform's outputs, so no IDs are committed, and both are safe to re-run.

The [schema Job](../k8s/db-init/db-init.yaml):
1. Signs in as `id-journal-dev-dbinit` through workload identity. The Key Vault CSI driver mounts the two database passwords as files; they never become a Kubernetes Secret.
2. Applies [database_setup.sql](../database_setup.sql).
3. Creates the `journal_app` role from a SCRAM-SHA-256 verifier computed in an init container, so the server never receives the password itself.
4. Grants `journal_app` read and write on `entries` only, then signs in as `journal_app` to prove it.

### Verify step 4

`run.sh` prints the Job's log. **Expected results:**

```text
connected as:            journal_app
TLS:                     TLSv1.3
select/insert/update/delete on entries: true
can create tables:       false
can create roles or DBs: false
is a server admin:       false
DB-INIT-OK
```

```bash
# The namespace enforces the restricted Pod Security Standard
kubectl get namespace journal --show-labels

# The ServiceAccount and Key Vault mapping exist
kubectl -n journal get serviceaccount/journal-api secretproviderclass/journal-api-kv
```

## Step 5: the Gateway, TLS and public routes

```bash
bash k8s/gateway/install.sh
```

The script:
1. Installs **Envoy Gateway** (pinned to 1.10.1) and **cert-manager** (pinned to v1.21.3) with Helm.
2. Applies [gateway.yaml](../k8s/gateway/gateway.yaml) in its own `gateway` namespace:
   - the Gateway on Terraform's public IP
   - a namespaced Let's Encrypt Issuer
   - the Certificate
   - an HTTP-to-HTTPS redirect
3. Applies [routes.yaml](../k8s/gateway/routes.yaml). This is the access restriction: the HTTPS listener routes exactly `GET /version` to the API, and adds an HSTS header.
4. Waits for the Gateway and the certificate, then tests the public URL.

Every other path and method, including the journal routes, the AI route and `/docs`, matches no route. Envoy answers `404` and the API never sees the request. To use those routes, open a private tunnel with your Kubernetes credentials:

```bash
kubectl -n journal port-forward svc/journal-api 8080:80
# then http://localhost:8080/docs
```

### Verify step 5

`install.sh` ends with these checks. **Expected results:**

```text
  GET    /version          200 (expected 200)
  GET    /entries          404 (expected 404)
  POST   /entries          404 (expected 404)
  DELETE /entries          404 (expected 404)
  GET    /docs             404 (expected 404)
  POST   /version          404 (expected 404)
  GET    http://…/version  301 (expected 301)
```

```bash
URL=$(terraform -chdir=infra/terraform output -raw production_url); H=${URL#https://}

# Issued by Let's Encrypt for this hostname. No -k flag: the certificate is trusted.
echo | openssl s_client -connect "$H:443" -servername "$H" 2>/dev/null | openssl x509 -noout -subject -issuer -enddate

# HSTS on the public response
curl -s -D - -o /dev/null "$URL/version" | grep -iE '^(HTTP|strict-transport)'

# The AI route is not reachable from the internet
curl -s -o /dev/null -w '%{http_code}\n' -X POST "$URL/entries/x/analyze"
```

**Expected results:** subject `CN=<your hostname>` with a Let's Encrypt issuer; `HTTP/2 200` with `strict-transport-security: max-age=31536000`; `404` for the AI route. cert-manager renews the certificate about a month before it expires.

## Step 6: GitHub Actions and the first deploy

[ci.yml](../.github/workflows/ci.yml) runs these jobs:

```text
lint ─┐
      ├─▶ build ─▶ deploy   (pushes to main only)
test ─┘
```

**Repository settings** (values from `terraform output`):

```bash
R=<owner>/<repo>
printf %s "$(terraform -chdir=infra/terraform output -raw github_client_id)" | gh secret set AZURE_CLIENT_ID -R $R
gh secret set AZURE_TENANT_ID -R $R --body "$(terraform -chdir=infra/terraform output -raw tenant_id)"
gh secret set AZURE_SUBSCRIPTION_ID -R $R --body "$(az account show --query id -o tsv)"
gh variable set ACR_NAME           -R $R --body "$(terraform -chdir=infra/terraform output -raw acr_name)"
gh variable set AKS_NAME           -R $R --body "$(terraform -chdir=infra/terraform output -raw aks_name)"
gh variable set AKS_RESOURCE_GROUP -R $R --body "$(terraform -chdir=infra/terraform output -raw resource_group)"
gh variable set PRODUCTION_URL     -R $R --body "$(terraform -chdir=infra/terraform output -raw production_url)"
```

Then create the `production` environment and allow deployments only from `main`. In the GitHub UI that is **Settings → Environments → New environment → Deployment branches: Selected branches → `main`**.

None of these values are credentials. With OIDC, only this repository's `main` branch and `production` environment can exchange the client ID for a short-lived Azure token.

**The build job** signs in with OIDC, builds the image with `--build-arg GIT_COMMIT=$GITHUB_SHA`, and pushes `<acr>.azurecr.io/journal-api:<sha>`.

**The deploy job** runs in `environment: production` with `url: <PRODUCTION_URL>`, so GitHub records a production deployment. It:
1. Signs in with OIDC. A job with an environment presents the subject `…:environment:production`, which the second federated credential trusts.
2. Installs `kubectl` and `kubelogin`, and gets cluster credentials through Entra ID.
3. Runs [deploy.sh](../k8s/app/deploy.sh): applies [app.yaml](../k8s/app/app.yaml), waits on `kubectl rollout status`, then checks that every running Pod is on the new image. A rollout that doesn't finish within `progressDeadlineSeconds` (300) makes the job fail.
4. Requests `PRODUCTION_URL/version` and fails unless it returns `$GITHUB_SHA`.

Pull requests run `lint`, `test` and `Task acceptance` only, and need a `task:` label (`task:setup` for this work). Runs on `main` queue rather than cancel, so a deploy is never cut off partway through.

You can also release from your machine. Push the image first, then:

```bash
bash k8s/app/deploy.sh <commit-sha>
```

### Verify step 6

After a merge to `main`:

```bash
R=<owner>/<repo>
RUN=$(gh run list -R $R --branch main --workflow ci.yml --event push --limit 1 --json databaseId --jq '.[0].databaseId')
gh run view $RUN -R $R --json headSha,attempt,conclusion,jobs \
  --jq '"sha=\(.headSha) attempt=\(.attempt) \(.conclusion)", (.jobs[] | "  \(.name): \(.conclusion)")'

# The recorded production deployment
D=$(gh api "repos/$R/deployments?environment=production&per_page=1" --jq '.[0].id')
gh api repos/$R/deployments/$D/statuses --jq '.[0] | "\(.state) \(.environment_url)"'

# The live API reports the main commit
git fetch -q && git rev-parse origin/main
curl -s "$(gh variable get PRODUCTION_URL -R $R)/version"

# Both Pods run the new image, with no restarts
kubectl -n journal get pods -l app=journal-api -o wide
```

**Expected results:** `test`, `build` and `deploy` are all `success` (and `Code quality` too); the deployment is `success` with the HTTPS URL; `/version` returns the same SHA as `origin/main`; 2 Pods are `Running` with 0 restarts.

## Step 7: observability and the alert

The API exports traces, metrics and logs to App Insights with OpenTelemetry ([api/telemetry.py](../api/telemetry.py)):
- **Custom span:** `db.create_entry` ([postgres_repository.py](../api/repositories/postgres_repository.py)).
- **Custom metric:** the entries-created counter ([entry_service.py](../api/services/entry_service.py)).
- **Trace-linked logs:** log lines carry the trace and span IDs.
- **Resource tags:** the Deployment sets `OTEL_RESOURCE_ATTRIBUTES`, so every item records the commit, the environment and the Pod name.
- **Quieter logs:** the Azure SDK's own loggers are set to WARNING, so its HTTP chatter doesn't bury the API's logs.

**The alert** ([monitoring.tf](terraform/monitoring.tf)) is for a problem users feel: the API answering with server errors. Every 5 minutes, a log search alert counts App Insights requests with a status of 500 or higher. One or more fires a **Sev1** alert, with a row per failing operation, and the action group emails you. It resolves itself after a clean 5 minutes.

### Verify step 7

**Test the alert without touching production.** Run the image locally with an invalid AI key, sending telemetry to the real App Insights, and make the AI route fail:

```bash
docker build --build-arg GIT_COMMIT=alert-test -t journal-api:alert-test .
E=$(mktemp) && umask 077 && {
  grep -E '^(DATABASE_URL|OPENAI_BASE_URL|OPENAI_MODEL)=' .env
  echo "OPENAI_API_KEY=sk-invalid-for-alert-test"
  echo "APPLICATIONINSIGHTS_CONNECTION_STRING=$(az keyvault secret show --vault-name "$KV" -n applicationinsights-connection-string --query value -o tsv)"
} > "$E"
docker run -d --rm --name alert-test --network devcontainer_default -p 18081:8000 --env-file "$E" journal-api:alert-test
rm -f "$E"; sleep 8

ID=$(curl -s -X POST localhost:18081/entries -H 'content-type: application/json' \
  -d '{"work":"Alert test","struggle":"None","intention":"See the alert"}' | jq -r '.entry.id // .id')
for i in 1 2 3; do curl -s -o /dev/null -w '%{http_code}\n' -X POST "localhost:18081/entries/$ID/analyze"; done
curl -s -o /dev/null -X DELETE "localhost:18081/entries/$ID"
sleep 30; docker stop alert-test        # stopping flushes the remaining telemetry
```

**Expected results:**
- Three `502` responses.
- Within about a minute, the requests appear in **App Insights → Failures** under `POST /entries/{entry_id}/analyze`.
- About 3 to 5 minutes later, the alert fires, and an email titled **"Journal API is returning server errors"** arrives.
- In our test, the alert fired 3.5 minutes after the first 502. Screenshots: [the Failures view](../images/AlertFailureScreenshot.png) and [the alert email](../images/AlertFailureEmail.png).

**Follow one request from its trace to its logs.** In **App Insights → Failures**, pick the operation, then **Drill into… Samples**, then a sample. The end-to-end transaction view shows the request, its spans, and its log lines together. Or run this in **Logs**:

```kusto
union requests, dependencies, traces
| where operation_Id == "<operation id>"
| order by timestamp asc
```

The failing request's `AuthenticationError` log line has the same operation ID as the request.

**The custom metric:**

```kusto
customMetrics | where name contains "entries" | order by timestamp desc
```

## Step 8: Phase 5 verification

The automated verifier reads:
1. The **latest** run of `ci.yml` on the current `main` commit. It must succeed, with exactly one successful job each named `test`, `build` and `deploy`.
2. The production deployment that the `deploy` job recorded, which must be over HTTPS.
3. One `GET /version` to that deployment's URL, which must return `{"commit": "<current main SHA>"}`.

Before running it:
- Make sure AKS and PostgreSQL are **running**, and that the verify commands in step 6 pass.
- Don't push to `main` while it runs: a new push makes a new "latest" run.
- If you rerun the workflow, choose **Re-run all jobs**. Re-running only failed jobs can leave required jobs missing from the latest attempt.

Verified on `main` at `0551678`: all three jobs succeeded on attempt 1, the deployment was recorded as `success` with the HTTPS URL, and `/version` returned that SHA.

## Day-to-day operations

```bash
# Stop to save money: about $85/month down to a few dollars
az aks stop -g rg-journal-dev -n aks-journal-dev
az postgres flexible-server stop -g rg-journal-dev -n psql-journal-dev-<suffix>

# Start again. The IP, hostname and certificate are kept.
az aks start -g rg-journal-dev -n aks-journal-dev
az postgres flexible-server start -g rg-journal-dev -n psql-journal-dev-<suffix>
```

- **Don't push to `main` while the cluster is stopped.** The `deploy` job would fail, and that failed run becomes the latest run.
- **Azure restarts a stopped PostgreSQL server after 7 days.** Stop it again if you're away longer.

| Task | Command |
| --- | --- |
| Use every route privately, including `/docs` | `kubectl -n journal port-forward svc/journal-api 8080:80` |
| Kubernetes credentials on a new machine | `az aks get-credentials -g rg-journal-dev -n aks-journal-dev && kubelogin convert-kubeconfig -l azurecli` |
| API logs | `kubectl -n journal logs deploy/journal-api` |
| Roll back to the previous release | `kubectl -n journal rollout undo deployment/journal-api`, then fix forward on `main` |
| Rotate the database passwords | Increase `secrets_version`, run `terraform apply`, run `bash k8s/db-init/run.sh`, then `kubectl -n journal rollout restart deployment/journal-api` |
| Rotate the AI key | Step 3 again, then `kubectl -n journal rollout restart deployment/journal-api` |
| Change the budget | `terraform apply -replace=azurerm_consumption_budget_subscription.project` (see [budget.tf](terraform/budget.tf)) |

## Tear down

```bash
cd infra/terraform
terraform destroy
```

- **The database refuses to be destroyed.** It has `prevent_destroy`. Remove that `lifecycle` block from [database.tf](terraform/database.tf) first, deliberately.
- **Key Vault stays soft-deleted for 7 days,** with its secrets. Recreating the same name within that time recovers it.
- **The state backend is left alone.** To remove it as well, delete the lock `protect-terraform-state`, then run `terraform destroy` in `bootstrap/`.

## How the requirements are met

| Requirement | Where |
| --- | --- |
| Docker image with locked dependencies | [Dockerfile](../Dockerfile): `uv sync --frozen --no-dev` in a build stage |
| Keep credentials out of the image | [.dockerignore](../.dockerignore) excludes `.env`; all settings come from the environment at runtime |
| Port 8000, tested locally | Uvicorn on 8000; `docker run --network devcontainer_default --env-file .env` |
| Registry, managed Kubernetes, private PostgreSQL in Terraform | [terraform/](terraform/) |
| Protect the state | [terraform/bootstrap/](terraform/bootstrap/), step 1 |
| Initialize the schema | [k8s/db-init/](../k8s/db-init/), step 4 |
| The cluster can pull the image | `AcrPull` for the kubelet identity ([identities.tf](terraform/identities.tf)) |
| The API can reach the database | NSG rule from `snet-aks`, private DNS zone, `database-url` from Key Vault |
| Deployment and Service | [app.yaml](../k8s/app/app.yaml) |
| Health probes | Startup, readiness and liveness on `/version` |
| Settings supplied at runtime | Key Vault CSI driver plus environment variables |
| Gateway and HTTPRoute with a trusted certificate | [k8s/gateway/](../k8s/gateway/), step 5 |
| Extend `ci.yml` and keep the starter checks | `deploy` job added; lint, test and task acceptance unchanged |
| Short-lived cloud access | OIDC federated credentials; no stored passwords |
| A failed rollout fails the job | `kubectl rollout status` in [deploy.sh](../k8s/app/deploy.sh) |
| OpenTelemetry with a custom span and metric | [telemetry.py](../api/telemetry.py), `db.create_entry`, the entries-created counter |
| Follow one request from its trace to its logs | Step 7 |
| Check the results in the cloud dashboard | App Insights; [screenshots](../images/) |
| Alert on a problem that affects users | 5xx alert, tested end to end (step 7) |
| Restrict the journal and AI routes | [routes.yaml](../k8s/gateway/routes.yaml) exposes only `GET /version` |

## Design decisions

- **`/version` reports the commit the image was built from.** It comes from the `GIT_COMMIT` build argument, not from GitHub at request time, so an old Pod reports its old commit and a stuck rollout is visible.
- **The image runs as a fixed numeric UID (10001).** Kubernetes can only verify `runAsNonRoot` for a numeric user, and the namespace enforces the restricted Pod Security Standard.
- **Each identity can do one thing.** The app can't read the admin password, the schema Job can't read the AI key, and CI can only write workloads in one namespace.
- **The platform files and the release are separate.** CI applies the Deployment, PodDisruptionBudget and Service. The ServiceAccount, the Key Vault mapping, the Gateway, the certificate and the routes are applied by an admin. A compromised pipeline can't widen what the app reads or what the internet can reach. The built-in AKS RBAC Writer role also doesn't cover those object types.
- **The Gateway has its own namespace,** outside `journal` where CI can write. Only the `journal` namespace may attach routes to its HTTPS listener.
- **The schema runs as a Job inside the cluster,** not from a jumpbox. This removed the jumpbox VM and Bastion, along with their cost.
- **Liveness doesn't check the database.** A database outage shouldn't make Kubernetes restart healthy Pods; readiness and the 5xx alert cover that case.
- **The public IP is created by Terraform.** The HTTPS hostname exists before the cluster does, and survives reinstalling the Gateway.
- **`externalTrafficPolicy: Local` on the Gateway's Service.** Azure's load balancer then checks kube-proxy's health port, instead of probing Envoy's `/` and getting a 404. As a bonus, the API sees real client IPs.
- **The availability test was skipped for cost.** The 5xx alert only sees requests that reach the API. If every Pod were down, Envoy would answer 503 itself and App Insights would record nothing. An App Insights availability test calling `/version` would close that gap.

## Problems hit along the way

| Problem | Cause and fix |
| --- | --- |
| The local container couldn't reach the database | `postgres` only resolves on the dev container's Docker network. Fix: `--network devcontainer_default`. |
| `budget-journal-dev` already existed | The legacy budget was at subscription level and survived deleting the resource group. Imported it, then replaced it, because Azure rejects edits to a monthly budget whose start date is in an earlier month. |
| Terraform wanted to remove a service endpoint from `snet-db` | Azure adds `Microsoft.Storage` for PostgreSQL itself. Fix: declare it in the configuration. |
| Terraform wanted to change the AI key secret's labels | Each `az keyvault secret set` makes a new version with its own metadata. Fix: `ignore_changes` on that secret's `content_type` and `tags`. |
| CI's role couldn't apply SecretProviderClass or Namespace objects | The built-in Writer role doesn't cover those. Fix: the platform/release split. |
| `old_ci.yml` | A leftover workflow in the same concurrency group, with `cancel-in-progress: true`, could cancel `ci.yml`'s run on `main`. Fix: deleted it. |
| Commits credited to another GitHub account | With no git email set, git used `brian@<hostname>.lan`, which another account had listed. Fix: set the GitHub noreply address in the global git config. |

## Questions to be able to answer

1. Why does `/version` report the build commit rather than the latest commit on GitHub?
2. How does a Pod read a Key Vault secret with no password stored anywhere?
3. Why doesn't the liveness probe check the database?
4. How are the database passwords kept out of Terraform state?
5. Why does the deploy job need its own federated credential?
6. What failure would the 5xx alert miss, and how would you catch it?
7. Why can't CI change the Gateway, the routes or the Key Vault mapping?
8. What protects the Terraform state, and what happens if two applies run at once?
