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
}

resource "azurerm_subnet_network_security_group_association" "vms" {
  subnet_id                 = azurerm_subnet.vms.id
  network_security_group_id = azurerm_network_security_group.vms.id
}

# ---------- Per-VM resources ----------

resource "azurerm_public_ip" "vm" {
  for_each = var.vms

  name                = "${each.key}-pip"
  location            = local.rg_location
  resource_group_name = local.rg_name
  sku                 = "Standard"
  allocation_method   = "Static" # Standard SKU requires static allocation
  tags                = var.tags
}

resource "azurerm_network_interface" "vm" {
  for_each = var.vms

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
