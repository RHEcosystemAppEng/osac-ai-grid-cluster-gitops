# osac-federation — GitOps persistence of the hub's OSAC identity federation

Persisted (OSAC-8563): the ai-dev07 hub's OSAC federation pieces that were
previously applied live-only, so Argo owns them, drift self-heals, and a
rebuilt hub can be restored. Deliberately **hub-only**; see "Spokes" below.

## What is in git

| File | Resource | Notes |
|---|---|---|
| `manifests/05-…oidc-config…yaml` | `ConfigMap/maas-db/maas-osac-oidc-config` | The **single source of truth** for the OSAC issuer URL: the kustomization injects its `issuerUrl` into `30-hub-oauth.yaml`, and the rhoai ingress-clusters policy reads it live via `fromConfigMap`. |
| `manifests/10-…crb…yaml` | `ClusterRoleBinding/ai-grid-osac-provider-admin` | Binds the osac realm's `ai-grid-provider-admins` group (IdP `groups` claim) to the provider-admin ClusterRole (owned by `apps/console`). |
| `manifests/20-…oauthclient…yaml` | `OAuthClient/ai-grid-proxy` | The BFF's hub-OAuth silent-login client. **Committed without its `secret` value.** |
| `manifests/30-hub-oauth.yaml` | `OAuth/cluster` identityProviders | The **complete** list — `googleidp` (pre-existing, kept so Argo owns the list) + `osac` — so Argo cannot fight live drift. IdP order is the login-page order. The `osac` IdP's `issuer` is a placeholder overwritten at render time from the `05-…` ConfigMap (`manifests/kustomization.yaml`). |

## What is deliberately NOT in git

Decision (2026-12-24): persist everything **except secrets and certificates** —
nothing sensitive is committed, and no Sealed Secrets are used for this app.

| Live-only resource | Kind | How to mint on a fresh hub |
|---|---|---|
| `openshift-config/osac-federation` | Secret (`clientSecret`) | `scripts/osac-single-login/hub-federation.sh` (production mode consumes `OSAC_FEDERATION_SECRET`); production source: the OSAC cluster's Secret `ai-grid-osac-federation` (written by `provision-osac-realm.sh`), lab source: the realm client's own secret |
| `openshift-config/osac-federation-ca` | ConfigMap (`ca.crt`) | Lab: the hub ingress serving chain (router-certs-default leaf + ingress-operator CA), extracted by `hub-federation.sh`. Production: the OSAC Keycloak serving CA (Secret `keycloak/keycloak-tls-cert`, key `ca.crt`) |
| `maas-db/ai-grid-hub-federation` | Secret | `hub-federation.sh` |
| `maas-db/ai-grid-proxy-oauth` | Secret | `hub-federation.sh` (with `OSAC_PROXY_REDIRECTS` set) |
| `ai-grid-provider-console/ai-grid-hub-oauth` | Secret | `scripts/osac-single-login/bff-hub-oauth-secret.sh` |
| `OAuthClient/ai-grid-proxy` `spec.secret` | field | `oc patch oauthclient ai-grid-proxy --type=merge -p '{"secret":"<ai-grid-hub-oauth clientSecret>"}'` |

Argo does not manage untracked fields, so on the live cluster these values are
left alone. The OAuth CR (`manifests/30-…`) references them **by name only**.

## Spokes

The spoke portal OAuth (IdP `osac` with the tenant broker hint, `lab-admin`
break-glass, trust material) is **not** gitops-managed. Its source of truth is
`scripts/osac-single-login/spoke-portal-oauth.sh` (merge-based, non-destructive:
IdPs it does not manage are preserved). Since the spoke secrets and certs are
also live-only, a rebuilt spoke needs the script run regardless — a policy here
would duplicate it and create a second source of truth.

## Keycloak realm

The `osac` realm (clients, mappers, group, broker) lives in the running
Keycloak, not git. The lab stand-in is imported from
`apps/keycloak/components/osac-federation/realm-osac.yaml` (KeycloakRealmImport
for operator-based Keycloak); the OSAC management cluster's realm is
provisioned by `scripts/osac-single-login/provision-osac-realm.sh`, which also
stores the generated client secrets for the hand-off above. See
`docs/osac-single-login/README.md` for both flows.
