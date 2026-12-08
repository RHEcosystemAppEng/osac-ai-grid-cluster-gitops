# OSAC single-login (provider console + MaaS)

Makes the **`osac` Keycloak realm** the shared issuer for:

1. **AI Grid provider console** — hub OpenShift OAuth IdP + BFF silent hub login ([OSAC-8173](https://redhat.atlassian.net/browse/OSAC-8173))
2. **MaaS on ingress spokes** — spoke AITenant OIDC (`maas-osac` / audience `maas-api`) for the consumer portal auth proxy and gateway ([OSAC-8563](https://redhat.atlassian.net/browse/OSAC-8563))

Deploy-time ownership lives in **this repo**. Stock OSAC installer installs are unchanged; production points the hub IdP at a real OSAC issuer with `OSAC_ISSUER` (do not require osac-installer realm patches for the AI Grid path).

Hub OAuth **runtime** (PKCE, `/api/v1/hub-auth`, `/oauth/callback`, Perses hub token) lives in
[ai-grid-provider-console](https://github.com/ai-grid-cloud/ai-grid-provider-console).
The OSAC UI proxy stays plugin-agnostic (forwards the Keycloak token only).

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

## Two Keycloak components (keep both)

| Component | Path | When to use |
|-----------|------|-------------|
| **Full lab realm** | `apps/keycloak/components/examples/osac-realm.json` | Default examples overlay: `maas-api`, `maas-osac`, `openshift-oauth-osac`, `osac-ui`, plus brokered IdP shape. Imported only when the realm does not already exist. |
| **Slim hub stand-in** | `apps/keycloak/components/osac-federation/realm-osac.yaml` | Hub-only federation lab: `openshift-oauth-osac` + `ai-grid-provider-admins` group via `KeycloakRealmImport`. Enable from a hub Keycloak overlay when running `hub-federation.sh` without the full examples realm. |

**Production:** skip both stand-ins; federate with `OSAC_ISSUER=https://<osac-keycloak>/realms/osac` and hand `Secret/osac-federation` + `ConfigMap/osac-federation-ca` into the hub `openshift-config` namespace.

## Argo merge-order trap (lab)

If a lab temporarily set the `rhoai` Application to `create-only` / removed auto-sync so a live AITenant change would not heal back to `saas`:

1. **Merge this gitops change first** (AITenant policy already on `osac` / `maas-osac` / `maas-api`).
2. **Then** restore Argo sync.

Re-enabling sync before the policy lands reverts ingress spokes to `saas` / `tenant-demo`.

## Scripts (provider-console federation)

All under `scripts/osac-single-login/`. Hub access: `HUB_KUBECONFIG` (or `KUBECONFIG`).
Keycloak namespace: `KEYCLOAK_NS` (default `keycloak`; labs often `maas-db`).

| Script | Purpose |
|--------|---------|
| `hub-federation.sh` | Hub IdP, CRB, optional `ai-grid-proxy` OAuthClient |
| `verify-hub-federation.sh` | Checks IdP / binding / BFF callback on OAuthClient |
| `bff-hub-oauth-config.sh` | Emit `HUB_OAUTH_*` env from live hub state |
| `bff-hub-oauth-secret.sh` | Apply Secret for `console.hubOAuth.existingSecret` |
| `grids-config.sh` / `grids-secret.sh` | Deprecated wrappers → BFF scripts (no `osac-ui-grids`) |

### Lab (stand-in realm on the hub)

1. Enable `apps/keycloak/components/osac-federation` on the hub Keycloak overlay (or apply
   `realm-osac.yaml` once `Secret/ai-grid-hub-federation` exists). Prefer the **examples**
   `osac-realm.json` path when the same Keycloak must also serve MaaS clients.
2. Deploy the provider console (needs `ClusterRole/ai-grid-provider-admin`).
3. Federate with the **BFF** callback host:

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

Never commit `/tmp/bff-hub-oauth.env` (contains the OAuthClient secret).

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

kube-auth-proxy must `skip-auth` `/oauth/callback` (chart default). The OSAC plugin proxy
reaches authenticated APIs on Service `:8080`; the browser hits the Route for the callback.

## MaaS on ingress spokes

Policy: `apps/rhoai/hub/02-ingress-clusters-policy.yaml` (`rhoai-aitenant`), delivered by
`rhoai-ingress-clusters` to ingress/combined spokes (lab: sno-02; inference-only spokes out of scope).

| Field | Old (`saas`) | New (`osac`) |
|-------|--------------|--------------|
| issuer realm | `…/realms/saas` | `…/realms/osac` |
| `clientId` | `tenant-demo` | `maas-osac` |
| `audience` | `tenant-demo` | `maas-api` |

Chain: one AITenant per ingress spoke → Authorino validates JWTs against the issuer →
`maas-gateway-auth` regenerates from the AITenant → consumer-portal auth proxy and gateway
enforce `org_id` / `groups` (entitlements via org-scoped `MaaSSubscription` / `MaaSAuthPolicy`).

The `maas-osac` client in the lab realm must carry the generated `KEYCLOAK_CLIENT_SECRET` so the
tenant OIDC client Secret keeps feeding the consumer-portal auth proxy.

### Post-merge smoke (authorized operator)

After Argo sync is restored:

- Fresh **osac**-realm token → `GET /v1/me` **200** (`azp=maas-osac`, `aud=maas-api`, `token_use=access`, `org_id`, `groups`)
- **Negative:** saas / `tenant-demo` token → **401**

See also [MaaS OIDC smoke](../maas-oidc-smoke/README.md) (still documents the legacy `saas` /
`tenant-demo` path until that doc is retargeted).

### Rollback

Revert the AITenant policy commit; the policy re-enforces `saas` / `tenant-demo` and the gateway
follows. Tokens from `saas` / `tenant-demo` stop working on the tenant as soon as the `osac`
policy merges, until clients move to the `osac` realm.

## Organizations (leave `saas`; tenants live in `osac`)

Provider-console **Organizations** and MaaS `org_id` claims must use the **`osac`** realm, not
`saas`.

- Realm import: `examples/osac-realm.json` sets `organizationsEnabled: true`. Create Keycloak
  Organizations (e.g. Grid Tenant 1/2) in that realm after import — realm JSON does not mint live
  org UUIDs for you.
- `maas-osac` carries a hardcoded `org_id` claim for the lab’s primary tenant demo; keep it equal to
  the Keycloak Organization id in `osac` (lab: Grid Tenant 1). Re-point the mapper when orgs are
  recreated.
- Console backend Keycloak (`ai-grid-backend-keycloak`) must target the same `osac` issuer that
  holds those orgs (OSAC management Keycloak or hub stand-in).

## Monitoring org filters need ACM Multicluster Observability

Perses datasource `cluster-prometheus-datasource` queries

`http://rbac-query-proxy.open-cluster-management-observability.svc.cluster.local:8080`

That Service is created only after **MultiClusterObservability** is Ready (gitops
`apps/acm/manifests/observability/`), which needs object storage (ODF/NooBaa OBC
`acm-observability-thanos`). Until `rbac-query-proxy` exists, Monitoring loads but org/cluster
label filters stay empty (Perses 500 / no such host). That is independent of Keycloak single-login.

## Related

- BFF hubauth: ai-grid-provider-console (`bff/internal/hubauth`)
- OSAC proxy: forwards Keycloak only (no `/api/grids`)
- Slim hub realm: `apps/keycloak/components/osac-federation/`
- Full lab realm: `apps/keycloak/components/examples/osac-realm.json`
- Ingress OIDC policy: `apps/rhoai/hub/02-ingress-clusters-policy.yaml`
