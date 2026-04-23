#!/usr/bin/env bash
# Spin up a 2-node Talos (qemu-based) cluster via `talosctl cluster create`,
# install Cilium with hostFirewall, and apply the L7 reply-drop repro.
#
# Must be invoked inside `nix develop` (see flake.nix) so all binaries and
# OVMF firmware are on PATH/OVMF_FD_DIR.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
STATE="$HERE/state"
# Talos state lives in /tmp because qemu monitor/guest-agent sockets under
# it must fit in 108 bytes; deep repo paths blow past that limit.
TALOS_STATE="${TALOS_STATE:-/tmp/cir}"
CLUSTER_NAME="${CLUSTER_NAME:-cilium-issue-repro}"
WORKERS="${WORKERS:-1}"
SUBNET="${SUBNET:-10.9.0.0/24}"
CILIUM_VERSION="${CILIUM_VERSION:-1.19.3}"
KUBECONFIG_PATH="$STATE/kubeconfig"

CYAN=$'\033[36m'; RST=$'\033[0m'
log() { printf "${CYAN}[repro]${RST} %s\n" "$1"; }
die() { printf "${CYAN}[repro]${RST} ERROR: %s\n" "$1" >&2; exit 1; }

check_prereqs() {
  command -v talosctl >/dev/null || die "talosctl not in PATH — run via 'nix develop'"
  command -v qemu-system-x86_64 >/dev/null || die "qemu-system-x86_64 not in PATH — run via 'nix develop'"
  command -v helm >/dev/null || die "helm not in PATH — run via 'nix develop'"
  command -v kubectl >/dev/null || die "kubectl not in PATH — run via 'nix develop'"
  [ -n "${OVMF_FD_DIR:-}" ] || die "OVMF_FD_DIR not set — run via 'nix develop'"
  [ -f "$OVMF_FD_DIR/OVMF_CODE.fd" ] || die "$OVMF_FD_DIR/OVMF_CODE.fd missing"
  [ -e /dev/kvm ] || die "/dev/kvm missing (KVM required)"
  sudo -n true 2>/dev/null || die "passwordless sudo required for qemu TAP/bridge setup"
}

# Talos machineconfig patch: no flannel, no kube-proxy (Cilium handles both).
write_config_patch() {
  mkdir -p "$STATE"
  cat > "$STATE/talos-patch.yaml" <<'EOF'
cluster:
  network:
    cni:
      name: none
  proxy:
    disabled: true
machine:
  network:
    # NixOS host /etc/resolv.conf is empty (systemd-resolved via nss), so
    # talosctl dnsd has no upstreams. Hard-code public resolvers so the VM
    # can pull factory.talos.dev and container images.
    nameservers:
      - 1.1.1.1
      - 8.8.8.8
EOF
}

create_cluster() {
  log "Creating Talos qemu cluster '$CLUSTER_NAME' (1 cp + $WORKERS worker(s))"
  write_config_patch

  # NixOS default-deny INPUT blocks traffic coming back from the cluster
  # bridge (DHCP replies, API-server responses to host-side kubectl). Open
  # the subnet before talosctl creates the bridge.
  sudo iptables -C INPUT -s "$SUBNET" -j ACCEPT 2>/dev/null || \
    sudo iptables -I INPUT 1 -s "$SUBNET" -j ACCEPT

  # talosctl 1.12 has no --extra-uefi-search-paths flag, so bind-mount OVMF
  # into /usr/share/qemu within a disposable mount namespace. Nothing
  # persists on the host.
  sudo -v
  sudo unshare --mount bash -c "
    set -e
    mkdir -p /usr/share/qemu
    mount --bind '$OVMF_FD_DIR' /usr/share/qemu
    exec '$(command -v talosctl)' cluster create qemu \
      --presets iso \
      --name '$CLUSTER_NAME' \
      --state '$TALOS_STATE' \
      --workers '$WORKERS' \
      --cidr '$SUBNET' \
      --memory-controlplanes 6144 \
      --memory-workers 6144 \
      --config-patch '@$STATE/talos-patch.yaml' \
      --talosconfig-destination '$STATE/talosconfig'
  "
  sudo chown -R "$(id -u):$(id -g)" "$TALOS_STATE" "$STATE/talosconfig"
}

fetch_kubeconfig() {
  log "Fetching kubeconfig"
  talosctl --talosconfig "$STATE/talosconfig" kubeconfig --force --merge=false "$KUBECONFIG_PATH"
}

install_cilium() {
  log "Installing Cilium $CILIUM_VERSION with hostFirewall"
  local server_url api_host api_port
  server_url=$(kubectl --kubeconfig "$KUBECONFIG_PATH" config view --minify -o jsonpath='{.clusters[0].cluster.server}')
  api_host=${server_url#https://}; api_host=${api_host%%:*}
  api_port=${server_url##*:}
  log "apiserver at $api_host:$api_port"
  helm repo add cilium https://helm.cilium.io/ >/dev/null 2>&1 || true
  helm repo update >/dev/null 2>&1
  helm upgrade --install cilium cilium/cilium \
    --kubeconfig "$KUBECONFIG_PATH" \
    --namespace kube-system --version "$CILIUM_VERSION" \
    --set kubeProxyReplacement=true \
    --set k8sServiceHost="$api_host" --set k8sServicePort="$api_port" \
    --set securityContext.capabilities.ciliumAgent='{CHOWN,KILL,NET_ADMIN,NET_RAW,IPC_LOCK,SYS_ADMIN,SYS_RESOURCE,DAC_OVERRIDE,FOWNER,SETGID,SETUID}' \
    --set securityContext.capabilities.cleanCiliumState='{NET_ADMIN,SYS_ADMIN,SYS_RESOURCE}' \
    --set cgroup.autoMount.enabled=false --set cgroup.hostRoot=/sys/fs/cgroup \
    --set operator.replicas=1 \
    --set hostFirewall.enabled=true \
    --set devices='{enp0s2}' \
    --set ipam.mode=kubernetes \
    --wait --timeout=6m
}

apply_host_trigger_ccnp() {
  log "Applying host default-deny trigger CCNP"
  # Trigger host default-deny (any ingress rule on host flips it on),
  # while keeping admin paths (apiserver via talosctl LB at 10.9.0.1,
  # Talos API on :50000) reachable from outside the cluster. The repro
  # relies on the fact that the server→cilium_host reply (ephemeral port)
  # has no matching rule and therefore falls through to deny.
  kubectl --kubeconfig "$KUBECONFIG_PATH" apply -f - <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumClusterwideNetworkPolicy
metadata: {name: host-default-deny-trigger}
spec:
  description: "Force host ingress default-deny."
  nodeSelector: {}
  ingress:
    - fromEntities: [host, remote-node, kube-apiserver]
    - fromEntities: [world]
      toPorts:
        - ports:
            - {port: "6443", protocol: TCP}
            - {port: "50000", protocol: TCP}
EOF
}

apply_repro() {
  local manifests_dir="$(dirname "$HERE")/manifests"
  log "Applying repro from $manifests_dir"
  kubectl --kubeconfig "$KUBECONFIG_PATH" apply -k "$manifests_dir"
  kubectl --kubeconfig "$KUBECONFIG_PATH" -n cilium-repro rollout status deploy/server --timeout=3m
  kubectl --kubeconfig "$KUBECONFIG_PATH" -n cilium-repro rollout status deploy/client --timeout=3m
  log "Repro applied."
}

main() {
  check_prereqs
  create_cluster
  fetch_kubeconfig
  install_cilium
  apply_host_trigger_ccnp
  apply_repro

  log ""
  log "Tail client logs: kubectl --kubeconfig $KUBECONFIG_PATH -n cilium-repro logs -f deploy/client"
  log "Observe drops:    kubectl --kubeconfig $KUBECONFIG_PATH -n kube-system exec -i ds/cilium -c cilium-agent -- hubble observe --namespace cilium-repro --verdict DROPPED --last 30"
  log "Stop:             ./stop-cluster.sh"
}

main "$@"
