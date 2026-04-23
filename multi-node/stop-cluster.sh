#!/usr/bin/env bash
# Tear down the cluster. Must be run inside `nix develop` (see flake.nix).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
STATE="$HERE/state"
TALOS_STATE="${TALOS_STATE:-/tmp/cir}"
CLUSTER_NAME="${CLUSTER_NAME:-cilium-issue-repro}"

command -v talosctl >/dev/null || { echo "talosctl not in PATH — run via 'nix develop'" >&2; exit 1; }

SUBNET="${SUBNET:-10.9.0.0/24}"

sudo -v
sudo "$(command -v talosctl)" cluster destroy --name "$CLUSTER_NAME" --state "$TALOS_STATE" 2>&1 | tail -10 || true
sudo rm -rf "$TALOS_STATE"
sudo iptables -D INPUT -s "$SUBNET" -j ACCEPT 2>/dev/null || true
rm -f "$STATE/kubeconfig" "$STATE/talosconfig" "$STATE/talos-patch.yaml"
echo "Done."
