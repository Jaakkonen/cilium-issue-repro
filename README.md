# Cilium L7 CNP cross-node reply-path drop

Self-contained reproduction of a Cilium bug where cilium-envoy's upstream
reply `SYN,ACK` is dropped with `policy-verdict:none` when the host
firewall is enabled, L7 HTTP rules are in play, and the forward leg
crosses nodes. Client sees 503/timeout; Hubble shows the server pod's
reply to the node's `cilium_host` IP denied.

## Layout

```
.
├── README.md          this file
├── ISSUE.md           upstream issue body (paste into a new Cilium issue)
├── manifests/         the k8s bundle: namespace + client + server + L7 CNPs
├── workaround.yaml    CCNP that clears the drop without removing L7
└── multi-node/        nix flake + scripts to boot a 2-node Talos lab on QEMU
```

## Two ways to run it

### A. Against an existing multi-node cluster

Requires Cilium with `hostFirewall.enabled=true`, kube-proxy replacement,
and at least one `CiliumClusterwideNetworkPolicy` that selects the host
(so the host's ingress is default-deny — that is the trigger).

```sh
kubectl apply -k manifests/
kubectl -n cilium-repro rollout status deploy/server deploy/client
kubectl -n cilium-repro logs -f deploy/client
```

Expect a mix of `000`/`503` on every sweep of `/path0`..`/path9`.

### B. Bring up the lab from scratch

A 1-cp + 1-worker Talos cluster runs in two QEMU VMs with Cilium 1.19.3
and the repro policies. Everything the upstream maintainer needs is in
`multi-node/`.

```sh
cd multi-node
nix develop -c ./start-cluster.sh      # ~5 min
nix develop -c kubectl --kubeconfig state/kubeconfig -n cilium-repro logs -f deploy/client
# when done:
nix develop -c ./stop-cluster.sh
```

Prereqs on the host: Linux with KVM, passwordless `sudo`, `nix` with
flakes enabled. Everything else (talosctl, qemu, OVMF, kubectl, helm) is
pinned in `multi-node/flake.nix`.

## Observing the drop

```sh
kubectl -n kube-system exec -c cilium-agent ds/cilium -- \
  hubble observe --namespace cilium-repro --verdict DROPPED --last 30
```

The dropped flows are all shaped like

```
cilium-repro/server-...:80 (ID:10769) <> 10.244.0.29:49590 (host) \
  policy-verdict:none TRAFFIC_DIRECTION_UNKNOWN DENIED (TCP Flags: SYN, ACK)
```

Source is the server pod's listening port; destination is the node's
`cilium_host` IP on an ephemeral port — cilium-envoy's upstream socket.
The forward leg was forwarded normally; only the reply is denied.

## Confirming the workaround

```sh
kubectl apply -f workaround.yaml
```

Within seconds every `/pathN` probe flips to `200` and Hubble drops in
the namespace stop. Delete the CCNP and the drops come back — the flip
is deterministic either way.

The workaround says "server pods in the repro namespace may initiate
TCP from ephemeral ports to the node". That is exactly the reply flow
the bug is misclassifying. It does not loosen any L7 enforcement on the
real ingress policies.

## Confirming it is L7-specific

Comment out the `rules:` block under `client-egress-to-server` in
`manifests/policy.yaml` (leave the L4 `ports:` entry), re-apply, and the
client flips to 200s. Restoring the block brings the drops back.

## Confirming it is multi-node-specific

With the client pinned to the control-plane node and the server spread
across both nodes (the default in this bundle), most requests cross
nodes and hit the drop. If you remove the `nodeSelector` on the client
and pin server replicas to the same node as the client, every probe
returns 200.

## Cleanup

```sh
kubectl delete ns cilium-repro
kubectl delete ccnp cilium-envoy-reply-workaround --ignore-not-found
kubectl -n kube-system delete cnp coredns-ingress-from-cilium-repro-client --ignore-not-found
```

Or, if you brought up the lab with `start-cluster.sh`, just
`./stop-cluster.sh` and the whole thing goes away.
