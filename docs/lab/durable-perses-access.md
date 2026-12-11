# Durable Perses access for a remote provider console

## Why a Route / HostNetwork is not enough

Hub ingress is often HostNetwork on the SNO node IP, so an off-cluster OSAC
BFF cannot rely on `*.apps.<hub>` Routes to reach Perses. The in-cluster URL
`https://perses.<ns>.svc:8080` only works when the BFF shares that cluster's
DNS.

The Perses serving-cert SANs are the Service DNS names (`perses.<ns>.svc`),
not the Route host. A client has to dial a reachable IP while presenting that
Service name as TLS SNI (as the URL host and/or `PERSES_SERVER_NAME`).

## Pattern (no hardcoded lab IPs in git)

```text
OSAC BFF
  hostAlias: perses.<ns>.svc  ->  <PERSES_REACHABLE_IP>
  PERSES_URL=https://perses.<ns>.svc[:<port>]
  PERSES_CA_FILE=<hub Perses / service CA>
        |
        v
  MetalLB Service/perses-lb :443  ->  Perses :8080
        ^
        |
  optional bastion: <LISTEN_ADDR>:<LISTEN_PORT> --TCP--> <PERSES_LB_IP>:443
```

Do not settle on `oc port-forward` or an SNI mux as the steady state.

## Hub steps

```bash
export KUBECONFIG=<hub-kubeconfig>

# 1) COO + Perses UIPlugin (if not already): Argo-managed in
#    apps/ai-grid-usage-logs/manifests/01-coo-perses-monitoring.yaml — sync the
#    ai-grid-usage-logs Application instead of applying by hand, and wait for
#    CSV Succeeded and pods Running in openshift-cluster-observability-operator

# 2) LoadBalancer front (VIP assigned by MetalLB / cloud LB — do not pin in git)
oc apply -f docs/lab/manifests/perses-lb-service.yaml
PERSES_LB_IP=$(oc -n openshift-cluster-observability-operator get svc perses-lb \
  -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
echo "PERSES_LB_IP=${PERSES_LB_IP}"

# 3) Export CA for the remote console (path is yours; not committed)
OUT=<workdir>/hub-perses-ca.crt ./docs/lab/manifests/export-perses-ca.sh

# 4) Optional: bastion forward when clients cannot reach the LB VIP directly
LISTEN_ADDR=<bastion-ip-clients-can-reach> \
UPSTREAM_ADDR="${PERSES_LB_IP}" \
  ./docs/lab/manifests/apply-perses-bastion-forward.sh
```

## Remote console Helm

See [`osac-console-perses-values.example.yaml`](manifests/osac-console-perses-values.example.yaml).

| Reachability | `hostAliases[].ip` | `console.perses.url` |
|--------------|--------------------|----------------------|
| BFF can route to LB VIP | `<PERSES_LB_IP>` | `https://<PERSES_SERVICE_DNS>` |
| BFF can only reach bastion | `<LISTEN_ADDR>` | `https://<PERSES_SERVICE_DNS>:<LISTEN_PORT>` |

Create ConfigMap `hub-perses-ca` from the exported cert before the upgrade.
Prefer chart values (hostAliases / serverName / ca bundle) over a live
`oc patch`, which `helm upgrade` would wipe.

## Verify

```bash
PERSES_SVC=perses.openshift-cluster-observability-operator.svc   # or your ns
# Via LB VIP:
curl -sk --resolve "${PERSES_SVC}:443:${PERSES_LB_IP}" \
  "https://${PERSES_SVC}/api/v1/projects"   # expect 401
# Via bastion forward:
curl -sk --resolve "${PERSES_SVC}:${LISTEN_PORT}:${LISTEN_ADDR}" \
  "https://${PERSES_SVC}:${LISTEN_PORT}/api/v1/projects"   # expect 401
```

When those pass, the Monitoring tab in the UI should authorize with hub
OAuth.

## Deprecated lab paths

- A HostNetwork Route URL alone for OSAC clients
- `oc port-forward` + SNI mux + `hostAliases` to loopback / mux
- Real VIP or bastion addresses committed into git
