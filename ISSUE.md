# L7 CNP + host firewall: upstream reply `SYN,ACK` dropped → 503/timeout for cross-node pod-to-pod HTTP

## Summary

With the host firewall enabled and at least one `CiliumClusterwideNetworkPolicy`
selecting the host (so host ingress goes default-deny), cross-node pod-to-pod
HTTP requests forwarded through cilium-envoy fail: the proxy's upstream
connection's `SYN,ACK` from the destination pod is dropped on the
`cilium_host` ingress path with `policy-verdict:none ... DENIED`. Envoy
times out the request and returns 503 (or the downstream caller's own
timeout yields `000`).

The request forwarded fine through the L7 filter — only the reply is
dropped. Same bundle on a single-node cluster works.

A minimal self-contained lab reproducing this (1 control-plane + 1
worker Talos VMs via QEMU, Cilium 1.19.3) is attached; see `multi-node/`
in the bundle.

## What I see

### Client probe

`client` loops `curl -H 'Connection: close'` against the server Service
every ~5 s, sweeping `/path0`..`/path9` through the L7 filter chain:

```
[12:24:32] GET /path0 -> 503
[12:24:47] GET /path1 -> 000
[12:25:02] GET /path2 -> 000
...
```

`000` is curl hitting its `--max-time 15`; `503` is cilium-envoy
synthesising the failure after upstream timeout/retry.

### Hubble drops (all server-pod `SYN,ACK` back to a node's cilium_host)

```
Apr 23 12:24:58.996: cilium-repro/server-...:80 (ID:10769) <> 10.244.0.29:49590 (host) policy-verdict:none TRAFFIC_DIRECTION_UNKNOWN DENIED (TCP Flags: SYN, ACK)
Apr 23 12:24:58.996: cilium-repro/server-...:80 (ID:10769) <> 10.244.0.29:49590 (host) Policy denied DROPPED (TCP Flags: SYN, ACK)
```

Source is the server pod's listening port (80); destination is the node
IP (`host` identity) on an ephemeral port — cilium-envoy's upstream TCP
socket. The verdict is `policy-verdict:none`, i.e. conntrack did not
associate the reply with a tracked forward flow and policy evaluation
found no rule permitting `server → host` on that port. The forward-
direction request to the server was accepted by the L7 filter; only the
reply is denied.

## What I expected

All ten probes should return 200; the policy explicitly permits each
`GET /pathN`. On a single-node cluster, or with the host firewall
disabled, this is what happens.

## Reproduction

Full bundle attached. All images are public (`nginx:1.27-alpine`,
`curlimages/curl:8.11.1`).

```sh
kubectl apply -k manifests/
# trigger host default-deny (the CCNP below, or any existing one that
# selects the host — e.g. via nodeSelector: {})
kubectl apply -f <<EOF
apiVersion: cilium.io/v2
kind: CiliumClusterwideNetworkPolicy
metadata: {name: host-default-deny-trigger}
spec:
  nodeSelector: {}
  ingress:
    - fromEntities: [host, remote-node, kube-apiserver]
EOF
kubectl -n cilium-repro rollout status deploy/server deploy/client
kubectl -n cilium-repro logs -f deploy/client
```

In another terminal:

```sh
kubectl -n kube-system exec -c cilium-agent ds/cilium -- \
  hubble observe --namespace cilium-repro --verdict DROPPED -f
```

### Trigger conditions (all required, confirmed by toggling in the lab)

1. Multi-node cluster, client and at least one server replica on
   different nodes.
2. `hostFirewall.enabled=true`.
3. At least one CCNP selecting the host so host ingress is default-deny.
4. At least one `CiliumNetworkPolicy` with `rules.http` on the server
   pod (the bundle ships 8 to make the failure 100%; with a single L7
   CNP the drop still reproduces but intermittently).

Removing any one of (1)–(4) makes the 503/000 disappear and every probe
return 200.

## Workaround that clears it

```yaml
apiVersion: cilium.io/v2
kind: CiliumClusterwideNetworkPolicy
metadata: {name: cilium-envoy-reply-workaround}
spec:
  nodeSelector: {}
  ingress:
    - fromEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: cilium-repro
            k8s:app: server
      toPorts:
        - ports:
            - {port: "32768", endPort: 65535, protocol: TCP}
```

Within seconds of applying, every `/pathN` returns 200 and Hubble drops
in the namespace stop. Deleting the CCNP brings the drops straight
back. In the lab this flip is deterministic in both directions.

The rule says "server pods in the repro namespace may initiate TCP
from ephemeral ports to the node" — which is exactly the reply leg the
bug is misclassifying. It does not loosen any L7 enforcement on the
real ingress policies.

Dropping `rules.http` from the affected policy and falling back to
L4-only is an alternative that also clears the drops, but at the cost
of losing path/method scoping. The ephemeral-port workaround above
keeps L7 enforcement intact.

## Environment

Lab environment (reproduces deterministically):

- **Cilium**: `v1.19.3`, helm-installed with `hostFirewall.enabled=true`,
  `kubeProxyReplacement=true`, `routingMode=tunnel`,
  `ipam.mode=kubernetes`.
- **Kubernetes**: `v1.35.2`.
- **OS / kernel**: Talos `v1.12.6`, two VMs (1 control-plane + 1
  worker) via `talosctl cluster create qemu`.
- **Datapath extras**: no SPIFFE, no mutual auth, no Gateway API, no
  custom `CiliumEnvoyConfig`.

## Hypothesis (not verified against code)

cilium-envoy on the destination node opens the upstream TCP to the
server pod with the original source identity preserved (the client pod's
identity, not `host`). The server's reply `SYN,ACK` is destined for the
`cilium_host` IP — resolved to `host` identity — on an ephemeral port.
Reverse-direction conntrack lookup doesn't find a matching entry (the
forward flow was tagged with the original source identity, not `host`),
so the reply falls through to policy evaluation. With the host firewall
on and no rule allowing `server → host` on that port, the packet is
dropped. Kubelet probes on the same port work because kubelet's source
identity *is* `host`, so the reply aligns.

## Related (none match exactly)

- #35056, #35535 (closed, fixed 1.16.3): reply-path regression on host,
  same verdict shape, different trigger (external destination).
- #42452: host firewall blocks CoreDNS replies — same "policy-verdict:
  none on reply" pattern, different path.
- #43964: CiliumEnvoyConfig "Cilium policy filter state not found" +
  "Non-local pod can not use original source address" on proxied
  Pod→Pod. Same identity/source-IP area.
- #33243: Envoy-to-colocated-pod 503 with `bpf.hostLegacyRouting`
  workaround.
- #18350: closed long ago, same top-level symptom.

None of these cover this exact combination on 1.19/1.20 as far as I
can tell. The L7 + host-firewall interaction seems to be the missing
corner.

## Expected fix

Either (a) cilium-envoy's upstream reply should short-circuit policy
eval via conntrack the same way kubelet-sourced replies do, or (b) the
generated datapath should install an implicit allow for
`destination-pod → local cilium_host` for the lifetime of the proxied
connection.
