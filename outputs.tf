output "resource_group_name" {
  description = "Resource group that holds the demo resources."
  value       = local.rg_name
}

output "nsg_name" {
  description = "NSG on the VM subnet. The pipeline adds a temporary rule here for the runner's IP."
  value       = azurerm_network_security_group.vms.name
}

output "vm_ids" {
  description = "Azure resource IDs of the VMs (Linux and Windows)."
  value = merge(
    { for name, vm in azurerm_linux_virtual_machine.vm : name => vm.id },
    { for name, vm in azurerm_windows_virtual_machine.vm : name => vm.id },
  )
}

output "vm_private_ips" {
  description = "Private IPv4 address of each VM (Linux and Windows)."
  value = merge(
    { for name, vm in azurerm_linux_virtual_machine.vm : name => vm.private_ip_address },
    { for name, vm in azurerm_windows_virtual_machine.vm : name => vm.private_ip_address },
  )
}

# Same name and shape as the Proxmox demo, so the Ansible configure step works unchanged.
output "vm_primary_ips" {
  description = "Public IPv4 address of each Linux VM. Feed this to Ansible (SSH)."
  value       = { for name in keys(var.vms) : name => azurerm_public_ip.vm[name].ip_address }
}

output "windows_vm_primary_ips" {
  description = "Public IPv4 address of each Windows VM. Feed this to Ansible (WinRM HTTPS, port 5986)."
  value       = { for name in keys(var.windows_vms) : name => azurerm_public_ip.vm[name].ip_address }
}
