output "resource_group_name" {
  description = "Resource group that holds the demo resources."
  value       = azurerm_resource_group.demo.name
}

output "vm_ids" {
  description = "Azure resource IDs of the VMs."
  value       = { for name, vm in azurerm_linux_virtual_machine.vm : name => vm.id }
}

output "vm_private_ips" {
  description = "Private IPv4 address of each VM."
  value       = { for name, vm in azurerm_linux_virtual_machine.vm : name => vm.private_ip_address }
}

# Same name and shape as the Proxmox demo, so the Ansible configure step works unchanged.
output "vm_primary_ips" {
  description = "Public IPv4 address of each VM. Feed this to Ansible."
  value       = { for name, pip in azurerm_public_ip.vm : name => pip.ip_address }
}
