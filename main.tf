# Either create the resource group or look up an existing one (restricted lab subscriptions).
resource "azurerm_resource_group" "demo" {
  count = var.create_resource_group ? 1 : 0

  name     = var.resource_group_name
  location = var.location
  tags     = var.tags
}

data "azurerm_resource_group" "existing" {
  count = var.create_resource_group ? 0 : 1

  name = var.resource_group_name
}

locals {
  rg_name     = var.create_resource_group ? azurerm_resource_group.demo[0].name : data.azurerm_resource_group.existing[0].name
  rg_location = var.create_resource_group ? azurerm_resource_group.demo[0].location : data.azurerm_resource_group.existing[0].location
}

# ---------- Network ----------

resource "azurerm_virtual_network" "demo" {
  name                = "${var.prefix}-vnet"
  location            = local.rg_location
  resource_group_name = local.rg_name
  address_space       = var.vnet_address_space
  tags                = var.tags
}

resource "azurerm_subnet" "vms" {
  name                 = "${var.prefix}-snet-vms"
  resource_group_name  = local.rg_name
  virtual_network_name = azurerm_virtual_network.demo.name
  address_prefixes     = [var.subnet_address_prefix]
}

# Standard public IPs are closed by default, so an NSG must allow the traffic Ansible and the browser need.
resource "azurerm_network_security_group" "vms" {
  name                = "${var.prefix}-nsg-vms"
  location            = local.rg_location
  resource_group_name = local.rg_name
  tags                = var.tags

  security_rule {
    name                       = "allow-ssh"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "22"
    source_address_prefix      = var.allowed_source_cidr
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "allow-http"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "80"
    source_address_prefix      = var.allowed_source_cidr
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "allow-winrm-https"
    priority                   = 120
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "5986"
    source_address_prefix      = var.allowed_source_cidr
    destination_address_prefix = "*"
  }

  dynamic "security_rule" {
    for_each = var.allow_rdp ? [1] : []
    content {
      name                       = "allow-rdp"
      priority                   = 130
      direction                  = "Inbound"
      access                     = "Allow"
      protocol                   = "Tcp"
      source_port_range          = "*"
      destination_port_range     = "3389"
      source_address_prefix      = var.allowed_source_cidr
      destination_address_prefix = "*"
    }
  }
}

resource "azurerm_subnet_network_security_group_association" "vms" {
  subnet_id                 = azurerm_subnet.vms.id
  network_security_group_id = azurerm_network_security_group.vms.id
}

# ---------- Per-VM resources ----------

locals {
  # Public IP and NIC are created the same way for Linux and Windows VMs.
  all_vms = merge(var.vms, var.windows_vms)
}

resource "azurerm_public_ip" "vm" {
  for_each = local.all_vms

  name                = "${each.key}-pip"
  location            = local.rg_location
  resource_group_name = local.rg_name
  sku                 = "Standard"
  allocation_method   = "Static" # Standard SKU requires static allocation
  tags                = var.tags

  lifecycle {
    precondition {
      condition     = length(setintersection(keys(var.vms), keys(var.windows_vms))) == 0
      error_message = "A name is used in both vms and windows_vms; VM names must be unique."
    }
  }
}

resource "azurerm_network_interface" "vm" {
  for_each = local.all_vms

  name                = "${each.key}-nic"
  location            = local.rg_location
  resource_group_name = local.rg_name
  tags                = var.tags

  ip_configuration {
    name                          = "primary"
    subnet_id                     = azurerm_subnet.vms.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.vm[each.key].id
  }
}

resource "azurerm_linux_virtual_machine" "vm" {
  for_each = var.vms

  name                  = each.key
  location              = local.rg_location
  resource_group_name   = local.rg_name
  size                  = each.value.size
  network_interface_ids = [azurerm_network_interface.vm[each.key].id]
  tags                  = var.tags

  admin_username                  = var.vm_user
  disable_password_authentication = true

  admin_ssh_key {
    username   = var.vm_user
    public_key = trimspace(var.ssh_public_key)
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = each.value.os_disk_type
  }

  source_image_reference {
    publisher = var.image.publisher
    offer     = var.image.offer
    sku       = var.image.sku
    version   = var.image.version
  }

  # The NSG must be attached before Ansible tries to connect.
  depends_on = [azurerm_subnet_network_security_group_association.vms]
}

# ---------- Windows VMs ----------

resource "azurerm_windows_virtual_machine" "vm" {
  for_each = var.windows_vms

  name                  = each.key
  computer_name         = each.key
  location              = local.rg_location
  resource_group_name   = local.rg_name
  size                  = each.value.size
  network_interface_ids = [azurerm_network_interface.vm[each.key].id]
  tags                  = var.tags

  admin_username = var.windows_admin_username
  admin_password = var.windows_admin_password

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = each.value.os_disk_type
  }

  source_image_reference {
    publisher = var.windows_image.publisher
    offer     = var.windows_image.offer
    sku       = var.windows_image.sku
    version   = var.windows_image.version
  }

  depends_on = [azurerm_subnet_network_security_group_association.vms]

  lifecycle {
    precondition {
      condition     = var.windows_admin_password != null
      error_message = "windows_admin_password must be set (TF_VAR_windows_admin_password) when windows_vms is not empty."
    }
  }
}

# The azurerm winrm_listener block needs a Key Vault certificate for HTTPS, so the HTTPS listener
# is created at first boot by the Custom Script Extension instead (self-signed certificate, as in
# the Ansible documentation's WinRM setup example). Ansible connects with certificate validation off.
locals {
  winrm_https_setup = <<-EOT
    $ErrorActionPreference = 'Stop'
    $existing = Get-ChildItem -Path WSMan:\localhost\Listener | Where-Object { $_.Keys -contains 'Transport=HTTPS' }
    if (-not $existing) {
      $cert = New-SelfSignedCertificate -CertStoreLocation 'Cert:\LocalMachine\My' -DnsName $env:COMPUTERNAME `
        -Subject "CN=$env:COMPUTERNAME" -NotAfter (Get-Date).AddYears(1) -Provider 'Microsoft Software Key Storage Provider'
      New-Item -Path WSMan:\localhost\Listener -Address * -Transport HTTPS -Port 5986 `
        -CertificateThumbPrint $cert.Thumbprint -Enabled $true -Force | Out-Null
    }
    if (-not (Get-NetFirewallRule -Name 'WinRM-HTTPS-In' -ErrorAction SilentlyContinue)) {
      New-NetFirewallRule -Name 'WinRM-HTTPS-In' -DisplayName 'Windows Remote Management (HTTPS-In)' `
        -Direction Inbound -LocalPort 5986 -Protocol TCP -Profile Any -Action Allow | Out-Null
    }
    # Local admin accounts keep full rights over remote sessions (needed for NTLM with local accounts).
    New-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' `
      -Name LocalAccountTokenFilterPolicy -Value 1 -PropertyType DWord -Force | Out-Null
    exit 0
  EOT
}

resource "azurerm_virtual_machine_extension" "winrm_https" {
  for_each = var.windows_vms

  name                 = "winrm-https-setup"
  virtual_machine_id   = azurerm_windows_virtual_machine.vm[each.key].id
  publisher            = "Microsoft.Compute"
  type                 = "CustomScriptExtension"
  type_handler_version = "1.10"
  tags                 = var.tags

  # -EncodedCommand (UTF-16LE base64) avoids quoting problems inside commandToExecute.
  protected_settings = jsonencode({
    commandToExecute = "powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand ${textencodebase64(local.winrm_https_setup, "UTF-16LE")}"
  })
}
