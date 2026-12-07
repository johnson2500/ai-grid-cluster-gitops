# Lab: workerbm1 OSAC single-login (applied + remaining)

Tracks what was applied on the RDU workerbm1 dedicated-hub lab (sno-01/02/03)
for OSAC single-login. Upstream ownership stays in PR
[ai-grid-cluster-gitops#359](https://github.com/ai-grid-cloud/ai-grid-cluster-gitops/pull/359)
and [provider-console#209](https://github.com/ai-grid-cloud/ai-grid-provider-console/pull/209).
Do **not** merge those PRs from the lab unless asked.

Branch: `lab/workerbm1-dedicated-hub` (fork `johnson2500/ai-grid-cluster-gitops`).

## Already in this branch (git)

| Item | Where |
|------|--------|
| AITenant policy `osac` / `maas-osac` / `maas-api` | `apps/rhoai/hub/02-ingress-clusters-policy.yaml` |
| Runbook + scripts | `docs/osac-single-login/`, `scripts/osac-single-login/` |
| Slim federation realm component | `apps/keycloak/components/osac-federation/` |
| Full lab realm JSON (workerbm1 redirect URIs) | `apps/keycloak/components/examples/osac-realm.json` |
| Console #209 + `console.hubOAuth.*` | `apps/console/application.yaml` |
| Lab script overrides (console NS, Keycloak route/admin) | `scripts/osac-single-login/*.sh` |

Console pin (lab):

- chart tip: `9a62f389c0c6b729ac2683277c31a1b57dcb3af6` (PR #209)
- image: `ghcr.io/ai-grid-cloud/ai-grid-provider-console:pr-209@sha256:16d43f39991adc37d769b5117dce7d306d94e449c695a6c374d71bc9b6c1d3a2`
- `returnDefault`: console host (no OSAC UI on this lab)

## Applied live (cluster; not all are git objects)

Re-runnable via scripts with:

```bash
export HUB_KUBECONFIG=/root/rj_folder/secrets/ai-grid-hub-for-osac.kubeconfig
export KEYCLOAK_NS=maas-db
export KEYCLOAK_ROUTE=keycloak
export CONSOLE_NAMESPACE=ai-grid-provider-console
export OSAC_ISSUER=https://keycloak-maas-db.apps.sno-01.workerbm1.example.com/realms/osac
export OSAC_CA_FILE=/path/to/ingress-ca.crt   # default-ingress-cert bundle
export OSAC_PROXY_REDIRECTS=https://ai-grid-provider-console-ai-grid-provider-console.apps.sno-01.workerbm1.example.com/oauth/callback

./scripts/osac-single-login/hub-federation.sh          # prefer OSAC_ISSUER on this lab
./scripts/osac-single-login/verify-hub-federation.sh
BFF_OUT=/tmp/bff-hub-oauth.env ./scripts/osac-single-login/bff-hub-oauth-config.sh
BFF_OUT=/tmp/bff-hub-oauth.env CONSOLE_KUBECONFIG=$HUB_KUBECONFIG \
  CONSOLE_NAMESPACE=ai-grid-provider-console \
  ./scripts/osac-single-login/bff-hub-oauth-secret.sh
```

Live artifacts (secrets stay out of git):

- `OAuthClient/ai-grid-proxy` (BFF callback)
- `Secret/ai-grid-proxy-oauth` (`maas-db`)
- `Secret/ai-grid-hub-oauth` (`ai-grid-provider-console`)
- `ConfigMap/ai-grid-hub-info` (`ai-grid-policies`)
- Keycloak `osac` group `ai-grid-provider-admins` + user `provider-admin`
  (`Secret/ai-grid-test-users`)

## Smoke (last run)

| Check | Result |
|-------|--------|
| Console deploy #209 / `HUB_OAUTH_*` | Synced Healthy; `/readyz` 200 |
| `verify-hub-federation.sh` + `OSAC_ISSUER` | ALL PASS |
| osac/`maas-osac` token → Authorino | authorized |
| saas/`tenant-demo` token → gateway | 401 |
| osac token → `GET /v1/me` | 503 (maas-api down) |

## Remaining work (track here until done)

1. **Submariner / Lighthouse** so spokes resolve
   `maas-db-rw.maas-db.svc.clusterset.local` — unblock `maas-api` → `/v1/me` 200.
2. Clean lab leftovers when Submariner lands: hub `Service/maas-db-rw-nodeport`,
   `maas-db-rw-external`; any spoke `maas-read-r` endpoints experiments;
   smoke users `smoke-maas` / `smoke-saas`; revert tenant-demo directAccessGrants
   if left enabled.
3. **Perses / Monitoring (partially unblocked):** COO + `UIPlugin/monitoring` +
   Perses dashboards are live — see `docs/lab/workerbm1-monitoring-perses.md`.
   Remote OSAC BFF access: `docs/lab/durable-perses-access.md` (LoadBalancer +
   optional bastion forward; no HostNetwork Route). Full ACM MCO + Loki
   usage-logs still need ODF (duplicate OperatorGroup with LVMS).
4. Upstream: merge #359 / #209 only when asked; keep lab branch ahead with pins.

## Related tickets

OSAC-8173 (console/BFF), OSAC-8563 (MaaS clients/realm), OSAC-6436/6437 context.
