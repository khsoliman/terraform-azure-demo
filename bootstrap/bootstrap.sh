#!/usr/bin/env bash
# One-time Azure bootstrap for terraform-azure-demo.
# Creates what Terraform needs before it can run, and what GitHub Actions needs to log in:
#   1. Resource group + Storage Account + blob container for Terraform state
#      (Entra ID auth only: shared keys disabled, public blob access disabled, versioning on)
#   2. Entra ID app registration + service principal for GitHub Actions
#   3. Federated credentials (OIDC) for this repo: main branch, pull requests, "production" environment
#   4. Role assignments: Contributor on the subscription, Storage Blob Data Contributor on the state account
#      (the signed-in user also gets Storage Blob Data Contributor, for local terraform runs)
#
# Run in Azure Cloud Shell (Bash) or anywhere `az login` works. Safe to re-run: existing objects are reused.
# Usage:
#   ./bootstrap.sh                       # uses the current `az account show` subscription
#   SUBSCRIPTION_ID=<id> ./bootstrap.sh
set -euo pipefail

# ---------- Settings (override with environment variables) ----------
GITHUB_REPO="${GITHUB_REPO:-khsoliman/terraform-azure-demo}"
GITHUB_ENVIRONMENT="${GITHUB_ENVIRONMENT:-production}"
LOCATION="${LOCATION:-eastus}"
STATE_RG="${STATE_RG:-rg-tfstate-demo}"
STATE_CONTAINER="${STATE_CONTAINER:-tfstate}"
STATE_KEY="${STATE_KEY:-azure-demo.tfstate}"
APP_NAME="${APP_NAME:-gh-terraform-azure-demo}"

if [[ -n "${SUBSCRIPTION_ID:-}" ]]; then
  az account set --subscription "$SUBSCRIPTION_ID"
fi
SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
TENANT_ID="$(az account show --query tenantId -o tsv)"
SUB_NAME="$(az account show --query name -o tsv)"

# Storage account names are global, 3-24 lowercase letters/digits. Derive a stable suffix from the subscription.
STATE_SA="${STATE_SA:-sttfdemo$(echo -n "$SUBSCRIPTION_ID" | sha256sum | cut -c1-10)}"

echo "Subscription : $SUB_NAME ($SUBSCRIPTION_ID)"
echo "Tenant       : $TENANT_ID"
echo "State        : $STATE_RG / $STATE_SA / $STATE_CONTAINER ($LOCATION)"
echo "App          : $APP_NAME  ->  repo $GITHUB_REPO, environment $GITHUB_ENVIRONMENT"
read -r -p "Continue? [y/N] " answer
[[ "$answer" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 1; }

# ---------- 1. State storage ----------
echo ">> Resource group"
az group create --name "$STATE_RG" --location "$LOCATION" \
  --tags purpose=terraform-state project=terraform-azure-demo -o none

echo ">> Storage account"
if ! az storage account show --name "$STATE_SA" --resource-group "$STATE_RG" -o none 2>/dev/null; then
  az storage account create \
    --name "$STATE_SA" \
    --resource-group "$STATE_RG" \
    --location "$LOCATION" \
    --sku Standard_LRS \
    --kind StorageV2 \
    --min-tls-version TLS1_2 \
    --allow-blob-public-access false \
    --allow-shared-key-access false \
    -o none
fi
SA_ID="$(az storage account show --name "$STATE_SA" --resource-group "$STATE_RG" --query id -o tsv)"

echo ">> Blob versioning (recover an older state file if one gets corrupted)"
az storage account blob-service-properties update \
  --account-name "$STATE_SA" --resource-group "$STATE_RG" \
  --enable-versioning true -o none

echo ">> Container (management plane, so no data-plane role is needed yet)"
az storage container-rm create \
  --storage-account "$STATE_SA" --resource-group "$STATE_RG" \
  --name "$STATE_CONTAINER" -o none 2>/dev/null || true

# ---------- 2. App registration + service principal ----------
echo ">> App registration"
APP_ID="$(az ad app list --display-name "$APP_NAME" --query '[0].appId' -o tsv)"
if [[ -z "$APP_ID" ]]; then
  APP_ID="$(az ad app create --display-name "$APP_NAME" --query appId -o tsv)"
fi
if ! az ad sp show --id "$APP_ID" -o none 2>/dev/null; then
  az ad sp create --id "$APP_ID" -o none
fi
SP_OBJECT_ID="$(az ad sp show --id "$APP_ID" --query id -o tsv)"

# ---------- 3. Federated credentials (GitHub OIDC) ----------
add_fic() {
  local name="$1" subject="$2"
  if az ad app federated-credential list --id "$APP_ID" --query "[?name=='$name'] | [0].name" -o tsv | grep -q .; then
    echo "   $name exists"
    return
  fi
  az ad app federated-credential create --id "$APP_ID" -o none --parameters "{
    \"name\": \"$name\",
    \"issuer\": \"https://token.actions.githubusercontent.com\",
    \"subject\": \"$subject\",
    \"audiences\": [\"api://AzureADTokenExchange\"]
  }"
  echo "   $name -> $subject"
}
echo ">> Federated credentials"
add_fic "github-main"         "repo:${GITHUB_REPO}:ref:refs/heads/main"
add_fic "github-pullrequest"  "repo:${GITHUB_REPO}:pull_request"
add_fic "github-env-${GITHUB_ENVIRONMENT}" "repo:${GITHUB_REPO}:environment:${GITHUB_ENVIRONMENT}"

# ---------- 4. Role assignments ----------
assign() {
  local assignee="$1" type="$2" role="$3" scope="$4"
  if [[ -n "$(az role assignment list --assignee "$assignee" --role "$role" --scope "$scope" --query '[0].id' -o tsv)" ]]; then
    echo "   $role already assigned"
    return
  fi
  az role assignment create --assignee-object-id "$assignee" --assignee-principal-type "$type" \
    --role "$role" --scope "$scope" -o none
  echo "   $role on ${scope##*/}"
}
echo ">> Roles for the GitHub service principal"
assign "$SP_OBJECT_ID" ServicePrincipal "Contributor"                   "/subscriptions/$SUBSCRIPTION_ID"
assign "$SP_OBJECT_ID" ServicePrincipal "Storage Blob Data Contributor" "$SA_ID"

echo ">> Role for you (local terraform runs)"
ME="$(az ad signed-in-user show --query id -o tsv 2>/dev/null || true)"
if [[ -n "$ME" ]]; then
  assign "$ME" User "Storage Blob Data Contributor" "$SA_ID"
else
  echo "   skipped (not signed in as a user)"
fi

# ---------- Output ----------
cat > backend.hcl <<EOF
storage_account_name = "$STATE_SA"
container_name       = "$STATE_CONTAINER"
key                  = "$STATE_KEY"
use_azuread_auth     = true
EOF

cat <<EOF

Done. Role assignments can take a few minutes to take effect.

GitHub repository variables (Settings > Secrets and variables > Actions > Variables):
  AZURE_CLIENT_ID        = $APP_ID
  AZURE_TENANT_ID        = $TENANT_ID
  AZURE_SUBSCRIPTION_ID  = $SUBSCRIPTION_ID
  TFSTATE_STORAGE_ACCOUNT = $STATE_SA
  TFSTATE_CONTAINER      = $STATE_CONTAINER
  TFSTATE_KEY            = $STATE_KEY

backend.hcl written to $(pwd)/backend.hcl (copy it to the repo root for local runs).
EOF
