# Azure infrastructure (legacy CLI and Bicep)

> **Archived.** Terraform replaces these scripts: see [infra/README.md](../README.md) for the current runbook. They are kept for reference and still run from this folder, but don't mix them with Terraform: two tools managing the same resources will fight over them.

Phased Azure CLI scripts that deploy the Journal API as two tiers:

- an **app tier**: Azure Container Apps, serving public HTTPS
- a **database tier**: Azure Database for PostgreSQL Flexible Server, reachable only from inside the virtual network

Phase 6, the app tier, has two options that share phases 0–5: **6a** runs the API on Azure Container Apps, and **6b** runs the same image on **Azure Kubernetes Service (AKS)**. Run one of them. Running both works, but doubles the app-tier cost, and together their replicas can open more database connections than the B1ms server allows.

Run one phase at a time and check its results before moving on.

To build the same thing by hand, [PORTAL-GUIDE.md](PORTAL-GUIDE.md) walks through each phase in the Azure portal, using the same names and settings.

```text
Internet ──HTTPS──► Container Apps env (snet-app 10.20.0.0/24)
                         │ TCP 5432, TLS
                         ▼
                    PostgreSQL Flexible Server (snet-db 10.20.1.0/28, no public access)
                         ▲
                         │ TCP 5432
                    jumpbox VM, no public IP (snet-admin 10.20.2.0/29) ◄── Azure Bastion ◄── you (Azure portal, Entra ID)
```

With phase 6b, the app tier is an AKS cluster instead:

```text
Internet ──HTTP:80──► AKS load balancer ──► AKS node (snet-aks 10.20.4.0/24) ── pods (overlay 10.244.0.0/16)
                                                  │ TCP 5432, TLS (from the node's IP)
                                                  ▼
                                             PostgreSQL Flexible Server (snet-db)
```

## Prerequisites

- Azure CLI 2.60 or later, signed in with `az login`, on the subscription you intend to use (check with `az account show`).
- A bash shell: Git Bash on Windows, WSL, the devcontainer, or Azure Cloud Shell.
- Run the scripts from the repository root, for example `./infra/legacy/00-budget.sh`.
- **Git Bash only:** before running any of the Verify commands below, run `export MSYS_NO_PATHCONV=1` in that terminal. Otherwise Git Bash rewrites arguments that start with `/`, such as `--scope /subscriptions/...`, into Windows paths, and az fails with `MissingSubscription`. The scripts already set this themselves. Other shells don't need it.

Every script prints the subscription, region and action, then asks before it changes anything. To change a setting, export it before running a script (for example `LOCATION=centralus`). [config.sh](config.sh) lists every setting with its default.

## Phases

| Phase | Script | Creates | Approx. cost |
|---|---|---|---|
| 0 | [00-budget.sh](00-budget.sh) | Resource group, plus a $40/month budget on it with email alerts at 50%, 80% and 100% of actual spend and 100% of forecast | Free |
| 1 | [01-foundation.sh](01-foundation.sh) | Provider registrations, Log Analytics (0.15 GB/day cap), 3 NSGs, VNet and 3 subnets, Postgres private DNS zone | About $0.50/month (the DNS zone) |
| 2 | [02-secrets.sh](02-secrets.sh) | Key Vault (RBAC, with audit logs), the app's managed identity, generated database passwords, AI provider API key | About $0.10/month |
| 3 | [03-database.sh](03-database.sh), [templates/postgres.bicep](templates/postgres.bicep) | PostgreSQL 17 Flexible Server (B1ms, private access only), `career_journal` database, you as Entra admin | About $17.70/month |
| 4 | [04-admin.sh](04-admin.sh), [remote/jumpbox-setup.sh](remote/jumpbox-setup.sh) | Bastion (Developer, free), jumpbox VM with no public IP; schema, least-privilege `journal_app` role, `database-url` secret | About $1.50/month, plus $0.013/hour while the jumpbox runs |
| 5 | [05-registry.sh](05-registry.sh) | Container Registry (Basic, no admin user), pull access for the app's identity; image build, local smoke test, push | About $5/month |
| 6a | [06a-container-apps.sh](06a-container-apps.sh), [templates/containerapp.bicep](templates/containerapp.bicep) | Container Apps environment in `snet-app`, the API app (public HTTPS, always on), Key Vault references; app identity narrowed to its two secrets | About $26 to $36/month: the replica ($4–14) plus the environment's load balancer and public IP ($21.90) |
| 6b | [06b-aks.sh](06b-aks.sh), [templates/aks-app.yaml](templates/aks-app.yaml) | Alternative to 6a: `snet-aks` and its NSG, an AKS cluster (Free tier, one B2s node, Entra sign-in only), workload identity to Key Vault; the API as a Kubernetes Deployment behind a public load balancer (HTTP) | About $67/month: node VM ($36), OS disk ($5), load balancer ($18), two public IPs ($7) |
| 99 | [99-teardown.sh](99-teardown.sh) | Deletes the resource group and everything in it | — |

Costs are pay-as-you-go prices for Central US, taken from the Azure Retail Prices API in November 2026 (phase 6b: December 2026).

## Phase 0: before provisioning

```bash
./infra/legacy/00-budget.sh
```

This budget covers only this project's resource group. Your existing subscription-wide `Labbing-budget` ($50/month, alerts at 75%, 85% and 90%) still covers everything else, including any AI resources. With everything deployed, this project costs about $51–61/month. That's more than this $40 budget and `Labbing-budget` on its own, so tear down when you're not using it (see Tear down).

## Phase 1: network foundation

```bash
./infra/legacy/01-foundation.sh
```

### Verify phase 1

```bash
export MSYS_NO_PATHCONV=1   # Git Bash only; see Prerequisites

# The budget exists, with four alerts
az rest --method get \
  --url "https://management.azure.com/subscriptions/$(az account show --query id -o tsv)/resourceGroups/rg-journal-dev/providers/Microsoft.Consumption/budgets/budget-journal-dev?api-version=2024-08-01" \
  --query "{amount:properties.amount, alerts:properties.notifications.*.[thresholdType, threshold]}"

# Subnets, delegations and NSGs
az network vnet subnet list -g rg-journal-dev --vnet-name vnet-journal-dev \
  --query "[].{name:name, prefix:addressPrefix, delegation:delegations[0].serviceName}" -o table

# The Postgres private DNS zone is linked to the VNet
az network private-dns link vnet list -g rg-journal-dev -z journal-dev.private.postgres.database.azure.com \
  --query "[].{name:name, state:virtualNetworkLinkState}" -o table

# Database-tier rules: 5432 from app and admin subnets only, everything else in the VNet denied
az network nsg rule list -g rg-journal-dev --nsg-name nsg-journal-dev-db \
  --query "sort_by([], &priority)[].{priority:priority, name:name, access:access, from:sourceAddressPrefix, port:destinationPortRange}" -o table
```

**Expected results:**
- `snet-app` is delegated to `Microsoft.App/environments`, and `snet-db` to `Microsoft.DBforPostgreSQL/flexibleServers`.
- The DNS zone has one link, `link-vnet-journal-dev`, in state `Completed`.
- The database NSG allows 5432 only from `10.20.0.0/24` and `10.20.2.0/29`, and denies the rest of the VNet at priority 4000. (After phase 6b it also allows `10.20.4.0/24`, the AKS subnet, at priority 105.)
- None of the NSGs allow inbound internet traffic except the app tier, on ports 80 and 443.

## Phase 2: identity and secrets

```bash
./infra/legacy/02-secrets.sh
```

The script asks for your AI provider's API key at a hidden prompt: an OpenAI key (`sk-...`), or an Azure AI Foundry key from your resource's **Keys and Endpoint** page. The endpoint and model go in `OPENAI_BASE_URL` and `OPENAI_MODEL` in [config.sh](config.sh). Press Enter to skip; re-run the script to add the key later, or use `ROTATE_OPENAI_KEY=1 ./infra/legacy/02-secrets.sh` to replace it.

### Verify phase 2

```bash
export MSYS_NO_PATHCONV=1   # Git Bash only; see Prerequisites

KV=$(az keyvault list -g rg-journal-dev --query "[0].name" -o tsv)

# RBAC on, 7-day soft delete
az keyvault show -n "$KV" \
  --query "{rbac:properties.enableRbacAuthorization, softDeleteDays:properties.softDeleteRetentionInDays}"

# One role assignment on the vault as a whole: you (Officer). The app identity
# gets read access to individual secrets later (phase 6), not to the vault.
az role assignment list --scope "$(az keyvault show -n "$KV" --query id -o tsv)" \
  --query "[].{who:principalName, principalType:principalType, role:roleDefinitionName}" -o table

# Secret names (no values)
az keyvault secret list --vault-name "$KV" --query "[].name" -o tsv

# Each password is 32 characters. This prints only the length, never the value.
az keyvault secret show --vault-name "$KV" -n pg-admin-password --query "length(value)"
```

**Expected results:**
- `rbac` is `true` and `softDeleteDays` is `7`.
- There's one role assignment: a `User` row for you, shown as your guest name (`...#EXT#@...onmicrosoft.com`), with `Key Vault Secrets Officer`.
  - If you set this up before phase 6 existed, you'll also see a `ServicePrincipal` row with `Key Vault Secrets User`. That's the app identity's old vault-wide access, which phase 6a replaces with access to two secrets.
- You see three secret names (two if you skipped the AI key).
- Each password length prints as `32`.
- Your shell history doesn't contain any of the secret values.

## Phase 3: database tier

```bash
./infra/legacy/03-database.sh
```

**Billing starts in this phase: about $17.70/month until you tear it down.** The deployment takes 5–15 minutes. To watch it, open the portal and go to **rg-journal-dev → Deployments**.

How the script keeps the admin password private:
- The template's parameters file holds only a reference to the `pg-admin-password` secret. Azure Resource Manager fetches the value from Key Vault itself, so it never passes through your shell.
- The template marks that parameter `@secure()`, which keeps it out of deployment history.
- For the reference to work, the script turns on the vault's "enabled for template deployment" setting.

Private access is fixed when the server is created and can't be changed later.

### Verify phase 3

```bash
export MSYS_NO_PATHCONV=1   # Git Bash only; see Prerequisites

PG=$(az postgres flexible-server list -g rg-journal-dev --query "[0].name" -o tsv)
FQDN=$(az postgres flexible-server show -g rg-journal-dev -n "$PG" --query fullyQualifiedDomainName -o tsv)

# Ready, private access only, B1ms, 7-day backups, Entra auth on
az postgres flexible-server show -g rg-journal-dev -n "$PG" \
  --query "{state:state, version:version, sku:sku.name, publicNetworkAccess:network.publicNetworkAccess, backupDays:backup.backupRetentionDays, entraAuth:authConfig.activeDirectoryAuth, passwordAuth:authConfig.passwordAuth}"

# The server's only address is a private IP in snet-db, registered in the private DNS zone
az network private-dns record-set a list -g rg-journal-dev -z journal-dev.private.postgres.database.azure.com \
  --query "[].{name:name, ip:aRecords[0].ipv4Address}" -o table

# TLS is required for every connection
az postgres flexible-server parameter show -g rg-journal-dev -s "$PG" -n require_secure_transport --query value -o tsv

# The app database exists, and you are the Entra admin
az postgres flexible-server db list -g rg-journal-dev -s "$PG" --query "[].name" -o tsv
az postgres flexible-server microsoft-entra-admin list -g rg-journal-dev -s "$PG" --query "[].principalName" -o tsv

# Requirement #2, from your laptop (outside the VNet): no public address, no connection
nslookup "$FQDN"
timeout 5 bash -c "</dev/tcp/$FQDN/5432" 2>/dev/null && echo "REACHABLE from the internet (bad)" || echo "Not reachable from the internet (expected)"
```

**Expected results:**
- The server shows `state` `Ready`, `version` `17`, `sku` `Standard_B1ms`, `publicNetworkAccess` `Disabled`, and `backupDays` `7`. Both `entraAuth` and `passwordAuth` are `Enabled`.
- There's one A record pointing at `10.20.1.x`, which is inside `snet-db`.
- `require_secure_transport` is `on`.
- The database list includes `career_journal`. The others (`postgres`, `azure_maintenance`, `azure_sys`) are created by Azure.
- The Entra admin is your `...#EXT#@...onmicrosoft.com` name.
- `nslookup` returns only an alias ending in `.private.postgres.database.azure.com`, with no public IP address, and the connection test prints "Not reachable from the internet (expected)".

If the deployment fails only on the Entra admin step, re-run it with `PG_ENTRA_ADMIN=0 ./infra/legacy/03-database.sh`. Phase 4 doesn't depend on it: it signs in with the password admin, read from Key Vault.

### If PostgreSQL isn't available in your region

The error `SkuNotAvailable: Specified SKU is not supported in this region` means Azure won't allocate that size to *your subscription* in that region right now. This can happen even when `az postgres flexible-server list-skus` lists the size and your quota is fine.

After a failed attempt, Azure deletes the partly created server; the portal shows it as **Dropping**. The name stays reserved until that finishes, which can take several minutes. Trying again before then fails with `ServerNameAlreadyExists`, so the script waits for the name to be released before each new attempt.

1. **Try other zones.** The script already tries zones 1, 2 and 3 (the `PG_ZONES` setting). Capacity sometimes differs by zone.
2. **Request access (free).** In the portal, go to **Help + support → Create a support request → Service and subscription limits (quotas)**. Choose **Azure Database for PostgreSQL Flexible Server**, then ask for region access to Burstable in your region. Then re-run phase 3.
3. **Move to another region.** The server must be in the same region as the VNet, so phases 0–2 have to be rebuilt there. They're free and take a few minutes.

   First check that the new region will accept the server, using a throwaway one. It costs a few cents. If the create fails with `SkuNotAvailable`, delete the test group and try another region.

   ```bash
   az group create -n rg-pgtest -l centralus -o none
   az postgres flexible-server create -g rg-pgtest -n psql-pgtest-<suffix> -l centralus \
     --tier Burstable --sku-name Standard_B1ms --storage-size 32 --version 17 \
     --public-access None --yes -o none
   az group delete -n rg-pgtest --yes --no-wait
   ```

   Then rebuild:

   ```bash
   ./infra/legacy/99-teardown.sh                    # deletes rg-journal-dev
   az group wait --deleted --resource-group rg-journal-dev
   # Change the LOCATION="${LOCATION:-...}" default in infra/legacy/config.sh to the new region,
   # so every later run uses it.
   ./infra/legacy/00-budget.sh
   ./infra/legacy/01-foundation.sh
   ./infra/legacy/02-secrets.sh                     # recovers the soft-deleted vault with its secrets
   ./infra/legacy/03-database.sh
   ```

   Azure can keep deleting the old resources in the background for several minutes after `az group wait` returns. The old and new resources share the same IDs, so this cleanup can remove new ones; once it removed the new DNS zone link. After rebuilding, run "Verify phase 1" again, and re-run `./infra/legacy/01-foundation.sh` if anything is missing. It only creates what's missing.

   Run phase 2 within 7 days of the teardown. After that, Azure purges the soft-deleted vault and its secrets.

   The recovered Key Vault stays in its original region. That's fine: the app reaches it over Azure's network using its managed identity, not through the VNet.

## Phase 4: administration and database setup

```bash
./infra/legacy/04-admin.sh
```

This takes about 10 minutes. It creates:

- **Azure Bastion, Developer SKU.** It's free, has no public IP, and opens SSH sessions in the Azure portal, so you sign in with your Entra account first. It allows one session at a time.
- **A jumpbox VM in `snet-admin`** with no public IP and no SSH port open to the internet.
  - It accepts only an SSH key. The script puts the private key straight into Key Vault as `jumpbox-ssh-key` and deletes the local copy.
  - It can't use Entra sign-in, because Microsoft doesn't support that for guest accounts like yours.
- **Read access for the VM's managed identity** to the two database password secrets, and nothing else. This lets it sign in to PostgreSQL without anyone typing or copying a password.

It then sets up the database on the jumpbox through `az vm run-command`. That runs through Azure's control plane, so it needs your Entra sign-in and Azure RBAC, is recorded in the activity log, and needs no inbound port. On the jumpbox, [remote/jumpbox-setup.sh](remote/jumpbox-setup.sh):

1. Installs psql 17 and two helpers:
   - `kv-secret` reads a secret using the VM's identity.
   - `journal-psql` opens psql as the server admin, over TLS with certificate and hostname checks.
2. Applies [database_setup.sql](../database_setup.sql), the same schema the devcontainer uses.
3. Creates the `journal_app` role. It can connect and read, insert, update and delete rows in `entries`, and nothing else. Only a SCRAM hash of its password is sent to the server, so the password can't end up in server logs or query statistics.
4. Signs in as `journal_app` and prints what it can and can't do.

Finally, it stores `database-url` in Key Vault for the app tier in phase 6 (6a or 6b), and deallocates the jumpbox. A deallocated VM costs only its disk. Set `JUMPBOX_KEEP_RUNNING=1` to leave it running. Either way, it shuts itself down daily at 06:00 UTC.

### Verify phase 4

The script's output should end with a block like this:

```text
connected as:            journal_app
TLS:                     TLSv1.3
select/insert/update/delete on entries: true
can create tables:       false
can create roles or DBs: false
is a server admin:       false
```

Then:

```bash
export MSYS_NO_PATHCONV=1   # Git Bash only; see Prerequisites
KV=$(az keyvault list -g rg-journal-dev --query "[0].name" -o tsv)
VM=vm-journal-dev-admin

# Private IP only, no NSG on the NIC (the snet-admin NSG applies), SSH key login only
az vm list-ip-addresses -g rg-journal-dev -n $VM \
  --query "[0].virtualMachine.network.{private:privateIpAddresses[0], public:publicIpAddresses}"
az network nic list -g rg-journal-dev --query "[].{nic:name, nsg:networkSecurityGroup.id}" -o table
az vm show -g rg-journal-dev -n $VM --query osProfile.linuxConfiguration.disablePasswordAuthentication

# Bastion is the free Developer SKU
az rest --method get \
  --url "https://management.azure.com$(az group show -n rg-journal-dev --query id -o tsv)/providers/Microsoft.Network/bastionHosts/bas-journal-dev?api-version=2024-05-01" \
  --query "{sku:sku.name, state:properties.provisioningState}"

# The only inbound rules open to the internet are the app tier's 80 and 443
az network nsg list -g rg-journal-dev \
  --query "[].{nsg:name, openToInternet:securityRules[?direction=='Inbound' && access=='Allow' && (sourceAddressPrefix=='Internet' || sourceAddressPrefix=='*')].destinationPortRanges[]}"

# The jumpbox's identity can read exactly two secrets
az role assignment list --all --assignee "$(az vm show -g rg-journal-dev -n $VM --query identity.principalId -o tsv)" \
  --query "[].{role:roleDefinitionName, scope:scope}" -o table

# Secret names, and database-url with its password masked
az keyvault secret list --vault-name "$KV" --query "[].name" -o tsv
az keyvault secret show --vault-name "$KV" -n database-url --query value -o tsv | sed -E 's#://([^:]+):[^@]+@#://\1:****@#'

# Deallocated
az vm get-instance-view -g rg-journal-dev -n $VM --query "instanceView.statuses[?starts_with(code, 'PowerState/')].displayStatus | [0]"
```

**Expected results:**
- `public` is empty (`[]`), and the private IP is in `10.20.2.0/29`. The jumpbox NIC's `nsg` is empty. `disablePasswordAuthentication` is `true`.
- Bastion shows `sku` `Developer` and `state` `Succeeded`.
- Only `nsg-journal-dev-app` lists ports (`80`, `443`). The `db` and `admin` NSGs list none.
- The jumpbox has two `Key Vault Secrets User` rows, with scopes ending in `/secrets/pg-admin-password` and `/secrets/pg-app-password`.
- The secrets now include `database-url` and `jumpbox-ssh-key`.
- The masked URL is `postgresql://journal_app:****@psql-journal-dev-d5775.postgres.database.azure.com:5432/career_journal?sslmode=verify-full&sslrootcert=/etc/ssl/certs/ca-certificates.crt`.
- The VM shows `VM deallocated`.

### Connect through Bastion

Use this for interactive database work, and to try the admin path for requirement 3 yourself:

1. Start the jumpbox: `az vm start -g rg-journal-dev -n vm-journal-dev-admin`.
2. In the portal, open **vm-journal-dev-admin → Connect → Connect via Bastion**.
3. For **Authentication Type**, choose **SSH Private Key from Azure Key Vault**. Enter username `journalops`, select vault `kv-journal-dev-d5775` and secret `jumpbox-ssh-key`, then select **Connect**.
4. In the session, run `journal-psql -c '\dt'` and `journal-psql -c '\du journal_app'`, or plain `journal-psql` for an interactive prompt.
5. Close the tab, then deallocate the VM: `az vm deallocate -g rg-journal-dev -n vm-journal-dev-admin`.

If the connection times out, look at the NIC's **Effective security rules**. Bastion Developer reaches the VM over Azure's platform network, which the `snet-admin` NSG's `Allow-AzureLoadBalancer` rule permits.

## Phase 5: container registry and image

Needs Docker running locally (Docker Desktop on Windows).

```bash
BUILD_ONLY=1 ./infra/legacy/05-registry.sh   # optional: build and smoke-test locally; changes nothing in Azure
./infra/legacy/05-registry.sh
```

The script creates:

- **A container registry**, `acrjournaldevd5775`. It's the Basic tier, about $5/month. Its admin user is off, so the registry has no password.
  - You push with your Entra sign-in: `az acr login` exchanges it for a short-lived token.
  - The app's managed identity gets `AcrPull` on this registry only. Phase 6a uses it to pull the image.

It then builds the image from the repo's [Dockerfile](../Dockerfile) for `linux/amd64` and smoke-tests it locally before pushing. The test runs the image against a throwaway PostgreSQL 17 container. It checks that the API starts as the non-root `app` user, creates an entry, lists it back, and that there's no `.env` in the image. The test containers are removed afterwards. Set `SKIP_SMOKE_TEST=1` to skip it.

Images are tagged with the git commit they were built from:

- **Clean build:** the tag is the commit, for example `eb01feecaa6a`. Re-running with the same commit skips the build.
- **Uncommitted changes:** if anything that goes into the image has uncommitted changes, the tag becomes `<commit>-dirty-<UTC time>`. That covers `api/`, `pyproject.toml`, `uv.lock`, `Dockerfile` and `.dockerignore`. Commit first if you want a tag that maps to an exact commit.

If a starter stub is still active in `api/` (an uncommented `501 Not implemented` or `NotImplementedError`), the script notes which files have one. Those endpoints would fail in Azure too. The leftover `TODO` instruction comments don't count; they stay in place after an exercise is done.

### Verify phase 5

```bash
export MSYS_NO_PATHCONV=1   # Git Bash only; see Prerequisites
ACR=$(az acr list -g rg-journal-dev --query "[0].name" -o tsv)

# Basic, admin user off, anonymous pull off
az acr show -n "$ACR" --query "{sku:sku.name, adminUser:adminUserEnabled, anonymousPull:anonymousPullEnabled, loginServer:loginServer}"

# Pushed tags, newest first
az acr repository show-tags -n "$ACR" --repository journal-api --orderby time_desc --detail \
  --query "[].{tag:name, created:createdTime}" -o table

# One role assignment on the registry: AcrPull for the app identity
az role assignment list --scope "$(az acr show -n "$ACR" --query id -o tsv)" \
  --query "[].{who:principalName, type:principalType, role:roleDefinitionName}" -o table

# Without a sign-in, the registry refuses to even list tags
curl -sI "https://$ACR.azurecr.io/v2/journal-api/tags/list" | head -n 1

# The image records its commit and runs as a non-root user
TAG=$(az acr repository show-tags -n "$ACR" --repository journal-api --orderby time_desc --top 1 -o tsv)
docker image inspect "$ACR.azurecr.io/journal-api:$TAG" \
  --format 'user={{.Config.User}} revision={{index .Config.Labels "org.opencontainers.image.revision"}}'
```

**Expected results:**
- `sku` is `Basic`, and `adminUser` and `anonymousPull` are both `false`.
- The newest tag is the one the script printed.
- There's one `ServicePrincipal` row with `AcrPull`. Its "who" GUID matches `az identity show -g rg-journal-dev -n id-journal-dev-app --query clientId -o tsv`.
- `curl` prints `HTTP/1.1 401 Unauthorized`.
- The image shows `user=app`, and its revision matches `git rev-parse --short=12 HEAD`.

## Phase 6a: the app tier on Container Apps

```bash
WHAT_IF=1 ./infra/legacy/06a-container-apps.sh   # optional: preview; changes nothing
./infra/legacy/06a-container-apps.sh
```

This takes 5–10 minutes the first time, mostly creating the environment. It creates:

- **A Container Apps environment**, `cae-journal-dev`, in `snet-app`. It uses workload profiles with the Consumption profile only, so you pay per use with no plan fee. App and system logs go to `log-journal-dev`.
- **The API app**, `ca-journal-api`:
  - It runs the newest image in the registry. Set `IMAGE_TAG=<tag>` to choose a different one.
  - It has one always-on replica of 0.25 vCPU / 0.5 GiB, and scales up to 3 under load.
  - `DATABASE_URL` and `OPENAI_API_KEY` are Key Vault references. Container Apps reads them with the app's managed identity and re-reads them every 30 minutes, so rotating a secret needs no redeploy.
  - `OPENAI_BASE_URL` and `OPENAI_MODEL` are plain settings from [config.sh](config.sh).

It also narrows the app identity's vault access to exactly `database-url` and `openai-api-key`. Earlier versions of phase 2 gave it read access to the whole vault, which includes the admin password and SSH key. The script removes that once the app is running.

Finally, it checks the app from the internet: `/docs` over HTTPS, the certificate, the HTTP redirect, and `GET /entries`.

To deploy a new image later, run phase 5, then this script again. Each new image becomes a new revision, and the old one is replaced once the new one passes its startup probe.

### Verify phase 6a: all five requirements

```bash
export MSYS_NO_PATHCONV=1   # Git Bash only; see Prerequisites
APP=ca-journal-api
URL="https://$(az containerapp show -g rg-journal-dev -n $APP --query properties.configuration.ingress.fqdn -o tsv)"
echo "$URL"
```

**1. Public HTTPS with a trusted certificate**

```bash
curl -sI "$URL/docs" | head -n 1                                    # HTTP/1.1 200 OK (curl checks the certificate)
curl -sI "${URL/https:/http:}/docs" | grep -i -E "^HTTP|^location"  # a redirect to https://
openssl s_client -connect "${URL#https://}:443" -servername "${URL#https://}" </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -enddate
```

**2. PostgreSQL accepts the app tier, not the internet**

```bash
curl -s "$URL/entries" | head -c 300; echo                          # 200 with JSON: the app reaches the database
az containerapp show -g rg-journal-dev -n $APP --query "properties.outboundIpAddresses" -o tsv
PGHOST=$(az postgres flexible-server list -g rg-journal-dev --query "[0].fullyQualifiedDomainName" -o tsv)
timeout 5 bash -c "</dev/tcp/$PGHOST/5432" 2>/dev/null && echo "REACHABLE (bad)" || echo "Not reachable from the internet (expected)"
```

**3. Credentials stay out of source control, config and logs**

```bash
# The app's secrets are Key Vault references; no value in its configuration
az containerapp show -g rg-journal-dev -n $APP \
  --query "{secrets:properties.configuration.secrets[].{name:name, keyVaultUrl:keyVaultUrl}, registries:properties.configuration.registries[].{server:server, identity:identity}}"
az containerapp show -g rg-journal-dev -n $APP --query "properties.template.containers[0].env" -o table

# The app identity: AcrPull on the registry, and read access to exactly two secrets
az role assignment list --all --assignee "$(az identity show -g rg-journal-dev -n id-journal-dev-app --query principalId -o tsv)" \
  --query "[].{role:roleDefinitionName, scope:scope}" -o table

# Nothing secret in the repo: the gitleaks hook, run over every tracked file
uvx pre-commit run gitleaks --all-files      # in the devcontainer: uv run pre-commit run gitleaks --all-files
```

**4. Keeps running after you sign out; data survives restarts**

```bash
az containerapp show -g rg-journal-dev -n $APP --query "properties.template.scale.{min:minReplicas, max:maxReplicas}"

# Write an entry, restart the app, read it back
curl -s -X POST "$URL/entries" -H 'Content-Type: application/json' \
  -d '{"work": "Deployed to Azure", "struggle": "Regional capacity", "intention": "Verify persistence"}'; echo
az containerapp revision restart -g rg-journal-dev -n $APP \
  --revision "$(az containerapp show -g rg-journal-dev -n $APP --query properties.latestRevisionName -o tsv)"
sleep 60
curl -s "$URL/entries" | grep -o '"Deployed to Azure"' && echo "entry survived the restart"
```

Close your terminal, sign out of Azure (`az logout`), and open `$URL/docs` in a browser from your phone. It still answers.

**5. CRUD and live AI analysis**

Open `$URL/docs` and work through each endpoint with **Try it out**: create, list, get by ID, update, delete, and `POST /entries/{entry_id}/analyze`. Each should behave as it does locally. The analyze call reaches your AI provider for real, so it uses a small amount of your API credit.

To ship code changes, run `./infra/legacy/05-registry.sh` followed by `./infra/legacy/06a-container-apps.sh`.

To see the app's logs:

```bash
az containerapp logs show -g rg-journal-dev -n $APP --tail 50 --format text
```

**Expected results:**
1. `/docs` returns `200 OK` over HTTPS. Plain HTTP returns a redirect (`301`) with a `location: https://...` header. The certificate's subject is `*.<environment>.centralus.azurecontainerapps.io`, issued by a Microsoft public CA, and it hasn't expired.
2. `/entries` returns JSON. The database connection test from your machine prints "Not reachable from the internet (expected)".
3. Each secret has a `keyVaultUrl` and no value. `DATABASE_URL` and `OPENAI_API_KEY` show a `secretRef`, not a value. The identity has three rows: `AcrPull` on the registry, and `Key Vault Secrets User` on `.../secrets/database-url` and on `.../secrets/openai-api-key`. Nothing at the vault level. gitleaks prints `Passed`.
4. `min` is `1`. The entry is still there after the restart.
5. Every endpoint matches its local behaviour, and analyze returns a real analysis.

## Phase 6b: the app tier on AKS

Option B for phase 6: the same image on Kubernetes instead of Container Apps. It needs phases 0–5 (the database, `database-url` secret and image), but not phase 6a.

Install `kubectl` and `kubelogin` first. `az aks install-cli` installs both; on macOS you can use `brew install kubectl Azure/kubelogin/kubelogin` instead.

```bash
RENDER_ONLY=1 ./infra/legacy/06b-aks.sh   # optional: print the Kubernetes manifest it would apply; changes nothing
./infra/legacy/06b-aks.sh
```

**Cost: about $67/month while the cluster exists**, on top of phases 3 and 5. That's more than the $40 project budget on its own. The node VM, its disk, the load balancer and the public IPs live in `rg-journal-dev-aks-nodes`, which Azure creates and manages for the cluster. That group is outside the budget's scope, so the budget alerts don't see this spending. Stop the cluster when you aren't using it (see below), and tear down when you're done.

This takes 10–15 minutes the first time, mostly creating the cluster.

**What the script creates in Azure:**

- **`snet-aks` (`10.20.4.0/24`) with its own NSG, `nsg-journal-dev-aks`.** The NSG lets in HTTP on port 80 from the internet and nothing else. `snet-app` can't host AKS, because phase 1 delegates it to Container Apps.
- **A rule on the database NSG:** `Allow-Postgres-From-AKS`, port 5432 from `snet-aks`, at priority 105.
- **The AKS cluster, `aks-journal-dev`:**
  - **Free tier and one `Standard_B2s` node** with a 32 GB OS disk. B2s is the smallest size AKS accepts for its system node.
  - **Azure CNI Overlay networking.** Pods get addresses from a private range (`10.244.0.0/16`) that isn't part of the VNet. When a pod connects to PostgreSQL, the traffic leaves with its node's address in `snet-aks`, which is why the one database NSG rule covers every pod.
  - **No SSH to the node, and Entra sign-in only.** Local admin accounts are off and Azure RBAC controls Kubernetes access. You get **Azure Kubernetes Service RBAC Cluster Admin** on this cluster. kubectl signs in with your Azure CLI token through `kubelogin`.
  - **Workload identity and the Key Vault CSI driver** add-on.
- **`AcrPull` on the registry for the cluster's kubelet identity.** The node pulls images with it, so there's no registry password.
- **Workload identity for the app's managed identity, `id-journal-dev-app`:**
  - A federated credential trusts tokens the cluster issues to the `journal-api` ServiceAccount in the `journal` namespace. Pods using that ServiceAccount sign in to Entra ID as `id-journal-dev-app`, with no password or key.
  - The identity can read exactly two secrets, `database-url` and `openai-api-key`, the same as in phase 6a.

**Then it applies [templates/aks-app.yaml](templates/aks-app.yaml)** with your values filled in:

| Object | What it does |
|---|---|
| Namespace `journal` | Keeps the app's objects together |
| ServiceAccount `journal-api` | The pods' identity; its annotation names the managed identity to sign in as |
| SecretProviderClass `journal-api-kv` | Tells the CSI driver to fetch `database-url` and `openai-api-key` from Key Vault and copy them into a Kubernetes Secret, `journal-api-secrets`, as `DATABASE_URL` and `OPENAI_API_KEY` |
| Deployment `journal-api` | Two replicas of the phase 5 image, with the same startup, readiness and liveness probes as phase 6a |
| Service `journal-api` | `type: LoadBalancer`: a public IP on port 80, forwarding to 8000, with the DNS name `journal-dev-d5775.centralus.cloudapp.azure.com` |

Finally, the script checks `/docs` and `GET /entries` from the internet.

**Afterwards, kubectl points at the AKS cluster.** The script prints the command to switch back to minikube: `kubectl config use-context minikube`.

**How this differs from phase 6a:**

- **HTTP, not HTTPS.** Container Apps gave you a trusted certificate automatically. AKS's load balancer forwards plain TCP. For HTTPS you'd add an ingress controller, such as the application routing add-on, plus a certificate, for example from Let's Encrypt through cert-manager. Requirement 1 is only partly met until then.
- **Secrets are copied into the cluster.** The CSI driver stores the two values in the `journal-api-secrets` Kubernetes Secret, because the app reads them from environment variables. AKS encrypts Secrets at rest. Anyone with cluster admin can read them, but that's only you, signed in through Entra ID.
- **Logs stay in the cluster.** Container Insights isn't enabled, because it would quickly hit the Log Analytics workspace's 0.15 GB/day cap. Read the logs with `kubectl logs` instead.

To deploy a new image, run `./infra/legacy/05-registry.sh`, then this script again. The Deployment rolls out the new image one pod at a time.

### Stop and start the cluster

```bash
az aks stop  -g rg-journal-dev -n aks-journal-dev   # node VM stops billing; the API goes offline
az aks start -g rg-journal-dev -n aks-journal-dev   # a few minutes; the pods come back on their own
```

While stopped, the node's disk, the load balancer and the public IPs still bill, about $31/month. Only `99-teardown.sh` stops all of it. Re-running `./infra/legacy/06b-aks.sh` also starts a stopped cluster.

### Verify phase 6b

```bash
export MSYS_NO_PATHCONV=1   # Git Bash only; see Prerequisites
kubectl config use-context aks-journal-dev
URL="http://$(kubectl get service journal-api -n journal -o jsonpath='{.metadata.annotations.service\.beta\.kubernetes\.io/azure-dns-label-name}').centralus.cloudapp.azure.com"
echo "$URL"
```

**The cluster and its node**

```bash
az aks show -g rg-journal-dev -n aks-journal-dev \
  --query "{state:powerState.code, tier:sku.tier, network:networkProfile.networkPluginMode, localAccounts:disableLocalAccounts, azureRbac:aadProfile.enableAzureRbac, workloadIdentity:securityProfile.workloadIdentity.enabled, kvAddon:addonProfiles.azureKeyvaultSecretsProvider.enabled}"
kubectl get nodes -o wide
kubectl get pods -n journal -o wide
```

**Public access, and PostgreSQL from the pods only**

```bash
curl -sI "$URL/docs" | head -n 1
curl -s "$URL/entries" | head -c 300; echo
az network nsg rule list -g rg-journal-dev --nsg-name nsg-journal-dev-db \
  --query "sort_by([], &priority)[].{priority:priority, name:name, from:sourceAddressPrefix, port:destinationPortRange}" -o table
PGHOST=$(az postgres flexible-server list -g rg-journal-dev --query "[0].fullyQualifiedDomainName" -o tsv)
timeout 5 bash -c "</dev/tcp/$PGHOST/5432" 2>/dev/null && echo "REACHABLE (bad)" || echo "Not reachable from the internet (expected)"
```

**Credentials**

```bash
# The federated credential, and the app identity's roles
az identity federated-credential list -g rg-journal-dev --identity-name id-journal-dev-app --query "[].{name:name, subject:subject}" -o table
az role assignment list --all --assignee "$(az identity show -g rg-journal-dev -n id-journal-dev-app --query principalId -o tsv)" \
  --query "[].{role:roleDefinitionName, scope:scope}" -o table

# The manifest names secrets but holds no values; the Secret's keys (not values)
kubectl get secretproviderclass journal-api-kv -n journal -o jsonpath='{.spec.parameters.objects}'; echo
kubectl get secret journal-api-secrets -n journal -o jsonpath='{.data}' | grep -o '"[A-Z_]*"'

# No local admin account: this is refused
az aks get-credentials -g rg-journal-dev -n aks-journal-dev --admin --file - 2>&1 | tail -n 1
```

**Data survives a restart**

```bash
curl -s -X POST "$URL/entries" -H 'Content-Type: application/json' \
  -d '{"work": "Deployed to AKS", "struggle": "Workload identity", "intention": "Verify persistence"}'; echo
kubectl rollout restart deployment/journal-api -n journal
kubectl rollout status deployment/journal-api -n journal
curl -s "$URL/entries" | grep -o '"Deployed to AKS"' && echo "entry survived the restart"
```

Then open `$URL/docs` and work through each endpoint with **Try it out**, as in phase 6a.

To see the app's logs: `kubectl logs deployment/journal-api -n journal --tail 50`.

**Expected results:**
- **Cluster settings:** `state` is `Running`, `tier` is `Free`, and `network` is `overlay`. `localAccounts`, `azureRbac`, `workloadIdentity` and `kvAddon` are all `true`.
- **Node and pods:** there's one node, with an internal IP in `10.20.4.0/24`. The two `journal-api` pods are `Running` with `1/1` ready, and their IPs are in `10.244.0.0/16`.
- **Public access:** `/docs` returns `HTTP/1.1 200 OK`, and `/entries` returns JSON.
- **Database NSG:** `Allow-Postgres-From-AKS` (`10.20.4.0/24`) is at priority 105. The connection test from your machine prints "Not reachable from the internet (expected)".
- **Federated credential:** one row, `aks-journal-journal-api`, with subject `system:serviceaccount:journal:journal-api`.
- **App identity roles:** `AcrPull` on the registry, and `Key Vault Secrets User` on `.../secrets/database-url` and `.../secrets/openai-api-key`.
- **Secrets:** the SecretProviderClass lists only secret names. The Secret's keys are `DATABASE_URL` and `OPENAI_API_KEY`.
- **No local admin:** the `--admin` request fails because local accounts are disabled.
- **Restart:** the entry is still there after the rollout.

## Credentials

- Nothing in `infra/legacy/` contains a secret. Passwords and keys are generated into Key Vault (phases 2 and 4) and are never passed as command-line arguments, which would end up in shell history.
- The container registry has no admin user or password. You push with your Entra sign-in, and the app pulls with its managed identity.
- The jumpbox's SSH private key exists only in Key Vault. The jumpbox reads database passwords with its own managed identity, so nobody types or copies them.
- `.env` is git-ignored and excluded from the Docker image by `.dockerignore`.
- The gitleaks hook in [.pre-commit-config.yaml](../.pre-commit-config.yaml) blocks commits that contain credentials. To install it, run `uv run pre-commit install` in the devcontainer, or `uvx pre-commit install` on Windows.
- [.gitleaksignore](../.gitleaksignore) lists the two reviewed upstream findings in old commits.

## Tear down

```bash
./infra/legacy/99-teardown.sh
```

This deletes the resource group and everything in it, **including all journal data**. You must type the group name to confirm. Spending stops once the deletion finishes. If you ran phase 6b, deleting the cluster also deletes `rg-journal-dev-aks-nodes`, and the script prints the kubectl commands to remove the cluster's leftover context.

### Before tearing down

1. **Commit everything**, so the repo matches what's deployed.
2. **Export your journal entries if you want to keep them.** Deleted servers can only be restored for a few days, so after a month the data is gone. Save the export outside the repo; it's your personal writing, not code:
   ```bash
   URL="https://$(az containerapp show -g rg-journal-dev -n ca-journal-api --query properties.configuration.ingress.fqdn -o tsv)"
   curl -s "$URL/entries" > ~/journal-entries-backup.json
   ```
   On AKS (phase 6b), use `URL="http://journal-dev-d5775.centralus.cloudapp.azure.com"` instead.
3. **Have your AI provider key available for later**: the OpenAI key in your OpenAI dashboard, which stays valid unless you revoke it. Key Vault keeps deleted secrets for only 7 days. After that, phase 2 creates a fresh vault and asks for the key again.

### Redeploy later

Everything is rebuilt from the repo with the same scripts, in order. Plan about an hour, mostly waiting.

```bash
./infra/legacy/00-budget.sh
./infra/legacy/01-foundation.sh   # then "Verify phase 1"; re-run if the DNS link is missing
./infra/legacy/02-secrets.sh      # paste the AI provider key at the prompt
./infra/legacy/03-database.sh
./infra/legacy/04-admin.sh
./infra/legacy/05-registry.sh     # needs Docker running
./infra/legacy/06a-container-apps.sh  # Container Apps, or:
./infra/legacy/06b-aks.sh             # AKS
```

Run each phase's Verify section before moving on.

- **Within 7 days of the teardown**, phase 2 recovers the old vault, with its passwords and AI key.
- **After that**, it creates a new vault and generates new passwords. Nothing else depends on the old ones.

What's different after a redeploy:

- **The app's URL changes.** The new environment gets a new random part in `*.azurecontainerapps.io`. The AKS name, `journal-dev-d5775.centralus.cloudapp.azure.com`, stays the same, because it's built from the same suffix as the other names.
- **The database starts empty.** To bring back exported entries:
  ```bash
  URL="https://$(az containerapp show -g rg-journal-dev -n ca-journal-api --query properties.configuration.ingress.fqdn -o tsv)"
  python -c "import json,sys; [print(json.dumps({k: e[k] for k in ('work','struggle','intention')})) for e in json.load(sys.stdin)['entries']]" \
    < ~/journal-entries-backup.json \
    | while read -r body; do curl -s -X POST "$URL/entries" -H 'Content-Type: application/json' -d "$body" >/dev/null; done
  ```
  Re-created entries get new IDs and today's timestamps; the API sets those itself.
- **Capacity can change.** If phase 3 or 4 hits `SkuNotAvailable` or a quota error again, see "If PostgreSQL isn't available in your region" and the phase 4 notes. You may need to change `LOCATION` or `JUMPBOX_SIZE` in [config.sh](config.sh).
- **Run 01 right after the teardown finishes?** Background cleanup of the old resources can remove new ones with the same IDs. Wait a few minutes after `az group wait --deleted`, or re-run phase 1 if its Verify fails. After a month, this doesn't apply.

Some things outside the resource group stay and cost nothing: the resource provider registrations, your subscription-wide `Labbing-budget`, and the `NetworkWatcherRG` group Azure creates for VNets. The `ME_cae-journal-dev_...` group belongs to the Container Apps environment, and Azure deletes it along with the environment.
