variable "location" {
  description = "Azure region for all resources. Ignored when create_resource_group = false (the existing group's region is used)."
  type        = string
  default     = "eastus"
}

variable "resource_provider_registrations" {
  description = "Which Azure resource providers the azurerm provider registers automatically: legacy (provider default), core, extended, all, or none (restricted lab subscriptions)."
  type        = string
  default     = "legacy"
}

variable "create_resource_group" {
  description = "true: Terraform creates resource_group_name. false: use an existing group (for example a restricted lab subscription)."
  type        = bool
  default     = true
}

variable "resource_group_name" {
  description = "Resource group that holds the demo resources."
  type        = string
  default     = "rg-tf-azure-demo"
}

variable "prefix" {
  description = "Name prefix for the network resources."
  type        = string
  default     = "tfdemo"
}

variable "vnet_address_space" {
  description = "Address space of the virtual network."
  type        = list(string)
  default     = ["10.10.0.0/16"]
}

variable "subnet_address_prefix" {
  description = "Address prefix of the VM subnet."
  type        = string
  default     = "10.10.1.0/24"
}

variable "allowed_source_cidr" {
  description = "Source address allowed to reach the VMs on SSH (22) and HTTP (80). Use your public IP /32, not 0.0.0.0/0."
  type        = string
}

variable "vm_user" {
  description = "Admin user created on each VM."
  type        = string
  default     = "azureuser"
}

variable "ssh_public_key" {
  description = "Public SSH key for the admin user. Password login is disabled on the VMs."
  type        = string
}

variable "image" {
  description = "Marketplace image. Check availability with: az vm image list --publisher Canonical --offer ubuntu-24_04-lts --all -o table"
  type = object({
    publisher = string
    offer     = string
    sku       = string
    version   = string
  })
  default = {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "server"
    version   = "latest"
  }
}

variable "vms" {
  description = "VMs to create. Key = VM name."
  type = map(object({
    size         = optional(string, "Standard_B2s")
    os_disk_type = optional(string, "Standard_LRS")
  }))
  default = {
    "tf-test-01" = {}
  }
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default = {
    environment = "demo"
    managed_by  = "terraform"
  }
}
