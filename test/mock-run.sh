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

  podman run --rm -v "$PWD":/repo:Z -w /repo fedora:44 ./test/mock-run.sh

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
# 01 also fetches oc for the agent ISO step; the mocked installer never runs
# it, so a no-op stub is enough.
mkdir -p "$WORKDIR/dist/client"
printf '#!/bin/sh\nexit 0\n' > "$WORKDIR/dist/client/oc"
chmod +x "$WORKDIR/dist/client/oc"
tar -czf "$WORKDIR/dist/openshift-client-linux.tar.gz" -C "$WORKDIR/dist/client" oc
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
  # `wait_for port: 22` still has to succeed, so park a bare listener there.
  if [ "$(id -u)" = "0" ]; then
    python3 -c "
import socket
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('0.0.0.0', 22)); s.listen(16)
while True:
    try: s.accept()[0].close()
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

echo "==> 01 with a bastion the state tracks: left alone"
before=$(bastion_undefines)
if MOCK_VIRSH_DOMAINS=sno01_bastion0 \
     MOCK_TOFU_STATE=$'libvirt_pool.default\nlibvirt_domain.sno01_bastion0' \
     ansible-playbook -i "$REPO_ROOT/test/inventory" --limit localhost \
     "${OVERRIDES[@]}" "$REPO_ROOT/01-infra-bastion.yml" >"$WORKDIR/tracked.log" 2>&1; then
  if [ "$(bastion_undefines)" -eq "$before" ]; then
    echo "    tracked bastion untouched, as expected"
  else
    echo "!! 01 undefined a bastion the state still tracks" >&2; rc=1
  fi
else
  echo "!! 01 failed with a tracked bastion — see $WORKDIR/tracked.log" >&2; rc=1
fi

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

echo "==> mocked commands invoked:"
sed 's/^/    /' "$MOCK_LOG"
exit "$rc"
