# Lab notes: Perses / Monitoring on workerbm1

COO + Perses UIPlugin enablement for this lab. Cross-cluster OSAC access is
documented without lab IPs in [`durable-perses-access.md`](durable-perses-access.md).

## Hub enablement

```bash
export KUBECONFIG=<hub-kubeconfig>
oc apply -f docs/lab/manifests/coo-perses-monitoring.yaml
oc apply -f docs/lab/manifests/perses-lb-service.yaml
# optional Route (same-cluster / ingress-reachable clients only):
#   ./docs/lab/manifests/apply-perses-route.sh
```

In-cluster console on the hub can keep:

- `console.perses.url`: `https://perses.<operator-ns>.svc:8080`
- `console.perses.project`: dashboards namespace (this lab: `redhat-ods-monitoring`)

## Remote OSAC console

Use MetalLB `perses-lb` (and optional bastion forward). Do **not** point OSAC at
the HostNetwork apps Route alone. Follow [`durable-perses-access.md`](durable-perses-access.md)
and [`manifests/osac-console-perses-values.example.yaml`](manifests/osac-console-perses-values.example.yaml).

## Still blocked on this lab

- ACM MCO + Loki usage-logs need ODF (duplicate OperatorGroup with LVMS in
  `openshift-storage`). Perses metrics dashboards work without that.
