# sno-auto-builder

[![Lint](https://github.com/nogunix/sno-auto-builder/actions/workflows/lint.yml/badge.svg)](https://github.com/nogunix/sno-auto-builder/actions/workflows/lint.yml)
[![Test](https://github.com/nogunix/sno-auto-builder/actions/workflows/test.yml/badge.svg)](https://github.com/nogunix/sno-auto-builder/actions/workflows/test.yml)
[![codecov](https://codecov.io/gh/nogunix/sno-auto-builder/graph/badge.svg)](https://codecov.io/gh/nogunix/sno-auto-builder)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![GitHub last commit](https://img.shields.io/github/last-commit/nogunix/sno-auto-builder)

**Full OpenShift on a Linux mini PC — or on a blank AWS account — not CRC.**
Deploy a production-like SNO cluster with proxy/air-gap testing and proper DNS — in two `ansible-playbook` commands.

### Quick Start

```bash
git clone https://github.com/nogunix/sno-auto-builder.git && cd sno-auto-builder
vim vars.yml                                    # set pull secret path, OCP version, IPs
ansible-galaxy collection install -r requirements.yml
ansible-playbook 01-infra-bastion.yml           # bastion + Agent ISO       (~5 min)
ansible-playbook 02-create-sno-cluster.yml      # boot SNO, wait for ready  (~90 min)
```

> **No Linux box with KVM?** `ansible-playbook 00-aws-host.yml` builds one on AWS (a nested-virtualization EC2 instance) and the same playbooks run there — see [Running on AWS](#running-on-aws-blank-account).

> **Need a pull secret?** Free Red Hat Developer account → [console.redhat.com/openshift/install/pull-secret](https://console.redhat.com/openshift/install/pull-secret)

### Why not CRC (OpenShift Local)?

| | CRC | sno-auto-builder |
|---|---|---|
| Cluster | Stripped-down, some operators disabled | **Full OCP** |
| Proxy / air-gap testing | No | **Yes** (squid included) |
| Network | Host-only | Bastion + DNS + HAProxy |
| Target | Laptop (macOS/Win/Linux) | Mini PC / server (Linux + KVM), or one EC2 instance |

---

Automatically deploy **OpenShift Single Node (SNO)** on Fedora / RHEL / CentOS Stream / Ubuntu + libvirt using the **Agent-based installer**.

Ansible drives the whole flow; **OpenTofu** provisions the libvirt objects (pool, networks, bastion VM, master VM).

**CI tested on:** Fedora 43 · Fedora 44 · CentOS Stream 9 · CentOS Stream 10 · Ubuntu 24.04 · Ubuntu 26.04

**SNO** is an OpenShift cluster topology that runs all control-plane components on a single master node.  
**Bastion VM** hosts DNS, proxy, and load balancer services, and acts as the jump host for `oc` commands.

> **Use cases:**
> - Testing Operators and custom workloads on a full OCP cluster
> - Home lab with a production-like setup

## Host Requirements

Runs comfortably on a Linux mini PC or spare workstation (on AWS, the default
`m8i.4xlarge` with a 300 GB root volume covers all of this — see
[Running on AWS](#running-on-aws-blank-account)):

| Resource | Minimum | Notes |
|---|---|---|
| CPU | 10 cores / threads | Hardware virtualization (VT-x / AMD-V) required; **x86-64-v3** (AVX2: Intel Haswell / AMD Excavator or newer) for OCP 5.x |
| RAM | 28 GB | 24 GB for VMs (defaults) + host OS headroom |
| Disk | 256 GB free | 140 GB for VM images + host OS |

OCP 5.x installs RHCOS 10, which does not boot on CPUs below x86-64-v3, and
the master VM passes the host CPU straight through. The installer does not
check this, so `01` does: when the target version is 5.x it fails up front on
an older CPU instead of an hour into `02`. On such a host, install 4.x
(`sno_cluster_version: "stable-4.22"`); `sno_check_cpu_level: false` skips the
check.

**VM breakdown (default `vars.yml`):**

| VM | vCPU | RAM | Disk |
|---|---|---|---|
| bastion (CentOS Stream) | 2 | 4 GB | 20 GB |
| SNO master (RHCOS) | 8 | 20 GB | 120 GB |

A [disconnected install](#disconnected-installs) puts a mirror registry on the
bastion and needs ≥ 100 GB there instead of 20 GB.

A [compact three-master cluster](#compact-ha-cluster-and-day-2-workers)
(`sno_topology: compact`) needs 14 vCPU / 50 GB RAM for its VMs and is sized
for a 64 GB / 8c16t host with KSM enabled.

## Prerequisites

- Fedora / RHEL 9+ / CentOS Stream 9+ / Ubuntu 22.04+ + libvirt/KVM
- `ansible-core` / `tofu` (OpenTofu) / `sshpass`
- OpenShift pull secret at `~/openshift-pull-secret/openshift-pull-secret.txt`

  A Red Hat Developer account is required (free): https://developers.redhat.com/register  
  Download the pull secret from Red Hat Console: https://console.redhat.com/openshift/install/pull-secret

  > **Note:** Without a paid Red Hat subscription, OpenShift runs as a **60-day evaluation**.  
  > For home lab / learning purposes the evaluation period is typically sufficient.

### Fedora

```bash
sudo dnf install -y ansible-core opentofu sshpass xorriso
```

> Not packaged on your release? Use the official installer:
> `curl -fsSL https://get.opentofu.org/install-opentofu.sh -o install-opentofu.sh && chmod +x install-opentofu.sh && ./install-opentofu.sh --install-method rpm`

### RHEL 9+ / CentOS Stream 9+

```bash
# RHEL only: enable EPEL (provides sshpass)
sudo dnf install -y https://dl.fedoraproject.org/pub/epel/epel-release-latest-9.noarch.rpm

# OpenTofu is not in the RHEL/CentOS repos — use the official installer
curl -fsSL https://get.opentofu.org/install-opentofu.sh -o install-opentofu.sh
chmod +x install-opentofu.sh && ./install-opentofu.sh --install-method rpm
sudo dnf install -y ansible-core sshpass xorriso
```

### Ubuntu 22.04+

```bash
# OpenTofu official installer (adds the deb repo and installs tofu)
curl -fsSL https://get.opentofu.org/install-opentofu.sh -o install-opentofu.sh
chmod +x install-opentofu.sh && ./install-opentofu.sh --install-method deb
sudo apt-get install -y ansible-core sshpass genisoimage
```

> The libvirt provider runs `mkisofs` to build the bastion's cloud-init disk; without it 01's `tofu apply` fails with `exec: "mkisofs": executable file not found`. On Fedora / EL, `xorriso` provides it (so does `genisoimage`); on Ubuntu only `genisoimage` does — Debian's `xorriso` ships `xorrisofs` but no `mkisofs`.
>
> The playbooks pin the `dmacvicar/libvirt` provider to **0.8.3**, which `tofu init` fetches automatically from `registry.opentofu.org`. The pin is deliberate: 0.9.x is a plugin-framework rewrite with an incompatible resource schema, so it is not a drop-in upgrade.
>
> Migrating a lab that was previously built with Terraform? Its state records the provider under `registry.terraform.io`, which `tofu init` will not install. Either rebuild it (`99-destroy-all.yml`, the clean path) or rewrite the address:
>
> ```bash
> cd ~/sno-lab/work
> tofu state replace-provider \
>   registry.terraform.io/dmacvicar/libvirt registry.opentofu.org/dmacvicar/libvirt
> rm -rf .terraform .terraform.lock.hcl && tofu init
> ```

### libvirt daemons

```bash
# Fedora / RHEL 9+ / CentOS Stream 9+ (modular daemons)
for drv in qemu interface network nodedev nwfilter secret storage; do
  sudo systemctl enable --now virt${drv}d.service
done
# The OpenTofu libvirt provider dials /var/run/libvirt/libvirt-sock, which
# only virtproxyd provides. Installed-but-never-started is common on a fresh
# EL10 host and makes 01's `tofu apply` fail with "no such file or directory".
sudo systemctl enable --now virtproxyd.socket

# Ubuntu
# sudo systemctl enable --now libvirtd
```

## Configuration

Edit `vars.yml` to set the cluster name, IPs, MAC addresses, OCP version, etc.  
Review all items marked with `[CHANGE]`.

The bastion's **management IP is not configurable** — it comes from the libvirt DHCP lease on `default_network`. The playbooks read it back from the `bastion_ip` OpenTofu output, so there is nothing to keep in sync. The management subnet and bridge themselves are `sno_mgmt_network` / `sno_mgmt_bridge`.

`sno_additional_ntp_sources` defaults to the bastion (`sno_proxy_ip`), which already runs chrony. It becomes `additionalNTPSources` in `agent-config.yaml` and is the node's **only** reachable clock — squid does not relay NTP, and a disconnected run has no egress at all. Without it the agent's time-sync validation can fail the install ([solution 7020898](https://access.redhat.com/solutions/7020898)). Point it at your own NTP servers if you have them; `[]` omits the block.

`sno_bastion_password` is stored in plaintext by default. For anything beyond a throwaway lab, encrypt it:

```bash
ansible-vault encrypt_string 'yourpassword' --name sno_bastion_password
```

### RHEL bastion

The bastion is CentOS Stream 9 by default. To use RHEL 9 instead:

1. Download the **Red Hat Enterprise Linux 9.x KVM Guest Image** (qcow2) from the Customer Portal (Downloads → Red Hat Enterprise Linux 9). It cannot be fetched anonymously, so the playbooks do not download it.
2. Create an activation key on console.redhat.com (Inventory → System Configuration → Activation Keys) and note your organization ID.
3. Set:

```yaml
sno_bastion_os: rhel
sno_bastion_os_image: /var/lib/libvirt/images/rhel-9.6-x86_64-kvm.qcow2   # a local path
sno_bastion_rhsm_org_id: "1234567"
sno_bastion_rhsm_activation_key: "sno-lab"   # ansible-vault encrypt_string
```

`01` checks the image file and both values before creating anything. It then registers the bastion before `helper_node.sh` runs, because dnf has no repositories until the bastion is registered. The key is never logged. `99-destroy-all.yml` unregisters the bastion before deleting it, so it does not linger in your console.redhat.com inventory.

A RHEL bastion also makes `sno_mirror_registry_type: omr` (Red Hat's mirror registry) a supported setup — see [Disconnected installs](#disconnected-installs).

Ansible behaviour (YAML output, task timing, SSH pipelining) is set in `ansible.cfg` at the repo root.

## Usage

```bash
git clone https://github.com/nogunix/sno-auto-builder.git
cd sno-auto-builder

# Install the collection dependency (also used by the profile_tasks
# callback configured in ansible.cfg)
ansible-galaxy collection install -r requirements.yml

# Step 1: provision bastion VM + generate Agent ISO on localhost (~5 min)
ansible-playbook 01-infra-bastion.yml

# Step 2: boot SNO master VM and monitor installation to completion (60–120 min)
ansible-playbook 02-create-sno-cluster.yml
```

`02-create-sno-cluster.yml` boots the master VM and then waits for installation to finish using `openshift-install agent wait-for`. The playbook exits once the installer reports installation complete. Cluster operators may take a few additional minutes to fully stabilize after the playbook finishes.

When complete, credentials are at:

```
~/sno-lab/work/generated/ocp4/auth/kubeconfig
~/sno-lab/work/generated/ocp4/auth/kubeadmin-password
```

> Replace `ocp4` with your `sno_cluster_name` if you changed it in `vars.yml`.

Access the cluster via the bastion VM (where `oc` and kubeconfig are installed):

```bash
# Log into the bastion
~/sno-lab/work/sno01_login_bastion0.sh

# On the bastion — kubeconfig is at ~/.kube/config, so oc works out of the box
oc get nodes
oc get clusterversion
oc get clusteroperators
```

The kubeadmin password is on the host if needed:

```bash
cat ~/sno-lab/work/generated/ocp4/auth/kubeadmin-password
```

> Replace `sno01` with your `sno_prefix` if changed in `vars.yml`.

## Monitoring Deployment Progress

`02-create-sno-cluster.yml` monitors progress automatically via `openshift-install agent wait-for`. It goes through two phases:

| Phase | What happens | Typical duration |
|---|---|---|
| **Bootstrap** | Agent ISO boots, writes RHCOS to disk, brings up temporary control plane | 15–30 min |
| **Install complete** | Installed system boots, all cluster operators become available | 45–90 min additional |

`openshift-install` gives up on the install-complete phase after a fixed 40
minutes even when the cluster is merely slow, so `02` re-runs that wait once
more on a timeout (`sno_install_complete_retries`, default `1`; `0` turns it
off). Other failures are not retried.

If you need to re-run only the monitoring step (e.g. after a restart), run from the host:

```bash
cd ~/sno-lab/work/generated/ocp4
~/sno-lab/work/openshift-install --log-level=info agent wait-for bootstrap-complete
~/sno-lab/work/openshift-install --log-level=info agent wait-for install-complete
```

## Web Console

Run the following playbook to expose the console to your home network via an nginx stream proxy on the host.

> **RedHat-family hosts only.** This playbook uses `dnf`, `semanage`, SELinux booleans, `firewalld`, and the `/etc/nginx/stream.d` / `http.d` layout, so it runs on Fedora / RHEL / CentOS Stream. It asserts this up front and stops with a clear message elsewhere. On other distributions, proxy ports 80/443/6443 to the ingress and API VIPs by hand. Playbooks `01`, `02` and `99` are unaffected.

```bash
ansible-playbook 03-expose-console.yml
```

This installs nginx, configures SSL passthrough to the SNO ingress VIP (routed by SNI on 443/6443, and by `Host` header on plain-HTTP port 80, so several clusters can share one host), opens ports 80/443/6443 in firewalld, and sets up **dnsmasq wildcard DNS** so every `*.apps` Route resolves automatically for LAN clients.

### LAN client setup (recommended)

Configure a per-domain resolver on each client device to use dnsmasq on the host. This is a one-time setup — all current and future Routes resolve automatically. Only queries for `sno_base_domain` (default: `example.com`) go to the host; other DNS is unaffected.

> Replace `<fedora-host-ip>` with the host's LAN IP and `example.com` with your `sno_base_domain` from `vars.yml` throughout.

**macOS:**

```bash
sudo bash -c 'mkdir -p /etc/resolver && echo "nameserver <fedora-host-ip>" > /etc/resolver/example.com'

# Verify
dig console-openshift-console.apps.ocp4.example.com  # should return <fedora-host-ip>

# Remove (when no longer needed)
sudo rm /etc/resolver/example.com
```

**Linux (systemd-resolved — Fedora / Ubuntu):**

```bash
# Find your NIC name
nmcli device status

# Add per-domain DNS routing (immediate, non-persistent)
sudo resolvectl dns enp3s0 <fedora-host-ip>
sudo resolvectl domain enp3s0 ~example.com

# Verify
resolvectl query console-openshift-console.apps.ocp4.example.com

# Persist via NetworkManager
sudo nmcli connection modify "<connection-name>" ipv4.dns "<fedora-host-ip>" ipv4.dns-search "~example.com"
sudo nmcli connection up "<connection-name>"
```

**Linux (no systemd-resolved — direct `/etc/resolv.conf`):**

```bash
echo 'nameserver <fedora-host-ip>' | sudo tee -a /etc/resolv.conf
```

> Note: `/etc/resolv.conf` does not support per-domain routing, so all DNS queries also go to the host. dnsmasq forwards non-matching queries to upstream DNS, so this is functionally harmless but systemd-resolved is preferred.

**Windows (PowerShell as Administrator):**

```powershell
# Add conditional forwarder for the domain
Add-DnsClientNrptRule -Namespace ".example.com" -NameServers "<fedora-host-ip>"

# Verify
nslookup console-openshift-console.apps.ocp4.example.com <fedora-host-ip>

# Remove (when no longer needed)
Get-DnsClientNrptRule | Where-Object Namespace -eq ".example.com" | Remove-DnsClientNrptRule
```

### Fallback: `/etc/hosts`

If you cannot configure a resolver, copy the entries from `~/sno-lab/hosts-entries.txt` into each device's `/etc/hosts`:

```bash
cat ~/sno-lab/hosts-entries.txt
```

```
<fedora-host-ip>  console-openshift-console.apps.ocp4.example.com
<fedora-host-ip>  oauth-openshift.apps.ocp4.example.com
<fedora-host-ip>  api.ocp4.example.com
```

> Update hostnames to match `sno_cluster_name` and `sno_base_domain` in `vars.yml`.
> Note: with `/etc/hosts` only the listed names resolve — custom Routes require additional entries.

### Access the console

Open in your browser:

```
https://console-openshift-console.apps.ocp4.example.com
```

Accept the self-signed certificate warning on first access.

Get the `kubeadmin` password:

```bash
cat ~/sno-lab/work/generated/ocp4/auth/kubeadmin-password
```

Log in with:
- **Username:** `kubeadmin`
- **Password:** output of the command above

## MCP Server

Run [openshift-mcp-server](https://github.com/openshift/openshift-mcp-server) on
the host so an AI agent can inspect the cluster over MCP:

> **RedHat-family hosts only**, same as `03-expose-console.yml` — it uses `dnf`
> and podman. It asserts this up front.

```bash
ansible-playbook 04-deploy-mcp-server.yml
```

This creates a read-only `mcp-metrics` ServiceAccount on the cluster, adds its
token to a copy of the cluster kubeconfig, writes the `/etc/hosts` entries for
the monitoring routes, and starts the server under podman. It finishes by
querying Thanos Querier and Alertmanager with that token, so a successful run
means the whole path works — not just that the container started.

Register it with your client:

```bash
claude mcp add --transport http openshift-mcp-server http://localhost:8082/mcp --scope user
```

The server is read-only and exposes the `core`, `config`, `openshift` and
`observability` toolsets. The image is Red Hat's build
(`registry.redhat.io/openshift-mcp-beta/openshift-mcp-server-rhel9`), pulled
with the credentials in `sno_pull_secret_path`. Newer upstream builds call the
monitoring toolset `metrics` instead and refuse to start on `observability` (and
the other way round), so if you change `sno_mcp_image`, change
`sno_mcp_toolsets` with it — the config file follows whichever name is listed.
Generated files land in `~/sno-lab/mcp/`; `secret.yaml` there is mode `0600`
because it embeds cluster credentials.

Re-running is safe: the pod is only restarted when the manifest, the kubeconfig
secret, or the pod's running state actually changed. Individual stages can be
run alone with `--tags rbac,kubeconfig,hosts,deploy,verify`.

Adjust `sno_mcp_port`, `sno_mcp_image` and `sno_mcp_toolsets` in `vars.yml` as
needed. Port 8082 is the default because 8080 collides so often.

## Verification

After installation, verify cluster health and console reachability with the included test script:

```bash
bash test/test-console.sh
```

This checks:
- Bastion IP resolves from the `bastion_ip` OpenTofu output
- `oc` and `openshift-install` binaries on the bastion
- Node status (`Ready`)
- Cluster version and all cluster operators (`Available`)
- nginx status and web console HTTP reachability (if `03-expose-console.yml` was run)
- dnsmasq wildcard DNS resolution (if `03-expose-console.yml` was run)
- Prints LAN client resolver setup instructions and the `kubeadmin` password

### Full lifecycle test

`test/cycle-test.sh` runs create → verify → destroy unattended and prints a
per-phase duration table. Use it to prove a change end-to-end rather than
eyeballing a single playbook run.

```bash
./test/cycle-test.sh --preflight-only   # environment checks only, creates nothing
./test/cycle-test.sh                    # one full cycle (1.5-2.5 h)
./test/cycle-test.sh -n 3               # three back-to-back cycles
./test/cycle-test.sh --keep             # create + verify, skip the teardown
```

Preflight alone is worth running before any long job: it checks the tool
chain, passwordless sudo, libvirt reachability, the pull secret, free
memory/disk, a conflicting `default` pool, and leftovers from a prior run.

> Phase logs land in `~/sno-cycle-logs/<timestamp>/`. The console-check log
> contains the **kubeadmin password**, so the directory is created mode 0700 —
> do not paste raw logs anywhere shared.

## Teardown

```bash
ansible-playbook 99-destroy-all.yml
```

This runs `tofu destroy` and then sweeps up by hand: `virsh undefine` for
anything the state no longer knows about, removal of `sno_base_dir`, the
nginx console config (rebuilt for any clusters that remain), and the `/etc/hosts` entries the playbooks added. The
manual sweep matters because a lost or partial state file would otherwise
leave orphaned domains and networks behind.

## Running on AWS (blank account)

No suitable physical host? `00-aws-host.yml` builds one on AWS: a single EC2
instance with **nested virtualization**, in a VPC of its own, and then runs the
normal playbooks *on that instance*. The libvirt layout (bastion VM, master VM,
NAT networks) is exactly the same — the EC2 instance simply takes the place of
your Fedora/RHEL box, so 01–99 are shared unchanged.

```
workstation ──(tofu, AWS API)──▶ VPC / subnet / IGW / SG / EC2 (m8i, nested KVM) / EIP
            ──(ssh, Ansible)───▶ EC2: libvirt + 01-infra-bastion.yml → 02 → 03 …
```

Requirements on the workstation (Linux or macOS): `ansible-core`, `tofu`, AWS
credentials, and the pull secret. Settings live under "AWS host" at the end of
`vars.yml` (`sno_aws_region`, `sno_aws_instance_type`, …).

**Credentials.** Keep the access key in a named profile rather than in the
environment or in `vars.yml` (which `00` copies to the instance):

```bash
aws configure --profile my-lab     # or write ~/.aws/credentials by hand
```

and set `sno_aws_profile: my-lab`. It is written into the provider block of
the generated `host.tf`, so `00` and `99-aws-destroy-host.yml` always talk to
the same account. Left empty, the standard chain applies (`AWS_PROFILE`,
`AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`, `aws-vault exec … --`, SSO).
Only the workstation needs credentials — the instance gets none.

```bash
ansible-galaxy collection install -r requirements.yml

# Create the instance and bootstrap it as a libvirt host (~3 min)
ansible-playbook 00-aws-host.yml

# Either install from the instance …
ssh -F ~/sno-aws/ssh_config sno01-lab-host
cd ~/sno-auto-builder
ansible-playbook 01-infra-bastion.yml 02-create-sno-cluster.yml 03-expose-console.yml

# … or let 00 drive it unattended
ansible-playbook 00-aws-host.yml \
  -e '{"sno_aws_run_playbooks": ["01-infra-bastion.yml", "02-create-sno-cluster.yml", "03-expose-console.yml"]}'

# Overrides for those runs go in sno_aws_run_extra_vars — a plain -e given to
# 00 stays on the workstation, and the instance reads only its vars.yml copy
ansible-playbook 00-aws-host.yml -e sno_aws_instance_type=r8i.4xlarge \
  -e '{"sno_aws_run_playbooks": ["01-infra-bastion.yml", "02-create-sno-cluster.yml"],
       "sno_aws_run_extra_vars": {"sno_topology": "compact"}}'

# Delete every AWS resource (the cluster goes with the instance)
ansible-playbook 99-aws-destroy-host.yml
```

- **Instance type.** Nested virtualization works on C8i/M8i/R8i (and since
  2026-06 on C7i/M7i/R7i and others); it must also be switched on per
  instance, which the manifest does (`cpu_options { nested_virtualization =
  "enabled" }`). The default `m8i.4xlarge` (16 vCPU / 64 GiB) fits SNO with room
  to spare. For `sno_topology: compact` use `r8i.4xlarge` (128 GiB) — on
  64 GiB it depends on KSM, as on a physical host. `00` fails early if
  `/dev/kvm` is missing.
- **Host OS is CentOS Stream 10.** CentOS Stream 9's ansible-core (2.14) is
  older than the collections in `requirements.yml` accept (2.16+); `00`
  asserts the version if you point `sno_aws_ami_id` at another image.
- **Measured** (ap-northeast-1, `m8i.4xlarge`, OCP 5.0.4): `00` 2 min 49 s,
  `01` ~5 min, `02` 44 min (bootstrap 12, install-complete 32), `03` 9 s.
  On `r8i.4xlarge`, compact took 39 min in `02` (KSM not needed on 128 GiB),
  and a disconnected 5.0.1 SNO took 18 min in `01` (14 of them mirroring) and
  38 min in `02`, using 66 GB of disk —
  see [VERIFICATION-NOTES-AWS.md](VERIFICATION-NOTES-AWS.md).
- **Disconnected on AWS.** Pass `sno_disconnected`, `sno_cluster_version`
  (equal to `sno_mirror_max_version`) and a larger `sno_bastion_disk_size`
  through `sno_aws_run_extra_vars`; the default 300 GB root volume is enough.
- **Cost.** The instance, its 300 GB gp3 root volume and the Elastic IP bill
  while they exist. Run `99-aws-destroy-host.yml` when you are done.
- **Access is limited to your own IP.** The security group allows 22, 80, 443
  and 6443 only from `sno_aws_allowed_cidrs` — by default this workstation's
  current public address. Re-run `00` after your address changes.
- **Console / `oc` from the workstation.** After `03`, add
  `~/sno-aws/hosts-entries.txt` (Elastic IP → console/oauth/api names) to
  `/etc/hosts`. Re-running `00` after `02` fetches the kubeconfig to
  `~/sno-aws/kubeconfig`; the API is reached through `03`'s nginx on 6443.
- **The instance's copy of the repo is overwritten by each `00` run** from
  the workstation's copy — edit `vars.yml` on the workstation. If it contains
  vault-encrypted values, pass the vault password on the instance as usual.
- **Do not delete `~/sno-aws` by hand**: it holds the OpenTofu state. `99-aws-destroy-host.yml`
  removes it only after the state is verifiably empty.

## Scaling Up

If you have more resources, increase the SNO master allocation in `vars.yml` for better workload capacity:

```yaml
sno_master_vcpu: 16       # more vCPUs for heavier workloads
sno_master_memory: 32     # GB — more RAM for running more pods
sno_master_disk_size: 200 # more disk for persistent volumes
```

The bastion VM (DNS, proxy, HAProxy, NFS, chrony) is lightweight and rarely needs more than the default 2 vCPU / 4 GB.

## Compact HA cluster and day-2 workers

SNO cannot exercise anything that needs more than one control-plane node: etcd
quorum, HA API and ingress, MachineConfig rolling updates, node drain and
reboot, multi-node scheduling. `sno_topology: compact` installs a three-node
compact cluster instead — three schedulable masters (`controlPlane.replicas: 3`,
`compute.replicas: 0`) — and `06-add-worker.yml` grows it into a multi-node
cluster with dedicated workers once it is steady.

A five-node day-0 install (3 masters + 2 workers) would allocate 66–74 GB
(8–12 GB workers; 74 GB with the default `sno_worker_memory: 12`) and pull
images on all five nodes at once, which on a 64 GB host means swapping and
etcd timeouts. Starting compact and adding workers later avoids both.

| VM | vCPU | RAM | Disk |
|---|---|---|---|
| bastion | 2 | 2 GB (4 GB if disconnected) | 20 GB |
| master × 3 | 4 | 16 GB | 100 GB thin qcow2 |
| **day-0 total** | **14** | **50 GB** | ~90–115 GB actually used |
| worker × 1–2 (day 2) | 4 | 12 GB | 100 GB thin qcow2 |

4 vCPU / 16 GB / 100 GB is the Agent installer's control-plane floor, not the
8 vCPU / 120 GB it recommends. Override with `sno_compact_master_*`.

### KSM

The three masters run the same RHCOS image, and kernel same-page merging
typically saves 25–40 % of their memory (~30–38 GB RSS for the 50 GB
allocated). That is what makes the topology fit a 64 GB host. `01` reads
`/sys/kernel/mm/ksm/run` and warns when it is off; `sno_enable_ksm: true`
lets it switch KSM on instead. Either way that is not persistent — to keep it
across reboots:

```bash
sudo systemctl enable --now ksm ksmtuned   # where these units exist (RHEL: qemu-kvm-common)
# or: echo 1 | sudo tee /sys/kernel/mm/ksm/run   (until next boot)
```

### Usage

```yaml
# vars.yml
sno_topology: "compact"
```

```bash
ansible-playbook 01-infra-bastion.yml
ansible-playbook 02-create-sno-cluster.yml
```

The masters come from `sno_master_nodes` (master0 keeps `sno_master_ip` /
`sno_master_mac`; master1 and master2 default to `.11` / `.12`). master0 is the
rendezvous host. The bastion resolves all three and its HAProxy balances API
(6443), machine-config (22623) and ingress (80/443) across them — platform
`none` requires exactly that external DNS and load balancer. Both master
layouts (`single`, `baremetal`) work; in `baremetal` each master needs its own
`nics`. `05-baremetal-day2.yml` stays SNO-only.

### Adding workers

```bash
ansible-playbook 06-add-worker.yml
```

`06` builds a node ISO per worker with `oc adm node-image create`, boots one VM
per worker, adds each to the bastion's DNS and — so routers that move onto a
worker stay reachable — to HAProxy's 80/443 backends
(`sno_worker_haproxy_ingress`). It works on SNO and compact clusters, in either
layout. Every worker in `sno_workers` is processed, each with its own asset
directory (`sno_worker_dir/<name>/`), OpenTofu file and targeted apply, so
adding `worker1` to the list later leaves `worker0` untouched:

```yaml
sno_workers:
  - name: "{{ sno_worker_name }}"
    ip: "{{ sno_worker_ip }}"
    nics: "{{ sno_worker_nics }}"
    mgmt_vlan_ip: "{{ sno_mgmt_vlan_worker_ip }}"
  - name: worker1
    ip: "192.168.10.21"
    nics:
      - {name: eno1, mac: "52:54:00:26:a1:50", network: sno}
      - {name: eno2, mac: "52:54:00:26:a1:51", network: sno}
      - {name: eno3, mac: "52:54:00:26:a1:52", network: storage}
    mgmt_vlan_ip: "192.168.120.21"
```

In layout `single` a worker uses only its first `network: sno` NIC. CSRs are
left for you to approve (`oc get csr`, `oc adm certificate approve`) unless
`sno_worker_approve_csrs: true`.

A worker created by an older `06` (assets directly in `sno_worker_dir`) gets a
fresh ISO in its own directory on the next run, and its domain is replaced once
because the ISO path changed. It keeps its root volume and boots from disk, so
this costs a reboot, not a reinstall.

## OpenShift AI

`07-openshift-ai.yml` installs **Red Hat OpenShift AI (RHOAI) 3.x** on the
cluster built by `01`/`02`. Connected installs only.

What it sets up, in this order:

| Stage (tag) | What | Why |
| --- | --- | --- |
| `preflight` | live OCP version and node size | RHOAI 3.4 supports OCP 4.19–4.20 only (4.19.9+) |
| `idp` | htpasswd provider, `sno_rhoai_admin_user` as cluster-admin and in `rhods-admins` | `kubeadmin` cannot use RHOAI. Done **before** RHOAI: on 3.4 an IdP added later sends the dashboard into a redirect loop ([solution 7143894](https://access.redhat.com/solutions/7143894)) |
| `lvms` | LVMS Operator + `LVMCluster` → default StorageClass `lvms-vg1` | the RHOAI Operator requires a default dynamic StorageClass |
| `s3` | SeaweedFS (S3 API) + bucket in `rhoai-s3` | connections / pipelines / model storage need S3 |
| `rhoai` | `rhods-operator` subscription | channel is checked against the catalog first |
| `dsc` | `DataScienceCluster` (v2) with `sno_rhoai_components` Managed, everything else Removed | default: dashboard + workbenches |
| `demo` | project `rhoai-demo` with an S3 connection | attach it to a workbench from the dashboard |
| `verify` | DSC Ready, `kube-auth-proxy` restart, dashboard URL | |

### Sizing — read this first

RHOAI documents **32 CPUs / 128 GiB** for a single-node cluster. A
16-thread / 64 GB host cannot meet that; running below it is **not a
supported configuration**. The playbook checks the node against a lab floor
instead (`sno_rhoai_min_cpu` / `sno_rhoai_min_memory_gib`, 12 / 40 GiB) and
enables only the dashboard and workbenches by default. There is no supported
accelerator on such a host (integrated GPUs are not covered by the AMD GPU
Operator), so anything model-related runs on CPU.

### Configuration

```yaml
# vars.yml
sno_cluster_version: "4.20.42"     # NOT "stable" — that is 5.x, which RHOAI 3.4 does not support
sno_master_vcpu: 14
sno_master_memory: 48
sno_master_lvms_disk_size: 100     # second disk for LVMS (layout "single")
sno_rhoai_enabled: true
sno_rhoai_admin_password: "..."    # ansible-vault
sno_rhoai_s3_secret_key: "..."     # ansible-vault
```

With `sno_rhoai_enabled: true`, `01-infra-bastion.yml` refuses to start
unless the version and the LVMS disk are right, so a wrong pin fails in
seconds rather than after the two-hour install. With the `baremetal` layout,
LVMS uses `data1` from `sno_master_disks` instead of an extra disk.

The host needs `htpasswd` (`dnf install httpd-tools` / `apt install apache2-utils`).

### Usage

```bash
ansible-playbook 01-infra-bastion.yml
ansible-playbook 02-create-sno-cluster.yml
ansible-playbook 03-expose-console.yml      # dashboard from the LAN
ansible-playbook 07-openshift-ai.yml        # ~20–30 min

# Re-run one stage
ansible-playbook 07-openshift-ai.yml --tags dsc
```

To enable more components later, add them to `sno_rhoai_components` and run
`--tags dsc`. `kserve` also needs the cert-manager Operator, and
`kueue`/`ray`/`trainingoperator` need the Kueue and cert-manager Operators —
`07` does not install those.

The dashboard is exposed through an OpenShift Route (RHOAI 3.2+ default
`ingressMode: OcpRoute`), so no MetalLB is needed; it lives under the same
`*.apps` wildcard the console uses, which `03-expose-console.yml` already
forwards.

### Why SeaweedFS and not MinIO

MinIO's images are no longer anonymously pullable (`quay.io/minio/minio` and
`docker.io/minio/minio` both refuse). SeaweedFS is Apache-2.0, one image, and
serves S3 on port 8333: in-cluster endpoint
`http://seaweedfs.rhoai-s3.svc:8333`, and an edge Route `s3` for the host.

## Disconnected installs

By default the cluster is **connected**: it reaches quay.io through the squid
proxy on the bastion. Setting `sno_disconnected: true` in `vars.yml` switches to
a **disconnected** install instead — a registry on the bastion serves the
mirrored release payload, the proxy block disappears from `install-config.yaml`,
and the SNO node talks to nothing but the bastion.

The *host* still needs internet. It is what runs `oc-mirror`; it is the cluster
that is cut off. That covers the usual "the cluster must not egress" requirement
without the extra machinery of a fully air-gapped build host (local dnf repos,
media handoff, offline collections) — see the note at the end of this section.

The cut-off is enforced, not just configured: the cluster network
(`sno_network`) switches from libvirt NAT to an **isolated** network, so the
node has no route off the bridge at all. Without that it could still reach
quay.io directly, and an image missing from the mirror would be pulled from
upstream instead of failing the install — the lab would look disconnected
while proving nothing. The host keeps its address on that bridge, so `02`'s
`wait-for` and the `03` proxy reach the VIPs as before. Flipping
`sno_disconnected` on an existing lab makes OpenTofu replace that network, so
tear down first.

```yaml
# vars.yml
sno_disconnected: true
sno_cluster_version: "5.0.1"         # must equal sno_mirror_max_version
sno_bastion_disk_size: 100     # the mirrored payload lands on the bastion
sno_mirror_channel: "stable-5.0"
sno_mirror_min_version: "5.0.1"
sno_mirror_max_version: "5.0.1"
sno_mirror_registry_password: "..."   # ansible-vault this
```

**`sno_cluster_version` is not optional here.** It selects the
`openshift-install` binary that builds the agent ISO, and the node installs
whatever that binary resolves to. Leave it at the default `stable` while the
mirror is pinned to 5.0.1 and the node asks the registry for a release that
was never pushed: the install fails ~an hour in with `manifest unknown`, then
falls back to quay.io, which it cannot reach
([solution 7111547](https://access.redhat.com/solutions/7111547)). A stream
with the right minor is not enough either — `stable-5.0` resolves to the
newest 5.0.z, not to 5.0.1 — so pin the exact version. A preflight assert
requires `sno_cluster_version` to equal `sno_mirror_max_version` and stops the
run in seconds otherwise. The host also
needs ≥ `sno_mirror_min_host_disk` (60 GB) free under `sno_base_dir` for
`oc-mirror`'s workspace and cache; that is checked as well.

Then run `01-infra-bastion.yml` as usual — the mirror stages are part of it:

1. **Preflight and PKI** (`tasks/mirror-ca.yml`, localhost) — asserts the
   bastion disk is big enough and the release range is pinned, generates a CA
   and a server certificate for the registry, and merges the mirror credentials
   into a copy of your pull secret.
2. **Registry** (`tasks/mirror-registry.yml`, bastion) — runs
   `quay.io/libpod/registry:2.8.2` as a Quadlet unit on port **8443** (443 is
   already HAProxy's), with TLS and htpasswd auth, and verifies it answers
   `401` over HTTPS.
3. **Mirroring** (`tasks/mirror-content.yml`, localhost) — trusts the CA,
   downloads `oc-mirror`, renders the `ImageSetConfiguration`, and mirrors the
   payload straight into the bastion registry.

`install-config.yaml` then gets `imageDigestSources`, `additionalTrustBundle`
and `additionalTrustBundlePolicy: Always`, and the agent ISO is built from the
mirrored payload.

**OpenShift 5.x notes.** Two things differ from 4.x, and both are handled:

- 5.0 publishes no `oc-mirror.tar.gz` on mirror.openshift.com, so `oc-mirror`
  comes from `sno_oc_mirror_version` (default `stable-4.22`) rather than from
  `sno_cluster_version`. That build mirrors a 5.0 payload fine.
- 5.x component images live in `ocp-v5.0-art-dev`, not `ocp-v4.0-art-dev`.
  `sno_mirror_image_sources` derives the repository from
  `sno_mirror_max_version`, and after mirroring, a check compares it with the
  `ImageDigestMirrorSet` oc-mirror generated, so a gap stops `01` instead of
  surfacing an hour into `02`.

**Budget for it.** Mirroring pulls roughly 20 GB and pushes it to the bastion,
so a first run adds **30–60 minutes** to playbook `01` depending on your link,
and the bastion needs **≥ 100 GB** of disk. The volume is thin-provisioned
qcow2, so the unused space costs nothing — but raising
`sno_bastion_disk_size` on an *existing* lab makes OpenTofu replace the bastion
volume. Set it before the first run, or tear down first.

**Mirroring operators.** To mirror operators as well, fill in `sno_mirror_operators` — and **pin every
package to one channel and version**:

```yaml
sno_mirror_operators:
  - catalog: registry.redhat.io/redhat/redhat-operator-index:v5.0
    packages:
      - name: local-storage-operator
        channels:
          - name: stable              # the package's DEFAULT CHANNEL
            minVersion: "<version>"   # the head's version (see below); the
            maxVersion: "<version>"   # same in both = just the head
```

With oc-mirror v2, a package listed **without `channels`** mirrors the head of
**every** channel, not just the default one, and a catalog listed without
`packages` mirrors the whole index. For packages with long channel histories
that adds up fast: eight packages from `redhat-operator-index:v5.0`
(rhacs-operator, cluster-logging, loki-operator, openshift-pipelines-operator-rh,
openshift-gitops-operator, rhtas-operator, rhdh, devspaces) came to 643 images
and filled a 236 GB cache when listed by name, against 124 images and a
53.7 GB archive when each was pinned to its default-channel head.
rhacs-operator alone contributed ~240 images (rhacs-3.62 … rhacs-5.0).

To find a package's default channel and its head, fetch `oc-mirror` yourself —
`01` only downloads it in its mirroring stage, after you have set the pins —
and point it at your pull secret through a private scratch `XDG_RUNTIME_DIR`,
so your own `$XDG_RUNTIME_DIR/containers/auth.json` is left alone. `oc-mirror`
links against `libgpgme.so.11`, which `01` would otherwise install for you:

```bash
sudo dnf install -y 'libgpgme.so.11()(64bit)'   # Fedora 44+: compat-gpgme124; Ubuntu: libgpgme11
d=$(mktemp -d) && mkdir "$d/containers"
curl -fsSL https://mirror.openshift.com/pub/openshift-v4/x86_64/clients/ocp/stable-4.22/oc-mirror.tar.gz \
  | tar xz -C "$d" oc-mirror && chmod +x "$d/oc-mirror"   # stable-4.22 = sno_oc_mirror_version
install -m 0600 ~/openshift-pull-secret/openshift-pull-secret.txt "$d/containers/auth.json"  # sno_pull_secret_path
ocm() { XDG_RUNTIME_DIR=$d "$d/oc-mirror" list operators --v1 \
          --catalog registry.redhat.io/redhat/redhat-operator-index:v5.0 "$@"; }
ocm --package local-storage-operator                    # default channel + head bundle
ocm --package local-storage-operator --channel stable   # versions in that channel
rm -rf "$d"
```

```
PACKAGE                 CHANNEL  HEAD
local-storage-operator  stable   local-storage-operator.v5.0.0-202611250233

VERSIONS
5.0.0-202610271435
5.0.0-202611030132
5.0.0-202611250233
```

`HEAD` is a bundle *name*, and bundle names do not follow one pattern
(`local-storage-operator.v5.0.0-…`, but `costmanagement-metrics-operator.4.5.1`).
Take the version from the `--channel` list instead — the entry the `HEAD` name
ends with (`5.0.0-202611250233` here) — and use it for both `minVersion` and
`maxVersion`. That list is **not** sorted, so do not just take its last line.
(`--v1` only selects the listing code path; the mirror itself still runs
oc-mirror v2. Once `01` has run, a copy of the binary is at
`<sno_mirror_dir>/oc-mirror`.)

`01` prints a warning for every unpinned package or whole catalog; set
`sno_mirror_require_pinned_operators: true` to make it a failure. Size the
disks for what you pin, too: `sno_mirror_min_host_disk` (60 GB) and
`sno_mirror_min_bastion_disk` (100 GB) cover the release payload only.

Teardown needs nothing extra: the registry goes with the bastion VM, and
`99-destroy-all.yml` removes the host's `/etc/hosts` entry and both copies of
the mirror CA (the `certs.d` one and the system trust anchor) whether or not
`sno_disconnected` is still set. `oc-mirror`'s cache is pinned under
`sno_mirror_dir` with `--cache-dir` rather than left in `$HOME`, where it
would survive the lab unnoticed — it is not cleaned up after a run.

**If image pulls still fail on the node**, check
`<sno_mirror_dir>/working-dir/cluster-resources/idms-oc-mirror.yaml`
against the `imageDigestSources` in `install-config.yaml` — that file is
authoritative. There is also a known installer issue where
`imageDigestSources` does not reach the node's `/etc/containers/registries.conf`
and it pulls from the upstream registry instead
([solution 7081644](https://access.redhat.com/solutions/7081644),
OCPBUGS-36780); `imageContentSources` is the fallback, at the price of a
deprecation warning.

**Two cluster settings are applied at install time**, because both would
otherwise keep calling registry.redhat.io from an isolated network: the Cluster
Samples Operator starts as `Removed`, and the default OperatorHub catalogs are
disabled (`disableAllDefaultSources: true`, the step Red Hat's
restricted-network docs have you do by hand after install).

**A third is applied after install.** On OCP 5.x (and 4.18+),
`disableAllDefaultSources` removes the default OLM v0 `CatalogSource`s only;
the OLM v1 `ClusterCatalog`s (`openshift-redhat-operators`,
`openshift-certified-operators`, `openshift-community-operators`) stay and
keep retrying registry.redhat.io. The cluster creates those itself, so they
cannot be set from the ISO: `02` patches them to
`spec.availabilityMode: Unavailable` once the install completes. The cluster
does not reset it: its operator only owns the catalogs' `source` and
`priority`.

**Mirrored operators: set `sno_mirror_apply_cluster_resources: true`.**
`sno_mirror_operators` fills the registry, but what makes the catalog usable —
and, with the defaults disabled, the only catalog the cluster has — is written
to `<sno_mirror_dir>/working-dir/cluster-resources/`:

| File | What it is |
|---|---|
| `idms-oc-mirror.yaml`, `itms-oc-mirror.yaml` | operator image mirror sets |
| `cs-*.yaml` | `CatalogSource` (OLM v0) |
| `cc-*.yaml` | `ClusterCatalog` (OLM v1, new in 5.x output) |
| `signature-configmap.yaml` | release signatures, for upgrades from the mirror |
| `updateService.yaml` | only with `sno_mirror_graph`; **not** applied (needs the OSUS operator) |

With the flag on, `02` copies them to the bastion, applies them in that order
at the end of the run, and waits up to `sno_mirror_catalog_timeout` for each
`CatalogSource` to report `READY` and each `ClusterCatalog` to be `Serving`.
With it off (the default) nothing changes: `oc apply -f` them yourself. The
release payload needs none of this — `imageDigestSources` in
`install-config.yaml` covers it.

> **Not covered: a fully air-gapped build host.** This path assumes the host can
> reach quay.io, mirror.openshift.com and the CentOS repos. Running the whole
> thing with no internet at all additionally needs a local dnf repository, an
> offline cloud image, pre-fetched OpenTofu providers and Ansible collections,
> and a two-sided `oc-mirror` (`file://` archive on the connected side, push on
> the other). That is a different project shape, not a flag.

## Comparison with OpenShift Local (CRC)

See the [comparison table at the top](#why-not-crc-openshift-local) for a side-by-side summary.

[OpenShift Local](https://developers.redhat.com/products/openshift-local/overview) is the easiest way to run OpenShift on a laptop. **Use this project if you need a production-like SNO environment** — edge deployment testing, proxy/air-gap scenarios, or validating configs before deploying on real hardware.

## Installation Method: Agent-based Installer

ISO generation and installation monitoring are handled directly by `openshift-install` — no external Ansible collections beyond `ansible.posix` are required.

| Step | Command |
|---|---|
| ISO generation | `openshift-install agent create image --dir <manifests>` |
| Bootstrap monitoring | `openshift-install agent wait-for bootstrap-complete` |
| Install monitoring | `openshift-install agent wait-for install-complete` |

This project provides the cluster-specific configuration (`install-config.yaml.j2`, `agent-config.yaml.j2`) and the libvirt infrastructure (bastion VM, networks, SNO master VM).

**Official documentation:**
- [Installing on a single node (SNO)](https://docs.redhat.com/en/documentation/openshift_container_platform/5.0/html-single/installing_on_a_single_node/index)
- [Agent-based Installer](https://docs.redhat.com/en/documentation/openshift_container_platform/5.0/html-single/installing_an_on-premise_cluster_with_the_agent-based_installer/index)

```
Host (localhost)
  install-config.yaml.j2 ──render──► install-config.yaml ──┐
  agent-config.yaml.j2   ──render──► agent-config.yaml   ──┤
                                                             ▼
                                     openshift-install agent create image
                                                             │
                                                             ▼
                                                    agent.x86_64.iso
                                                             │
                                                          boot
                                                             ▼
                                              SNO master VM (RHCOS)
                                               ├─ discovers hardware
                                               ├─ writes RHCOS to disk
                                               └─ bootstraps OpenShift
                                                             │
                                     openshift-install agent wait-for
                                      (bootstrap-complete / install-complete)
                                                             │
                                               SNO master running
                                               etcd · kube-apiserver
                                               kubelet · OVN · …
```

```
Host (Fedora / RHEL / CentOS Stream / Ubuntu + libvirt)
  ├─ bastion VM (CentOS Stream)   <DHCP> / 192.168.10.2
  │    dnsmasq · squid · HAProxy · NFS · chrony · oc · openshift-install
  └─ SNO master VM (RHCOS)        192.168.10.10
       control-plane · etcd · ingress · kubelet … all on one node

Networks
  default_network   192.168.222.0/24  NAT  host ↔ bastion (management, DHCP)
  sno01_network     192.168.10.0/24   NAT  bastion ↔ master (cluster L2, static)

VIPs on the bastion cluster NIC: 192.168.10.100 (API) · 192.168.10.101 (ingress)
```

## License

This project is licensed under the [MIT License](LICENSE).
