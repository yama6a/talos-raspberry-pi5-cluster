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

CLUSTER="$CLUSTER_NAME"
EPHEMERAL="$EPHEMERAL_SIZE"
VIP="$CLUSTER_VIP"
KVER="$KUBERNETES_VERSION"

# ---- state ----
REAPPLY=false # set by parse_args
JOIN_ONE=""
TARGETS=()
REGISTRIES_BLOCK="" # set by build_registries_block
RESOLVER_BLOCK=""   # set by build_resolver_block
PROXY_ENABLED=true  # set by parse_args, the inverse of PROXY_DISABLED
# Set by detect_links: the link that holds each node's inventory IP, and that address's prefix length.
declare -A NODE_LINK NODE_PREFIX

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
  echo "Cluster:  ${CLUSTER}     VIP: ${VIP}     gateway: ${NODE_GATEWAY}     k8s: ${KVER}     EPHEMERAL cap: ${EPHEMERAL}"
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

# Every node authenticates every ghcr.io pull, so no namespace needs imagePullSecrets. GitHub Packages accepts
# only a classic token. It lands in the render scratch dir and the machine config, never in git.
# A RegistryAuthConfig document, appended to both role patches.
build_registries_block() {
  echo
  if [ -z "${GITHUB_GHCR_PULL_TOKEN_SECRET}" ]; then
    echo "   GITHUB_GHCR_PULL_TOKEN_SECRET is empty in .env, so no registry auth. Fine if every image is public."
    return 0
  fi
  REGISTRIES_BLOCK="$(
    cat << EOF
---
apiVersion: v1alpha1
kind: RegistryAuthConfig
name: ${GHCR_SERVER}
username: ${GHCR_USER}
password: ${GITHUB_GHCR_PULL_TOKEN_SECRET}
EOF
  )"
  echo "   ${GHCR_SERVER} auth from GITHUB_GHCR_PULL_TOKEN_SECRET goes into every node's machine config."
}

# DHCP no longer runs once a link has static config, so the DNS servers are set here. A ResolverConfig document,
# merged into the one gen config emits, appended to both role patches.
build_resolver_block() {
  local ns
  [ -n "${NODE_GATEWAY}" ] || die "NODE_GATEWAY is empty in .env. Set it to your router's IP, see .env.example"
  [ -n "${NODE_NAMESERVERS}" ] || die "NODE_NAMESERVERS is empty in .env. Set it to your DNS servers, see .env.example"
  RESOLVER_BLOCK="$(
    printf '%s\n' '---' 'apiVersion: v1alpha1' 'kind: ResolverConfig' 'nameservers:'
    for ns in ${NODE_NAMESERVERS}; do printf '  - address: %s\n' "$ns"; done
  )"
}

# Reads the link that holds each node's inventory IP, and its prefix length, from the node itself. Link names
# differ by hardware (end0 on a Pi 5, eno1 on a ThinkCentre), so a hardcoded name would cut a node off.
# The match is on the exact IP, so the VIP that a control-plane node may hold never counts.
# $1: --insecure for nodes in maintenance mode, nothing for running nodes.
detect_links() {
  local host ip found
  say "detecting the link that holds each node's IP"
  for host in "${TARGETS[@]}"; do
    ip="${NODE_IP[$host]}"
    found="$(talosctl -e "$ip" -n "$ip" get addresses -o yaml "$@" 2> /dev/null \
      | yq -r "select(.spec.address // \"\" | test(\"^${ip//./\\.}/\")) | .spec.linkName + \" \" + (.spec.address | sub(\".*/\"; \"\"))" \
      | head -1)"
    [ -n "$found" ] || die "${host} holds no address ${ip}, so its link is unknown. Check that the router hands out ${ip} to ${host}"
    NODE_LINK[$host]="${found% *}"
    NODE_PREFIX[$host]="${found#* }"
    printf '   %-12s %-16s %s/%s\n' "$host" "${NODE_LINK[$host]}" "$ip" "${NODE_PREFIX[$host]}"
    write_network_patch "$host"
  done
}

# Static address and default route on the detected link. A link that loses carrier keeps its address, so a
# bounced link or a router restart no longer drops the node off the LAN until DHCP answers again.
# Control-plane nodes also carry the VIP on that link.
write_network_patch() {
  local host="$1" link="${NODE_LINK[$1]}"
  {
    printf '%s\n' '---' 'apiVersion: v1alpha1' 'kind: LinkConfig' "name: ${link}" 'addresses:'
    printf '  - address: %s/%s\n' "${NODE_IP[$host]}" "${NODE_PREFIX[$host]}"
    printf '%s\n' 'routes:' "  - gateway: ${NODE_GATEWAY}"
    if [ "${NODE_ROLE[$host]}" = controlplane ]; then
      printf '%s\n' '---' 'apiVersion: v1alpha1' 'kind: Layer2VIPConfig' "name: ${VIP}" "link: ${link}"
    fi
  } > "${TALOS_SCRATCH}/net-${host}.yaml"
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

# Talos refuses a v1alpha1 field that a typed document also covers, so each setting goes where 1.14 wants it:
# the typed document when gen config emits one, the v1alpha1 document for what has none (etcd, the VIP).
# The kubelet is the exception: KubeletConfig has no extraMounts, so its document is deleted and the kubelet
# stays in .machine.kubelet. Image and seccomp default are restated there, since gen config set them only in
# the deleted document.
kubelet_block() {
  cat << EOF
  kubelet:
    image: ghcr.io/siderolabs/kubelet:v${KVER}
    defaultRuntimeSeccompProfileEnabled: true
    # The kubelet runs in a container that sees /var/mnt read-only, so a CSI driver needs this bind.
    # rshared makes the driver's per-volume mounts visible on the host too.
    extraMounts:
      - destination: /var/mnt/storage
        type: bind
        source: /var/mnt/storage
        options: [bind, rshared, rw]
    # The default GC starts at 85% of EPHEMERAL, the same point as the default imagefs eviction (15% free).
    # GC at 75% frees space before the kubelet evicts pods. imageMaximumGCAge removes an image unused for a
    # week, counted from kubelet start, not from the pull.
    extraConfig:
      imageGCHighThresholdPercent: 75    # % of EPHEMERAL used that starts image GC
      imageGCLowThresholdPercent: 70     # % of EPHEMERAL used where image GC stops
      imageMaximumGCAge: 168h
EOF
}

# certSANs name the VIP and the control-plane IPs only. A worker serves no apiserver.
write_control_plane_patch() {
  local certsans cni_doc=""
  certsans="$(printf '  - %s\n' "${VIP}" "${CP_IPS[@]}")"
  # From DISABLE_FLANNEL_AND_KUBE_PROXY: none leaves the CNI to you, flannel keeps Talos' own. Flannel is on
  # while its document exists.
  if [ "${CNI_NAME}" = none ]; then
    cni_doc="$(printf '%s\n' '---' 'apiVersion: v1alpha1' 'kind: KubeFlannelCNIConfig' '$patch: delete')"
  fi
  cat > "${TALOS_SCRATCH}/cp-patch.yaml" << EOF
machine:
$(kubelet_block)
cluster:
  # At the defaults, a cold boot saturates the one NVMe, etcd fsyncs stall past a second, and followers call
  # needless elections that lag every watch. Raised 5x, election still 10x heartbeat.
  etcd:
    extraArgs:
      heartbeat-interval: "500"    # ms (etcd default 100)
      election-timeout: "5000"     # ms (etcd default 1000)
---
apiVersion: v1alpha1
kind: KubeletConfig
\$patch: delete
---
# Workloads schedule on the control plane: drop the taint gen config puts there.
apiVersion: v1alpha1
kind: KubeNodeConfig
taints:
  node-role.kubernetes.io/control-plane:
    \$patch: delete
---
# A KubePrismConfig document is what enables KubePrism.
apiVersion: v1alpha1
kind: KubePrismConfig
port: 7445
---
# From DISABLE_FLANNEL_AND_KUBE_PROXY: false leaves kube-proxy to you.
apiVersion: v1alpha1
kind: KubeProxyConfig
enabled: ${PROXY_ENABLED}
${cni_doc}
---
# Memory runs out first on the 8 GB Pis. Weighting free memory 3:1 sends pods to the node with room, instead
# of a near-tie decided by CPU requests.
apiVersion: v1alpha1
kind: KubeSchedulerConfig
config:
  apiVersion: kubescheduler.config.k8s.io/v1
  kind: KubeSchedulerConfiguration
  profiles:
    - schedulerName: default-scheduler
      pluginConfig:
        - name: NodeResourcesFit
          args:
            scoringStrategy:
              type: LeastAllocated
              resources:
                - {name: cpu, weight: 1}
                - {name: memory, weight: 3}
---
apiVersion: v1alpha1
kind: KubeAPIServerConfig
# The Talos default request is far below real use, so the scheduler overpacks the Pis until pods get
# OOM-killed. cpu is the Talos default.
resources:
  requests:
    cpu: 200m
    memory: 2Gi
# Go lets the heap reach twice the live size before it collects. GOMEMLIMIT collects earlier, just under the
# 2Gi request. It counts all Go memory. At peak that is about 1.2 GiB live heap, 300 MiB fragmentation and
# 100 MiB stacks. At 1500MiB the collector ran nonstop and took 5 cores on tc3.
# memprofilerate=0 turns off the Go memory profiler. Go never frees its per-stack records, so they grew by
# 7 MiB a day (golang/go#69590). Talos sets --profiling=false, so nothing reads them.
env:
  GOMEMLIMIT: 1900MiB
  GODEBUG: memprofilerate=0
# Histograms no dashboard or alert reads. A disabled metric is never recorded, so it costs no CPU or memory.
# apiserver_request_duration_seconds stays, because a dashboard reads its _count and _sum.
extraArgs:
  disabled-metrics:
    - apiserver_request_sli_duration_seconds
    - etcd_request_duration_seconds
    - apiserver_watch_events_dispatch_duration_seconds
    - apiserver_response_sizes
    - apiserver_watch_list_duration_seconds
    - apiserver_request_body_size_bytes
    - apiserver_storage_list_duration_seconds
    - apiserver_watch_cache_initialization_duration_seconds
    - apiserver_watch_cache_read_wait_seconds
certExtraSANs:
${certsans}
---
# Talos audits every request by default, mostly leases and controller reads. These rules keep writes to
# real objects: who created, changed or deleted what. The configuration replaces the generated one whole.
apiVersion: v1alpha1
kind: KubeAuditPolicyConfig
configuration:
  apiVersion: audit.k8s.io/v1
  kind: Policy
  omitStages: [RequestReceived] # one event per request instead of two
  rules:
    - level: None
      verbs: [get, list, watch] # most of the volume, and nobody reviews them
    - level: None
      resources:
        - group: coordination.k8s.io
          resources: [leases] # leader election and kubelet heartbeats
    - level: None
      resources:
        - group: ""
          resources: [events, nodes/status, pods/status] # controller status churn, already in metrics
        - group: events.k8s.io
          resources: [events]
    - level: Metadata # never Request or RequestResponse: those log Secret and ConfigMap contents
${RESOLVER_BLOCK}
${REGISTRIES_BLOCK}
EOF
}

# Kubelet mounts, image GC age, KubePrism and DNS only. The link config is per node, in write_network_patch.
write_worker_patch() {
  [ "${#WORKER_HOSTS[@]}" -gt 0 ] || return 0
  cat > "${TALOS_SCRATCH}/worker-patch.yaml" << EOF
machine:
$(kubelet_block)
---
apiVersion: v1alpha1
kind: KubeletConfig
\$patch: delete
---
apiVersion: v1alpha1
kind: KubePrismConfig
port: 7445
${RESOLVER_BLOCK}
${REGISTRIES_BLOCK}
EOF
}

# Talos provisions each volume once, so renaming one on a live cluster orphans the old partition.
# system_disk follows installDisk. Matching on transport would miss a SATA node or pick the wrong NVMe.
# A patch, not appended: gen config already emits an EPHEMERAL VolumeConfig, and this merges into it.
write_volume_config() {
  cat > "${TALOS_SCRATCH}/volumes.yaml" << EOF
---
apiVersion: v1alpha1
kind: VolumeConfig
name: EPHEMERAL
provisioning:
  diskSelector:
    match: system_disk
  maxSize: ${EPHEMERAL}
---
apiVersion: v1alpha1
kind: UserVolumeConfig
name: storage
provisioning:
  diskSelector:
    match: system_disk
  minSize: 50GiB
filesystem:
  type: xfs
EOF
}

# The machine-config half of the Pi 5 `macb` NIC fix (siderolabs/sbc-raspberrypi #91). It lives here, not in a
# `patch mc`, because every apply-config replaces the whole machine config. The why is in docs/03_operating_system.md.
write_rpi5_patch() {
  local k
  {
    echo "---"
    echo "apiVersion: v1alpha1"
    echo "kind: EthernetConfig"
    echo "name: ${IFACE}"
    echo "rings:"
    echo "  rx: ${RPI5_RINGS_RX}"
    echo "  tx: ${RPI5_RINGS_TX}"
    echo "features:"
    for k in "${RPI5_OFFLOADS_OFF[@]}"; do echo "  ${k}: false"; done
    echo "---"
    echo "apiVersion: v1alpha1"
    echo "kind: WatchdogTimerConfig"
    echo "device: ${RPI5_WATCHDOG_DEVICE}"
    echo "timeout: ${RPI5_WATCHDOG_TIMEOUT}"
  } > "${TALOS_SCRATCH}/rpi5-patch.yaml"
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

# The hostname goes in a HostnameConfig document (needs Talos >= 1.12). gen config already ships one, and also
# setting machine.network.hostname fails with "static hostname is already set".
# Install image and disk go in the generated UnattendedInstallConfig, the instance-type label in KubeNodeConfig,
# whose labels merge with the generated ones. Their v1alpha1 twins (.machine.install, .machine.nodeLabels) are
# rejected next to those documents.
# -e is required on the secure path: gen config --force left talosconfig with no endpoints.
apply_to() {
  local host="$1"
  shift
  local ip="${NODE_IP[$host]}" base rpatch ipatch lpatch hpatch=()
  case "${NODE_ROLE[$host]}" in
    controlplane)
      base="/scratch/controlplane.yaml"
      rpatch="/scratch/cp-patch.yaml"
      ;;
    worker)
      base="/scratch/worker.yaml"
      rpatch="/scratch/worker-patch.yaml"
      ;;
  esac
  ipatch="$(printf '{"apiVersion":"v1alpha1","kind":"UnattendedInstallConfig","installer":{"image":"%s"},"provisioning":{"diskSelector":{"match":"disk.dev_path == \\"%s\\""}}}' \
    "$(installer_ref_for "$host")" "${NODE_INSTALL_DISK[$host]}")"
  lpatch="$(printf '{"apiVersion":"v1alpha1","kind":"KubeNodeConfig","labels":{"node.kubernetes.io/instance-type":"%s"}}' \
    "${NODE_TYPE[$host]}")"
  [ "${NODE_TYPE[$host]}" = rpi5 ] && hpatch=(-p @/scratch/rpi5-patch.yaml)
  talosctl apply-config -e "${ip}" -n "${ip}" -f "$base" \
    -p @"$rpatch" \
    -p @/scratch/volumes.yaml \
    -p @"/scratch/net-${host}.yaml" \
    "${hpatch[@]}" \
    -p "$ipatch" \
    -p "$lpatch" \
    -p '{"apiVersion":"v1alpha1","kind":"HostnameConfig","hostname":"'"${host}"'","auto":"off"}' \
    "$@"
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
build_registries_block
build_resolver_block

ensure_secrets_bundle
render_base_configs
set_talosconfig_endpoints
write_control_plane_patch
write_worker_patch
write_volume_config
write_rpi5_patch

if [ "$REAPPLY" = true ]; then
  assert_kubernetes_version
  assert_nodes_running
  detect_links
  confirm_reapply
else
  wait_for_maintenance
  report_hardware # reads over the insecure API, which a running node refuses
  detect_links --insecure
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
