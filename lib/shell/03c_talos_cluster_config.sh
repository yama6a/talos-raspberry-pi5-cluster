#!/usr/bin/env bash
# Renders the Talos machine config from inventory.yaml + versions.env + .env and applies it.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/common.sh"

usage() {
  cat << EOF
03c_talos_cluster_config.sh [--reapply] [<host>]
  (none)      every node in maintenance mode: apply insecurely, bootstrap etcd, write the kubeconfig.
              For the first bring-up, or a rebuild after DANGEROUS_reset_talos_cluster.sh.
  --reapply   every node already running: apply over the Talos API with --mode auto, never bootstrap.
              How a config change reaches a live cluster without wiping it.
  <host>      that node only, from maintenance mode, without bootstrapping etcd. To add a node, or to put
              a replaced one back. certSANs and talosconfig endpoints still come from every control-plane
              node, or the node would trust a cert that names only itself.

A worker gets a subset of the control-plane config: no VIP, no certSANs, no etcd tuning, no bootstrap.
The node's role in inventory.yaml decides which. Needs docker with host networking.
EOF
}

# ---- knobs ----
OUTDIR="${CLUSTER_DIR}" # talosctl() mounts it as /work
# Render files, including the pull token, go to an OS temp dir mounted at /scratch. Kept after a failure.
TALOS_SCRATCH="$(mktemp -d)"
PATCH_DIR="${REPO_ROOT}/lib/talos/patches"

CLUSTER="$CLUSTER_NAME"
EPHEMERAL="$EPHEMERAL_SIZE"
VIP="$CLUSTER_VIP"
KVER="$KUBERNETES_VERSION"

# ---- state ----
REAPPLY=false # set by parse_args
JOIN_ONE=""
TARGETS=()
PATCH_ARGS=()      # set by render_patches
PROXY_ENABLED=true # set by parse_args, the inverse of PROXY_DISABLED

# ---- functions ----

parse_args() {
  # Control-plane nodes first, so etcd exists before a worker tries to join it.
  TARGETS=("${CP_HOSTS[@]}" "${WORKER_HOSTS[@]}")
  while [ $# -gt 0 ]; do
    case "$1" in
      -h | --help)
        usage
        exit 0
        ;;
      --reapply)
        REAPPLY=true
        shift
        ;;
      -*) die "unknown flag: $1 (see --help)" ;;
      *)
        JOIN_ONE="$1"
        shift
        ;;
    esac
  done
  if [ "${PROXY_DISABLED}" = true ]; then PROXY_ENABLED=false; fi
  if [ -n "$JOIN_ONE" ]; then
    [ -n "${NODE_ROLE[$JOIN_ONE]:-}" ] || die "unknown node '${JOIN_ONE}': inventory.yaml has ${ALL_HOSTS[*]}"
    TARGETS=("$JOIN_ONE")
  fi
}

print_plan() {
  local h
  echo "Scratch:  ${TALOS_SCRATCH}   (render files, removed by the OS)"
  echo "== Talos cluster setup (talosctl ${TALOSCTL_VERSION}, dockerized) =="
  echo "Cluster:  ${CLUSTER}     VIP: ${VIP}     NIC: ${IFACE}     k8s: ${KVER}     EPHEMERAL cap: ${EPHEMERAL}"
  for h in "${TARGETS[@]}"; do
    printf '  %-12s %-16s %-13s %-16s %s\n' "$h" "${NODE_IP[$h]}" "${NODE_ROLE[$h]}" "${NODE_TYPE[$h]}" "${NODE_INSTALL_DISK[$h]}"
  done
  if [ "$REAPPLY" = true ]; then
    echo "Mode:     reapply to running nodes (--mode auto), no etcd bootstrap"
  elif [ -n "$JOIN_ONE" ]; then
    echo "Mode:     joining ${JOIN_ONE} only, from maintenance mode, no etcd bootstrap"
  fi
  echo "Output:   ${OUTDIR}"
}

# GitHub Packages accepts only a classic token. It lands in the render scratch dir and the machine config, never
# in git.
report_registry_auth() {
  echo
  if [ -z "${GITHUB_GHCR_PULL_TOKEN_SECRET}" ]; then
    echo "   GITHUB_GHCR_PULL_TOKEN_SECRET is empty in .env, so no registry auth. Fine if every image is public."
  else
    echo "   ${GHCR_SERVER} auth from GITHUB_GHCR_PULL_TOKEN_SECRET goes into every node's machine config."
  fi
}

# The cluster PKI: generated once and never rotated, so the cluster identity survives every re-run.
# With only a controlplane.yaml present, extract from it: a fresh `gen secrets` would not match the live nodes.
ensure_secrets_bundle() {
  [ -f "${OUTDIR}/secrets.yaml" ] && return 0
  if [ -f "${OUTDIR}/controlplane.yaml" ]; then
    say "extracting secrets.yaml from the existing controlplane.yaml (preserves the running cluster's PKI)"
    talosctl gen secrets --from-controlplane-config controlplane.yaml -o secrets.yaml
  else
    say "generating a fresh secrets.yaml (new cluster PKI, created once, never rotated)"
    talosctl gen secrets -o secrets.yaml
  fi
}

# Rendered fresh each run from secrets.yaml and the current versions.env and .env, so a version bump reaches
# the nodes. No --install-image or --install-disk: both follow the node, so apply_to patches them per node.
# Since Talos 1.12 the output is multi-document: next to the v1alpha1 document come typed ones (VolumeConfig
# EPHEMERAL, KubeletConfig, KubeNodeConfig, KubeAPIServerConfig, ...). Never append to these files: a second
# document of the same kind and name is rejected. Every change below goes through talosctl's strategic merge
# patch (-p), which matches documents by apiVersion, kind and name, merges into one that exists, adds one that
# does not, and removes one marked `$patch: delete`.
render_base_configs() {
  talosctl gen config "${CLUSTER}" "https://${VIP}:6443" \
    --with-secrets secrets.yaml \
    --kubernetes-version "${KVER}" \
    --output-types controlplane,talosconfig \
    --force
  # gen config writes controlplane.yaml next to talosconfig. Move it out, so the secrets dir keeps only creds.
  mv "${OUTDIR}/controlplane.yaml" "${TALOS_SCRATCH}/controlplane.yaml"

  if [ "${#WORKER_HOSTS[@]}" -gt 0 ]; then
    talosctl gen config "${CLUSTER}" "https://${VIP}:6443" \
      --with-secrets secrets.yaml \
      --kubernetes-version "${KVER}" \
      --output-types worker \
      --force
    mv "${OUTDIR}/worker.yaml" "${TALOS_SCRATCH}/worker.yaml"
  fi
}

# Right after gen config, which leaves talosconfig with no endpoints, so an abort below still leaves it usable.
# Control-plane IPs, not the VIP. A worker cannot proxy the Talos API.
set_talosconfig_endpoints() {
  talosctl config endpoint "${CP_IPS[@]}"
  talosctl config node "${CP_IPS[0]}"
}

# Only a maintenance node answers --insecure. After a reset the nodes reboot at their own pace, so this waits
# until each is really back, or the insecure apply fails on a slow one.
wait_for_maintenance() {
  local host ip
  say "waiting for nodes in maintenance (up to 5 min each)..."
  for host in "${TARGETS[@]}"; do
    ip="${NODE_IP[$host]}"
    printf '   %-12s %-16s ' "$host" "$ip"
    wait_talos_api "$ip" 300 insecure \
      || {
        echo "timed out"
        die "${ip} not in maintenance after 300s. If it is already running, you want --reapply."
      }
    echo "ready"
  done
}

# The config carries the kubelet and control-plane images of versions.env, so a reapply after a Renovate bump
# would upgrade Kubernetes on every node at once, past the checks of `make upgrade-k8s`.
assert_kubernetes_version() {
  local versions
  require kubectl
  use_kubeconfig
  versions="$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.nodeInfo.kubeletVersion}{"\n"}{end}' | sort -u)" \
    || die "kubectl could not list nodes through ${KUBECONFIG}"
  [ "$versions" = "v${KVER}" ] \
    || die "versions.env pins Kubernetes ${KVER}, but the kubelets run $(tr '\n' ' ' <<< "$versions"). Run make upgrade-k8s first."
}

# The opposite test: a secure answer proves the node already holds our PKI.
assert_nodes_running() {
  local host ip
  say "checking the target nodes are running and hold our PKI"
  for host in "${TARGETS[@]}"; do
    ip="${NODE_IP[$host]}"
    printf '   %-12s %-16s ' "$host" "$ip"
    talosctl -e "$ip" -n "$ip" version > /dev/null 2>&1 \
      || die "${ip} does not answer the secure API, so it is not a running node of this cluster. Drop --reapply to initialise it from maintenance."
    echo "running"
  done
}

# Reports rather than asserts: the NIC name depends on firmware and nothing here needs it. The install disk
# is the exception, because the wrong one writes the wrong device.
report_hardware() {
  local host ip disks disk
  for host in "${TARGETS[@]}"; do
    ip="${NODE_IP[$host]}"
    disk="${NODE_INSTALL_DISK[$host]}"
    say "${host} (${ip}, ${NODE_TYPE[$host]}) hardware"
    talosctl -e "$ip" -n "$ip" get cpus --insecure 2> /dev/null | tail -n +2 | sed 's/^/   cpu   /' || true
    talosctl -e "$ip" -n "$ip" get links --insecure 2> /dev/null | tail -n +2 | sed 's/^/   link  /' || true
    disks="$(talosctl -e "$ip" -n "$ip" get disks --insecure 2> /dev/null || true)"
    printf '%s\n' "$disks" | tail -n +2 | sed 's/^/   disk  /'
    grep -qE "[[:space:]/]${disk##*/}([[:space:]]|\$)" <<< "$disks" \
      || die "${host} has no ${disk}, so installing to it would write a device that is not there. Set its installDisk in inventory.yaml to one of the disks listed above."
  done
}

# render_patch <file> [NAME=value...] fills each ${NAME} in a file of PATCH_DIR and adds it to PATCH_ARGS. Dies on a
# placeholder without a value, or the node would get the literal text.
render_patch() {
  local file="$1" text pair
  shift
  text="$(< "${PATCH_DIR}/${file}")"
  for pair in "$@"; do
    text="${text//"\${${pair%%=*}}"/"${pair#*=}"}"
  done
  [[ ! "$text" =~ \$\{[A-Z_0-9]+\} ]] || die "${file}: no value for ${BASH_REMATCH[0]}"
  printf '%s\n' "$text" > "${TALOS_SCRATCH}/${file}"
  PATCH_ARGS+=(-p "@/scratch/${file}")
}

# yaml_list <item...> prints ["a", "b"], so a list fits in one placeholder.
yaml_list() {
  local items
  items="$(printf '"%s", ' "$@")"
  printf '[%s]' "${items%, }"
}

# Talos refuses a v1alpha1 field that a typed document also covers, so each setting goes where 1.14 wants it: the
# typed document when gen config emits one, the v1alpha1 document for what has none (etcd, the VIP, the kubelet).
render_patches() {
  local host="$1" installer offloads
  installer="$(installer_ref_for "$host")"
  PATCH_ARGS=()
  render_patch kubelet.yaml KUBERNETES_VERSION="$KVER"
  render_patch kubeprism.yaml
  render_patch volumes.yaml EPHEMERAL_SIZE="$EPHEMERAL"
  render_patch time-sync.yaml
  render_patch resolvers.yaml
  render_patch node.yaml HOST="$host" INSTALLER_IMAGE="$installer" \
    INSTALL_DISK="${NODE_INSTALL_DISK[$host]}" NODE_TYPE="${NODE_TYPE[$host]}"
  if [ -n "$GITHUB_GHCR_PULL_TOKEN_SECRET" ]; then
    render_patch registry-auth.yaml GHCR_SERVER="$GHCR_SERVER" GHCR_USER="$GHCR_USER" \
      GHCR_PULL_TOKEN="$GITHUB_GHCR_PULL_TOKEN_SECRET"
  fi
  if [ "${NODE_ROLE[$host]}" = controlplane ]; then
    render_patch control-plane.yaml IFACE="$IFACE" VIP="$VIP" PROXY_ENABLED="$PROXY_ENABLED"
    render_patch apiserver.yaml CERT_SANS="$(yaml_list "$VIP" "${CP_IPS[@]}")"
    [ "$CNI_NAME" != none ] || render_patch no-flannel.yaml
  fi
  if [ "${NODE_TYPE[$host]}" = rpi5 ]; then
    offloads="$(printf '%s: false, ' "${RPI5_OFFLOADS_OFF[@]}")"
    render_patch rpi5.yaml IFACE="$IFACE" RINGS_RX="$RPI5_RINGS_RX" RINGS_TX="$RPI5_RINGS_TX" \
      OFFLOADS_OFF="{${offloads%, }}" WATCHDOG_DEVICE="$RPI5_WATCHDOG_DEVICE" WATCHDOG_TIMEOUT="$RPI5_WATCHDOG_TIMEOUT"
  fi
}

# Patches, not `patch mc` later, because every apply-config replaces the whole machine config.
# -e is required on the secure path: gen config --force left talosconfig with no endpoints.
apply_to() {
  local host="$1" ip="${NODE_IP[$1]}"
  shift
  render_patches "$host"
  talosctl apply-config -e "${ip}" -n "${ip}" -f "/scratch/${NODE_ROLE[$host]}.yaml" "${PATCH_ARGS[@]}" "$@"
}

# The cluster is serving, so show the dry run and ask first.
confirm_reapply() {
  local host answer
  say "dry run: what each node would do with this config"
  for host in "${TARGETS[@]}"; do
    echo "   --- ${host} (${NODE_IP[$host]}) ---"
    apply_to "$host" --mode auto --dry-run 2>&1 | sed 's/^/   /'
  done
  warn "volume sizes are fixed when a node is first configured. A size change here reaches new nodes only"
  printf '>> apply to %d running node(s)? Some changes reboot. Type yes: ' "${#TARGETS[@]}"
  read -r answer < /dev/tty 2> /dev/null || answer=""
  [ "$answer" = "yes" ] || die "aborted, nothing applied"
}

apply_configs() {
  local host
  for host in "${TARGETS[@]}"; do
    say "applying ${NODE_ROLE[$host]} config to ${host} (${NODE_IP[$host]})"
    if [ "$REAPPLY" = true ]; then
      apply_to "$host" --mode auto
    else
      apply_to "$host" --insecure
    fi
  done
}

# A secure `version` answer is the ready signal. With --reapply, a node that did not need a reboot passes at once.
wait_for_configured() {
  local host ip
  say "waiting for nodes to settle into their configured state (up to 5 min each)..."
  sleep 10 # let a reboot start, or the old instance answers ready
  for host in "${TARGETS[@]}"; do
    ip="${NODE_IP[$host]}"
    printf '   %-12s %-16s ' "$host" "$ip"
    wait_talos_api "$ip" 300 secure \
      || {
        echo "timed out"
        die "${ip} never came back. Check its console and power"
      }
    echo "ready"
  done
  sleep 10
}

bootstrap_etcd_and_fetch_kubeconfig() {
  talosctl bootstrap -n "${CP_IPS[0]}" # once, on the first control-plane node only
  sleep 10
  say "waiting for cluster health (a few minutes)..."
  talosctl health --wait-timeout 10m || warn "health timed out. Check with kubectl below"
  talosctl kubeconfig .
  say "Done."
  echo "   talosconfig: ${OUTDIR}/talosconfig   (export TALOSCONFIG=${OUTDIR}/talosconfig)"
  echo "   kubeconfig:  ${OUTDIR}/kubeconfig    (export KUBECONFIG=${OUTDIR}/kubeconfig && kubectl get nodes)"
  echo "   to make it your default kubectl context:  make merge-kubeconfig"
}

print_reapply_result() {
  say "reapplied to ${#TARGETS[@]} node(s). Nothing was bootstrapped, the cluster was already running."
  say "Check: make check-health   and   make talosctl -- -n <ip> get mc v1alpha1 -o yaml"
}

print_join_result() {
  if [ "${NODE_ROLE[$JOIN_ONE]}" = worker ]; then
    say "${JOIN_ONE} has its config and is rebooting into it. Its kubelet registers by itself."
  else
    say "${JOIN_ONE} has its config and is rebooting into it. It joins etcd by itself."
  fi
  say "No bootstrap and no new kubeconfig, because this cluster already exists."
}

# ---- main ----

require docker
mkdir -p "${OUTDIR}"
parse_args "$@"
print_plan
report_registry_auth

ensure_secrets_bundle
render_base_configs
set_talosconfig_endpoints

if [ "$REAPPLY" = true ]; then
  assert_kubernetes_version
  assert_nodes_running
  confirm_reapply
else
  wait_for_maintenance
  report_hardware # reads over the insecure API, which a running node refuses
fi

apply_configs
wait_for_configured

if [ "$REAPPLY" = true ]; then
  print_reapply_result
elif [ -n "$JOIN_ONE" ]; then
  print_join_result
else
  bootstrap_etcd_and_fetch_kubeconfig
fi

use_kubeconfig
for host in "${TARGETS[@]}"; do sync_node_taints "$host"; done
