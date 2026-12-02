# terraform-azure-demo

Terraform and Ansible working together on Azure: a GitHub Actions pipeline builds a Linux VM and a Windows Server 2022 VM with Terraform, waits for a manual approval, then configures them with Ansible: Apache on Linux (over SSH) and IIS on Windows (over WinRM HTTPS), each serving the same demo page.

It is the Azure/GitHub port of `terraform-proxmox-demo` (Proxmox/GitLab). It runs in a normal subscription or in a restricted lab subscription (tested on a KodeKloud Azure playground).

## Contents

- [Architecture](#architecture)
- [Repository layout](#repository-layout)
- [How GitHub logs in to Azure (OIDC)](#how-github-logs-in-to-azure-oidc)
- [Pipeline](#pipeline)
- [First-time setup](#first-time-setup)
- [New lab runbook](#new-lab-runbook)
- [Destroy](#destroy)
- [Running locally](#running-locally)
- [Configuration reference](#configuration-reference)
- [Troubleshooting](#troubleshooting)
- [Security notes](#security-notes)

## Architecture

```mermaid
flowchart LR
  dev[Run workflow<br/>manual] --> gha

  subgraph GitHub
    gha[GitHub Actions<br/>validate, plan, apply, configure]
    env[production environment<br/>required reviewer]
    sec[Secrets and variables]
    oidc[GitHub OIDC token]
    gha -.-> env
    sec -.-> gha
    gha --> oidc
  end

  subgraph Entra["Microsoft Entra ID"]
    app[App registration<br/>federated credentials]
  end

  subgraph RG["Azure resource group"]
    st[(Storage account<br/>tfstate container)]
    nsg[NSG 22/80/5986]
    vnet[VNet / subnet]
    pip[Public IP]
    vm[Ubuntu 24.04 VM<br/>Apache]
    win[Windows Server 2022 VM<br/>IIS]
  end

  oidc -->|token exchange| app
  app -->|Azure access token| gha
  gha -->|Terraform state| st
  gha -->|Terraform apply| vm
  gha -->|Ansible over SSH| vm
  gha -->|Ansible over WinRM HTTPS| win
  vnet --- nsg
  vm --- pip
  win --- pip
```

What Terraform creates with the defaults (11 resources): VNet, subnet, NSG, NSG-subnet association; per VM a Standard static public IP and a NIC; the Linux VM; the Windows VM and its WinRM setup extension.

**Windows and WinRM:** Azure's built-in `winrm_listener` needs a Key Vault certificate for HTTPS, so a Custom Script Extension runs a PowerShell script at first boot instead. It creates a self-signed certificate, an HTTPS listener on 5986 and a Windows firewall rule (the same approach as the Ansible documentation's WinRM setup example). Ansible connects with NTLM and certificate validation off, as in the Proxmox demo. The resource group is either created by Terraform or an existing one is used (`create_resource_group = false`, required in labs).

## Repository layout

| Path | Purpose |
|---|---|
| `versions.tf` | Terraform and azurerm (`~> 4.0`) requirements, `azurerm` backend (partial config), provider |
| `variables.tf` | Inputs: region, resource group, network ranges, allowed CIDR, SSH key, image, VM map |
| `main.tf` | Resource group (create or look up), network, NSG, public IPs, NICs, VMs |
| `outputs.tf` | `vm_primary_ips` (Linux), `windows_vm_primary_ips` (Windows), `nsg_name`, `resource_group_name`, private IPs, VM IDs |
| `.terraform.lock.hcl` | Provider version lock (macOS and Linux checksums). Not state |
| `terraform.tfvars.example` | Template for local inputs |
| `backend.hcl.example` | Template for the state backend settings |
| `bootstrap/bootstrap.sh` | One-time Azure setup: state storage, OIDC federated credentials, role assignments |
| `ansible/site.yml` | Configures the VMs: Apache on Linux (`target_hosts`, SSH), IIS on Windows (`windows_target_hosts`, WinRM HTTPS); in-memory inventory |
| `ansible/deploy.yml` | Ansible equivalent of the pipeline: imports `provision.yml` then `site.yml` |
| `ansible/provision.yml` | Terraform only via `cloud.terraform`: plan, approval gate, apply; leaves the VM IPs as facts |
| `ansible/destroy.yml` | `terraform destroy` via `cloud.terraform` (no approval prompt) |
| `.github/workflows/terraform.yml` | Main pipeline |
| `.github/workflows/azure-access-check.yml` | Manual smoke test of the Azure login and permissions |

## How GitHub logs in to Azure (OIDC)

No client secret is stored. The pipeline uses OpenID Connect (Microsoft: workload identity federation).

1. `bootstrap.sh` adds federated credentials to an Entra ID app registration. Each trusts tokens from issuer `https://token.actions.githubusercontent.com`, audience `api://AzureADTokenExchange`, and one subject:

   | Credential | Subject | Used by |
   |---|---|---|
   | `github-main` | `<prefix>:ref:refs/heads/main` | plan/configure when run from `main` |
   | `github-pullrequest` | `<prefix>:pull_request` | not used since the pipeline became manual-only; harmless to keep |
   | `github-env-production` | `<prefix>:environment:production` | apply (after approval) |

2. At run time the job requests a signed token from GitHub (`permissions: id-token: write`), exchanges it with Entra ID for a short-lived Azure access token, and Terraform/`az` use that token.

`<prefix>` must match exactly what GitHub presents. This repository uses GitHub's **immutable subject** format, which contains the owner and repo IDs:

```bash
gh api repos/khsoliman/terraform-azure-demo/actions/oidc/customization/sub --jq .sub_claim_prefix
```

References: Microsoft Learn, "Use GitHub Actions to connect to Azure" and "Workload identity federation"; GitHub Docs, "Configuring OpenID Connect in Azure".

## Pipeline

`.github/workflows/terraform.yml`

| Job | Runs on | What it does |
|---|---|---|
| `validate` | every run | `terraform fmt -check`, `terraform validate`, Ansible syntax check. No Azure access |
| `plan` | every run | `terraform plan -detailed-exitcode`; plan shown in the run summary; plan file encrypted (AES-256, `TFPLAN_PASSPHRASE`) and uploaded (1 day) |
| `apply` | `main` only, when the plan has changes | Waits for approval (`production` environment), decrypts and applies the saved plan |
| `configure` | `main` only, after apply (or when there were no infra changes) | Reads Linux and Windows IPs from state, adds a temporary NSG rule for the runner IP (22/80/5986), installs Ansible with `pywinrm`, runs `ansible/site.yml`, removes the rule |

The pipeline only starts manually (Actions > Terraform > Run workflow, branch `main`). Pushes and pull requests do not start it.

| Run workflow input | Result |
|---|---|
| `action=apply` | validate, plan, apply (waits for approval), configure |
| `action=destroy` | validate, plan a destroy, apply it (waits for approval) |

Only one run touches the state at a time (`concurrency: terraform-state`); a later run queues while an apply waits for approval.

## First-time setup

| # | Step | Where |
|---|---|---|
| 1 | Run `bootstrap/bootstrap.sh` | Azure Cloud Shell (Bash) |
| 2 | Create the `production` environment with a required reviewer, deployment branch `main` | GitHub repo settings |
| 3 | Generate a demo SSH key pair, a Windows admin password and a plan passphrase | Local |
| 4 | Set secrets and variables (see [Configuration reference](#configuration-reference)) | GitHub repo settings or `gh` |
| 5 | Run **Azure access check** | GitHub Actions |
| 6 | Run workflow `action=apply`, then approve | GitHub Actions |

**Own subscription** (Owner, or Contributor + User Access Administrator, plus rights to create app registrations):

```bash
./bootstrap.sh
```

The script creates the state resource group, storage account, container, app registration and role assignments, and prints the values for GitHub. Set `CREATE_RESOURCE_GROUP=true` (or leave it unset) and do not set `RESOURCE_PROVIDER_REGISTRATIONS`.

**SSH key, Windows password and plan passphrase** (step 3):

```bash
ssh-keygen -t ed25519 -N '' -C tf-azure-demo -f ~/.ssh/tf_azure_demo_ed25519
```

The Windows password must be 12-123 characters with upper case, lower case, a digit and a special character. Keep a copy if you want to RDP to the VM; GitHub secrets cannot be read back. In this setup both values are kept in `~/.config/tf-azure-demo/` (mode 600) on the machine that generated them.

## New lab runbook

A lab session gives a new resource group and app registration, and everything (including the Terraform state) is deleted when it expires. Repeat these steps for every new lab.

**1. In the lab's Azure Cloud Shell (Bash), find the lab's resource group and app registration:**

```bash
az group list -o table
```

```bash
az ad app list --show-mine --query "[].displayName" -o tsv
```

**2. Run the bootstrap with those names:**

```bash
git clone https://github.com/khsoliman/terraform-azure-demo.git && cd terraform-azure-demo/bootstrap
```

```bash
STATE_RG=<lab resource group> APP_NAME=<lab app display name> ./bootstrap.sh
```

Expected in a lab: three `no permission to assign ...` warnings. They are harmless when the access check in step 4 passes, because the lab already grants the app what it needs.

**3. Update GitHub with the values the script prints** (from a machine where `gh` is logged in):

```bash
R=khsoliman/terraform-azure-demo
gh secret set AZURE_CLIENT_ID -R $R -b <AZURE_CLIENT_ID>
gh secret set AZURE_TENANT_ID -R $R -b <AZURE_TENANT_ID>
gh secret set AZURE_SUBSCRIPTION_ID -R $R -b <AZURE_SUBSCRIPTION_ID>
gh variable set TFSTATE_STORAGE_ACCOUNT -R $R -b <TFSTATE_STORAGE_ACCOUNT>
gh variable set RESOURCE_GROUP -R $R -b <lab resource group>
```

Unchanged between labs: `TFSTATE_CONTAINER`, `TFSTATE_KEY`, `CREATE_RESOURCE_GROUP=false`, `RESOURCE_PROVIDER_REGISTRATIONS=none`, the SSH key secrets, `WINDOWS_ADMIN_PASSWORD`, `TFPLAN_PASSPHRASE`. Check `ALLOWED_SOURCE_CIDR` still matches your public IP:

```bash
gh variable set ALLOWED_SOURCE_CIDR -R khsoliman/terraform-azure-demo -b "$(curl -fsS https://api.ipify.org)/32"
```

**4. Run Actions > Azure access check.** All steps must print `OK`:

| Step | Proves |
|---|---|
| Azure login (OIDC) | Federated credentials match |
| Read the resource group | `RESOURCE_GROUP` is correct and visible |
| Write test | The app can create resources in the group |
| State container | The app can read/write state with Entra ID auth |

**5. Deploy:** Actions > Terraform > Run workflow (`action=apply`), approve the `production` deployment, then open the URL in the run summary.

**6. Before the lab expires:** run the destroy (below). If the lab expires first, nothing needs cleaning up; start again from step 1 next time.

## Destroy

Actions > Terraform > Run workflow, `action=destroy`, review the destroy plan in the run summary, approve `production`.

With `create_resource_group = false` the lab's resource group and the state storage account are kept; only the demo resources (11 with the defaults) are removed.

## Running locally

Needs Terraform >= 1.6, Azure CLI (`az login`) and, for the playbooks, Ansible with `ansible/requirements.yml`.

```bash
cp backend.hcl.example backend.hcl            # fill in from the bootstrap output
cp terraform.tfvars.example terraform.tfvars  # fill in; lab: create_resource_group = false, resource_provider_registrations = "none"
export ARM_SUBSCRIPTION_ID=<subscription id>
terraform init -backend-config=backend.hcl
terraform plan
```

### Everything from Ansible

The playbooks in `ansible/` do the same as the pipeline without GitHub, for example from a Linux machine with Ansible or from Ansible Automation Platform. They use the same Terraform state as the pipeline.

| Playbook | Does | Approval gate |
|---|---|---|
| `deploy.yml` | `provision.yml` then `site.yml`: build and configure in one go | Yes (from `provision.yml`) |
| `provision.yml` | Terraform plan, apply, VM IPs as facts | Yes |
| `site.yml` | Configure existing VMs (`-e target_hosts=... -e windows_target_hosts=...`) | No |
| `destroy.yml` | Terraform destroy | No |

```bash
cd ansible
ansible-galaxy collection install -r requirements.yml
sudo apt install python3-winrm   # if Ansible came from apt; see the pywinrm note below
export SSH_PRIVATE_KEY_FILE=~/.ssh/tf_azure_demo_ed25519
export TF_VAR_windows_admin_password='...'
ansible-playbook deploy.yml
```

The gate shows the plan and waits for Enter; Ctrl+C then A aborts (nothing applied, `site.yml` does not run). `-e auto_approve=true` skips it, for example in AAP where a workflow approval node takes its place. The plan file is deleted after the apply because it holds the Windows password in clear.

For Windows hosts, Ansible needs `pywinrm` installed in the Python that Ansible itself runs on (`ansible --version` shows it). On Debian/Ubuntu a plain `pip install pywinrm` fails with `externally-managed-environment` (PEP 668); use:

| Ansible installed with | Install pywinrm with |
|---|---|
| apt | `sudo apt install python3-winrm` |
| pipx | `pipx inject ansible pywinrm` (or `ansible-core`, whichever package was installed) |
| a virtual environment | `<venv>/bin/pip install pywinrm` |

Do not use `--break-system-packages`. Ansible also needs `WINDOWS_ADMIN_PASSWORD` (or `TF_VAR_windows_admin_password`) in the environment. The Ansible docs warn that WinRM from macOS often fails; set `OBJC_DISABLE_INITIALIZE_FORK_SAFETY=yes` or run from Linux/Cloud Shell.

Your user needs data access to the state container (Storage Blob Data Contributor or equivalent). Your public IP must be in `allowed_source_cidr` for Ansible to reach the VMs.

## Configuration reference

**GitHub secrets** (Settings > Secrets and variables > Actions > Secrets)

| Name | Value |
|---|---|
| `AZURE_CLIENT_ID` | App registration client ID (bootstrap output) |
| `AZURE_TENANT_ID` | Tenant ID |
| `AZURE_SUBSCRIPTION_ID` | Subscription ID |
| `SSH_PUBLIC_KEY` | Public key injected into the VMs |
| `SSH_PRIVATE_KEY` | Matching private key, used by Ansible in the `configure` job |
| `WINDOWS_ADMIN_PASSWORD` | Local admin password for the Windows VMs; Terraform and Ansible (WinRM) |
| `TFPLAN_PASSPHRASE` | Encrypts the plan artifact (plan files contain sensitive values in clear) |

The three Azure IDs are not credentials; they are secrets so they are masked in this public repository's logs.

**GitHub variables** (Settings > Secrets and variables > Actions > Variables)

| Name | Example | Notes |
|---|---|---|
| `TFSTATE_STORAGE_ACCOUNT` | `sttfdemo0123456789` | Bootstrap output |
| `TFSTATE_CONTAINER` | `tfstate` | |
| `TFSTATE_KEY` | `azure-demo.tfstate` | |
| `RESOURCE_GROUP` | `kml_rg_main-xxxxxxxx` | Lab RG, or the name Terraform should create |
| `CREATE_RESOURCE_GROUP` | `false` | `false` in labs |
| `RESOURCE_PROVIDER_REGISTRATIONS` | `none` | `none` in labs; unset elsewhere (provider default `legacy`) |
| `ALLOWED_SOURCE_CIDR` | `203.0.113.10/32` | Who may reach the VMs on 22/80 |

How they reach Terraform: the workflow maps them to environment variables (`TF_VAR_<name>` for Terraform variables, `ARM_*` for the provider/backend login, `-backend-config` flags for the state location).

**Terraform variables** (`variables.tf`)

| Variable | Default | Notes |
|---|---|---|
| `location` | `eastus` | Ignored when using an existing RG |
| `create_resource_group` | `true` | |
| `resource_group_name` | `rg-tf-azure-demo` | |
| `resource_provider_registrations` | `legacy` | `none` in restricted subscriptions |
| `prefix` | `tfdemo` | Network resource names |
| `vnet_address_space` / `subnet_address_prefix` | `10.10.0.0/16` / `10.10.1.0/24` | |
| `allowed_source_cidr` | required | |
| `vm_user` | `azureuser` | |
| `ssh_public_key` | required | Password login is disabled |
| `image` | Canonical `ubuntu-24_04-lts` `server` `latest` | |
| `vms` | `{ "tf-linux-01" = {} }` | Linux VMs. Per VM: `size` (`Standard_B2s`), `os_disk_type` (`Standard_LRS`) |
| `windows_vms` | `{ "tf-win-01" = {} }` | Windows VMs, names max 15 characters, `{}` for none. Per VM: `size` (`Standard_D2s_v3`), `os_disk_type` |
| `windows_admin_username` | `azureadmin` | Reserved names (administrator, admin, root, ...) are rejected by Azure |
| `windows_admin_password` | none | Required when `windows_vms` is not empty; sensitive |
| `windows_image` | `MicrosoftWindowsServer` `WindowsServer` `2022-datacenter-azure-edition` `latest` | |
| `allow_rdp` | `false` | Opens 3389 from `allowed_source_cidr` |

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `AADSTS700213: No matching federated identity record` | Subject in the federated credential does not match the token | Check the prefix with the `gh api ... oidc/customization/sub` command above; re-run `bootstrap.sh` (it updates existing credentials) |
| Login works, `Read the resource group` fails | `RESOURCE_GROUP` or `AZURE_*` still point at the previous lab | Update the secrets and variables (runbook step 3) |
| Plan fails: `Terraform does not have the necessary permissions to register Resource Providers` | Restricted subscription | Set variable `RESOURCE_PROVIDER_REGISTRATIONS=none` |
| `terraform init` fails with 403 on the state container | The identity has no data access to the storage account | Own subscription: re-run bootstrap and wait a few minutes for role assignments. Lab: run the access check to confirm |
| `AuthorizationFailed` creating a resource group | Lab does not allow it | `CREATE_RESOURCE_GROUP=false` and `RESOURCE_GROUP=<lab RG>` |
| Ansible `wait_for` times out on port 22 | NSG rule for the runner missing, or VM not ready | Check the `Allow this runner through the NSG` step; re-run the workflow |
| Demo page does not open in your browser | Your IP is not `ALLOWED_SOURCE_CIDR` | Update the variable, then re-run so Terraform updates the NSG |
| Ansible `wait_for` times out on port 5986 | WinRM setup extension failed or still running | Azure portal > VM > Extensions > `winrm-https-setup` status; the script runs once, so change it (or recreate the VM) to rerun |
| WinRM `ntlm: ... 401` / `credentials were rejected` | Wrong user or password | `WINDOWS_ADMIN_PASSWORD` must match the password the VM was created with; changing the secret later does not change the VM |
| `RequestDisallowedByPolicy: This virtual machine SKU is not allowed` | Lab Azure Policy limits VM sizes | Use a size from the error's allowed list. KodeKloud (2026-12): `Standard_D2s_v3`, `Standard_B2s`, `Standard_B1s`, `Standard_DS1_v2`, `Standard_B2ts_v2`, `Standard_B2ls_v2` |
| Image not found | Marketplace offer changed | `az vm image list --publisher Canonical --offer ubuntu-24_04-lts --all -o table` and override `image` |

## Security notes

- No long-lived Azure credential exists: OIDC tokens are short-lived and bound to this repository, branch `main`, or the `production` environment.
- Apply and destroy require approval through the `production` environment, which only accepts deployments from `main`.
- The pipeline runs only when someone with write access starts it; pushes, pull requests and forks cannot start it.
- State storage: Entra ID auth, shared keys disabled (by default), public blob access disabled, TLS 1.2, blob versioning on.
- NSG allows 22/80/5986 (and 3389 only with `allow_rdp`) from `ALLOWED_SOURCE_CIDR`; the runner's IP is allowed only for the duration of the `configure` job.
- WinRM uses HTTPS with a self-signed certificate and Ansible skips certificate validation: acceptable for a demo, not for production (use a CA-issued certificate or Key Vault).
- The Windows admin password is in the Terraform state (as every VM password is); the state container is private and Entra ID-only.
- The repository is public: workflow logs and artifacts can be read by others. The plan artifact is encrypted because plan files contain sensitive values (the Windows password) in clear; variables are printed in clear in logs.
- The demo SSH private key is stored only in the `SSH_PRIVATE_KEY` secret and on the machine that generated it.
