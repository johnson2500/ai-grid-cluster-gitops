#!/usr/bin/env bash
# rh-ai portal OAuth (OSAC-7903 lab): wire an ingress spoke's OpenShift OAuth to
# the hub Keycloak `osac` realm, so tenant users can sign in at the rh-ai portal
# (maas-portal / maas-ui BFF) through the brokered tenant IdP — what the lab did
# by hand on sno-02:
#
#   1. One OAuth IdP per tenant (type OpenID; this OCP accepts legacy `OpenID`,
#      not `OIDC`) against https://<keycloak>/realms/osac, each with
#      extraAuthorizeParameters kc_idp_hint=<broker> so its authorize hop skips
#      the osac realm's dead-end password form and lands directly on the
#      tenant's login page (the tenant brokers are hideOnLogin: organization
#      identity-first is not active for this client). Two tenants ship by
#      default: provider `osac` → broker grid-tenant-1-idp, provider
#      `osac-tenant-2` → broker grid-tenant-2-idp; override with
#      OSAC_TENANT_IDPS="name=broker[,name=broker...]".
#   2. HTPasswd IdP `lab-admin` (cluster-admin break-glass). A single IdP renders
#      a dead-end password form, so a second IdP is the minimum for provider
#      selection to render at all.
#   3. openshift-config trust material: ConfigMap keycloak-maas-db-ca (the hub
#      ingress serving chain: router-certs-default leaf + ingress-operator CA)
#      and Secret osac-oidc-client-secret (keycloak client openshift-oauth-osac,
#      shared by every tenant IdP).
#   4. Keycloak side, idempotent: the client's redirectUris gain each spoke
#      callback https://<oauth-host>/oauth2callback/<idp-name>. The
#      keycloak-redirect-uris CronJob only manages `tenant-demo`; this client is
#      ours to keep. The tenant brokers themselves must already exist in the
#      osac realm (mirroring grid-tenant-1-idp; create via the Keycloak admin
#      API like the lab did — see docs/osac-single-login/README.md).
#
# Safe to rerun; existing Secrets/ConfigMaps keep their values (so the
# lab-admin password and the client secret survive). Models entitlement for the
# OpenShift-side identity is granted by
# apps/acm-models/maas/policies/2[234]-*-maas-policies.yaml (the
# maas-ui BFF forwards OpenShift identity, not the Keycloak token).
#
# HUB_KUBECONFIG must reach the AI Grid hub (Keycloak admin Secret
# keycloak-secrets in KEYCLOAK_NS); SPOKE_KUBECONFIG the ingress spoke.
# KEYCLOAK_NS (default maas-db: the lab mimic), KEYCLOAK_ROUTE (default
# keycloak-maas-db), OSAC_TENANT_IDPS (default
# "osac=grid-tenant-1-idp,osac-tenant-2=grid-tenant-2-idp"),
# LAB_ADMIN_PASSWORD (default: random; printed once on first creation).
source "$(dirname "$0")/lib.sh"
ns=${KEYCLOAK_NS:-maas-db}
kc_route=${KEYCLOAK_ROUTE:-keycloak}
realm=osac client=openshift-oauth-osac
tenant_idps=${OSAC_TENANT_IDPS:-osac=grid-tenant-1-idp,osac-tenant-2=grid-tenant-2-idp}
[[ $tenant_idps == *=* ]] || die "OSAC_TENANT_IDPS must be name=broker pairs, comma-separated"
idp_names=() idp_hints=()
IFS=',' read -r -a _pairs <<< "$tenant_idps"
for p in "${_pairs[@]}"; do
  name=${p%%=*} hint=${p#*=}
  [[ -n $name && -n $hint && $name != "$p" ]] || die "bad OSAC_TENANT_IDPS entry: $p (want name=broker)"
  idp_names+=("$name") idp_hints+=("$hint")
done

spoke_kubeconfig() {
  [[ -n ${SPOKE_KUBECONFIG:-} ]] || die "set SPOKE_KUBECONFIG to the ingress spoke (rh-ai portal)"
  printf '%s\n' "$SPOKE_KUBECONFIG"
}
soc() { oc --kubeconfig "$(spoke_kubeconfig)" "$@"; }
require() { command -v "$1" >/dev/null || die "missing dependency: $1"; }
require jq; require openssl
# htpasswd is only needed to mint the break-glass secret; existing installs
# keep theirs, so don't hard-fail reruns on hosts without the binary.
command -v htpasswd >/dev/null || log "note: htpasswd not found — fine unless lab-admin-htpasswd must be created"

# Keycloak route TLS on the lab is the hub ingress self-signed chain; verify
# strictly in deployments that front it with a trusted cert by setting
# KEYCLOAK_TLS_VERIFY=1.
kc_tls_verify=${KEYCLOAK_TLS_VERIFY:-0}
kc_curl() { if [[ $kc_tls_verify == 1 ]]; then curl -fsS "$@"; else curl -ksS "$@"; fi; }

# --- hub side: issuer, admin API, client secret, redirect URI ---------------
hoc get route "$kc_route" -n $ns >/dev/null 2>&1 || die "route $kc_route not found in $ns (set KEYCLOAK_ROUTE)"
kchost=$(hoc get route "$kc_route" -n $ns -o jsonpath='{.spec.host}')
issuer="https://$kchost/realms/$realm"
au=$(hoc get secret keycloak-secrets -n $ns -o jsonpath='{.data.KC_BOOTSTRAP_ADMIN_USERNAME}' | base64 -d)
ap=$(hoc get secret keycloak-secrets -n $ns -o jsonpath='{.data.KC_BOOTSTRAP_ADMIN_PASSWORD}' | base64 -d)
[[ -n $au && -n $ap ]] || die "secret keycloak-secrets missing admin keys in $ns"
# Secrets reach curl through a pipe, never argv.
tok=$(printf %s "$ap" | kc_curl -d grant_type=password -d client_id=admin-cli --data-urlencode "username=$au" \
  --data-urlencode password@- "https://$kchost/realms/master/protocol/openid-connect/token" | jq -r .access_token); unset ap
[[ -n $tok && $tok != null ]] || die "Keycloak admin login failed"
api() { kc_curl -H @<(printf 'Authorization: Bearer %s\n' "$tok") -H 'Content-Type: application/json' "$@"; }
base="https://$kchost/admin/realms/$realm"

cid=$(api "$base/clients?clientId=$client" | jq -r '.[0].id // empty')
[[ -n $cid ]] || die "client $client missing in realm $realm (import the osac realm first: apps/keycloak/components/examples/osac-realm.json)"
kcs=$(api "$base/clients/$cid/client-secret" | jq -r .value)

oauthhost=$(soc get route oauth-openshift -n openshift-authentication -o jsonpath='{.spec.host}')
[[ -n $oauthhost ]] || die "route oauth-openshift missing on the spoke: not an OpenShift cluster?"
cur_uris=$(api "$base/clients/$cid" | jq -c .redirectUris)
for i in "${!idp_names[@]}"; do
  callback="https://$oauthhost/oauth2callback/${idp_names[$i]}"
  # -nc: old jq (RHEL 8) rejects multi-line --argjson values, and without -n jq
  # waits on stdin (there is none) and never evaluates the filter.
  # any(): index() is substring search, not array membership.
  new_uris=$(jq -nc --argjson cur "$cur_uris" --arg cb "$callback" 'if ($cur | any(. == $cb)) then $cur else $cur + [$cb] end')
  [[ "$new_uris" == "$cur_uris" ]] || { cur_uris=$new_uris; log "keycloak: $client redirectUris += $callback"; }
done
jq -n --argjson uris "$cur_uris" '{redirectUris: $uris}' \
  | api -X PUT "$base/clients/$cid" --data-binary @- >/dev/null

# --- spoke side: trust material, credentials, OAuth CR ----------------------
# Client secret: keep an existing one (OpenShift IdP references it by name).
if ! soc get secret osac-oidc-client-secret -n openshift-config >/dev/null 2>&1; then
  KCS=$kcs jq -n '{apiVersion:"v1", kind:"Secret", type:"Opaque",
    metadata:{name:"osac-oidc-client-secret", namespace:"openshift-config"},
    stringData:{clientSecret:env.KCS}}' | soc apply -f - >/dev/null
  log "spoke: created secret osac-oidc-client-secret"
else
  log "spoke: secret osac-oidc-client-secret exists, keeping it"
fi

# CA chain: the hub router's default serving cert (leaf) plus the ingress
# operator CA that signs it, as plain PEM under ca.crt — OAuth reads
# ConfigMap key ca.crt and expects the full chain it will verify against.
if ! soc get configmap keycloak-maas-db-ca -n openshift-config >/dev/null 2>&1; then
  hoc get secret router-certs-default -n openshift-ingress -o jsonpath='{.data.tls\.crt}' | base64 -d > /tmp/spoke-ca.$$.pem
  hoc get secret router-ca -n openshift-ingress-operator -o jsonpath='{.data.tls\.crt}' | base64 -d >> /tmp/spoke-ca.$$.pem
  CA=$(cat /tmp/spoke-ca.$$.pem) jq -n \
    '{apiVersion:"v1", kind:"ConfigMap",
      metadata:{name:"keycloak-maas-db-ca", namespace:"openshift-config"},
      data:{"ca.crt": env.CA}}' | soc apply -f - >/dev/null
  rm -f /tmp/spoke-ca.$$.pem
  log "spoke: created configmap keycloak-maas-db-ca (hub ingress serving chain)"
else
  log "spoke: configmap keycloak-maas-db-ca exists, keeping it"
fi

# Break-glass cluster-admin via HTPasswd. Keeps an existing secret; prints the
# password only when it first creates it. htpasswd -B = bcrypt.
if ! soc get secret lab-admin-htpasswd -n openshift-config >/dev/null 2>&1; then
  command -v htpasswd >/dev/null || die "secret lab-admin-htpasswd missing and htpasswd not installed — create it elsewhere (htpasswd -bnB) or install httpd-tools"
  pw=${LAB_ADMIN_PASSWORD:-$(openssl rand -base64 18 | tr -d '=+/' | cut -c1-20)}
  HASH=$(htpasswd -bnB lab-admin "$pw" | tr -d '\n') jq -n \
    '{apiVersion:"v1", kind:"Secret", type:"Opaque",
      metadata:{name:"lab-admin-htpasswd", namespace:"openshift-config"},
      stringData:{htpasswd:env.HASH}}' | soc apply -f - >/dev/null
  log "spoke: created lab-admin (cluster-admin) — password: $pw (store it; reruns keep it)"
else
  log "spoke: secret lab-admin-htpasswd exists, keeping its password"
fi
if ! soc get clusterrolebinding lab-admin-cluster-admin >/dev/null 2>&1; then
  jq -n '{apiVersion:"rbac.authorization.k8s.io/v1", kind:"ClusterRoleBinding",
    metadata:{name:"lab-admin-cluster-admin"},
    roleRef:{apiGroup:"rbac.authorization.k8s.io", kind:"ClusterRole", name:"cluster-admin"},
    subjects:[{apiGroup:"rbac.authorization.k8s.io", kind:"User", name:"lab-admin"}]}' \
    | soc apply -f - >/dev/null
  log "spoke: cluster-admin bound to user lab-admin"
fi

# OAuth CR: one IdP per tenant plus lab-admin. The full spec is applied, so
# reruns are idempotent but any hand-added provider is replaced — every IdP
# must be listed in OSAC_TENANT_IDPS or it is dropped.
idp_yaml=$(mktemp)
for i in "${!idp_names[@]}"; do
  cat >> "$idp_yaml" <<EOF
    - name: ${idp_names[$i]}
      mappingMethod: claim
      type: OpenID
      openID:
        issuer: $issuer
        clientID: $client
        clientSecret:
          name: osac-oidc-client-secret
        ca:
          name: keycloak-maas-db-ca
        extraAuthorizeParameters:
          kc_idp_hint: ${idp_hints[$i]}
        claims:
          preferredUsername:
            - preferred_username
          name:
            - name
          email:
            - email
EOF
done
soc apply -f - >/dev/null <<EOF
apiVersion: config.openshift.io/v1
kind: OAuth
metadata:
  name: cluster
  annotations:
    ai-grid.lab/purpose: rh-ai-portal-tenant-login
spec:
  identityProviders:
$(cat "$idp_yaml")
    - name: lab-admin
      mappingMethod: claim
      type: HTPasswd
      htpasswd:
        fileData:
          name: lab-admin-htpasswd
EOF
rm -f "$idp_yaml"
log "spoke: OAuth CR applied (${idp_names[*]} + lab-admin)"

# The operator regenerates the oauth server config from the CR but does not
# always roll the pods for every field (extraAuthorizeParameters hit this), so
# watch the deployment and nudge it if it did not move.
before=$(soc get deploy oauth-openshift -n openshift-authentication -o jsonpath='{.metadata.generation}')
sleep 45
after=$(soc get deploy oauth-openshift -n openshift-authentication -o jsonpath='{.metadata.generation}')
if [[ "$before" == "$after" ]]; then
  soc rollout restart deploy/oauth-openshift -n openshift-authentication >/dev/null
  log "spoke: operator did not roll oauth; restarted (extraAuthorizeParameters quirk)"
fi
soc rollout status deploy/oauth-openshift -n openshift-authentication --timeout=5m >/dev/null
soc wait --for=jsonpath='{.status.readyReplicas}'=1 deploy/oauth-openshift -n openshift-authentication --timeout=5m

# Verify every chain: authorize with idp=<name> must 302 to keycloak carrying
# that tenant's hint.
for i in "${!idp_names[@]}"; do
  name=${idp_names[$i]} hint=${idp_hints[$i]}
  probe=$(curl -ksS -o /dev/null -w '%{redirect_url}' \
    "https://$oauthhost/oauth/authorize?approval_prompt=force&client_id=data-science&idp=$name&redirect_uri=https%3A%2F%2Frh-ai.apps.sno-02.workerbm1.example.com%2Foauth2%2Fcallback&response_type=code&scope=user%3Afull&state=probe")
  [[ $probe == *"kc_idp_hint=$hint"* ]] || die "authorize idp=$name did not redirect to keycloak with kc_idp_hint=$hint (got: ${probe:-none})"
  log "OK: $name authorize redirects to keycloak with kc_idp_hint=$hint"
done
log "done. portal login: https://<portal>/maas-portal/maas/keys-and-subs → provider per tenant → tenant login page"
