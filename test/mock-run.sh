#!/usr/bin/env bash
#
# Run 01-infra-bastion.yml and 02-create-sno-cluster.yml end to end against
# mocked external commands, purely to exercise task coverage.
#
# Why not --check: every `command` task is skipped in check mode, so the facts
# the playbooks register (tofu stdout, the bastion IP) come back empty and the
# run dies at the first assert — 01 reaches 8 of 35 tasks. With shims on PATH
# the registers are real, `when:` branches evaluate, and both playbooks run to
# the end.
#
# Destructive: 02 writes to /etc/hosts and the bastion plays add a local user,
# so this refuses to run outside a container or CI unless --force is given.
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKDIR="${MOCK_WORKDIR:-/tmp/sno-mock-run}"
COVERAGE_OUT="${ANSIBLE_COVERAGE_OUTPUT:-$REPO_ROOT/coverage.xml}"
FORCE=0
LIMIT_ARGS=()

usage() {
  cat <<'USAGE'
Usage: test/mock-run.sh [--force] [--workdir DIR]

  --force        run even outside a container/CI (modifies /etc/hosts)
  --workdir DIR  scratch directory for the fake lab (default /tmp/sno-mock-run)

Environment:
  ANSIBLE_COVERAGE_OUTPUT  Cobertura XML to merge into (default ./coverage.xml)
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --force) FORCE=1 ;;
    --workdir) WORKDIR="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

# --- Safety guard ------------------------------------------------------------
in_container() {
  [ -f /run/.containerenv ] || [ -f /.dockerenv ] || grep -qa 'container=' /proc/1/environ 2>/dev/null
}
if [ "$FORCE" != "1" ] && ! in_container && [ -z "${CI:-}" ]; then
  cat >&2 <<'REFUSE'
test/mock-run.sh refuses to run here.

02-create-sno-cluster.yml appends to /etc/hosts and the bastion plays create a
local user, so this is meant for a throwaway container or a CI runner. Run it as:

  podman run --rm -v "$PWD":/repo:Z -w /repo fedora:44 bash -c \
    'dnf install -y ansible-core git tar openssh-server openssh-clients sshpass openssl "libgpgme.so.11()(64bit)" && \
     ansible-galaxy collection install -r requirements.yml && ./test/mock-run.sh'

(openssh-clients is required: 01 and 00 run ssh-keygen.)

or pass --force if this host really is disposable.
REFUSE
  exit 1
fi

echo "==> workspace: $WORKDIR"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"/{work,pool,dist,home}

export MOCK_LOG="$WORKDIR/mock-commands.log"
: > "$MOCK_LOG"

# --- Collections -------------------------------------------------------------
# The HOME redirect below hides ~/.ansible/collections, so pin the real search
# path first. 01 statically imports tasks/mirror-registry.yml, and every module
# in an imported file must resolve at parse time even when sno_disconnected is
# false and the tasks are skipped — without this, ansible.posix.firewalld fails.
_real_collections="$(ansible-config dump 2>/dev/null \
  | sed -n 's/^COLLECTIONS_PATHS([^)]*) = \(.*\)$/\1/p' \
  | tr -d "[]' " | tr ',' ':')"
export ANSIBLE_COLLECTIONS_PATH="${_real_collections:-$HOME/.ansible/collections:/usr/share/ansible/collections}"

# --- Fake pull secret --------------------------------------------------------
# vars.yml resolves sno_pull_secret_path from $HOME, so point HOME at the
# scratch tree rather than writing into the caller's home directory.
export HOME="$WORKDIR/home"
mkdir -p "$HOME/openshift-pull-secret"
echo '{"auths":{"fake.example.com":{"auth":"ZmFrZTpmYWtl"}}}' \
  > "$HOME/openshift-pull-secret/openshift-pull-secret.txt"

# --- Installer tarball served over file:// -----------------------------------
# Lets get_url and unarchive run for real instead of being stubbed out.
tar -czf "$WORKDIR/dist/openshift-install-linux.tar.gz" \
  -C "$REPO_ROOT/test/mock-bin" openshift-install
# 01 also fetches oc for the agent ISO step (the mocked installer never runs
# it). 06 then runs that same binary from sno_tf_dir, so ship the oc shim.
mkdir -p "$WORKDIR/dist/client"
cp "$REPO_ROOT/test/mock-bin/oc" "$WORKDIR/dist/client/oc"
tar -czf "$WORKDIR/dist/openshift-client-linux.tar.gz" -C "$WORKDIR/dist/client" oc
# The disconnected phase fetches oc-mirror the same way.
tar -czf "$WORKDIR/dist/oc-mirror.tar.gz" -C "$REPO_ROOT/test/mock-bin" oc-mirror
# 01 and mirror-content verify the tarballs against the release directory's
# sha256sum.txt, as mirror.openshift.com publishes it.
dist_checksums() { (cd "$WORKDIR/dist" && sha256sum ./*.tar.gz | sed 's| \./| |' > sha256sum.txt); }
dist_checksums
echo "==> built fake installer and client tarballs"

# --- Bastion stand-in --------------------------------------------------------
# The bastion plays connect over SSH to whatever `tofu output -raw bastion_ip`
# returns. Point that at this machine and give it a matching local account.
BASTION_IP="127.0.0.1"
BASTION_USER="$(sed -n 's/^sno_bastion_user: *"\(.*\)"/\1/p' "$REPO_ROOT/vars.yml")"
BASTION_PASS="$(sed -n 's/^sno_bastion_password: *"\(.*\)"/\1/p' "$REPO_ROOT/vars.yml")"
export MOCK_BASTION_IP="$BASTION_IP"

setup_sshd() {
  # Both halves matter: sshd to accept the connection, and the ssh client for
  # Ansible's connection plugin. openssh-server does not pull in the client, and
  # without it wait_for_connection silently retries for its full 300s timeout.
  command -v sshd >/dev/null 2>&1 || return 1
  command -v ssh >/dev/null 2>&1 || return 1
  command -v sshpass >/dev/null 2>&1 || return 1
  [ "$(id -u)" = "0" ] || return 1
  ssh-keygen -A >/dev/null 2>&1 || return 1
  id "$BASTION_USER" >/dev/null 2>&1 || useradd -m "$BASTION_USER"
  echo "$BASTION_USER:$BASTION_PASS" | chpasswd
  echo "$BASTION_USER ALL=(ALL) NOPASSWD: ALL" > "/etc/sudoers.d/99-$BASTION_USER"
  chmod 0440 "/etc/sudoers.d/99-$BASTION_USER"
  # helper_node.sh installs dnsmasq/HAProxy/NFS and reconfigures the network —
  # far too much for a test container. Pre-create its completion marker so the
  # playbook takes its documented idempotency-guard path instead.
  touch /etc/helper_node_setup_info
  mkdir -p /run/sshd /var/empty/sshd
  /usr/sbin/sshd -o UsePAM=yes -o PasswordAuthentication=yes
  for _ in $(seq 30); do
    (exec 3<>/dev/tcp/127.0.0.1/22) 2>/dev/null && return 0
    sleep 0.5
  done
  return 1
}

if setup_sshd; then
  echo "==> sshd up on $BASTION_IP:22 — bastion plays will run"
else
  echo "==> no usable sshd; skipping the bastion plays"
  LIMIT_ARGS=(--limit localhost)
  # `wait_for port: 22` still has to succeed, so park a listener there. It
  # sends an SSH banner because 00-aws-host.yml waits with
  # search_regex: OpenSSH; a silent socket would stall it for 10 minutes.
  if [ "$(id -u)" = "0" ]; then
    python3 -c "
import socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('0.0.0.0', 22)); s.listen(16)
while True:
    try:
        c = s.accept()[0]
        c.sendall(b'SSH-2.0-OpenSSH_9.9 mock\\r\\n')
        c.close()
    except OSError: pass
" &
    echo $! > "$WORKDIR/listener.pid"
    sleep 1
  else
    echo "!! not root: nothing can listen on port 22, 01 will stall at 'Wait for bastion SSH'" >&2
  fi
fi

# shellcheck disable=SC2329  # invoked via trap
cleanup() {
  [ -f "$WORKDIR/listener.pid" ] && kill "$(cat "$WORKDIR/listener.pid")" 2>/dev/null || true
  # The stand-in registry the oc-mirror shim starts.
  [ -f "$WORKDIR/registry.pid" ] && kill "$(cat "$WORKDIR/registry.pid")" 2>/dev/null || true
}
trap cleanup EXIT

# --- Run ---------------------------------------------------------------------
export PATH="$REPO_ROOT/test/mock-bin:$PATH"
export ANSIBLE_CALLBACKS_ENABLED="coverage_reporter"
export ANSIBLE_COVERAGE_OUTPUT="$COVERAGE_OUT"
export ANSIBLE_HOST_KEY_CHECKING=False
# 02 writes /etc/hosts, which a container runtime bind-mounts from the host.
# Ansible's atomic rename onto a bind mount fails with EBUSY, so fall back to
# writing in place. Test-harness only — production runs write a real file.
export ANSIBLE_UNSAFE_WRITES=1
# 02's wait-for tasks are async. The async status file is looked up under the
# *connection user's* home, which no longer matches the HOME redirected above,
# so pin the directory explicitly or async_status reports "could not find job".
export ANSIBLE_ASYNC_DIR="$WORKDIR/.ansible_async"

OVERRIDES=(
  -e "sno_base_dir=$WORKDIR"
  -e "sno_tf_dir=$WORKDIR/work"
  -e "sno_pool_dir=$WORKDIR/pool"
  -e "sno_installer_url=file://$WORKDIR/dist/openshift-install-linux.tar.gz"
  -e "sno_client_url=file://$WORKDIR/dist/openshift-client-linux.tar.gz"
)

rc=0
# One simulated install-complete timeout: 02 must retry it and still pass.
export MOCK_INSTALL_COMPLETE_TIMEOUTS=1
for pb in 01-infra-bastion.yml 02-create-sno-cluster.yml; do
  echo "==> $pb"
  ansible-playbook -i "$REPO_ROOT/test/inventory" "${LIMIT_ARGS[@]}" \
    "${OVERRIDES[@]}" "$REPO_ROOT/$pb" || { rc=1; echo "!! $pb failed"; }
done
unset MOCK_INSTALL_COMPLETE_TIMEOUTS

waits=$(grep -c 'agent wait-for install-complete' "$MOCK_LOG" || true)
if [ "$waits" -eq 2 ]; then
  echo "==> install-complete timed out once and was retried, as expected"
else
  echo "!! expected 2 install-complete calls (timeout + retry), saw $waits" >&2
  rc=1
fi

# --- Compact topology, then back to SNO ---------------------------------------
# 02 renders one master file per master and cleans up each domain; switching
# back to "sno" must prune master1/master2 rather than apply them again.
echo "==> compact: 02 with sno_topology=compact"
if ansible-playbook -i "$REPO_ROOT/test/inventory" "${LIMIT_ARGS[@]}" \
     "${OVERRIDES[@]}" -e sno_topology=compact "$REPO_ROOT/02-create-sno-cluster.yml" \
     >"$WORKDIR/compact.log" 2>&1; then
  for m in master0 master1 master2; do
    if [ ! -f "$WORKDIR/work/sno01_cluster_${m}.tf" ]; then
      echo "!! compact run did not render sno01_cluster_${m}.tf" >&2; rc=1
    fi
    if ! grep -q "destroy sno01_${m}\$" "$MOCK_LOG"; then
      echo "!! compact run did not stop sno01_${m} before recreating it" >&2; rc=1
    fi
  done
else
  echo "!! 02 failed with sno_topology=compact — see $WORKDIR/compact.log" >&2
  rc=1
fi

echo "==> compact -> sno: 02 prunes master1/master2"
if ansible-playbook -i "$REPO_ROOT/test/inventory" "${LIMIT_ARGS[@]}" \
     "${OVERRIDES[@]}" -e sno_topology=sno "$REPO_ROOT/02-create-sno-cluster.yml" \
     >"$WORKDIR/back-to-sno.log" 2>&1; then
  [ -f "$WORKDIR/work/sno01_cluster_master0.tf" ] || { echo "!! master0 file missing after the sno run" >&2; rc=1; }
  for m in master1 master2; do
    if [ -e "$WORKDIR/work/sno01_cluster_${m}.tf" ]; then
      echo "!! sno01_cluster_${m}.tf survived the switch back to sno" >&2; rc=1
    fi
  done
else
  echo "!! 02 failed after switching back to sno — see $WORKDIR/back-to-sno.log" >&2
  rc=1
fi

# --- 01 and a bastion domain the state does not track ------------------------
# A failed apply can leave the domain defined in libvirt but not in the state;
# 01 must remove that one — and must leave a tracked bastion alone, since
# re-running 01 against a working lab is documented as safe.
bastion_undefines() { grep -c 'undefine --nvram sno01_bastion0$' "$MOCK_LOG" || true; }
bastion_touches() { grep -cE '(destroy|undefine --nvram) sno01_bastion0$' "$MOCK_LOG" || true; }

echo "==> 01 with an untracked sno01_bastion0 domain: removed before apply"
before=$(bastion_undefines)
if MOCK_VIRSH_DOMAINS=sno01_bastion0 MOCK_TOFU_STATE="libvirt_pool.default" \
     ansible-playbook -i "$REPO_ROOT/test/inventory" --limit localhost \
     "${OVERRIDES[@]}" "$REPO_ROOT/01-infra-bastion.yml" >"$WORKDIR/orphan.log" 2>&1; then
  if [ "$(bastion_undefines)" -eq $((before + 1)) ]; then
    echo "    undefined the untracked domain, as expected"
  else
    echo "!! 01 did not undefine the untracked bastion domain" >&2; rc=1
  fi
else
  echo "!! 01 failed with an untracked bastion domain — see $WORKDIR/orphan.log" >&2; rc=1
fi

echo "==> 01 with a bastion and a master the state tracks"
# Also a re-run after 02: the master's disks must leave the state together with
# its domain (01 removes the master files, so a volume left in the state would
# be destroyed under the running VM), and the bastion must stay. A new
# installer tarball is published first: 01 must pick it up rather than keep
# the binary it extracted on the first run.
cp "$REPO_ROOT/test/mock-bin/openshift-install" "$WORKDIR/dist/openshift-install"
echo '# mock-installer-rev2' >> "$WORKDIR/dist/openshift-install"
tar -czf "$WORKDIR/dist/openshift-install-linux.tar.gz" -C "$WORKDIR/dist" openshift-install
dist_checksums
before=$(bastion_undefines)
if MOCK_VIRSH_DOMAINS=sno01_bastion0 \
     MOCK_TOFU_STATE=$'libvirt_pool.default\nlibvirt_domain.sno01_bastion0\nlibvirt_domain.sno01_master0\nlibvirt_volume.sno01_master0_0\nlibvirt_volume.sno01_master0_lvms' \
     ansible-playbook -i "$REPO_ROOT/test/inventory" --limit localhost \
     "${OVERRIDES[@]}" "$REPO_ROOT/01-infra-bastion.yml" >"$WORKDIR/tracked.log" 2>&1; then
  if [ "$(bastion_undefines)" -eq "$before" ]; then
    echo "    tracked bastion untouched, as expected"
  else
    echo "!! 01 undefined a bastion the state still tracks" >&2; rc=1
  fi
  for addr in libvirt_domain.sno01_master0 libvirt_volume.sno01_master0_0 libvirt_volume.sno01_master0_lvms; do
    grep -qxF "[mock-tofu] argv: state rm $addr" "$MOCK_LOG" \
      || { echo "!! 01 left $addr in the state" >&2; rc=1; }
  done
  if grep -q 'argv: state rm libvirt_domain.sno01_bastion0' "$MOCK_LOG"; then
    echo "!! 01 removed the bastion from the state" >&2; rc=1
  fi
  grep -q 'mock-installer-rev2' "$WORKDIR/work/openshift-install" \
    || { echo "!! 01 kept the old openshift-install after the tarball changed" >&2; rc=1; }
else
  echo "!! 01 failed with a tracked bastion — see $WORKDIR/tracked.log" >&2; rc=1
fi

echo "==> 01 after an interrupted extract: the binary follows the tarball"
# The new tarball is already on disk (so get_url reports no change) but the
# extract never finished: the binary and its marker are still the old ones.
# 01 must extract again rather than keep the old installer.
cp "$REPO_ROOT/test/mock-bin/openshift-install" "$WORKDIR/dist/openshift-install"
echo '# mock-installer-rev3' >> "$WORKDIR/dist/openshift-install"
tar -czf "$WORKDIR/dist/openshift-install-linux.tar.gz" -C "$WORKDIR/dist" openshift-install
dist_checksums
cp "$WORKDIR/dist/openshift-install-linux.tar.gz" "$WORKDIR/work/openshift-install-linux.tar.gz"
if ansible-playbook -i "$REPO_ROOT/test/inventory" --limit localhost \
     "${OVERRIDES[@]}" "$REPO_ROOT/01-infra-bastion.yml" >"$WORKDIR/reextract.log" 2>&1 \
   && grep -q 'mock-installer-rev3' "$WORKDIR/work/openshift-install"; then
  echo "    re-extracted the installer, as expected"
else
  echo "!! 01 kept the old installer after an interrupted extract — see $WORKDIR/reextract.log" >&2; rc=1
fi

echo "==> 02 after that 01: the master's disk is imported, not recreated"
mkdir -p "$WORKDIR/pool" && touch "$WORKDIR/pool/sno01_master0_0.qcow2"
if MOCK_TOFU_STATE=$'libvirt_pool.default\nlibvirt_domain.sno01_bastion0' \
     ansible-playbook -i "$REPO_ROOT/test/inventory" "${LIMIT_ARGS[@]}" \
     "${OVERRIDES[@]}" "$REPO_ROOT/02-create-sno-cluster.yml" >"$WORKDIR/import.log" 2>&1 \
   && grep -qF "argv: import -input=false libvirt_volume.sno01_master0_0 $WORKDIR/pool/sno01_master0_0.qcow2" "$MOCK_LOG"; then
  echo "    imported sno01_master0_0 from the pool, as expected"
else
  echo "!! 02 did not import the untracked master volume — see $WORKDIR/import.log" >&2; rc=1
fi
rm -f "$WORKDIR/pool/sno01_master0_0.qcow2"

echo "==> 01 when tofu state list fails: bastion domain left alone"
# A failed listing is not proof of absence; the phase only checks that the
# cleanup was not taken, so 01's own outcome is irrelevant here.
before=$(bastion_touches)
MOCK_VIRSH_DOMAINS=sno01_bastion0 MOCK_TOFU_STATE_LIST_RC=1 \
  ansible-playbook -i "$REPO_ROOT/test/inventory" --limit localhost \
  "${OVERRIDES[@]}" "$REPO_ROOT/01-infra-bastion.yml" >"$WORKDIR/statefail.log" 2>&1 || true
if [ "$(bastion_touches)" -eq "$before" ]; then
  echo "    no destroy/undefine on a failed listing, as expected"
else
  echo "!! 01 removed the bastion although tofu state list failed — see $WORKDIR/statefail.log" >&2; rc=1
fi

# --- RHEL bastion (sno_bastion_os: rhel) -------------------------------------
# The bastion play registers the bastion before anything else. It runs over
# SSH with become, where sudo's secure_path reaches /usr/local/bin but not the
# mock PATH, so a wrapper there points at the shim (same trick as `oc` below).
RHEL_IMAGE="$WORKDIR/rhel-9-kvm.qcow2"
RHEL_ARGS=(-e sno_bastion_os=rhel -e "sno_bastion_os_image=$RHEL_IMAGE"
  -e sno_bastion_rhsm_org_id=1234567 -e sno_bastion_rhsm_activation_key=mock-key)
registers() { grep -c 'mock-subscription-manager\] register$' "$MOCK_LOG" || true; }

echo "==> negative: RHEL bastion without a local image"
# A fresh base dir: the preflight must reject the run before 01 creates
# anything there (libvirt directories, the mirror PKI, rendered .tf files).
RHEL_NEG="$WORKDIR/rhel-neg"
if ansible-playbook -i "$REPO_ROOT/test/inventory" --limit localhost "${OVERRIDES[@]}" \
     -e "sno_base_dir=$RHEL_NEG" -e "sno_tf_dir=$RHEL_NEG/work" -e "sno_pool_dir=$RHEL_NEG/pool" \
     "${RHEL_ARGS[@]}" "$REPO_ROOT/01-infra-bastion.yml" >"$WORKDIR/rhel-noimage.log" 2>&1; then
  echo "!! expected 01 to refuse sno_bastion_os=rhel without the image file" >&2; rc=1
elif ! grep -q 'sno_bastion_os=rhel needs: sno_bastion_os_image' "$WORKDIR/rhel-noimage.log"; then
  echo "!! 01 failed elsewhere — see $WORKDIR/rhel-noimage.log" >&2; rc=1
elif [ -e "$RHEL_NEG" ]; then
  echo "!! the RHEL preflight failed only after 01 had created $RHEL_NEG" >&2; rc=1
else
  echo "    refused by the RHEL preflight before touching the host, as expected"
fi

if [ ${#LIMIT_ARGS[@]} -eq 0 ]; then
  : > "$RHEL_IMAGE"
  export MOCK_RHSM_STATE="$WORKDIR/rhsm-registered"
  printf '#!/bin/sh\nMOCK_LOG=%q MOCK_RHSM_STATE=%q exec %q "$@"\n' \
    "$MOCK_LOG" "$MOCK_RHSM_STATE" "$REPO_ROOT/test/mock-bin/subscription-manager" \
    > /usr/local/bin/subscription-manager
  chmod 0755 /usr/local/bin/subscription-manager
  chmod 0666 "$MOCK_LOG"

  echo "==> 01 with a RHEL bastion: registered once"
  before=$(registers)
  if ansible-playbook -i "$REPO_ROOT/test/inventory" "${OVERRIDES[@]}" "${RHEL_ARGS[@]}" \
       "$REPO_ROOT/01-infra-bastion.yml" >"$WORKDIR/rhel.log" 2>&1 \
     && [ "$(registers)" -eq $((before + 1)) ] \
     && grep -q "source *= \"$RHEL_IMAGE\"" "$WORKDIR/work/sno01_bastion0.tf"; then
    echo "    registered the bastion and rendered the local image"
  else
    echo "!! 01 with a RHEL bastion failed or did not register — see $WORKDIR/rhel.log" >&2; rc=1
  fi

  echo "==> 01 with a RHEL bastion again: not registered twice"
  before=$(registers)
  if ansible-playbook -i "$REPO_ROOT/test/inventory" "${OVERRIDES[@]}" "${RHEL_ARGS[@]}" \
       "$REPO_ROOT/01-infra-bastion.yml" >"$WORKDIR/rhel-rerun.log" 2>&1 \
     && [ "$(registers)" -eq "$before" ]; then
    echo "    left the registration alone, as expected"
  else
    echo "!! 01 re-run failed or registered again — see $WORKDIR/rhel-rerun.log" >&2; rc=1
  fi
  # Back to the default bastion for the phases below.
  rm -f /usr/local/bin/subscription-manager "$MOCK_RHSM_STATE"
  unset MOCK_RHSM_STATE
fi

# --- Negative path: the tofu-output-missing gotcha ---------------------------
# A missing output makes real tofu warn on *stdout* and exit 0, so the callers
# validate the IPv4 shape rather than the exit code. Prove the assert catches it.
echo "==> negative: tofu output -raw bastion_ip returns a warning, exit 0"
if MOCK_TOFU_OUTPUT_MISSING=1 ansible-playbook -i "$REPO_ROOT/test/inventory" \
     --limit localhost "${OVERRIDES[@]}" "$REPO_ROOT/01-infra-bastion.yml" \
     >"$WORKDIR/negative.log" 2>&1; then
  echo "!! expected 01 to fail its bastion-IP assert, but it passed" >&2
  rc=1
elif grep -q 'The bastion has no management IP' "$WORKDIR/negative.log"; then
  echo "    caught by 'Assert the bastion received a DHCP lease' as expected"
else
  echo "!! 01 failed, but not at the bastion-IP assert — see $WORKDIR/negative.log" >&2
  rc=1
fi

# --- 06-add-worker.yml -------------------------------------------------------
# Runs after 01/02 against their sno_tf_dir. --limit localhost skips the
# bastion play: it restarts dnsmasq and reloads HAProxy via systemd, which
# this container does not run (test/mock-run-host.sh is the systemd harness).
WORKER_ARGS=(-i "$REPO_ROOT/test/inventory" --limit localhost "${OVERRIDES[@]}"
  -e sno_worker_approve_csrs=true)
WORKER_DIR="$WORKDIR/work/worker/worker0"
node_images() { grep -c 'mock-oc\] adm node-image create' "$MOCK_LOG" || true; }

echo "==> 06-add-worker.yml: first worker"
# Drop 01's oc so 06's own download/extract path runs (from sno_client_url).
rm -f "$WORKDIR/work/oc" "$WORKDIR/work/openshift-client-linux.tar.gz"
before=$(node_images)
if ansible-playbook "${WORKER_ARGS[@]}" "$REPO_ROOT/06-add-worker.yml" \
     >"$WORKDIR/worker.log" 2>&1 \
   && [ "$(node_images)" -eq $((before + 1)) ] \
   && [ -x "$WORKDIR/work/oc" ] \
   && [ -f "$WORKER_DIR/node.x86_64.iso" ] \
   && cmp -s "$WORKER_DIR/nodes-config.yaml" "$WORKER_DIR/node.x86_64.iso.nodes-config.yaml" \
   && [ -f "$WORKDIR/work/sno01_worker0.tf" ] \
   && grep -q 'argv: apply .*-target=libvirt_domain.sno01_worker0' "$MOCK_LOG" \
   && grep -q 'mock-oc\] adm certificate approve csr-mock1$' "$MOCK_LOG" \
   && ! grep -q 'mock-oc\] adm certificate approve.*csr-done' "$MOCK_LOG"; then
  echo "    built the node ISO, recorded its config, applied only the worker,"
  echo "    approved only the pending CSR"
else
  echo "!! 06 failed or skipped a step — see $WORKDIR/worker.log" >&2; rc=1
fi

echo "==> 06-add-worker.yml again, same config: ISO reused"
before=$(node_images)
if ansible-playbook "${WORKER_ARGS[@]}" "$REPO_ROOT/06-add-worker.yml" \
     >"$WORKDIR/worker-rerun.log" 2>&1 && [ "$(node_images)" -eq "$before" ]; then
  echo "    no rebuild, as expected"
else
  echo "!! 06 re-run failed or rebuilt an unchanged ISO — see $WORKDIR/worker-rerun.log" >&2; rc=1
fi

echo "==> 06-add-worker.yml with a changed worker config: ISO rebuilt"
before=$(node_images)
if ansible-playbook "${WORKER_ARGS[@]}" -e sno_worker_ip=192.168.10.21 \
     "$REPO_ROOT/06-add-worker.yml" >"$WORKDIR/worker-changed.log" 2>&1 \
   && [ "$(node_images)" -eq $((before + 1)) ] \
   && grep -q '192.168.10.21' "$WORKER_DIR/node.x86_64.iso.nodes-config.yaml"; then
  echo "    rebuilt from the new config, as expected"
else
  echo "!! 06 did not rebuild after a config change — see $WORKDIR/worker-changed.log" >&2; rc=1
fi

# --- 05-baremetal-day2.yml ---------------------------------------------------
# Localhost plays only: the iSCSI-target play drives nmcli, targetcli, dnf and
# firewalld on the bastion. oc-mirror's cluster-resources output is faked.
DAY2_ARGS=(-i "$REPO_ROOT/test/inventory" --limit localhost "${OVERRIDES[@]}"
  -e sno_master_layout=baremetal -e sno_disconnected=true)
RES_DIR="$WORKDIR/mirror/working-dir/cluster-resources"
mkdir -p "$RES_DIR"
for f in idms-oc-mirror.yaml itms-oc-mirror.yaml cs-redhat-operator-index-v4-20.yaml \
         cc-redhat-operator-index-v4-20.yaml; do
  echo "# fake $f" > "$RES_DIR/$f"
done

echo "==> 05-baremetal-day2.yml: day-2 on the baremetal layout"
rm -f "$WORKDIR/work/oc" "$WORKDIR/work/openshift-client-linux.tar.gz"
if ansible-playbook "${DAY2_ARGS[@]}" "$REPO_ROOT/05-baremetal-day2.yml" \
     >"$WORKDIR/day2.log" 2>&1; then
  applied=$(grep 'mock-oc\] apply -f .*idms-oc-mirror.yaml' "$MOCK_LOG" | tail -1)
  ok=1
  # §6.2: IDMS, ITMS and CatalogSources by name — never the ClusterCatalog.
  for want in idms-oc-mirror.yaml itms-oc-mirror.yaml cs-redhat-operator-index-v4-20.yaml; do
    case "$applied" in *"$want"*) ;; *) echo "!! 05 did not apply $want" >&2; ok=0 ;; esac
  done
  case "$applied" in *cc-*) echo "!! 05 applied a ClusterCatalog (cc-*.yaml)" >&2; ok=0 ;; esac
  grep -q 'mac-address: "52:54:00:26:A1:12"' "$WORKDIR/work/nncp-master0.yaml" \
    || { echo "!! the NNCP does not select the storage NIC by MAC" >&2; ok=0; }
  grep -q 'mock-oc\] debug node/master0' "$MOCK_LOG" \
    || { echo "!! 05 never ran the iSCSI login check" >&2; ok=0; }
  # support-tools is not mirrored; the debug pod must use the payload image.
  grep -q 'mock-oc\] debug node/master0.* --image=quay.io/openshift-release-dev/ocp-v4.0-art-dev@sha256:' "$MOCK_LOG" \
    || { echo "!! 05's oc debug does not use the release tools image" >&2; ok=0; }
  if [ "$ok" = 1 ]; then
    echo "    applied the mirror manifests by name, rendered the NNCP, ran the iSCSI check"
  else
    rc=1
  fi
else
  echo "!! 05 failed — see $WORKDIR/day2.log" >&2; rc=1
fi

echo "==> negative: 05 on the single layout"
# Only the layout is wrong: disconnected and topology satisfy the assert, so
# the failure can come from the layout condition alone.
if ansible-playbook -i "$REPO_ROOT/test/inventory" --limit localhost "${OVERRIDES[@]}" \
     -e sno_master_layout=single -e sno_disconnected=true -e sno_topology=sno \
     "$REPO_ROOT/05-baremetal-day2.yml" >"$WORKDIR/day2-layout.log" 2>&1; then
  echo "!! expected 05 to refuse sno_master_layout=single" >&2; rc=1
elif grep -q "sno_master_layout == 'baremetal'" "$WORKDIR/day2-layout.log"; then
  echo "    refused by the layout assert, as expected"
else
  echo "!! 05 failed elsewhere — see $WORKDIR/day2-layout.log" >&2; rc=1
fi

# --- 00-aws-host.yml (workstation play) and 99-aws-destroy-host.yml ---------
# The tofu shim answers `output -json` with 127.0.0.1, so 00's wait_for meets
# the port-22 listener above. Its second play configures a real EC2 instance
# (dnf, /dev/kvm, libvirt sockets) and is out of reach here; --limit keeps the
# host it add_host-s out of the run.
AWS_DIR="$WORKDIR/aws"
AWS_SECRET="$WORKDIR/aws-pull-secret.json"
echo '{"auths":{"quay.io":{"auth":"ZmFrZTpmYWtl"},"registry.redhat.io":{"auth":"ZmFrZTpmYWtl"}}}' \
  > "$AWS_SECRET"
AWS_ARGS=(-i "$REPO_ROOT/test/inventory" --limit localhost
  -e "sno_aws_dir=$AWS_DIR" -e '{"sno_aws_allowed_cidrs": ["192.0.2.1/32"]}')

echo "==> 00-aws-host.yml: workstation play"
if ansible-playbook "${AWS_ARGS[@]}" -e "sno_pull_secret_path=$AWS_SECRET" \
     "$REPO_ROOT/00-aws-host.yml" >"$WORKDIR/aws-00.log" 2>&1; then
  for f in host.tf ssh_config id_ed25519 id_ed25519.pub; do
    [ -f "$AWS_DIR/$f" ] || { echo "!! 00 did not write $AWS_DIR/$f" >&2; rc=1; }
  done
  grep -q '"192.0.2.1/32"' "$AWS_DIR/host.tf" \
    || { echo "!! host.tf does not carry sno_aws_allowed_cidrs" >&2; rc=1; }
  echo "    rendered host.tf, SSH key and ssh_config"
else
  echo "!! 00-aws-host.yml failed — see $WORKDIR/aws-00.log" >&2; rc=1
fi

echo "==> negative: 00 with a pull secret that cannot pull the payload"
applies_before=$(grep -c 'mock-tofu\] argv: apply' "$MOCK_LOG" || true)
if ansible-playbook "${AWS_ARGS[@]}" \
     "$REPO_ROOT/00-aws-host.yml" >"$WORKDIR/aws-00-secret.log" 2>&1; then
  echo "!! expected 00 to reject the fake.example.com-only pull secret" >&2; rc=1
elif grep -q 'Assert the pull secret can pull the release payload' "$WORKDIR/aws-00-secret.log" \
     && [ "$(grep -c 'mock-tofu\] argv: apply' "$MOCK_LOG" || true)" -eq "$applies_before" ]; then
  echo "    stopped before tofu apply, as expected"
else
  echo "!! 00 failed elsewhere — see $WORKDIR/aws-00-secret.log" >&2; rc=1
fi

echo "==> negative: 99-aws with state but no host.tf keeps everything"
echo '{"version": 4, "resources": [{"type": "aws_instance", "name": "host"}]}' \
  > "$AWS_DIR/terraform.tfstate"
# Tolerant moves: if 00 failed above there is no host.tf, and set -e must not
# abort the phases that follow.
mv "$AWS_DIR/host.tf" "$AWS_DIR/host.tf.bak" 2>/dev/null || true
if ansible-playbook "${AWS_ARGS[@]}" "$REPO_ROOT/99-aws-destroy-host.yml" \
     >"$WORKDIR/aws-99-guard.log" 2>&1; then
  echo "!! expected 99-aws to refuse without host.tf" >&2; rc=1
elif [ -f "$AWS_DIR/terraform.tfstate" ] && grep -q 'host.tf is' "$WORKDIR/aws-99-guard.log"; then
  echo "    refused and kept the state, as expected"
else
  echo "!! 99-aws failed elsewhere or removed the state — see $WORKDIR/aws-99-guard.log" >&2; rc=1
fi
mv "$AWS_DIR/host.tf.bak" "$AWS_DIR/host.tf" 2>/dev/null || true

echo "==> 99-aws-destroy-host.yml"
if ansible-playbook "${AWS_ARGS[@]}" "$REPO_ROOT/99-aws-destroy-host.yml" \
     >"$WORKDIR/aws-99.log" 2>&1 && [ ! -e "$AWS_DIR" ]; then
  echo "    destroyed and removed $AWS_DIR"
else
  echo "!! 99-aws failed or left $AWS_DIR — see $WORKDIR/aws-99.log" >&2; rc=1
fi

echo "==> 99-aws-destroy-host.yml again: nothing to destroy"
ansible-playbook "${AWS_ARGS[@]}" "$REPO_ROOT/99-aws-destroy-host.yml" \
  >"$WORKDIR/aws-99-noop.log" 2>&1 \
  || { echo "!! 99-aws failed with nothing to destroy — see $WORKDIR/aws-99-noop.log" >&2; rc=1; }

# --- 07-openshift-ai.yml against a mocked oc --------------------------------
# test/mock-bin/oc answers every query with a healthy RHOAI install's value.
RHOAI_ARGS=(-i "$REPO_ROOT/test/inventory" --limit localhost "${OVERRIDES[@]}"
  -e sno_rhoai_enabled=true -e sno_rhoai_admin_password=mock-Passw0rd)
oauth_patches() { grep -c 'mock-oc\] patch oauth cluster' "$MOCK_LOG" || true; }

echo "==> 07-openshift-ai.yml: fresh cluster"
before=$(oauth_patches)
if ansible-playbook "${RHOAI_ARGS[@]}" "$REPO_ROOT/07-openshift-ai.yml" \
     >"$WORKDIR/rhoai.log" 2>&1 && [ "$(oauth_patches)" -eq $((before + 1)) ]; then
  echo "    completed and added the htpasswd provider"
else
  echo "!! 07 failed or did not patch the OAuth config — see $WORKDIR/rhoai.log" >&2; rc=1
fi

echo "==> 07-openshift-ai.yml: provider already configured"
before=$(oauth_patches)
if MOCK_OC_IDPS="corp-ldap sno-htpasswd" ansible-playbook "${RHOAI_ARGS[@]}" \
     "$REPO_ROOT/07-openshift-ai.yml" >"$WORKDIR/rhoai-rerun.log" 2>&1 \
     && [ "$(oauth_patches)" -eq "$before" ]; then
  echo "    left the OAuth config alone, as expected"
else
  echo "!! 07 re-run failed or patched OAuth again — see $WORKDIR/rhoai-rerun.log" >&2; rc=1
fi

echo "==> negative: 07 on an OCP release RHOAI does not support"
if MOCK_OC_OCP_VERSION=5.0.4 ansible-playbook "${RHOAI_ARGS[@]}" \
     "$REPO_ROOT/07-openshift-ai.yml" >"$WORKDIR/rhoai-version.log" 2>&1; then
  echo "!! expected 07 to reject OCP 5.0.4" >&2; rc=1
elif grep -q 'is not in sno_rhoai_supported_ocp' "$WORKDIR/rhoai-version.log"; then
  echo "    rejected by the version assert, as expected"
else
  echo "!! 07 failed elsewhere — see $WORKDIR/rhoai-version.log" >&2; rc=1
fi

echo "==> negative: 07 against a 2.x Operator (no v2 DataScienceCluster)"
if MOCK_OC_DSC_VERSIONS=v1 ansible-playbook "${RHOAI_ARGS[@]}" \
     "$REPO_ROOT/07-openshift-ai.yml" >"$WORKDIR/rhoai-dsc-v1.log" 2>&1; then
  echo "!! expected 07 to reject a CRD without v2" >&2; rc=1
elif grep -q 'this playbook needs v2' "$WORKDIR/rhoai-dsc-v1.log"; then
  echo "    rejected by the DSC version assert, as expected"
else
  echo "!! 07 failed elsewhere — see $WORKDIR/rhoai-dsc-v1.log" >&2; rc=1
fi

# --- 01 with sno_disconnected: registry PKI, trust stores, oc-mirror ---------
# Its own sno_base_dir so the connected lab above stays as it was. Localhost
# only: tasks/mirror-registry.yml runs the registry on the bastion under
# systemd. tasks/mirror-ca.yml (openssl, df) and the localhost half of
# tasks/mirror-content.yml (/etc/hosts, both CA trust stores, update-ca-trust)
# run for real; the oc-mirror shim writes the IDMS it would have and starts an
# HTTPS stand-in for the registry with the certificate mirror-ca just signed,
# so the tag check's ca_path verification is real too. sno_proxy_ip points at
# 127.0.0.1 so the registry name in /etc/hosts and the cert SAN reach it.
export MOCK_REGISTRY_PIDFILE="$WORKDIR/registry.pid"
DISC="$WORKDIR/disc"
DISC_ARGS=(-i "$REPO_ROOT/test/inventory" --limit localhost
  -e "sno_base_dir=$DISC" -e "sno_tf_dir=$DISC/work" -e "sno_pool_dir=$DISC/pool"
  -e "sno_installer_url=file://$WORKDIR/dist/openshift-install-linux.tar.gz"
  -e "sno_client_url=file://$WORKDIR/dist/openshift-client-linux.tar.gz"
  -e "sno_oc_mirror_url=file://$WORKDIR/dist/oc-mirror.tar.gz"
  -e sno_disconnected=true -e sno_cluster_version=5.0.1 -e sno_bastion_disk_size=120
  -e sno_mirror_min_host_disk=1 -e sno_proxy_ip=127.0.0.1
  # One operator package without a channel pin: warned about, not fatal.
  -e '{"sno_mirror_operators": [{"catalog": "registry.redhat.io/redhat/redhat-operator-index:v5.0", "packages": [{"name": "lvms-operator"}]}]}')
REG="bastion0.ocp4.example.com:8443"

echo "==> 01-infra-bastion.yml with sno_disconnected=true"
if ansible-playbook "${DISC_ARGS[@]}" "$REPO_ROOT/01-infra-bastion.yml" \
     >"$WORKDIR/disc.log" 2>&1; then
  ok=1
  ic="$DISC/work/generated/ocp4/install-config.yaml"
  check() { "$@" || { echo "!! disconnected: failed check: ${*: -2}" >&2; ok=0; }; }
  check grep -q 'imageDigestSources:' "$ic"
  check grep -q 'quay.io/openshift-release-dev/ocp-v5.0-art-dev' "$ic"
  check grep -q 'additionalTrustBundlePolicy: Always' "$ic"
  if grep -q 'httpProxy' "$ic"; then echo "!! disconnected install-config still has a proxy" >&2; ok=0; fi
  check grep -q 'mode *= *"none"' "$DISC/work/infra.tf"
  check grep -q "\"$REG\"" "$DISC/mirror/containers/auth.json"
  [ "$(stat -c %a "$DISC/mirror/containers/auth.json")" = 600 ] \
    || { echo "!! the merged pull secret is not 0600" >&2; ok=0; }
  check test -f "/etc/containers/certs.d/$REG/ca.crt"
  check test -f /etc/pki/ca-trust/source/anchors/sno-mirror-ocp4.example.com.crt
  check grep -q "mock-oc-mirror\] umask=0022 .*--cache-dir $DISC/mirror/.cache" "$MOCK_LOG"
  check grep -q 'WARNING: sno_mirror_operators has no channel pin for lvms-operator' "$WORKDIR/disc.log"
  if [ "$ok" = 1 ]; then
    echo "    PKI, trust stores, mirror and install-config all in place"
  else
    rc=1
  fi
else
  echo "!! 01 (disconnected) failed — see $WORKDIR/disc.log" >&2; rc=1
fi

# --- 02 with sno_disconnected: post-install settings on the bastion ---------
# tasks/post-install-disconnected.yml runs `oc` as the bastion user over SSH,
# where neither the mock PATH nor MOCK_LOG reaches. A wrapper in
# /usr/local/bin (on the login PATH, like the real oc) points at the shim and
# its log. Needs the sshd stand-in; skipped on the --limit localhost fallback.
if [ ${#LIMIT_ARGS[@]} -eq 0 ]; then
  # %q: the paths become shell literals, so a checkout under a path with
  # spaces still works.
  printf '#!/bin/sh\nMOCK_LOG=%q exec %q "$@"\n' "$MOCK_LOG" "$REPO_ROOT/test/mock-bin/oc" \
    > /usr/local/bin/oc
  chmod 0755 /usr/local/bin/oc
  chmod 0666 "$MOCK_LOG"
  # What a run with sno_mirror_operators leaves besides the IDMS. updateService
  # must never be applied (it needs the OSUS operator).
  for f in itms-oc-mirror.yaml signature-configmap.yaml cs-redhat-operator-index-v5-0.yaml \
           cc-redhat-operator-index-v5-0.yaml updateService.yaml; do
    echo "# fake $f" > "$DISC/mirror/working-dir/cluster-resources/$f"
  done
  DISC02_ARGS=()
  for a in "${DISC_ARGS[@]}"; do
    [ "$a" = "--limit" ] || [ "$a" = "localhost" ] || DISC02_ARGS+=("$a")
  done

  echo "==> 02-create-sno-cluster.yml with sno_disconnected=true"
  start=$(wc -l < "$MOCK_LOG")
  if ansible-playbook "${DISC02_ARGS[@]}" -e sno_mirror_apply_cluster_resources=true \
       "$REPO_ROOT/02-create-sno-cluster.yml" >"$WORKDIR/disc02.log" 2>&1; then
    calls=$(tail -n +"$((start + 1))" "$MOCK_LOG" | sed -n 's/^\[mock-oc\] //p')
    ok=1
    for c in openshift-redhat-operators openshift-certified-operators openshift-community-operators; do
      grep -q "^patch clustercatalog $c .*Unavailable" <<<"$calls" \
        || { echo "!! $c was not made Unavailable" >&2; ok=0; }
    done
    if grep -q 'clustercatalog openshift-redhat-marketplace' <<<"$calls"; then
      echo "!! patched a ClusterCatalog the cluster does not have" >&2; ok=0
    fi
    # Mirror sets first, then the signature ConfigMap, then the catalogs (cc-
    # and cs- in sort order; OLM v0 and v1 do not depend on each other).
    order=$(sed -n 's|^apply -f .*/cluster-resources/||p' <<<"$calls" | tr '\n' ' ')
    [ "$order" = "idms-oc-mirror.yaml itms-oc-mirror.yaml signature-configmap.yaml cc-redhat-operator-index-v5-0.yaml cs-redhat-operator-index-v5-0.yaml " ] \
      || { echo "!! cluster resources applied in the wrong order or set: $order" >&2; ok=0; }
    grep -q '^wait -f .*cs-redhat-operator-index-v5-0.yaml .*READY' <<<"$calls" \
      || { echo "!! no CatalogSource READY wait" >&2; ok=0; }
    grep -q '^wait -f .*cc-redhat-operator-index-v5-0.yaml .*Serving' <<<"$calls" \
      || { echo "!! no ClusterCatalog Serving wait" >&2; ok=0; }
    if [ "$ok" = 1 ]; then
      echo "    defaults Unavailable, mirror resources applied in order, catalogs waited on"
    else
      rc=1
    fi
  else
    echo "!! 02 (disconnected) failed — see $WORKDIR/disc02.log" >&2; rc=1
  fi
else
  echo "==> 02 with sno_disconnected: skipped (needs the sshd bastion stand-in)"
fi

echo "==> negative: the registry has no release tags after the mirror"
if MOCK_OC_MIRROR_NO_TAGS=1 ansible-playbook "${DISC_ARGS[@]}" \
     "$REPO_ROOT/01-infra-bastion.yml" >"$WORKDIR/disc-notags.log" 2>&1; then
  echo "!! expected 01 to fail on an empty tag list" >&2; rc=1
elif grep -q 'The registry has no tags under openshift/release-images' "$WORKDIR/disc-notags.log"; then
  echo "    caught by the tag check, as expected"
else
  echo "!! 01 failed elsewhere — see $WORKDIR/disc-notags.log" >&2; rc=1
fi

echo "==> negative: unpinned operator with sno_mirror_require_pinned_operators"
if ansible-playbook "${DISC_ARGS[@]}" -e sno_mirror_require_pinned_operators=true \
     "$REPO_ROOT/01-infra-bastion.yml" >"$WORKDIR/disc-unpinned.log" 2>&1; then
  echo "!! expected 01 to refuse the unpinned operator" >&2; rc=1
elif grep -q 'sno_mirror_require_pinned_operators is true' "$WORKDIR/disc-unpinned.log"; then
  echo "    refused by the pinning assert, as expected"
else
  echo "!! 01 failed elsewhere — see $WORKDIR/disc-unpinned.log" >&2; rc=1
fi

echo "==> negative: installer version does not match the mirror pin"
if ansible-playbook "${DISC_ARGS[@]}" -e sno_cluster_version=5.0.2 \
     "$REPO_ROOT/01-infra-bastion.yml" >"$WORKDIR/disc-skew.log" 2>&1; then
  echo "!! expected 01 to refuse sno_cluster_version != sno_mirror_max_version" >&2; rc=1
elif grep -q 'sno_cluster_version == sno_mirror_max_version' "$WORKDIR/disc-skew.log"; then
  echo "    refused by the version-alignment assert, as expected"
else
  echo "!! 01 failed elsewhere — see $WORKDIR/disc-skew.log" >&2; rc=1
fi

echo "==> mocked commands invoked:"
sed 's/^/    /' "$MOCK_LOG"
exit "$rc"
