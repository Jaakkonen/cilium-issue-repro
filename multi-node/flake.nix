{
  description = "Cilium L7 reply-drop multi-node repro (Talos + Cilium)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };
      in {
        devShells.default = pkgs.mkShell {
          packages = with pkgs; [
            talosctl
            kubectl
            kubernetes-helm
            jq
            qemu_kvm
            swtpm
            OVMFFull
            socat
            iproute2
          ];
          # talosctl qemu searches hard-coded FHS paths for OVMF. Export the
          # nix-store path via OVMF_FD so start-cluster.sh can forward it to
          # --extra-uefi-search-paths (the flag exists in talosctl 1.13+).
          shellHook = ''
            export OVMF_FD_DIR="${pkgs.OVMFFull.fd}/FV"
          '';
        };
      });
}
