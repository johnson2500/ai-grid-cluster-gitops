#!/usr/bin/env bash
# rh-ai portal OAuth (OSAC-7903 lab): wire an ingress spoke's OpenShift OAuth to
# the hub Keycloak `osac` realm, so tenant users can sign in at the rh-ai portal
# (maas-portal / maas-ui BFF) through the brokered tenant IdP — what the lab did
# by hand on sno-02:
#
#   1. One OAuth IdP per tenant (type OpenID; this OCP accepts legacy `OpenID`,
#      not `OIDC`) against https://<keycloak>/realms/osac. `name=broker` adds
#      kc_idp_hint to send users directly to a brokered tenant login; bare `name`
#      leaves the hint out and shows the OSAC realm's local login form. Defaults
#      keep both tenant brokers; set OSAC_TENANT_IDPS="osac,osac-tenant-2=grid-tenant-2-idp"
#      to test a local OSAC account for provider `osac` while retaining tenant 2.
#   2. Optional HTPasswd IdP `lab-admin` (cluster-admin break-glass). At least
#      two IdPs are needed for the provider-selection page to render.
#   3. openshift-config trust material: ConfigMap osac-keycloak-ca (the hub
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
# Safe to rerun; the OSAC client secret and CA bundle are refreshed from the
# selected Keycloak, while the lab-admin password is preserved. IdPs the script
# does not manage are preserved too: only the OSAC_TENANT_IDPS entries and
# lab-admin are written, merged into the spoke's existing identityProviders
# list (set OSAC_PRUNE_IDPS=1 to drop everything else instead). Models entitlement for the
# OpenShift-side identity is granted by
# apps/acm-models/maas/policies/2[234]-*-maas-policies.yaml (the
# maas-ui BFF forwards OpenShift identity, not the Keycloak token).
#
# HUB_KUBECONFIG must reach the AI Grid hub (Keycloak admin Secret
# keycloak-secrets in KEYCLOAK_NS); SPOKE_KUBECONFIG the ingress spoke.
# KEYCLOAK_NS (default keycloak), KEYCLOAK_ROUTE (default keycloak),
# HUB_API_SERVER / HUB_TLS_SERVER_NAME and SPOKE_API_SERVER /
# SPOKE_TLS_SERVER_NAME optionally override API endpoints in the kubeconfigs.
# OSAC_TENANT_IDPS defaults to
# "osac=grid-tenant-1-idp,osac-tenant-2=grid-tenant-2-idp";
# a bare provider name omits kc_idp_hint and uses local OSAC login.
# LAB_ADMIN_PASSWORD (default: random; printed once on first creation).
source "$(dirname "$0")/lib.sh"
ns=${KEYCLOAK_NS:-keycloak}
kc_route=${KEYCLOAK_ROUTE:-keycloak}
realm=osac client=openshift-oauth-osac
tenant_idps=${OSAC_TENANT_IDPS:-osac=grid-tenant-1-idp,osac-tenant-2=grid-tenant-2-idp}
idp_names=() idp_hints=()
IFS=',' read -r -a _pairs <<< "$tenant_idps"
for p in "${_pairs[@]}"; do
  if [[ $p == *=* ]]; then
    name=${p%%=*} hint=${p#*=}
    [[ -n $hint ]] || die "bad OSAC_TENANT_IDPS entry: $p (use bare name for local OSAC login)"
  else
    name=$p hint=
  fi
  [[ -n $name ]] || die "bad OSAC_TENANT_IDPS entry: $p (want name or name=broker)"
  idp_names+=("$name") idp_hints+=("$hint")
done

spoke_kubeconfig() {
  [[ -n ${SPOKE_KUBECONFIG:-} ]] || die "set SPOKE_KUBECONFIG to the ingress spoke (rh-ai portal)"
  printf '%s\n' "$SPOKE_KUBECONFIG"
}
soc() {
  local -a oc_args
  oc_args=(--kubeconfig "$(spoke_kubeconfig)")
  if [[ -n ${SPOKE_API_SERVER:-} ]]; then oc_args+=(--server="$SPOKE_API_SERVER"); fi
  if [[ -n ${SPOKE_TLS_SERVER_NAME:-} ]]; then oc_args+=(--tls-server-name="$SPOKE_TLS_SERVER_NAME"); fi
  oc "${oc_args[@]}" "$@"
}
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
if hoc get secret keycloak-secrets -n "$ns" >/dev/null 2>&1; then
  au=$(hoc get secret keycloak-secrets -n "$ns" -o jsonpath='{.data.KC_BOOTSTRAP_ADMIN_USERNAME}' | base64 -d)
  ap=$(hoc get secret keycloak-secrets -n "$ns" -o jsonpath='{.data.KC_BOOTSTRAP_ADMIN_PASSWORD}' | base64 -d)
else
  au=${KEYCLOAK_ADMIN_USERNAME:-}
  ap=${KEYCLOAK_ADMIN_PASSWORD:-}
  if [[ -z $au ]]; then read -r -p "Keycloak admin username: " au; fi
  if [[ -z $ap ]]; then
    read -r -s -p "Keycloak admin password: " ap
    printf '\n' >&2
  fi
fi
[[ -n $au && -n $ap ]] || die "Keycloak admin credentials are required"
# Secrets reach curl through a pipe, never argv.
tok=$(printf %s "$ap" | kc_curl -d grant_type=password -d client_id=admin-cli --data-urlencode "username=$au" \
  --data-urlencode password@- "https://$kchost/realms/master/protocol/openid-connect/token" | jq -r .access_token); unset ap
[[ -n $tok && $tok != null ]] || die "Keycloak admin login failed"
api() { kc_curl -H @<(printf 'Authorization: Bearer %s\n' "$tok") -H 'Content-Type: application/json' "$@"; }
base="https://$kchost/admin/realms/$realm"

cid=$(api "$base/clients?clientId=$client" | jq -r '.[0].id // empty')
[[ -n $cid ]] || die "client $client missing in realm $realm (import the osac realm first: apps/keycloak/components/examples/osac-realm.json)"
kcs=$(api "$base/clients/$cid/client-secret" | jq -r .value)
[[ -n $kcs && $kcs != null ]] || die "client $client has no secret in realm $realm"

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
# Refresh the client secret: the selected Keycloak instance may differ from the
# one previously configured on the spoke.
KCS=$kcs jq -n '{apiVersion:"v1", kind:"Secret", type:"Opaque",
  metadata:{name:"osac-oidc-client-secret", namespace:"openshift-config"},
  stringData:{clientSecret:env.KCS}}' | soc apply -f - >/dev/null
log "spoke: synchronized secret osac-oidc-client-secret"

# CA chain: the hub router's default serving cert (leaf) plus the ingress
# operator CA that signs it, as plain PEM under ca.crt — OAuth reads
# ConfigMap key ca.crt and expects the full chain it will verify against.
hoc get secret router-certs-default -n openshift-ingress -o jsonpath='{.data.tls\.crt}' | base64 -d > /tmp/spoke-ca.$$.pem
hoc get secret router-ca -n openshift-ingress-operator -o jsonpath='{.data.tls\.crt}' | base64 -d >> /tmp/spoke-ca.$$.pem
CA=$(cat /tmp/spoke-ca.$$.pem) jq -n \
  '{apiVersion:"v1", kind:"ConfigMap",
    metadata:{name:"osac-keycloak-ca", namespace:"openshift-config"},
    data:{"ca.crt": env.CA}}' | soc apply -f - >/dev/null
rm -f /tmp/spoke-ca.$$.pem
log "spoke: synchronized ConfigMap osac-keycloak-ca"

# Break-glass cluster-admin via HTPasswd. Keep an existing secret; create the
# optional IdP when htpasswd is available. htpasswd -B = bcrypt.
lab_admin_enabled=true
if ! soc get secret lab-admin-htpasswd -n openshift-config >/dev/null 2>&1; then
  if command -v htpasswd >/dev/null; then
    pw=${LAB_ADMIN_PASSWORD:-$(openssl rand -base64 18 | tr -d '=+/' | cut -c1-20)}
    HASH=$(htpasswd -bnB lab-admin "$pw" | tr -d '\n') jq -n \
      '{apiVersion:"v1", kind:"Secret", type:"Opaque",
        metadata:{name:"lab-admin-htpasswd", namespace:"openshift-config"},
        stringData:{htpasswd:env.HASH}}' | soc apply -f - >/dev/null
    log "spoke: created lab-admin (cluster-admin) — password: $pw (store it; reruns keep it)"
  else
    lab_admin_enabled=false
    log "note: skipping optional lab-admin IdP; htpasswd is unavailable and its Secret is absent"
  fi
else
  log "spoke: secret lab-admin-htpasswd exists, keeping its password"
fi
if [[ $lab_admin_enabled == true ]]; then
  if ! soc get clusterrolebinding lab-admin-cluster-admin >/dev/null 2>&1; then
    jq -n '{apiVersion:"rbac.authorization.k8s.io/v1", kind:"ClusterRoleBinding",
      metadata:{name:"lab-admin-cluster-admin"},
      roleRef:{apiGroup:"rbac.authorization.k8s.io", kind:"ClusterRole", name:"cluster-admin"},
      subjects:[{apiGroup:"rbac.authorization.k8s.io", kind:"User", name:"lab-admin"}]}' \
      | soc apply -f - >/dev/null
    log "spoke: cluster-admin bound to user lab-admin"
  fi
elif (( ${#idp_names[@]} < 2 )); then
  die "lab-admin is unavailable; configure at least two OSAC tenant IdPs"
fi

# OAuth CR: one IdP per tenant plus optional lab-admin. Managed IdPs are merged
# into the spoke's existing identityProviders list: IdPs this script owns (the
# OSAC_TENANT_IDPS names plus lab-admin) are replaced in place, anything else
# already on the cluster is preserved. Set OSAC_PRUNE_IDPS=1 to restore the
# legacy replace-all behavior (drop every IdP not listed here).
prune_idps=${OSAC_PRUNE_IDPS:-0}
managed_names=$(printf '%s\n' "${idp_names[@]}")
if [[ $lab_admin_enabled == true ]]; then managed_names+=$'\nlab-admin'; fi
new_idps=()
for i in "${!idp_names[@]}"; do
  new_idps+=("$(jq -cn --arg name "${idp_names[$i]}" --arg issuer "$issuer" \
    --arg client "$client" --arg hint "${idp_hints[$i]}" '
    {name:$name, mappingMethod:"claim", type:"OpenID",
     openID:({issuer:$issuer, clientID:$client,
              clientSecret:{name:"osac-oidc-client-secret"},
              ca:{name:"osac-keycloak-ca"},
              claims:{preferredUsername:["preferred_username"],
                      name:["name"], email:["email"]}}
            + (if $hint == "" then {} else {extraAuthorizeParameters:{"kc_idp_hint":$hint}} end))}')")
done
if [[ $lab_admin_enabled == true ]]; then
  new_idps+=('{"name":"lab-admin","mappingMethod":"claim","type":"HTPasswd","htpasswd":{"fileData":{"name":"lab-admin-htpasswd"}}}')
fi
if [[ $prune_idps == 1 ]]; then
  kept_idps='[]'
else
  kept_idps=$(soc get oauth cluster -o json | jq --argjson managed "$(printf '%s' "$managed_names" | jq -Rsc 'split("\n")')" \
    '[.spec.identityProviders // [] | .[] | select(.name as $n | $managed | index($n) | not)]')
fi
merged_idps=$(jq -cn --argjson keep "$kept_idps" --argjson add "$(printf '%s\n' "${new_idps[@]}" | jq -sc '.')" '$keep + $add')
if [[ $prune_idps != 1 ]]; then
  preserved=$(printf '%s' "$kept_idps" | jq -r 'if length == 0 then "none" else [.[].name] | join(", ") end')
  log "spoke: preserving pre-existing IdPs not managed by this script: $preserved"
fi
soc patch oauth cluster --type=merge -p "{\"spec\":{\"identityProviders\":$merged_idps}}" >/dev/null
applied_idps=${idp_names[*]}
if [[ $lab_admin_enabled == true ]]; then applied_idps+=" lab-admin"; fi
log "spoke: OAuth CR updated (managed: $applied_idps)"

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

# Verify each provider redirects to the selected OSAC issuer and carries only
# the configured broker hint, if any.
for i in "${!idp_names[@]}"; do
  name=${idp_names[$i]} hint=${idp_hints[$i]}
  probe=$(curl -ksS -o /dev/null -w '%{redirect_url}' \
    "https://$oauthhost/oauth/authorize?approval_prompt=force&client_id=data-science&idp=$name&redirect_uri=https%3A%2F%2Frh-ai.apps.sno-02.workerbm1.example.com%2Foauth2%2Fcallback&response_type=code&scope=user%3Afull&state=probe")
  [[ $probe == *"$issuer/protocol/openid-connect/auth"* ]] || die "authorize idp=$name did not redirect to $issuer (got: ${probe:-none})"
  if [[ -n $hint ]]; then
    [[ $probe == *"kc_idp_hint=$hint"* ]] || die "authorize idp=$name did not redirect with kc_idp_hint=$hint (got: ${probe:-none})"
    log "OK: $name authorize redirects to $issuer with kc_idp_hint=$hint"
  else
    [[ $probe != *"kc_idp_hint="* ]] || die "authorize idp=$name unexpectedly includes a broker hint (got: ${probe:-none})"
    log "OK: $name authorize redirects to the local OSAC login form"
  fi
done
log "done. portal login: https://<portal>/maas-portal/maas/keys-and-subs → provider → OSAC or tenant login"
