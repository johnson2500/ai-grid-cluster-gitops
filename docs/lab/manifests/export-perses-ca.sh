#!/usr/bin/env bash
# Export the public CA that verifies hub Perses (service serving cert) for a
# remote console to mount. Writes only the CA certificate (not the private key).
#
# Usage:
#   export KUBECONFIG=<hub-kubeconfig>
#   OUT=<path>/hub-perses-ca.crt ./docs/lab/manifests/export-perses-ca.sh
set -euo pipefail

NS=${PERSES_NAMESPACE:-openshift-cluster-observability-operator}
SECRET=${PERSES_TLS_SECRET:-perses}
OUT=${OUT:?set OUT to the destination .crt path}

mkdir -p "$(dirname "$OUT")"
# Prefer the CA bundle OpenShift injects; fall back to the leaf issuer in tls.crt chain.
if oc get secret "$SECRET" -n "$NS" -o jsonpath='{.data.tls\.crt}' >/dev/null 2>&1; then
  oc get secret "$SECRET" -n "$NS" -o jsonpath='{.data.tls\.crt}' | base64 -d | \
    openssl crl2pkcs7 -nocrl -certfile /dev/stdin 2>/dev/null | \
    openssl pkcs7 -print_certs -out "$OUT" 2>/dev/null \
    || oc get secret "$SECRET" -n "$NS" -o jsonpath='{.data.tls\.crt}' | base64 -d >"$OUT"
else
  echo "secret ${NS}/${SECRET} not found" >&2
  exit 1
fi

# Also try cluster service-ca for clients that trust the signer rather than the leaf chain.
if oc get cm openshift-service-ca.crt -n "$NS" -o jsonpath='{.data.service-ca\.crt}' >/dev/null 2>&1; then
  CA_OUT=${OUT%.crt}-service-ca.crt
  oc get cm openshift-service-ca.crt -n "$NS" -o jsonpath='{.data.service-ca\.crt}' >"$CA_OUT"
  echo "Wrote service CA: $CA_OUT"
fi

echo "Wrote: $OUT"
openssl x509 -in "$OUT" -noout -subject -issuer 2>/dev/null || true
