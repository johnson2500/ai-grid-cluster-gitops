# Durable Perses access for a remote provider console

## Why Route / HostNetwork is not enough

Hub ingress is often **HostNetwork** on the SNO node IP. Off-cluster OSAC BFFs
cannot rely on `*.apps.<hub>` Routes for Perses. In-cluster
`https://perses.<ns>.svc:8080` only works when the BFF shares that cluster DNS.

Perses serving-cert SANs are the Service DNS names (`perses.<ns>.svc`), not the
Route host. Clients must dial a reachable IP while presenting that Service name
as TLS SNI (URL host and/or `PERSES_SERVER_NAME`).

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

Do **not** keep `oc port-forward` or an SNI mux as the steady state.

## Hub steps

```bash
export KUBECONFIG=<hub-kubeconfig>

# 1) COO + Perses UIPlugin (if not already)
oc apply -f docs/lab/manifests/coo-perses-monitoring.yaml
# wait for CSV Succeeded and pods Running in openshift-cluster-observability-operator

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

Create ConfigMap `hub-perses-ca` from the exported cert before upgrade. Prefer
chart values (hostAliases / serverName / ca bundle) over live `oc patch` so
`helm upgrade` does not wipe them.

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

Then Monitoring in the UI with hub OAuth should authorize.

## Deprecated lab paths

- HostNetwork Route URL alone for OSAC clients
- `oc port-forward` + SNI mux + `hostAliases` to loopback / mux
- Committing real VIP / bastion addresses into git
