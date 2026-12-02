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
    "tf-linux-01" = {}
  }
}

# ---------- Windows ----------

variable "windows_vms" {
  description = "Windows VMs to create. Key = VM name (also the Windows computer name, max 15 characters). Empty map = no Windows VMs."
  type = map(object({
    size         = optional(string, "Standard_D2s_v3") # 2 vCPU, 8 GB; allowed by the KodeKloud lab policy
    os_disk_type = optional(string, "Standard_LRS")
  }))
  default = {
    "tf-win-01" = {}
  }

  validation {
    condition     = alltrue([for name in keys(var.windows_vms) : length(name) <= 15])
    error_message = "Windows VM names are used as the computer name and must be 15 characters or fewer."
  }
}

variable "windows_admin_username" {
  description = "Local admin user on the Windows VMs. Azure rejects reserved names such as administrator, admin, root, user, test."
  type        = string
  default     = "azureadmin"
}

variable "windows_admin_password" {
  description = "Local admin password for the Windows VMs (12-123 characters; upper, lower, digit, special). Set through TF_VAR_windows_admin_password; never commit it."
  type        = string
  sensitive   = true
  default     = null
}

variable "windows_image" {
  description = "Windows Marketplace image."
  type = object({
    publisher = string
    offer     = string
    sku       = string
    version   = string
  })
  default = {
    publisher = "MicrosoftWindowsServer"
    offer     = "WindowsServer"
    sku       = "2022-datacenter-azure-edition"
    version   = "latest"
  }
}

variable "allow_rdp" {
  description = "Also allow RDP (3389) from allowed_source_cidr to the VMs."
  type        = bool
  default     = false
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default = {
    environment = "demo"
    managed_by  = "terraform"
  }
}
