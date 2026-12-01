terraform {
  required_version = ">= 1.6.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
      # After the first `terraform init`, commit the generated .terraform.lock.hcl
      # so local runs and GitHub Actions use the same provider build.
    }
  }

  # State lives in an Azure Storage Account container (locking is handled by the backend).
  # Values are supplied at init time so nothing environment-specific is hard-coded:
  #   terraform init -backend-config=backend.hcl
  # See backend.hcl.example.
  backend "azurerm" {}
}

# Authentication comes from the environment, so no secret is stored in code.
#   Local:          az login, then export ARM_SUBSCRIPTION_ID=<subscription id>
#   GitHub Actions: OIDC (ARM_USE_OIDC=true, ARM_CLIENT_ID, ARM_TENANT_ID, ARM_SUBSCRIPTION_ID)
# azurerm 4.x requires a subscription ID: either subscription_id here or ARM_SUBSCRIPTION_ID.
provider "azurerm" {
  features {}

  # Restricted subscriptions (labs) cannot register resource providers; use "none" there.
  resource_provider_registrations = var.resource_provider_registrations
}
