#!/usr/bin/env bash
# One-time Azure bootstrap for terraform-azure-demo.
# Creates what Terraform needs before it can run, and what GitHub Actions needs to log in:
#   1. Storage Account + blob container for Terraform state
#      (Entra ID auth by default: shared keys disabled, public blob access disabled, versioning on)
#   2. Entra ID app registration + service principal for GitHub Actions (or reuses an existing one)
#   3. Federated credentials (OIDC) for this repo: main branch, pull requests, "production" environment
#   4. Role assignments: Contributor for the app, Storage Blob Data Contributor on the state account
#      (the signed-in user also gets Storage Blob Data Contributor, for local terraform runs)
#
# Works in two modes:
#   Own subscription : creates its own resource group and app registration (defaults).
#   Restricted lab   : reuse the resource group and app registration the lab already gives you:
#       STATE_RG=<existing rg> APP_NAME=<existing app display name> ./bootstrap.sh
#     Steps the lab does not allow (for example role assignments) are reported as warnings, not errors.
#
# Run in Azure Cloud Shell (Bash) or anywhere `az login` works. Safe to re-run: existing objects are reused.
set -euo pipefail

# ---------- Settings (override with environment variables) ----------
GITHUB_ENVIRONMENT="${GITHUB_ENVIRONMENT:-production}"
# OIDC subject prefix exactly as GitHub presents it. Repos with immutable subjects include the owner and repo IDs.
# Get it with: gh api repos/<owner>/<repo>/actions/oidc/customization/sub --jq .sub_claim_prefix
GITHUB_SUBJECT_PREFIX="${GITHUB_SUBJECT_PREFIX:-repo:khsoliman@7153088/terraform-azure-demo@1479589440}"
LOCATION="${LOCATION:-eastus}"
STATE_RG="${STATE_RG:-rg-tfstate-demo}"
STATE_CONTAINER="${STATE_CONTAINER:-tfstate}"
STATE_KEY="${STATE_KEY:-azure-demo.tfstate}"
APP_NAME="${APP_NAME:-gh-terraform-azure-demo}"
# Set to true only if Entra ID data access to the state account cannot be granted (falls back to access keys).
ALLOW_SHARED_KEY="${ALLOW_SHARED_KEY:-false}"

if [[ -n "${SUBSCRIPTION_ID:-}" ]]; then
  az account set --subscription "$SUBSCRIPTION_ID"
fi
SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
TENANT_ID="$(az account show --query tenantId -o tsv)"
SUB_NAME="$(az account show --query name -o tsv)"

# Storage account names are global, 3-24 lowercase letters/digits. Derive a stable suffix.
STATE_SA="${STATE_SA:-sttfdemo$(echo -n "$SUBSCRIPTION_ID$STATE_RG" | sha256sum | cut -c1-10)}"

RG_EXISTS=false
if az group show --name "$STATE_RG" -o none 2>/dev/null; then
  RG_EXISTS=true
  LOCATION="$(az group show --name "$STATE_RG" --query location -o tsv)"
fi

echo "Subscription : $SUB_NAME ($SUBSCRIPTION_ID)"
echo "Tenant       : $TENANT_ID"
echo "Resource grp : $STATE_RG ($LOCATION) $([[ $RG_EXISTS == true ]] && echo '[existing]' || echo '[will create]')"
echo "State        : $STATE_SA / $STATE_CONTAINER  (shared keys allowed: $ALLOW_SHARED_KEY)"
echo "App          : $APP_NAME  ->  $GITHUB_SUBJECT_PREFIX, environment $GITHUB_ENVIRONMENT"
read -r -p "Continue? [y/N] " answer
[[ "$answer" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 1; }

WARNINGS=()
warn() { echo "   WARNING: $*"; WARNINGS+=("$*"); }

# ---------- 1. State storage ----------
if [[ $RG_EXISTS == false ]]; then
  echo ">> Resource group"
  az group create --name "$STATE_RG" --location "$LOCATION" \
    --tags purpose=terraform-state project=terraform-azure-demo -o none
fi
RG_ID="$(az group show --name "$STATE_RG" --query id -o tsv)"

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
    --allow-shared-key-access "$ALLOW_SHARED_KEY" \
    -o none
fi
SA_ID="$(az storage account show --name "$STATE_SA" --resource-group "$STATE_RG" --query id -o tsv)"

echo ">> Blob versioning (recover an older state file if one gets corrupted)"
az storage account blob-service-properties update \
  --account-name "$STATE_SA" --resource-group "$STATE_RG" \
  --enable-versioning true -o none || warn "could not enable blob versioning"

echo ">> Container (management plane, so no data-plane role is needed yet)"
az storage container-rm create \
  --storage-account "$STATE_SA" --resource-group "$STATE_RG" \
  --name "$STATE_CONTAINER" -o none 2>/dev/null || true

# ---------- 2. App registration + service principal ----------
echo ">> App registration"
APP_ID="$(az ad app list --display-name "$APP_NAME" --query '[0].appId' -o tsv)"
if [[ -z "$APP_ID" ]]; then
  APP_ID="$(az ad app create --display-name "$APP_NAME" --query appId -o tsv)"
  echo "   created $APP_NAME"
else
  echo "   reusing $APP_NAME"
fi
if ! az ad sp show --id "$APP_ID" -o none 2>/dev/null; then
  az ad sp create --id "$APP_ID" -o none
fi
SP_OBJECT_ID="$(az ad sp show --id "$APP_ID" --query id -o tsv)"

# ---------- 3. Federated credentials (GitHub OIDC) ----------
add_fic() {
  local name="$1" subject="$2" current params
  params="{
    \"name\": \"$name\",
    \"issuer\": \"https://token.actions.githubusercontent.com\",
    \"subject\": \"$subject\",
    \"audiences\": [\"api://AzureADTokenExchange\"]
  }"
  current="$(az ad app federated-credential list --id "$APP_ID" --query "[?name=='$name'] | [0].subject" -o tsv)"
  if [[ "$current" == "$subject" ]]; then
    echo "   $name exists"
  elif [[ -n "$current" ]]; then
    if az ad app federated-credential update --id "$APP_ID" --federated-credential-id "$name" --parameters "$params" -o none; then
      echo "   $name updated -> $subject"
    else
      warn "could not update federated credential $name"
    fi
  elif az ad app federated-credential create --id "$APP_ID" --parameters "$params" -o none; then
    echo "   $name -> $subject"
  else
    warn "could not add federated credential $name"
  fi
}
echo ">> Federated credentials"
add_fic "github-main"         "${GITHUB_SUBJECT_PREFIX}:ref:refs/heads/main"
add_fic "github-pullrequest"  "${GITHUB_SUBJECT_PREFIX}:pull_request"
add_fic "github-env-${GITHUB_ENVIRONMENT}" "${GITHUB_SUBJECT_PREFIX}:environment:${GITHUB_ENVIRONMENT}"

# ---------- 4. Role assignments ----------
assign() {
  local assignee="$1" type="$2" role="$3" scope="$4"
  if [[ -n "$(az role assignment list --assignee "$assignee" --role "$role" --scope "$scope" --query '[0].id' -o tsv 2>/dev/null)" ]]; then
    echo "   $role already assigned on ${scope##*/}"
    return
  fi
  if az role assignment create --assignee-object-id "$assignee" --assignee-principal-type "$type" \
       --role "$role" --scope "$scope" -o none 2>/dev/null; then
    echo "   $role on ${scope##*/}"
  else
    warn "no permission to assign '$role' to $type on ${scope##*/}"
  fi
}
# Own subscription: Contributor on the subscription (Terraform creates the demo resource group).
# Existing RG: Contributor on that RG only.
if [[ $RG_EXISTS == true ]]; then APP_SCOPE="$RG_ID"; else APP_SCOPE="/subscriptions/$SUBSCRIPTION_ID"; fi
echo ">> Roles for the GitHub service principal"
assign "$SP_OBJECT_ID" ServicePrincipal "Contributor"                   "$APP_SCOPE"
assign "$SP_OBJECT_ID" ServicePrincipal "Storage Blob Data Contributor" "$SA_ID"

echo ">> Role for you (local terraform runs)"
ME="$(az ad signed-in-user show --query id -o tsv 2>/dev/null || true)"
if [[ -n "$ME" ]]; then
  assign "$ME" User "Storage Blob Data Contributor" "$SA_ID"
else
  echo "   skipped (not signed in as a user)"
fi

# ---------- 5. Checks ----------
echo ">> Roles the service principal has (as visible to you)"
az role assignment list --assignee "$SP_OBJECT_ID" --all \
  --query "[].{role:roleDefinitionName, scope:scope}" -o table 2>/dev/null || echo "   (cannot list)"

echo ">> Entra ID data access to the state container (role assignments can take a few minutes)"
if az storage container exists --account-name "$STATE_SA" --name "$STATE_CONTAINER" \
     --auth-mode login --query exists -o tsv 2>/dev/null | grep -q true; then
  echo "   OK"
else
  warn "Entra ID data access to $STATE_SA failed. Wait 5 minutes and run: az storage container exists --account-name $STATE_SA --name $STATE_CONTAINER --auth-mode login"
fi

# ---------- Output ----------
cat > backend.hcl <<EOF
storage_account_name = "$STATE_SA"
container_name       = "$STATE_CONTAINER"
key                  = "$STATE_KEY"
use_azuread_auth     = true
EOF

cat <<EOF

Done.

GitHub repository variables (Settings > Secrets and variables > Actions > Variables):
  AZURE_CLIENT_ID         = $APP_ID
  AZURE_TENANT_ID         = $TENANT_ID
  AZURE_SUBSCRIPTION_ID   = $SUBSCRIPTION_ID
  TFSTATE_STORAGE_ACCOUNT = $STATE_SA
  TFSTATE_CONTAINER       = $STATE_CONTAINER
  TFSTATE_KEY             = $STATE_KEY
  RESOURCE_GROUP          = $STATE_RG ($([[ $RG_EXISTS == true ]] && echo 'existing: set TF_VAR_create_resource_group=false' || echo 'Terraform creates its own'))

backend.hcl written to $(pwd)/backend.hcl (copy it to the repo root for local runs).
EOF

if (( ${#WARNINGS[@]} )); then
  echo
  echo "Warnings:"
  printf '  - %s\n' "${WARNINGS[@]}"
fi
