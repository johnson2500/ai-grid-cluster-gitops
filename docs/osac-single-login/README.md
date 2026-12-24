# OSAC single-login (provider console + MaaS)

One `osac` Keycloak realm issues every login on the grid:

1. The AI Grid provider console: hub OpenShift OAuth IdP plus silent hub login
   through the BFF ([OSAC-8173](https://redhat.atlassian.net/browse/OSAC-8173)).
2. MaaS on ingress spokes: the spoke AITenant OIDC (`maas-osac`, audience
   `maas-api`) behind the consumer portal auth proxy and the gateway
   ([OSAC-8563](https://redhat.atlassian.net/browse/OSAC-8563)).

This repo owns the deploy-time pieces. A stock OSAC installer install is
untouched: production points the hub IdP at a real OSAC issuer with
`OSAC_ISSUER`, so the AI Grid path needs no osac-installer realm patches.

The hub OAuth runtime (PKCE, `/api/v1/hub-auth`, `/oauth/callback`, the Perses
hub token) lives in
[ai-grid-provider-console](https://github.com/ai-grid-cloud/ai-grid-provider-console).
The OSAC UI proxy stays plugin-agnostic and only forwards the Keycloak token.

```text
Provider console                          MaaS consumer / gateway
────────────────                          ───────────────────────
osac realm ──► hub OpenShift OAuth        osac realm ──► AITenant OIDC
               IdP osac + OAuthClient                    client maas-osac
               ai-grid-proxy                             audience maas-api
               redirect …/oauth/callback                 issuer …/realms/osac
                        │                                         │
               BFF Secret ai-grid-hub-oauth              Authorino + maas-gateway-auth
               console.hubOAuth.* / HUB_OAUTH_*          consumer-portal auth proxy
```

## Two Keycloak components

| Component | Path | When to use |
|-----------|------|-------------|
| Full lab realm | `apps/keycloak/components/examples/osac-realm.json` | Default examples overlay: `maas-api`, `maas-osac`, `openshift-oauth-osac`, `osac-ui`, plus brokered IdP shape. Imported only when the realm does not already exist. |
| Slim hub stand-in | `apps/keycloak/components/osac-federation/realm-osac.yaml` | Hub-only federation lab: `openshift-oauth-osac` and the `ai-grid-provider-admins` group via `KeycloakRealmImport`. Enable from a hub Keycloak overlay when running `hub-federation.sh` without the full examples realm. |

Production: skip both stand-ins and federate with
`OSAC_ISSUER=https://<osac-keycloak>/realms/osac`, handing
`Secret/osac-federation` and `ConfigMap/osac-federation-ca` to the hub
`openshift-config` namespace.

## Argo merge-order trap (lab)

If a lab set the `rhoai` Application to `create-only` or removed auto-sync so
a live AITenant change would not heal back to `saas`:

1. Merge this gitops change first; the AITenant policy is already on `osac` /
   `maas-osac` / `maas-api`.
2. Restore Argo sync second.

If sync comes back before the policy lands, the ingress spokes revert to
`saas` / `tenant-demo`.

## Scripts (provider-console federation)

All under `scripts/osac-single-login/`. Hub access: `HUB_KUBECONFIG` (or
`KUBECONFIG`). Keycloak namespace: `KEYCLOAK_NS` (default `keycloak`; labs
often `maas-db`).

| Script | Purpose |
|--------|---------|
| `hub-federation.sh` | Hub IdP, CRB, optional `ai-grid-proxy` OAuthClient |
| `verify-hub-federation.sh` | Checks IdP / binding / BFF callback on OAuthClient |
| `bff-hub-oauth-config.sh` | Emit `HUB_OAUTH_*` env from live hub state |
| `bff-hub-oauth-secret.sh` | Apply Secret for `console.hubOAuth.existingSecret` |
| `spoke-portal-oauth.sh` | Legacy spoke OpenShift OAuth IdP wiring; not the direct `rh-ai` MaaS portal flow |

### rh-ai MaaS portal direct OSAC OIDC (SNO-02 lab)

> **Disabled.** The RHOAI Dashboard gateway's OpenShift login (`kube-auth-proxy`)
> runs in front of this proxy and conflicts with it. OSAC OIDC users sign in at
> `https://maas.apps.<site>/maas-portal/`, the consumer portal that
> ai-gateway-controller builds from the AITenant's `spec.oidc`. The `rh-ai`
> Dashboard `/maas-portal` keeps its OpenShift login.

The opt-in `apps/rhoai/portal-auth` source adds a dedicated OIDC proxy and an
AuthPolicy for the Dashboard-owned `/maas-portal` route. It is enabled only by
`apps/rhoai/portal-auth-sno-02.yaml` for SNO-02's `rh-ai` host. The proxy uses
the OSAC realm's `maas-osac` client under `/maas-portal/oauth2`, because the
Dashboard's own OpenShift login already owns `/oauth2` on the same host.
`https://<rh-ai host>/maas-portal/oauth2/callback` must be present in that
client's redirect URIs. The policy checks the proxy session and forwards the
OSAC access token and identity claims to the portal backend. The separate
`maas.apps` consumer-portal flow is unchanged.

After Argo sync, verify the route, proxy and AuthPolicy health, then complete a
fresh browser login and confirm that MaaS receives the OSAC token's `groups`
and top-level `org_id`. Keep the temporary OpenShift `ai-grid-users` membership
in place until models and the OSAC subscription are confirmed in the portal. A
rendered chart alone does not verify the live OIDC, token-claim or entitlement
flow.

### Legacy spoke OpenShift OAuth flow (OSAC-7903 lab)

The steps below configure spoke OpenShift OAuth IdPs for the older portal flow.
They do not configure the direct OIDC integration above; do not run
`spoke-portal-oauth.sh` to set up the new `rh-ai` MaaS portal path.


The rh-ai portal (`maas-portal` / `maas-ui` BFF, `--auth-method=user_token`)
authenticates against the **spoke's OpenShift OAuth**, not the Keycloak
`maas-osac` client (that path only serves the `maas.apps` consumer portal).
Tenant users therefore need the spoke itself federated to Keycloak:

```
portal → spoke OAuth (client data-science) → IdP `osac` (tenant-1) / `osac-tenant-2` (tenant-2)
       → keycloak realm osac (kc_idp_hint per IdP) → broker grid-tenant-{1,2}-idp → tenant login
       → /oauth2callback/<idp> → portal session (OpenShift identity)
```

`spoke-portal-oauth.sh` (rerunnable) creates the OpenID IdP `osac` with
`extraAuthorizeParameters.kc_idp_hint=<broker>` when its `OSAC_TENANT_IDPS`
entry is `osac=<broker>` — the
broker is `hideOnLogin` (organization-linked) and the realm's identity-first
routing is not active for this client, so the hint is what makes the provider
hop land on the tenant login page instead of a dead-end password form. It also
adds the break-glass HTPasswd IdP `lab-admin` when its password file exists or
`htpasswd` is available (two IdPs are required for the provider-selection page
to render), the `openshift-config` trust material
(ConfigMap `osac-keycloak-ca` from the hub ingress serving chain, Secret
`osac-oidc-client-secret` from the `openshift-oauth-osac` client), the
`lab-admin-cluster-admin` ClusterRoleBinding, and the spoke callback in the
Keycloak client's `redirectUris` (the `keycloak-redirect-uris` CronJob manages
only `tenant-demo`).

For a local-account smoke test against the OSAC realm, use a bare provider name
so no broker hint is sent. This keeps tenant 2 brokered while using OSAC's local
login form for tenant 1:

```sh
HUB_KUBECONFIG=/root/kubeconfig.sno-01 \
SPOKE_KUBECONFIG=/root/kubeconfig.sno-02 \
HUB_API_SERVER=https://192.168.122.101:6443 \
HUB_TLS_SERVER_NAME=api.sno-01.maas-lab.example.com \
SPOKE_API_SERVER=https://192.168.122.102:6443 \
SPOKE_TLS_SERVER_NAME=api.sno-02.workerbm1.example.com \
KEYCLOAK_NS=keycloak \
KEYCLOAK_ROUTE=keycloak \
OSAC_TENANT_IDPS='osac,osac-tenant-2=grid-tenant-2-idp' \
  scripts/osac-single-login/spoke-portal-oauth.sh
```

Select `osac` and sign in with the local OSAC account. The script refreshes the
spoke's `openshift-oauth-osac` client secret and CA bundle from the Keycloak
selected by `KEYCLOAK_NS` and `KEYCLOAK_ROUTE` (defaults: `keycloak` and
`keycloak`). Set `HUB_API_SERVER`, `HUB_TLS_SERVER_NAME`, `SPOKE_API_SERVER`,
and `SPOKE_TLS_SERVER_NAME` when the kubeconfig API endpoints need overrides.
If `keycloak-secrets` is absent in the selected namespace, the helper prompts
for the Keycloak admin username and password; the password prompt does not echo.

In the legacy flow, the BFF forwards the OpenShift identity, so `/v1/models`
uses OpenShift groups rather than Keycloak claims. The direct OSAC OIDC flow is
intended to pass OSAC token claims; keep the temporary OCP Group until the live
smoke test confirms the models and OSAC subscription are visible. The legacy
membership comes from the OCP Group created by the `osac` IdP login plus
`apps/acm-models/maas/policies/22-osac-portal-users-maas-policies.yaml`
(Group `ai-grid-users` + `MaaSSubscription`/`MaaSAuthPolicy`
`osac-portal-users`, plus the `dec-preview` entry in
`23-osac-portal-users-preview-maas-policies.yaml`).

### Multi-tenant login (tenant-2 and beyond)

Per-tenant login needs four pieces, one per tenant:

1. **A broker in the `osac` realm** (Identity Provider instance, type `oidc`)
   mirroring `grid-tenant-1-idp`: same shape, tenant realm's URLs, `saas-broker`
   client + that realm's secret, `hideOnLogin: true`, `syncMode: FORCE`. The
   tenant realm's `saas-broker` must already trust the osac broker endpoint
   redirect (the `grid-tenant-*-idp-realm.json` files ship both).
2. **A spoke OAuth IdP** — one provider per tenant on the login page.
   `spoke-portal-oauth.sh` takes these from
   `OSAC_TENANT_IDPS="name[=broker][,...]"` (default
   `osac=grid-tenant-1-idp,osac-tenant-2=grid-tenant-2-idp`). A broker adds
   `kc_idp_hint`; a bare name uses the OSAC realm's local login form. The script
   adds each `/oauth2callback/<idp>` to the Keycloak client and merges its IdPs
   into the spoke's existing OAuth CR — IdPs the script manages are replaced in
   place, everything else is preserved (set `OSAC_PRUNE_IDPS=1` to drop
   unmanaged IdPs instead).
3. **An OCP Group + policies file** for the tenant's portal users
   (`24-osac-portal-users-tenant-2-maas-policies.yaml` is the template). The
   Group starts empty; the claim-mapped UUID user name is only knowable after
   the tenant user's first login, so add it then.
4. **Tenant user credentials** in the tenant realm (reset via the admin API,
   verify with an `admin-cli` password grant).

### Spoke portal login: troubleshooting (OSAC-7903 lab findings)

Symptom: the portal login **rejects valid tenant credentials** on the
keycloak form. Check which form is actually rejecting first — the address
bar (and page title) name the realm:

- `…/realms/grid-tenant-1-idp/…` — "Sign in to **grid-tenant-1-idp**":
  the tenant realm; tenant users' credentials belong here.
- `…/realms/osac/…` — "Sign in to **osac**": the hub stand-in realm.
  Tenant users do **not** exist here, so valid tenant credentials fail with
  "Invalid username or password" — the credentials are fine, the form is
  wrong.

The usual cause of landing on the bare `osac` form is a **stale keycloak
session cookie** (e.g. from logins before an OAuth pod roll or realm
change): the browser resumes an old auth session instead of following
`kc_idp_hint` into the tenant broker. Fix: retry in a fresh private window
or clear cookies for the keycloak host. If a truly fresh session still
lands on the `osac` form, the hint is not being sent — check the OAuth CR's
`extraAuthorizeParameters` and that `oauth-openshift` rolled after it was
set (the operator does not always roll for that field).

Server-side checks (no browser needed):

- **Tenant password**: password-grant against the tenant realm with
  `admin-cli` (it has direct access grants; `saas-broker` does not):
  `curl -sk -d grant_type=password -d client_id=admin-cli -d username=alice
  --data-urlencode "password=…" "$KC/realms/grid-tenant-1-idp/protocol/openid-connect/token"`
- **Full browser flow**: walk the authorize hop with a cookie jar —
  `oauth/authorize?…idp=osac` → keycloak (303, sets session cookies) →
  `broker/grid-tenant-1-idp/login` (303 with cookies, 400 without them —
  that 400 is expected for a cookie-less probe) → tenant login form → POST
  credentials → 302 back to `broker/…/endpoint` with a code.
- **Break-glass HTPasswd**: fetch `secret/lab-admin-htpasswd`
  (openshift-config) and run `htpasswd -vb <file> lab-admin <password>`.

### maas-api entitlement probes (header path)

The rh-ai BFF injects identity headers; maas-api's `/v1/models` check can be
reproduced in-cluster against the maas-api pod (`localhost:8443`):

- an `Authorization` header must be **present** (any non-empty value passes
  the existence check; `Bearer sk-oai-…` API keys additionally require an
  `X-Maas-Subscription` header),
- `X-MaaS-Group` must be a **JSON array** (`["ai-grid-users"]`) or
  Authorino's bracket-wrapped form (`[ai-grid-users]`) — a bare group name
  is rejected; error `refId`s 001/002/003 mean empty username / missing
  group header / unparseable group header respectively.

A user seeing zero models has no subscription matching their **OpenShift**
groups (not keycloak claims) — grant via the `ai-grid-users` Group and the
`osac-portal-users(-preview)` policies above.


### Lab (stand-in realm on the hub)

1. Enable `apps/keycloak/components/osac-federation` on the hub Keycloak
   overlay (or apply `realm-osac.yaml` once `Secret/ai-grid-hub-federation`
   exists). Prefer the examples `osac-realm.json` path when the same Keycloak
   must also serve MaaS clients.
2. Deploy the provider console (needs `ClusterRole/ai-grid-provider-admin`).
3. Federate with the BFF callback host:

```bash
export HUB_KUBECONFIG=/path/to/hub.kubeconfig
export KEYCLOAK_NS=keycloak   # or maas-db
export OSAC_PROXY_REDIRECTS="https://ai-grid-provider-console-ai-grid.apps.example.com/oauth/callback"
./scripts/osac-single-login/hub-federation.sh
./scripts/osac-single-login/verify-hub-federation.sh
```

### Production (real OSAC realm)

Hand off trust into the hub `openshift-config` namespace, then:

```bash
export OSAC_ISSUER=https://keycloak.example.com/realms/osac
# Secret osac-federation (clientSecret) + ConfigMap osac-federation-ca (ca.crt) already on hub
OSAC_ISSUER=$OSAC_ISSUER \
OSAC_PROXY_REDIRECTS="https://ai-grid-provider-console-ai-grid.apps.example.com/oauth/callback" \
  ./scripts/osac-single-login/hub-federation.sh
```

### Hand hub OAuth secret to the BFF

```bash
BFF_OUT=/tmp/bff-hub-oauth.env ./scripts/osac-single-login/bff-hub-oauth-config.sh

BFF_OUT=/tmp/bff-hub-oauth.env \
CONSOLE_KUBECONFIG=/path/to/console.kubeconfig \
CONSOLE_NAMESPACE=ai-grid \
  ./scripts/osac-single-login/bff-hub-oauth-secret.sh
```

Never commit `/tmp/bff-hub-oauth.env`: it contains the OAuthClient secret.

### Provider-console Helm values

```yaml
console:
  hubOAuth:
    url: https://oauth-openshift.apps.example.com
    clientId: ai-grid-proxy
    existingSecret: ai-grid-hub-oauth
    existingSecretKey: clientSecret
    idp: osac
    redirectUrl: https://ai-grid-provider-console-ai-grid.apps.example.com/oauth/callback
    returnDefault: https://osac-ui.example.com/ai-grid   # OSAC plugin path after login
```

kube-auth-proxy must `skip-auth` on `/oauth/callback` (it is the chart
default). The OSAC plugin proxy reaches authenticated APIs on Service `:8080`;
the browser hits the Route for the callback.

## MaaS on ingress spokes

Policy: `apps/rhoai/hub/02-ingress-clusters-policy.yaml` (`rhoai-aitenant`),
delivered by `rhoai-ingress-clusters` to ingress/combined spokes (on the lab:
sno-02; inference-only spokes are out of scope).

| Field | Old (`saas`) | New (`osac`) |
|-------|--------------|--------------|
| issuer realm | `…/realms/saas` | `…/realms/osac` |
| `clientId` | `tenant-demo` | `maas-osac` |
| `audience` | `tenant-demo` | `maas-api` |

One AITenant per ingress spoke: Authorino validates JWTs against the issuer,
`maas-gateway-auth` regenerates from the AITenant, and the consumer-portal
auth proxy and the gateway enforce `org_id` / `groups` (entitlements come from
org-scoped `MaaSSubscription` / `MaaSAuthPolicy`).

The OSAC-owned `maas-osac` client secret is retrieved from the OSAC Keycloak
admin UI; the current `keycloak-client-secrets` Secret contains automation
clients and has no `maas-osac` key. For the lab integration, an operator enters
the secret at a hidden prompt and seals it with the OSAC Keycloak TLS CA from
`keycloak/keycloak-tls-cert` (`ca.crt`). Git stores only ciphertext in the hub
Secret `maas-db/maas-osac-client-secret`; the `maas-osac-oidc-config`
ConfigMap supplies the issuer URL.

Before relying on the issuer switch, verify a fresh `maas-osac` access token
contains `aud: maas-api`, `token_use: access`, `groups`, and a **top-level**
`org_id`. The live preview shared for Alice has `aud: account` and the org UUID
nested at `organization.tenant1.id`, with no top-level `org_id`; that token does
not yet meet MaaS's claim contract. Updating the AITenant issuer alone will not
resolve that claim mismatch.

### Post-merge smoke (authorized operator)

After the target `maas-osac` client emits the required claims and Argo sync is
restored:

- A fresh `osac`-realm token gets `GET /v1/me` 200 (`azp=maas-osac`,
  `aud=maas-api`, `token_use=access`, top-level `org_id`, `groups`).
- A `saas` / `tenant-demo` token gets 401.

See also the [MaaS OIDC smoke](../maas-oidc-smoke/README.md) test, which
still documents the legacy `saas` / `tenant-demo` path until it is
retargeted.

### Rollback

Revert the AITenant policy commit; the policy re-enforces `saas` /
`tenant-demo` and the gateway follows. Tokens from `saas` / `tenant-demo`
stop working on the tenant as soon as the `osac` policy merges, until clients
move to the `osac` realm.

## Organizations (leave `saas`; tenants live in `osac`)

Provider-console Organizations and MaaS `org_id` claims come from the `osac`
realm, not `saas`.

- Realm import: `examples/osac-realm.json` sets `organizationsEnabled: true`.
  Create the Keycloak Organizations (Grid Tenant 1/2 on the lab) in that realm
  after import; the realm JSON does not mint live org UUIDs for you.
- `maas-osac` carries a hardcoded `org_id` claim. The example realm points it
  at the example organization id `42c3e46f-…` (the same tenant the example
  `20-tenant-42c3e46f-…` MaaS policies subscribe), so a fresh install is
  self-consistent. On the lab, re-point the mapper at the live Grid Tenant 1
  organization (see `AGENTS.md` for the `ai-grid.lab/` convention) whenever
  orgs are recreated.
- The console backend Keycloak (`ai-grid-backend-keycloak`) must target the
  same `osac` issuer that holds those orgs (the OSAC management Keycloak or
  the hub stand-in).

## Monitoring org filters need ACM Multicluster Observability

The Perses datasource `cluster-prometheus-datasource` queries
`http://rbac-query-proxy.open-cluster-management-observability.svc.cluster.local:8080`.

That Service is created only after MultiClusterObservability is Ready
(gitops `apps/acm/manifests/observability/`), which needs object storage
(ODF/NooBaa OBC `acm-observability-thanos`). Until `rbac-query-proxy` exists,
Monitoring loads but the org/cluster label filters stay empty (Perses 500 /
no such host). That is independent of Keycloak single-login.

## Related

- BFF hubauth: ai-grid-provider-console (`bff/internal/hubauth`)
- OSAC proxy: forwards Keycloak only (no `/api/grids`)
- Slim hub realm: `apps/keycloak/components/osac-federation/`
- Full lab realm: `apps/keycloak/components/examples/osac-realm.json`
- Ingress OIDC policy: `apps/rhoai/hub/02-ingress-clusters-policy.yaml`
