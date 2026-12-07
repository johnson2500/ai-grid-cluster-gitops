#!/usr/bin/env bash
# Apply Perses Route and merge destinationCACertificate from the Service CA.
# Optional: ROUTE_HOST=<fqdn> to set spec.host after apply.
set -euo pipefail

NS=${PERSES_NAMESPACE:-openshift-cluster-observability-operator}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)

oc apply -f "$ROOT/docs/lab/manifests/perses-route.yaml"

if [[ -n "${ROUTE_HOST:-}" ]]; then
  oc -n "$NS" patch route perses --type merge -p "{\"spec\":{\"host\":\"${ROUTE_HOST}\"}}"
fi

CA=$(oc get cm openshift-service-ca.crt -n "$NS" -o jsonpath='{.data.service-ca\.crt}')
export CA
oc get route perses -n "$NS" -o json | python3 -c '
import json,sys,os
r=json.load(sys.stdin)
r.setdefault("spec",{}).setdefault("tls",{})["destinationCACertificate"]=os.environ["CA"]
for k in ("status","managedFields"):
  r.pop(k, None)
md=r.get("metadata",{})
for k in ("resourceVersion","uid","creationTimestamp","generation","managedFields"):
  md.pop(k, None)
json.dump(r, sys.stdout)
' | oc apply -f -

echo "Perses Route host: $(oc get route perses -n "$NS" -o jsonpath='{.spec.host}')"
