# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What This Repo Does

Automates deployment of **OpenShift Single Node (SNO)** on a Fedora/RHEL/CentOS Stream/Ubuntu host using Ansible + OpenTofu + libvirt/KVM. Two VMs are provisioned: a bastion (CentOS Stream) and an SNO master (RHCOS).

## Running the Playbooks

```bash
# Install Ansible collection dependency first
ansible-galaxy collection install -r requirements.yml

# Step 1: provision libvirt infra + bastion VM, generate Agent ISO (~5 min)
ansible-playbook 01-infra-bastion.yml

# Step 2: boot SNO master VM from the Agent ISO (installation takes 60–120 min)
ansible-playbook 02-create-sno-cluster.yml

# Optional: expose the OCP web console via nginx stream proxy on the host
ansible-playbook 03-expose-console.yml

# Optional: run openshift-mcp-server on the host, pointed at the cluster
ansible-playbook 04-deploy-mcp-server.yml

# Optional: Red Hat OpenShift AI on the cluster (needs sno_rhoai_enabled: true
# from the start — 01 asserts the OCP version and the LVMS disk)
ansible-playbook 07-openshift-ai.yml

# Tear everything down
ansible-playbook 99-destroy-all.yml

# Optional, from a workstation: build the lab host itself on AWS, run 01-99
# there, and delete it again
ansible-playbook 00-aws-host.yml
ansible-playbook 99-aws-destroy-host.yml
```

`04-deploy-mcp-server.yml` is tagged so its stages can run on their own:
`rbac` (ServiceAccount + bindings), `kubeconfig` (token → kubeconfig →
`secret.yaml`), `hosts` (the `/etc/hosts` block), `deploy` (render + `podman
kube play` + verify), and `verify` alone to re-check a live deployment.

## Ansible configuration

`ansible.cfg` at the repo root is picked up automatically when running from there:

- `result_format = yaml` — ansible-core's native YAML output. Do **not** switch this to `stdout_callback = yaml`; that resolves to the deprecated `community.general.yaml` callback, which raises `TypeError: function() argument 'code' must be code, not str` on recent Python.
- `callbacks_enabled = ansible.posix.profile_tasks` — per-task timings. This makes `ansible.posix` a dependency of *every* playbook, not just `03`/`99`, so `ansible-galaxy collection install -r requirements.yml` must run first.
- `localhost_warning = False`, `interpreter_python = auto_silent`, `force_handlers = True`, `pipelining = True`.

`requirements.yml` installs each collection from its upstream git repository, pinned to the commit of a release tag, so installing never depends on galaxy.ansible.com and needs `git` on the machine (CI, the mock-host image and `00`'s instance all have it). Keep the pins as commit SHAs with the tag in a comment, and check that a new version still declares no collection `dependencies` — those would be resolved through Galaxy again.

## Linting and tests

CI uses `ansible-lint` (GitHub Actions, `ansible/ansible-lint@v25`). The repo passes the **production** profile, so keep it that way:

```bash
ansible-lint --profile production
```

There is no unit test suite. The other checks are `shellcheck` on the two scripts in `test/` (not in CI), and the scripts themselves, which need a *live* lab — see below.

## Local verification before pushing

Reproduce the full CI suite locally before pushing (mirrors `lint.yml` + `test.yml`):

```bash
# 1. Lint (pip install --user ansible-lint if the command is missing)
ansible-lint --profile production

# 1b. Shell scripts (not in CI, but keep them clean)
shellcheck test/test-console.sh test/cycle-test.sh test/mock-run.sh test/mock-run-host.sh

# 2. Syntax-check all playbooks
ansible-playbook --syntax-check -i test/inventory \
  01-infra-bastion.yml 02-create-sno-cluster.yml 03-expose-console.yml 07-openshift-ai.yml 99-destroy-all.yml

# 3. Render templates with default vars, then validate the generated .tf
ansible-playbook test-render.yml          # writes to /tmp/sno-rendered
cd /tmp/sno-rendered && tofu init -backend=false && tofu validate && tofu fmt -check -diff
```

`test-render.yml` (repo root) renders `infra.tf.j2`, `bastion.tf.j2`, `master.tf.j2`, `install-config.yaml.j2`, and `agent-config.yaml.j2` — no libvirt or VMs needed, so this is safe to run anywhere.

## Mocked end-to-end run (task coverage)

`test/mock-run.sh` runs `01` and `02` to completion against shims in `test/mock-bin/` (`tofu`, `virsh`, `semanage`, `restorecon`, `openshift-install`, plus `oc` and `htpasswd` for `07`). It exists because **`--check` is nearly useless here**: every `command` task is skipped in check mode, so the facts the playbooks register come back empty and the run dies at the first assert — `01` reaches 8 of its 35 tasks, `02` reaches 3 of 16. With the shims on `PATH` the registers are real, `when:` branches evaluate, and `get_url`/`unarchive` actually run against a `file://` tarball built from the fake installer.

```bash
podman run --rm -v "$PWD":/repo:Z -w /repo fedora:44 bash -c \
  'dnf install -y ansible-core git tar openssh-server openssh-clients sshpass openssl "libgpgme.so.11()(64bit)" && \
   ansible-galaxy collection install -r requirements.yml && ./test/mock-run.sh'
```

- **It refuses to run outside a container or CI** unless given `--force`: `02` appends to `/etc/hosts` and the bastion plays create a local user. Keep that guard.
- `HOME` is redirected into the scratch workspace so the fake pull secret never lands in the caller's home directory.
- The script stands up a real `sshd` on `127.0.0.1:22` and a local `redhat` account so the `hosts: bastion_server` plays run; the mock `tofu output -raw bastion_ip` returns `127.0.0.1` to match. Without a usable `sshd` it falls back to `--limit localhost` plus a bare TCP listener on port 22 (which `wait_for` still needs) and the bastion plays are skipped.
- It pre-creates `/etc/helper_node_setup_info` so the bastion block takes its documented idempotency-guard path instead of actually running `helper_node.sh`.
- Two phases run `01` with a `sno01_bastion0` domain present (`MOCK_VIRSH_DOMAINS`): once absent from the mocked state (`MOCK_TOFU_STATE`), where `01` must undefine it, and once tracked, where it must not.
- The last phase is a **negative test**: `MOCK_TOFU_OUTPUT_MISSING=1` makes the mock reproduce the documented gotcha — a missing output warns on *stdout* and exits 0 — and the script asserts that `01` fails at `Assert the bastion received a DHCP lease`. That is the regression test for the IPv4-shape validation; check mode can never reach it.
- **`06-add-worker.yml`** runs next against 01/02's `sno_tf_dir` (the fake client tarball ships `test/mock-bin/oc`, which `06` runs from there and which writes the node ISO for `adm node-image create`). `01`'s `oc` is removed first so `06`'s own download from `sno_client_url` runs. Three phases: a first run (ISO built, its config recorded, `tofu apply` targeted at the worker only), a re-run (ISO must be reused) and `sno_worker_ip` changed (ISO must be rebuilt). `--limit localhost` skips the bastion play, which needs systemd.
- **`05-baremetal-day2.yml`** follows with `sno_master_layout=baremetal sno_disconnected=true` and a faked `mirror/working-dir/cluster-resources/` (IDMS, ITMS, a `cs-*` and a `cc-*` file). It asserts the manifests are applied **by name** — never the `cc-*` ClusterCatalog — that the NNCP selects the storage NIC by MAC, and that the iSCSI check ran; a negative run on the single layout must fail the layout assert. The bastion iSCSI-target play (nmcli/targetcli/dnf/firewalld) is skipped with `--limit localhost`.
- **`01` with `sno_disconnected=true`** runs last, in its own `sno_base_dir` (`$WORKDIR/disc`) and `--limit localhost` (`tasks/mirror-registry.yml` needs the bastion's systemd). `tasks/mirror-ca.yml` signs the registry PKI with real `openssl` and the localhost half of `tasks/mirror-content.yml` writes `/etc/hosts` and both CA trust stores for real. `test/mock-bin/oc-mirror` (fetched from `sno_oc_mirror_url` as a `file://` tarball) writes the `idms-oc-mirror.yaml` the real run leaves, with `ocp-v<major>.0-art-dev` taken from `--config`, and starts an HTTPS stand-in registry on the `docker://` port with the certificate mirror-ca just signed — so the tag check's `ca_path` verification and the IDMS-coverage assert are real. `sno_proxy_ip=127.0.0.1` makes the registry name and the cert SAN point at it; `MOCK_REGISTRY_PIDFILE` lets the trap stop it. The phase asserts the install-config (`imageDigestSources`, `additionalTrustBundlePolicy: Always`, no proxy), `mode = "none"` in `infra.tf`, the merged pull secret (0600), both trust stores, `umask 0022` and `--cache-dir` on the oc-mirror call, and the unpinned-operator warning. Negatives: an empty tag list (`MOCK_OC_MIRROR_NO_TAGS=1`), `sno_mirror_require_pinned_operators=true`, and `sno_cluster_version` ≠ `sno_mirror_max_version`. The container needs `openssl` and `libgpgme.so.11()(64bit)` (the latter because the playbook dnf-installs it). With the sshd stand-in it then runs **`02` disconnected** with `sno_mirror_apply_cluster_resources=true`, so `tasks/post-install-disconnected.yml` runs on the bastion as the bastion user: SSH sessions get neither the mock `PATH` nor `MOCK_LOG`, so the script installs a `/usr/local/bin/oc` wrapper pointing at the shim and its log. It asserts the three default ClusterCatalogs are patched `Unavailable` (and the absent `openshift-redhat-marketplace` is not), the oc-mirror resources are applied mirror sets → signature ConfigMap → catalogs with `updateService.yaml` left out, and both catalog waits run.
- After that it runs **`00-aws-host.yml`'s workstation play** (the tofu shim answers `output -json` with `127.0.0.1`; `--limit localhost` keeps out the instance play, which needs a real EC2 host), a pull secret without `quay.io` (must stop before `tofu apply`), **`99-aws-destroy-host.yml`** with state but no `host.tf` (must refuse and keep the state), a real destroy and a no-op destroy. Then **`07-openshift-ai.yml`** against `test/mock-bin/oc`: a fresh run (must patch OAuth once), a re-run with the provider present (`MOCK_OC_IDPS`, must not), and OCP 5.0.4 (`MOCK_OC_OCP_VERSION`, must fail the version assert).

### What the coverage number means

`callback_plugins/coverage_reporter.py` turns these runs into Cobertura XML for Codecov, one "line" per task. Three rules keep the number honest — keep them if you touch it:

- **A task is covered only when it ran on a host** (`v2_runner_on_ok` / `on_failed`; meta tasks on start). Counting the task-start event credited tasks every run skipped — the whole disconnected path, imported by `01` under `when: sno_disconnected`, looked covered without ever executing.
- **The denominator is product code only**: root-level playbooks except `test-*.yml`, plus `tasks/**`. The harnesses used to score themselves (~100 tasks at ~100%), and `tasks/*.yml` without an `import_tasks` line were not counted at all.
- **Task lines come from `yaml.compose`**, not a `- name:` regex: named blocks never fire a task event, static `import_*` lines never run, and the composed node's start line is what `task.get_path()` reports on every ansible-core version (`AnsibleLoader`/`ansible_pos` changed in 2.19).

The CI jobs upload separately and Codecov merges them by line. Uncovered by design: `00`'s instance play and the bastion plays of `05` and `06`. Not yet covered: the bastion-side registry task files (`mirror-registry`, `omr-registry`, `mirror-m2d2m`), which need the bastion's systemd.
- `sno_installer_url` (`vars.yml`) exists so this run can point `get_url` at a local file. It also lets a real deployment use an internal mirror — which must then also serve the release directory's `sha256sum.txt`: `01` (installer, client) and `tasks/mirror-content.yml` (oc-mirror) pass it as `get_url`'s `checksum`, so a changed `sno_cluster_version` or a stream that moved on downloads and re-extracts the binaries instead of keeping the first ones forever. The script writes a `sha256sum.txt` next to its fake tarballs and republishes the installer mid-run to assert the refresh.

`test/mock-run-host.sh` is the companion for `03`, `04` and `99`. Those need more than PATH shims — `03`/`99` drive systemd units and firewalld, and `04` talks to a Kubernetes API — so it runs inside the systemd image built from `test/Containerfile.mock-host`:

```bash
podman build -t sno-mock-host -f test/Containerfile.mock-host .
podman run -d --name sno-mock-host --systemd=always --cap-add=NET_ADMIN,NET_RAW \
  -v "$PWD":/repo:Z sno-mock-host
podman exec -w /repo sno-mock-host ansible-galaxy collection install -r requirements.yml
podman exec -w /repo sno-mock-host ./test/mock-run-host.sh
```

- **nginx, dnsmasq, firewalld and systemd are real** in that container — that is the point, since `03` is mostly about whether the generated nginx config loads.
- **Cluster access is faked by shadowing collections, not by editing the playbooks.** `test/mock-collections/` holds test doubles for `kubernetes.core.k8s`/`k8s_info` and `containers.podman.podman_pod`/`podman_pod_info`/`podman_secret`, and `ANSIBLE_COLLECTIONS_PATH` puts that directory ahead of the real ones. Note that variable *replaces* the default search path rather than extending it, so the script has to read the real paths out of `ansible-config dump` and append them — drop that and `03`/`99` lose `ansible.posix.firewalld`.
- `04` runs **before** `03` deliberately: its verification stubs listen on 443, which `03` then hands to the nginx stream proxy.
- The script generates a throwaway CA, signs a server certificate for the three monitoring-route names, and embeds that CA in the fake kubeconfig — so `04`'s `ca_path` verification is exercised for real rather than skipped. The CA needs explicit `basicConstraints`/`keyUsage` extensions or Python rejects it with `CA cert does not include key usage extension`.
- `sno_ingress_vip` is overridden to `127.0.0.1` so the `/etc/hosts` block `04` writes points at those stubs.
- `MOCK_LOG` lives **outside** `WORKDIR`, because `WORKDIR` is `sno_base_dir` and `99` deletes it — same reasoning as `test/cycle-test.sh`'s log directory.
- After `99` the script asserts that both `/etc/hosts` marker blocks, the nginx backend JSON, the nginx stream and HTTP configs and the dnsmasq config are gone. That is the executable form of the "markers must stay byte-identical" rule below; a rename in `03`/`04` without the matching change in `99` fails here.

## Verifying a live cluster

`test/test-console.sh` is the end-to-end check; it needs a running lab and is **not** part of CI.

```bash
./test/test-console.sh      # exits non-zero if any check fails
```

It reads the bastion IP from `tofu output -raw bastion_ip` (same source as the playbooks), SSHes in as the bastion user, and checks `oc`/`openshift-install`, node readiness, clusterversion, all ClusterOperators, nginx, and console HTTP reachability. It also prints the kubeadmin password, so avoid pasting its raw output into anything shared.

The console check passes `curl --resolve …:443:<host IP>` deliberately, even though `03-expose-console.yml` now manages the host's `/etc/hosts`: the check is about the proxy path, and it must give the same answer whether or not the resolver happens to be set up. Without `--resolve` it returned HTTP 000 against a perfectly healthy cluster. Keep it if you touch that check. Resolution is verified separately, as its own assertion.

## Full lifecycle cycle test

`test/cycle-test.sh` runs the whole lab lifecycle unattended — `01` → `02` → `03` → `test/test-console.sh` → `99` — and is the way to exercise create *and* teardown in one go.

```bash
./test/cycle-test.sh                  # one cycle
./test/cycle-test.sh -n 3             # three back-to-back cycles
./test/cycle-test.sh --no-console     # skip 03 and the console check
./test/cycle-test.sh --preflight-only # environment checks only, creates nothing
./test/cycle-test.sh --keep           # create + verify, skip 99
```

- Per-phase logs and a duration summary land in `~/sno-cycle-logs/<timestamp>/` (mode `0700` — the verify log contains the kubeadmin password). The log directory deliberately lives **outside** `sno_base_dir`, which `99` deletes.
- **Destroy guard:** `infra.tf.j2` names its libvirt pool literally `default` and `99-destroy-all.yml` undefines it by name, so an unattended teardown on a host with a stock `default` pool would destroy someone else's storage. The script runs the destroy phase only when `virsh pool-dumpxml default` points at `sno_pool_dir`, and checks the same in preflight. `99` itself now applies the same check to its `pool-destroy`/`pool-undefine` (so a hand-run `99` after a failed `01` no longer takes a stock pool with it), and `test/mock-run-host.sh` asserts both sides via `MOCK_VIRSH_POOL_PATH`. Keep both guards: the script's also stops the rest of the teardown.
- On failure the lab is **left running** for post-mortem and the loop stops; `--destroy-on-fail` overrides.
- Reference timing on a 60 GB / 8-core host: ~40 min total (01 ≈ 5½ min, 02 ≈ 35 min, 03 and 99 seconds each). The 60–120 min in this file and the README is the upstream install figure; well past ~50 min in `02` means something is wrong. Memory is the binding constraint — the lab needs 24 GB (20 master + 4 bastion).

## Architecture

### Playbook sequence

| Playbook | Runs on | What it does |
|---|---|---|
| `00-aws-host.yml` | workstation → EC2 instance | Optional. Renders `aws-host.tf.j2` into `sno_aws_dir` and applies it (VPC, subnet, IGW, SG limited to `sno_aws_allowed_cidrs`, key pair, nested-virt EC2, EIP), bootstraps the instance as a libvirt host (EPEL, OpenTofu repo, libvirt, firewalld, `libvirt` group), copies the repo + pull secret over, and optionally runs `sno_aws_run_playbooks` there. Writes `ssh_config`, `hosts-entries.txt` (EIP) and, after `02`, fetches the kubeconfig |
| `01-infra-bastion.yml` | localhost → bastion → localhost | Renders OpenTofu templates, calls `tofu apply` to create pool/networks/bastion VM, SSHes into bastion to install helper services (dnsmasq, squid, HAProxy, NFS, chrony), then generates the Agent ISO on **localhost** via `openshift-install agent create image` (built in `sno_manifests_dir`, then copied to `sno_tf_dir`). When `sno_disconnected` is true it also stands up a mirror registry on the bastion and fills it with `oc-mirror` — see "Disconnected task files" below |
| `02-create-sno-cluster.yml` | localhost | Renders `master.tf.j2` once per master (1, or 3 with `sno_topology: compact`), calls `tofu apply` to create the master VMs which boot from the Agent ISO |
| `03-expose-console.yml` | localhost | Installs nginx on the host, configures **SNI-based stream proxy** (multiple clusters share ports 443/6443 via `ssl_preread`) plus a **Host-header HTTP proxy** for port 80, opens ports 80/443/6443 in firewalld, adds the console `/etc/hosts` block on this host, writes `hosts-entries.txt` for fallback, and sets up **dnsmasq wildcard DNS** (`*.apps` → host LAN IP) so LAN clients only need a one-line resolver config. Each cluster registers a backend JSON in `/etc/nginx/stream.d/backends.d/` |
| `04-deploy-mcp-server.yml` | localhost | Creates a read-only `mcp-metrics` ServiceAccount plus a long-lived token on the cluster, injects that token into a copy of the cluster kubeconfig, renders the pod manifest, adds the monitoring-route `/etc/hosts` block, and runs `openshift-mcp-server` under podman on the host |
| `99-aws-destroy-host.yml` | workstation | Optional. `tofu destroy` in `sno_aws_dir`, then deletes that directory only if `tofu state list` is empty |
| `99-destroy-all.yml` | localhost | Removes the MCP pod/secret, `tofu destroy`, manual `virsh destroy`/`undefine` fallbacks for every master and worker name, removes `sno_base_dir`, cleans up this cluster's nginx backend (rebuilds the stream and HTTP configs if other clusters remain, otherwise tears nginx down), removes per-cluster dnsmasq DNS config, and all three `/etc/hosts` entries |

### Template rendering flow

All files in `templates/` are Jinja2 templates, rendered at runtime by the playbooks (most by `01`; `master.tf.j2` by `02`). Destinations vary as noted below:

- `infra.tf.j2` → `infra.tf` — `required_version`/provider pin, libvirt pool, `default_network` (NAT, `sno_mgmt_network`, DHCP), `sno_prefix_network` (NAT, no DHCP)
- `bastion.tf.j2` → `sno_prefix_bastion0.tf` — bastion VM with cloud-init (user/password, static IP on cluster NIC) plus the `bastion_ip` output
- `master.tf.j2` → `sno_prefix_cluster_<master>.tf`, **one file per entry of `sno_masters`** (`_sno_master` is the loop var; without it the template falls back to the first master) — master VM booting from Agent ISO as cdrom. `master-bootorder.xsl.j2` is rendered per master the same way (layout `baremetal`)
- `worker.tf.j2` / `nodes-config.yaml.j2` → `sno_prefix_<worker>.tf` and `sno_worker_dir/<worker>/nodes-config.yaml`, one per entry of `sno_workers` (`_sno_worker`), rendered by `06`
- `helper_node.sh.j2` → runs on bastion — installs dnsmasq/squid/HAProxy/NFS/chrony, downloads `oc` + `openshift-install` from `mirror.openshift.com`
- `install-config.yaml.j2` → rendered on localhost into `sno_manifests_dir`
- `agent-config.yaml.j2` → rendered on localhost into `sno_manifests_dir`; `openshift-install agent create image` then generates the ISO
- `nginx.conf.j2` → `/etc/nginx/nginx.conf` — `stream` block including `/etc/nginx/stream.d/*.conf` and an `http` block including only `/etc/nginx/http.d/*.conf` (rendered by `03`)
- `nginx-sno-stream.conf.j2` → `/etc/nginx/stream.d/sno.conf` — SNI-based stream proxy for ports 443/6443, supports multiple clusters via `ssl_preread` routing (rendered by `03`, rebuilt by `99`)
- `nginx-sno-http.conf.j2` → `/etc/nginx/http.d/sno.conf` — Host-header reverse proxy for port 80, one `server` per cluster (rendered by `03`, rebuilt by `99`)
- `dnsmasq-sno.conf.j2` → `/etc/dnsmasq.d/sno-<cluster>.<domain>.conf` — per-cluster wildcard DNS for `*.apps` and `api`/`api-int` (rendered by `03`)
- `openshift-mcp-server-pod.yaml.j2` → `sno_mcp_dir/openshift-mcp-server-pod.yaml` — podman kube manifest, two documents (ConfigMap holding the server's `config.toml`, then the Pod) (rendered by `04`)
- `imageset-config.yaml.j2` → `sno_mirror_dir/imageset-config.yaml` — oc-mirror v2 `ImageSetConfiguration` (rendered by `01` only when `sno_disconnected`)
- `aws-host.tf.j2` → `sno_aws_dir/host.tf` on the **workstation** — the AWS lab host (rendered by `00-aws-host.yml`, validated by CI as its own root module under `/tmp/sno-rendered/aws`)
- `mirror-registry.container.j2` → `/etc/containers/systemd/sno-mirror-registry.container` on the **bastion** — Quadlet unit for the mirror registry (rendered by `01` only when `sno_disconnected`)

### Disconnected task files

`tasks/` holds the four stages that only run when `sno_disconnected` is true.
The first three are `import_tasks`-ed from `01-infra-bastion.yml` under that flag,
the fourth from `02-create-sno-cluster.yml`;
nothing else in the repo references them, and a connected run skips all of it.

| File | Runs on | Where it is imported | What it does |
|---|---|---|---|
| `tasks/mirror-ca.yml` | localhost | top of the infrastructure play | Preflight asserts (bastion disk, host disk, pinned release, installer/mirror version alignment), registry CA + server cert, pull secret merged with the mirror credentials into `sno_mirror_dir/containers/auth.json` |
| `tasks/mirror-registry.yml` | bastion | end of the bastion play, **outside** the `helper_node.sh` guard | podman + htpasswd, Quadlet unit, firewalld, verifies the registry answers `401` over TLS |
| `tasks/mirror-content.yml` | localhost | ISO play, **before** `install-config.yaml` is rendered | `/etc/hosts` + both CA trust stores, `oc-mirror` download, `ImageSetConfiguration`, the mirror run, and a tag check |
| `tasks/post-install-disconnected.yml` | bastion | end of `02`'s bastion play, after the kubeconfig copy | default `ClusterCatalog`s → `Unavailable`; with `sno_mirror_apply_cluster_resources`, applies oc-mirror's `cluster-resources/` and waits for the catalogs |

Ordering is load-bearing: the CA must exist before the bastion play copies the
certificate over, and the payload must be mirrored before the agent ISO is
built from it.

### Network topology

```
Host (libvirt)
  ├─ default_network  192.168.222.0/24  NAT  DHCP — host ↔ bastion management NIC
  └─ sno_network      192.168.10.0/24   NAT  no DHCP — bastion cluster NIC ↔ master
                                         (isolated, no forwarding, when sno_disconnected)
       bastion eth1:  192.168.10.2 (proxy_ip) + .100 (api_vip) + .101 (ingress_vip)
       master enp1s0: 192.168.10.10
```

### Key design decisions

- **AWS support replaces the host, not the libvirt layer.** EC2 cannot boot the agent ISO, so instead of a second set of cloud-native templates, `00-aws-host.yml` creates one nested-virtualization EC2 instance and 01–99 run *on it* as `localhost`, unchanged. That keeps one install path to maintain; the AWS-specific code is only `00`, `99-aws-destroy-host.yml` and `aws-host.tf.j2`. Consequences worth knowing: (1) in `00`'s second play, `vars.yml` paths derived from `lookup('env', 'HOME')` resolve to the *workstation's* home (lookups run on the controller), so `00` rebases them onto the instance's home — keep that if you add paths; (2) the repo goes over as an uncompressed tarball (macOS ships openrsync, which `synchronize` cannot rely on), re-extracted by handler only when its checksum changes; (3) `03`'s `hosts-entries.txt` lists the instance's private IP, so `00` writes its own with the Elastic IP; (4) the security group defaults to the workstation's `/32` from checkip — never `0.0.0.0/0`; (5) `aws_instance` ignores `ami` changes so a newer AMI never replaces a host carrying a cluster; (6) the provider floor `>= 6.33.0` is where `cpu_options.nested_virtualization` appeared. (7) the host is CentOS Stream 10, not 9 — EL9's ansible-core 2.14 is below the collections' `requires_ansible >= 2.16`, and `00` asserts the version; (8) the libvirt daemons are started as **sockets**, including `virtproxyd.socket`: the dmacvicar provider dials `/var/run/libvirt/libvirt-sock`, which only virtproxyd provides, and dnf leaves it enabled-but-stopped (virsh works regardless, so `00` asserts the socket itself); (9) `xorriso` supplies the `mkisofs` the provider execs for the bastion's cloud-init ISO; (10) qemu gets a traverse-only (`x`) ACL on the login user's 0700 home so it can reach `~/sno-lab/pool`; (11) `sno_aws_run_playbooks` runs as one shell that stops at the first failure — a task loop does not; (12) `00` asserts the pull secret has `quay.io` and `registry.redhat.io` auths before anything is billed (01 cannot: the mocked runs use a placeholder); (13) overrides for the instance-side runs go through `sno_aws_run_extra_vars` (one JSON `-e`), because a `-e` given to `00` never reaches the instance — compact and disconnected were verified on `r8i.4xlarge` that way. All of these were found on a live run — see `VERIFICATION-NOTES-AWS.md`.
- **01 fetches `oc` next to `openshift-install`.** `openshift-install agent create image` execs `oc image extract`; a host without `oc` on PATH fails with `exec: "oc": executable file not found`. 01 extracts `oc` from `sno_client_url` (same release directory as the installer) into `sno_tf_dir` and prepends that directory to PATH for the ISO step only. `test/mock-run.sh` serves a stub client tarball for it.

- **OpenTofu state is split**: infra (pool, networks, bastion) is managed by `01-infra-bastion.yml`; the master VM is managed by `02-create-sno-cluster.yml`. Playbook `01` removes every master resource from state before applying — the `libvirt_volume`s as well as the `libvirt_domain`, matched from `tofu state list` — so re-running `01` never touches the master. Removing only the domain used to leave the disk volumes in the state with no config behind them, and the apply deleted the qcow2 under a running master. `02` then `tofu import`s any master volume that exists in the pool but not in the state (creating it again would fail with `already exists`), so its disks survive a `01` re-run exactly as they survive a plain `02` re-run. `test/mock-run.sh` asserts both halves. **Re-run safety:** `01` is safe to re-run — it leaves a running master untouched (and the bastion setup is idempotency-guarded). Re-running `02` re-renders `master.tf` and re-applies the master VM, so only re-run it when you intend to recreate/reconfigure the master. It `virsh destroy`s a running master before undefining it: `undefine` alone leaves a running domain alive as a transient one and the apply fails with `domain ... already exists`.
- **Bastion IP comes from an OpenTofu output, not `virsh`**: the bastion's management NIC is DHCP, and `bastion.tf.j2` exposes the lease as the `bastion_ip` output (`wait_for_lease = true` guarantees it is populated at apply time). `01`, `02` and `test/test-console.sh` all read it with `tofu output -raw bastion_ip`. There is **no** `sno_bastion_ip` variable in `vars.yml` — it is a runtime fact only.
  - **Gotcha:** when the output is missing (e.g. state predating this change), `tofu output -raw` writes a *warning to stdout* and still **exits 0**. An emptiness or exit-code check would treat that warning text as an IP, so every caller validates the IPv4 shape instead. Keep that validation if you touch these call sites.
- **`/etc/hosts` is written by two playbooks, pointing at two different IPs — deliberately.** `02-create-sno-cluster.yml` adds one plain line for `api`/`api-int` → `sno_api_vip`, because the host reaches the VIP directly over the libvirt NAT network and `openshift-install wait-for` needs it during the install. `03-expose-console.yml` adds a marker block for the `apps.*` names → the *host's* LAN IP, which goes through the nginx stream proxy. Do **not** add `api` to the 03 block: two entries for the same name would shadow each other. Devices other than the host cannot reach the VIP at all, so `hosts-entries.txt` lists `api` → host IP for them. `99-destroy-all.yml` removes both, and the marker/line there must stay byte-identical to what 02 and 03 write or teardown silently leaks a stale entry.
- **Secrets are marked `no_log`**: the tasks that render `login_bastion.sh` (mode `0700`, it embeds the password) and that `add_host` the bastion with `ansible_password` both set `no_log: true`. Do not remove it to make debugging easier. In `04-deploy-mcp-server.yml` the same applies to every task that touches the ServiceAccount token or the kubeconfig body.
- **`04`'s `/etc/hosts` block is what makes the metrics tools work, not the pod's `hostAliases`.** Under `hostNetwork: true`, `podman kube play` silently ignores `hostAliases` and seeds the container's `/etc/hosts` from the *host's* file. The manifest keeps its `hostAliases` as documentation and as a fallback if `hostNetwork` is ever dropped, but the host block is load-bearing — without it the tools fail with `dial tcp: lookup ...: no such host`. Its names point straight at `sno_ingress_vip`, unlike `03`'s console block which goes via the host's LAN IP: the MCP server runs on this host and reaches the VIP directly, so the nginx hairpin would be pointless. The two name sets are disjoint, so neither shadows the other.
- **The MCP kubeconfig carries a client certificate *and* a token, deliberately.** The monitoring routes sit behind `kube-rbac-proxy`, which only accepts a bearer token — a client certificate alone gets `401`, so `auth_mode = "kubeconfig"` needs a token in the file. Both credentials coexist: the Kubernetes API authenticates the certificate first and keeps admin access, and only the routes use the token. `cluster-monitoring-view` covers Thanos Querier; Alertmanager additionally needs the namespaced `monitoring-alertmanager-view` or it answers `403`. The bindings are named after the ServiceAccount rather than the ClusterRole, because `oc adm policy add-cluster-role-to-user` would reuse a generic shared binding that teardown could not remove safely.
- **`04`'s verification requests pass `ca_path`, not the system trust store.** The server validates the route certificate against the kubeconfig CA bundle, which carries the ingress CA; this host's system store does not. A plain `validate_certs: true` check therefore fails on a perfectly good deployment, so the playbook writes the bundle to `sno_mcp_dir/cluster-ca.crt` and points `uri` at it.
- **`04`'s monitoring toolset name follows the image, and the config block follows the name.** The default image is Red Hat's `openshift-mcp-server-rhel9:0.2` (pulled with `--authfile` = the pull secret; the Konflux image used before stopped allowing anonymous pulls). It calls the toolset `observability` and finds the Thanos/Alertmanager routes through the API (`monitoring_namespace` is its only setting); newer upstream builds call it `metrics` and need `prometheus_url`/`alertmanager_url`/`auth_mode`. Each rejects the other's name at start-up and the pod restarts forever, so the template renders the block for whichever name `sno_mcp_toolsets` lists; `test-render.yml` asserts both.
- **Host-side ansible-core can be 2.16 (the AWS host, CentOS Stream 10), while CI and the mocks run 2.20.** 2.16 templated a `{% raw %}`-wrapped go-template in a task's `environment` a second time and failed; 2.20 did not. Avoid Go/Jinja-looking `{{ }}` in task arguments altogether (06 now picks pending CSRs by the `CONDITION` column) — the mocks cannot catch this class of bug.
- **`04` only redeploys when something changed**: redeploying restarts the server, so the pod/secret teardown and `podman kube play` are gated on the rendered manifest or `secret.yaml` having changed, or the pod not being `Running`. Keep that guard — without it every re-run bounces a healthy pod.
- **Provider is pinned to `dmacvicar/libvirt` 0.8.3 deliberately**: 0.9.x is a plugin-framework rewrite with an incompatible schema (`devices = { disks = [...] }`, `os = { boot_devices = [...] }` replace `disk`/`network_interface`/`cloudinit`/`boot_device`). Do not "upgrade" the pin without rewriting all three `.tf` templates.
- **`03-expose-console.yml` is RedHat-family only** and asserts so up front: it uses `dnf`, `semanage`, `seboolean`, `firewalld`, and the `/etc/nginx/stream.d` / `http.d` layout. The other playbooks are portable. CI syntax-checks Ubuntu, but syntax-check does not execute these tasks.
- **nginx uses SNI-based routing to support multiple clusters on the same host.** Ports 443 and 6443 use `ssl_preread` + `map` to inspect the TLS ClientHello SNI and route to the correct cluster's VIP. Each cluster registers its backend definition as a JSON file in `/etc/nginx/stream.d/backends.d/<cluster>.<domain>.json`; `03-expose-console.yml` discovers all registered backends and renders a single unified stream config. `99-destroy-all.yml` removes only the destroyed cluster's backend file and rebuilds the config for remaining clusters (or tears nginx down entirely if none remain). Port 80 has no TLS and so no SNI; it is served by an `http` block instead (`/etc/nginx/http.d/sno.conf`) that routes on the `Host` header with one `server_name *.<apps_domain>` per cluster, falling back to the first registered cluster. `99` rebuilds that file alongside the stream config, or deletes it with the last cluster. When rebuilding, `99` also redeploys `nginx.conf` and creates `http.d` first: the last `03` on the host may predate the `http` block, and rebuilding only the drop-ins would then leave the remaining clusters without port 80 (and the template task fails outright on the missing directory). That `http` block includes `http.d/*.conf`, **not** `conf.d/*.conf`: `conf.d` is shared with other packages (php-fpm, nginx.org's `default.conf` on port 80), and the original stream-only design existed precisely to keep such configs out. Its proxy settings (`client_max_body_size 0`, HTTP/1.1 with `Upgrade`, no buffering, 10 min timeouts) exist to keep port 80 behaving like the raw TCP proxy it replaced — without them uploads over 1 MB get `413` and plain-HTTP WebSockets break. Do not use firewall `forward-port` rules for cluster traffic — they bypass nginx and conflict with SNI routing.
- **dnsmasq wildcard DNS complements `/etc/hosts`, not replaces it.** `/etc/hosts` on the host ensures resolution even if dnsmasq is down; dnsmasq on the host's LAN IP provides `*.apps` wildcard so every Route resolves for LAN clients without per-name entries. dnsmasq uses `listen-address` + `bind-dynamic` to bind only the LAN IP, avoiding port 53 conflicts with systemd-resolved (which listens on 127.0.0.53). It must stay `bind-dynamic`, **not** `bind-interfaces`: the LAN address is normally a DHCP lease, and stock `dnsmasq.service` is ordered `After=network.target` only, so at boot the address does not exist yet and `bind-interfaces` aborts the service with `failed to create listening socket ...: Cannot assign requested address`. Note the directive is global to dnsmasq, so a single stale `/etc/dnsmasq.d/*.conf` still carrying `bind-interfaces` brings the bug back for every cluster. The config also sets `no-hosts`, and that is load-bearing: without it dnsmasq serves this host's `/etc/hosts` too, and those entries win over the `address=` lines. `02` writes `api`/`api-int` → `sno_api_vip` and `04` writes the monitoring routes → `sno_ingress_vip` there — both libvirt NAT addresses that LAN clients cannot reach — so dropping `no-hosts` hands out unreachable answers for exactly the names this file exists to fix ("the console alone won't open").
- **`sno_disconnected` cuts off the *cluster*, not the host.** The host keeps its internet — it is what runs `oc-mirror`. What changes is that `install-config.yaml` loses its `proxy` block and gains `imageDigestSources`, so the node can only pull from the bastion. A fully air-gapped *build host* is deliberately out of scope: it would additionally need local dnf repos, an offline cloud image, pre-fetched OpenTofu providers and collections, and a two-sided `oc-mirror`. That is a different project shape, not a flag.
- **`additionalTrustBundlePolicy: Always` is mandatory in the disconnected branch, not decoration.** The default is `Proxyonly`, which only injects `additionalTrustBundle` into the cluster trust *when a proxy is configured* — and the disconnected branch is precisely the one that removes the proxy. Leave it at the default and the mirror CA is silently dropped, so every image pull on the node fails x509. `test-render.yml` asserts on it.
- **The mirror registry is plain Docker Distribution on port 8443.** Not Red Hat's `mirror-registry`: that one is supported on RHEL only (this bastion is CentOS Stream) and wants ~8 GB RAM against `sno_bastion_memory`'s 4. Port 8443 because `helper_node.sh` already binds HAProxy to `*:443` on the bastion — 443 is not available. The image comes from `quay.io/libpod/registry` rather than Docker Hub to stay clear of the anonymous rate limit. It runs as a **Quadlet** unit (`podman generate systemd` is deprecated; CentOS Stream 9's podman is new enough).
- **The mirror CA goes into two trust stores on the host, deliberately.** `/etc/containers/certs.d/<registry>/ca.crt` covers podman and `oc-mirror` (containers/image); the `/etc/pki/ca-trust` anchor covers `openshift-install`, which does not read `certs.d`. Dropping either one produces an x509 failure in only one of the two stages, which is a miserable thing to debug. Both are removed by `99`.
- **`sno_cluster_version` and the mirror pin are asserted to agree.** The installer binary comes from `sno_cluster_version` while the payload comes from `sno_mirror_channel`/`sno_mirror_max_version`; if they drift, `openshift-install` builds the ISO around a release digest the registry never received and the node fails with `manifest unknown` an hour into `02`, then tries quay.io, which it cannot reach ([solution 7111547](https://access.redhat.com/solutions/7111547)). `tasks/mirror-ca.yml` requires `sno_cluster_version` to equal `sno_mirror_max_version` exactly. An x.y comparison is not enough: `stable-4.20` resolves to the newest 4.20.z, so it passes against a mirror pinned to 4.20.0 and still fails the install. `sno_release_image_override` is the escape hatch for a deliberate skew. Red Hat's own answer is stronger: extract the binary from the mirror with `oc adm release extract --command=openshift-install`. That is the right eventual fix; the assert is the cheap one.
- **The node's only clock is the bastion.** `sno_additional_ntp_sources` (default `sno_proxy_ip`) becomes `additionalNTPSources` in `agent-config.yaml`. `helper_node.sh.j2` has always installed chrony and opened the ntp service, but nothing pointed the cluster at it; squid does not relay UDP/123 and the disconnected branch has no egress at all, so without the block the agent's `ntp_synchronizer` validation can fail the install ([solution 7020898](https://access.redhat.com/solutions/7020898)). `test-render.yml` asserts the block renders.
- **`oc-mirror` runs under `umask 0022` and with an explicit `--cache-dir`.** The umask is a documented requirement of oc-mirror v2, and ansible inherits whatever the caller had; `shell` rather than `command` exists only for that. The cache defaults to `$HOME`, is tens of GB, and is *not* removed after a run — pinning it to `sno_mirror_dir/.cache` means `99-destroy-all.yml` reclaims it with `sno_base_dir` instead of leaving it behind. The matching `sno_mirror_min_host_disk` preflight covers the host side the way `sno_mirror_min_bastion_disk` covers the bastion.
- **`imageDigestSources` is the right parameter, with one known caveat.** `imageContentSources` is deprecated in favour of it ([solution 7080678](https://access.redhat.com/solutions/7080678)), but OCPBUGS-36780 reports cases where it does not reach the node's `registries.conf` and the node pulls upstream anyway ([solution 7081644](https://access.redhat.com/solutions/7081644)). If a disconnected install fails that way, swapping the key is the workaround — do not swap it pre-emptively.
- **Unpinned operator packages are warned about, not silently mirrored.** oc-mirror v2 mirrors the head of *every* channel for a package without `channels` (and every package for a catalog without `packages`); eight packages from `redhat-operator-index:v5.0` went from 124 images pinned to 643 and a full 236 GB disk unpinned. `tasks/mirror-ca.yml` lists them in a preflight warning before anything is created; `sno_mirror_require_pinned_operators: true` turns that into a failure. A channel without `minVersion`/`maxVersion` is not flagged — v2 mirrors only that channel's head.
- **Mirrored operators are wired up only on request.** `sno_mirror_operators` fills the registry; the `CatalogSource`/`ClusterCatalog`/`ITMS`/operator `IDMS`/signature ConfigMap oc-mirror writes to `working-dir/cluster-resources/` are applied by `tasks/post-install-disconnected.yml` (end of `02`'s bastion play, `oc` as the bastion user) only when `sno_mirror_apply_cluster_resources` is true. Mirror sets and the signature ConfigMap go first so the catalog pods can pull as soon as they start. `updateService.yaml` is deliberately never applied — it needs the OSUS operator. The `ClusterCatalog` wait is checked separately from the `CatalogSource` one: catalogd failed x509 against the mirror on a cluster installed without `additionalTrustBundlePolicy: Always` (issue #13). With `Always`, as here, a live 5.0.1 run served the mirrored `ClusterCatalog` with `additionalTrustedCA` unset, and a Subscription from the mirrored catalog installed; the failure message still points at `additionalTrustedCA` in case `Always` is ever dropped. The release payload needs no such step because `imageDigestSources` covers it.
- **Disconnected installs make the default `ClusterCatalog`s `Unavailable` after install.** `disableAllDefaultSources` only removes OLM v0 `CatalogSource`s; the OLM v1 `ClusterCatalog`s are created by the cluster (not installer manifests), so unlike the OperatorHub setting they cannot ride in the ISO. `tasks/post-install-disconnected.yml` patches the ones that exist — `oc get clustercatalogs` is allowed to fail only with "doesn't have a resource type". The patch sticks: cluster-olm-operator server-side-applies these objects but owns only `spec.priority`/`spec.source` (checked via `managedFields` on 5.0.1), so its reconcile never resets `availabilityMode`.
- **One file holds the merged pull secret**: `sno_mirror_dir/containers/auth.json`, which is both `$XDG_RUNTIME_DIR/containers/auth.json` for `oc-mirror` and the `pullSecret` that `install-config.yaml.j2` reads via `_sno_effective_pull_secret`. Keeping one copy rather than two avoids a second secret on disk. The connected path leaves that fact undefined and falls back to `sno_pull_secret_path`, so it is unchanged.
- **`99`'s mirror cleanup is *not* gated on `sno_disconnected`.** Flipping the flag back to false before tearing down would otherwise leak a host trust anchor and an `/etc/hosts` entry for a registry that no longer exists. Removing what is not there is a no-op, so unconditional is strictly safer — same reasoning as the `/etc/hosts` markers above.
- **The release component repository is named after the major version.** Every 4.x payload keeps its images in `quay.io/openshift-release-dev/ocp-v4.0-art-dev`; 5.0 moved them to `ocp-v5.0-art-dev`. `sno_mirror_image_sources` derives the name from `sno_mirror_max_version`, and `tasks/mirror-content.yml` asserts after the mirror run that every `openshift-release-dev` source in oc-mirror's `idms-oc-mirror.yaml` is covered. Without the derivation a 5.x disconnected install leaves every component pull unmapped and the isolated node fails to reach quay.io. Operator and additional-image sources are excluded from that assert on purpose (day-2, see below). `test-render.yml` renders both a 5.x and a 4.x pin.
- **The registry certificate carries `authorityKeyIdentifier`/`subjectKeyIdentifier`, and is re-signed when `registry.ext` changes.** Python 3.13+ verifies with `VERIFY_X509_STRICT` and rejects a leaf without an AKI (`Missing Authority Key Identifier`), so the `uri` tag check in `tasks/mirror-content.yml` failed right after a successful mirror while curl, podman and oc-mirror were all happy. The signing task keys on the `registry.ext` change rather than `creates:` alone, otherwise an existing lab would keep the old certificate forever.
- **Disconnected installs start the Cluster Samples Operator as `Removed`** via `openshift/99-samples-removed.yaml`. Without a Config it dials registry.redhat.io for 5 minutes, twice, on an isolated network before falling back to `Removed`, and that only starts once openshift-apiserver is up — on a live 5.0.1 run it pushed `wait-for install-complete` past its 40-minute limit on a healthy cluster. With the manifest the same install completed in 38.4 minutes, so the margin is thin; the rest is ordinary SNO bring-up — hence the retry below.
- **Disconnected installs disable the default OperatorHub catalogs** via `openshift/99-operatorhub-disable-default-sources.yaml` (`disableAllDefaultSources: true`). They point at registry.redhat.io, so their pods otherwise sit in `ImagePullBackOff` forever. Red Hat documents this as a post-install `oc patch`; doing it from a manifest works because the CVO ships `OperatorHub/cluster` as `release.openshift.io/create-only`.
- **Optional manifests are removed before they are (re)written.** `openshift/` survives between runs of `01`, so the cleanup task deletes the disconnected-only manifests (and the retired composefs MachineConfig) first; otherwise flipping `sno_disconnected` off would leave them in the next ISO.
- **There is no composefs MachineConfig any more.** `01` used to ship one that ran `modprobe composefs` "for OCP 4.22+", but RHEL 9.6 and 10 kernels have no composefs module (composefs is userspace over erofs + overlayfs) and nothing in the 4.22/5.0.1 installer or MCO refers to it. Do not bring it back without a concrete failure that needs it.
- **`02` retries `wait-for install-complete` on a timeout.** The installer's install-complete wait is a fixed 40 minutes and exits `6` (`7` if operators never settle) even on a healthy, slow cluster. The task uses `until` on `async` to re-run the wait `sno_install_complete_retries` more times (default 1) for those two exit codes only; anything else fails at once. `test/mock-run.sh` sets `MOCK_INSTALL_COMPLETE_TIMEOUTS=1` so the retry path runs in CI and asserts the installer was called twice.
- **The bastion's HAProxy restarts itself on failure.** `helper_node.sh.j2` adds a `Restart=on-failure` drop-in (`/etc/systemd/system/haproxy.service.d/10-restart.conf`) because the stock unit has none. On a live 5.0.1 run on a heavily loaded host, HAProxy's watchdog aborted the process (exit 134) eight minutes into `wait-for install-complete`; the API VIP then refused connections for the rest of the run, and both wait attempts failed against a cluster that had in fact finished installing. The drop-in is written inside the `helper_node.sh` guard, so a bastion set up before this change only gets it when it is recreated.
- **The disconnected path is covered on the host side only.** `test/mock-run.sh` runs `01` with `sno_disconnected=true` (localhost plays): `tasks/mirror-ca.yml` and the localhost half of `tasks/mirror-content.yml` run for real, and `test/mock-bin/oc-mirror` stands in for the mirror run *and* the registry (see the mock-run section). 02's `tasks/post-install-disconnected.yml` runs on the sshd bastion stand-in. The registry side — `tasks/mirror-registry.yml` under systemd/Quadlet, OMR and m2d2m — is not exercised. CI also covers `test-render.yml`, which renders `install-config.yaml.j2` in both modes and parses the result back — that catches the indentation of the embedded PEM block, which renders fine and fails at install time if it is off by a space. Adding the shims is the obvious next step if this path gets used in anger.
- **`01` checks the host CPU for x86-64-v3 when the target is 5.x.** OCP 5.x installs RHCOS 10 (RHEL 10 needs x86-64-v3, KCS 7066628) and nothing in the installer, agent or MCO validates the CPU baseline, so an older CPU only failed once RHCOS 10 booted. The master is `host-passthrough`, so checking the host is enough. The target major comes from `sno_mirror_max_version` when disconnected, else `sno_cluster_version`; a bare channel (`stable`, `fast`) counts as 5. The glibc loader's `--help` is the primary check (path differs: `/usr/lib64` vs `/lib64` on Ubuntu), `/proc/cpuinfo` flags the fallback. `sno_check_cpu_level: false` skips it.
- **`sno_topology: sno` must render byte-identically to the pre-topology templates.** Every template loops over `sno_masters`, which is `sno_master_nodes[:1]` for SNO, and master0 keeps `sno_master_ip` / `sno_master_mac` / `sno_master_nics`. Resource names (`sno01_master0`, `sno01_master0_0`) and the file name `sno01_cluster_master0.tf` are unchanged, so an existing lab sees no diff. When changing a template, diff the default render against `main`.
- **Compact sizing is in separate `sno_compact_*` vars, not Jinja inside `sno_master_*`.** `test/cycle-test.sh` greps `vars.yml` for literal numbers (`sno_master_memory` etc.) and does shell arithmetic on them, so those keys must stay plain integers. `sno_effective_*` picks the right one; `cycle-test.sh` mirrors that logic for its preflight.
- **Compact uses platform `none` with the bastion as the external LB.** That is what ABI requires for multi-node `none` ([solution 7101704](https://access.redhat.com/solutions/7101704)): the API/ingress VIPs already live on the bastion, so `helper_node.sh.j2` just lists all masters as HAProxy backends. master0 is always the rendezvous host.
- **02 and 01 prune master files by glob, and 99 sweeps every name in `sno_master_nodes` + `sno_workers`.** A `sno_cluster_master1.tf` left from a compact run would otherwise be applied by the next SNO `02` (or by `01`'s infrastructure apply), and flipping the topology back before `99` would leak domains. `test/mock-run.sh` runs 02 as compact and then as SNO and asserts the pruning.
- **`01` re-syncs the bastion's master hosts entries and HAProxy backends on every run**, outside the `helper_node.sh` guard. `helper_node.sh` only writes them on first setup, so a bastion configured as SNO and re-used after switching to compact (or back) would otherwise keep routing the VIPs to the old master set. The `lineinfile` lines must stay byte-identical to `helper_node.sh.j2`'s; `test-validate.yml` (via `test/resync-bastion.yml`) re-syncs an SNO render to compact and back and compares each result with a fresh render. It is skipped when `/etc/haproxy/haproxy.cfg` is absent (bastion not set up, or the mocked run).
- **`06` rebuilds a node ISO only when its `nodes-config.yaml` differs from the copy recorded at build time** (`node.x86_64.iso.nodes-config.yaml`), not on this run's `changed` — otherwise a config changed in a run that failed before the ISO step keeps the old ISO forever.
- **`06` adds workers to HAProxy 80/443 itself.** The default IngressController schedules routers on any node with the worker role, so a joined worker can take a router; `helper_node.sh` only knows the masters. A worker without a router fails the health check and stays out of rotation (`sno_worker_haproxy_ingress`).
- **`05`'s `oc debug node` passes `--image=` the `openshift/tools` ImageStream's digest.** The default `registry.redhat.io/rhel9/support-tools` is not in the mirror, and on a live disconnected run the debug pod sat in `ImagePullBackOff` until the 15-minute timeout; the payload's tools image is covered by the release IDMS. Keep the jsonpath single-quoted — the `command` module strips the inner `"latest"` quotes otherwise, and the mock `oc` now rejects that.
- **`05-baremetal-day2.yml` is SNO-only** and asserts so: its NNCP and iSCSI test address master0's single storage/VLAN address.
- **KSM is warned about, not required.** Compact relies on KSM merging the three RHCOS masters to fit a 64 GB host; `01` reads `/sys/kernel/mm/ksm/run` and warns, or enables it (non-persistently) with `sno_enable_ksm`.
- **01 removes a bastion domain the state does not track — and only that.** A failed apply can leave `sno01_bastion0` defined in libvirt but absent from the state (define succeeded, start failed), after which every apply fails with `domain ... already exists`. 01 checks `tofu state list` and `virsh dominfo` after `tofu init` and destroys/undefines the domain only when the listing *succeeded* and lacks `libvirt_domain.<prefix>_bastion0`. A tracked bastion is never touched (re-running 01 must stay safe), and a failed listing is not read as "absent". `test/mock-run.sh` covers both sides via `MOCK_TOFU_STATE` / `MOCK_VIRSH_DOMAINS`.
- **A RHEL bastion (`sno_bastion_os: rhel`) is registered by Ansible, not cloud-init.**
  - Ansible registers it with an activation key, outside the `helper_node.sh` guard and before it: dnf has no repositories until then, and a bastion that loses its registration gets it back on the next run.
  - cloud-init's `rh_subscription` would write the key into the cloud-init ISO in the pool and into the rendered `.tf`.
  - The register task is `no_log` with `failed_when: false`, and a follow-up assert prints only stderr. Otherwise a wrong key fails as "censored" with no reason.
  - The image has to be a local qcow2: Red Hat's KVM Guest Image needs a login to download. 01 asserts the file exists before anything is created.
  - 99 unregisters over SSH (`sshpass -e`, best effort, not gated on `sno_bastion_os`), so destroyed bastions do not pile up in the console.redhat.com inventory.
  - `test/mock-run.sh` covers it with a `subscription-manager` shim on the sshd stand-in.
  - Verified on AWS with the `rhel-9.8-x86_64-kvm.qcow2` guest image: `helper_node.sh` needed no change (all packages are in BaseOS/AppStream), the SNO installed and `test/test-console.sh` passed, and 99's unregister reported `System has been unregistered`.
- **Idempotency guard on bastion setup**: `helper_node.sh` writes `/etc/helper_node_setup_info` on completion; `01-infra-bastion.yml` skips the block if that file exists.
- **ISO handoff**: the Agent ISO is generated on **localhost** (not the bastion) by `openshift-install agent create image` into `sno_manifests_dir`, then copied to `sno_tf_dir`; the master VM references it as a local file path in its disk block.
- **A disconnected cluster network is isolated, not NATed.** `infra.tf.j2` renders `sno_network` with `mode = "none"` when `sno_disconnected` is true. Under NAT the node reached quay.io directly (verified on a live run: `curl https://quay.io/v2/` from the node answered `401`), so a gap in the mirror was silently papered over by an upstream pull. Isolated mode keeps the host on the bridge at `sno_gateway` — the node's default route still has a next hop, which OVN-Kubernetes needs, and the host still reaches the VIPs — but libvirt forwards nothing off it. The bastion's own default route on that NIC (metric 101) becomes dead but harmless; its egress is the management NIC (metric 100). `test-render.yml` asserts the mode follows the flag.
- **Bastion cluster NIC**: assigned a static IP via cloud-init network config in `bastion.tf.j2`; `helper_node.sh` then adds the api/ingress VIPs as additional addresses via `nmcli`.
- **Bastion kubeconfig lives at the bastion user's `~/.kube/config`** (default user `redhat`), copied there by `02-create-sno-cluster.yml` — *not* `/root/kubeconfig`, and there is no `KUBECONFIG` env var. `oc`/`kubectl` find it via the default path. **Anything that runs `oc` on the bastion must run as the bastion user, not root** — root has no kubeconfig. `test/test-console.sh` uses `sudo -iu "$BASTION_USER"` for this reason; do not change it to `sudo -i` (root). The `oc`/`openshift-install` binaries are in `/usr/local/bin` (on the login PATH).

## Configuration

All tunable parameters are in `vars.yml`. Fields marked `[CHANGE]` must be reviewed before first run:

- `sno_base_dir` — where OpenTofu state, pool, and ISO land on the host (default: `~/sno-lab`)
- `sno_cluster_version` — OCP release stream (e.g. `stable`, `stable-5.0`, `stable-4.22`). `stable` is 5.x since 5.0.1; 5.x clients still live under `openshift-v4/` on mirror.openshift.com
- `sno_oc_mirror_version` — client directory `oc-mirror` is downloaded from, deliberately independent of `sno_cluster_version` (5.0 ships no `oc-mirror.tar.gz`)
- `sno_bastion_password` / `sno_bastion_os_image` — bastion credentials and cloud image URL
- `sno_cluster_name` / `sno_base_domain` — cluster FQDN components
- `sno_master_mac` / `sno_interface` — must match the libvirt NIC definition in `master.tf.j2`
- MAC addresses for bastion NICs (`sno_bastion_mac_mgmt`, `sno_bastion_mac_sno`) — must be unique on the host
- `sno_mgmt_network` / `sno_mgmt_bridge` — CIDR and bridge name for `default_network` (were hardcoded in `infra.tf.j2` before)
- `sno_install_complete_retries` — extra 40-minute `wait-for install-complete` attempts `02` makes after a timeout (default 1)
- `sno_additional_ntp_sources` — NTP servers handed to the node via `additionalNTPSources`; defaults to the bastion, which is the only clock it can reach
- `sno_topology` — `sno` (default) or `compact` (three schedulable masters from `sno_master_nodes`). Compact sizing lives in `sno_compact_*`; templates read the derived `sno_masters` / `sno_effective_*` vars, never `sno_master_vcpu` etc. directly
- `sno_workers` — day-2 workers for `06-add-worker.yml`; the first entry is built from the legacy `sno_worker_*` vars
- `sno_disconnected` — off by default. When true it pulls in everything under the "Disconnected install" heading in `vars.yml` (registry endpoint and credentials, `sno_mirror_*` release pinning, `sno_mirror_image_sources`), needs `sno_bastion_disk_size` raised to at least `sno_mirror_min_bastion_disk`, `sno_mirror_min_host_disk` free under `sno_base_dir`, and `sno_cluster_version` set to exactly `sno_mirror_max_version` (an x.y.z, not a stream)

The bastion's management IP is deliberately **absent** from `vars.yml` — see the OpenTofu-output design decision above.

## CI

- **Lint** (`.github/workflows/lint.yml`): runs `ansible-lint` on every push/PR to `main`
- **Test** (`.github/workflows/test.yml`): runs on every push/PR to `main`
  - **Syntax check**: `ansible-playbook --syntax-check` on all 4 playbooks, across 6 distros (Fedora 43/44, CentOS Stream 9/10, Ubuntu 24.04/26.04) using container jobs
  - **Template render + tofu validate**: renders all Jinja2 templates with default vars, then runs `tofu init -backend=false`, `tofu validate` and `tofu fmt -check -diff` on the generated `.tf` files (uses `opentofu/setup-opentofu@v1` with `tofu_wrapper: false`). Templates must therefore render *already formatted* — run `tofu fmt` on `/tmp/sno-rendered` and port any change back into the `.j2` source.
  - Test playbook is `test-render.yml` (repo root); minimal inventory for syntax check is `test/inventory`
  - The AWS manifest (`/tmp/sno-rendered/aws/host.tf`) gets its own `tofu init`/`validate`/`fmt` step — validate needs no AWS credentials
- **OCP version check** (`.github/workflows/ocp-version-check.yml`): runs weekly (Monday 00:00 UTC), fetches `stable`, `stable-5.0` and `stable-4.22`, verifies download URLs for `oc`/`openshift-install` in each plus `oc-mirror` at `sno_oc_mirror_version` (read from `vars.yml`), re-runs `ansible-lint`, and opens a GitHub issue (or adds a comment to an existing one) if anything fails

## OpenShift AI (07-openshift-ai.yml)

- **The version gate exists twice on purpose.** `01` checks `sno_cluster_version` against `sno_rhoai_supported_ocp` before anything is created (the default `stable` is 5.x, which RHOAI 3.4 does not support — finding that out after `02` costs two hours); `07` checks the live ClusterVersion, and also excludes 4.19.0–4.19.8, whose Service Mesh ignores the gateway's ClusterIP request so the dashboard waits for a LoadBalancer IP that bare metal never gives (article 7140413).
- **The IdP stage runs before the Operator, and `verify` still restarts `kube-auth-proxy`.** On RHOAI 3.4 the proxy caches OAuth discovery at start-up; an IdP added afterwards leaves the dashboard in a redirect loop (solution 7143894). Do not reorder the plays.
- **The node-size check is a lab floor, not the product minimum.** RHOAI documents 32 CPU / 128 GiB for SNO; `sno_rhoai_min_cpu` / `sno_rhoai_min_memory_gib` are deliberately lower and the success message says so. Keep that wording honest.
- **LVMS devices are addressed by `/dev/disk/by-id/wwn-…`.** The extra disk in `master.tf.j2` (layout `single`, `sno_master_lvms_disk_size > 0`) carries `sno_master_lvms_disk_wwn` for that reason; the LVMS subscription channel is `stable-<cluster x.y>`.
- **S3 is SeaweedFS, not MinIO.** MinIO images are no longer anonymously pullable from quay.io or Docker Hub. SeaweedFS has no S3 client in its image, so the bucket is created by a Job running `weed shell`; the Job is deleted and recreated on every run because Jobs are immutable.
- **`sno_rhoai_channel` is pinned to a 3.x channel and 07 asserts the DSC CRD serves `v2`.** `templates/rhoai-dsc.yaml.j2` is a v2 DataScienceCluster; on a live 4.20 run the `stable` channel installed RHOAI 2.25, which serves only v1, and the DSC apply failed after a clean Operator install. 2.x does not upgrade in place to 3.x (delete Subscription, CSV and DSCInitialization first).
- **Every 07 play puts `sno_tf_dir` first on PATH** — that is where 01 extracts `oc`, and a fresh host has no other copy.
- **The SeaweedFS bucket Job only creates the bucket when `s3.bucket.list` lacks it.** `s3.bucket.create` on an existing bucket fails, and the Job is recreated on every run, so the second 07 run used to time out.
- **`test-render.yml` renders every RHOAI template** and asserts that the DSC manages exactly `sno_rhoai_components`, that LVMS follows the cluster minor and the WWN path, and that the LVMS disk only appears when sized.
