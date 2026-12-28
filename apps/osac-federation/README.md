# osac-federation — GitOps persistence of the hub's OSAC identity federation

Persisted (OSAC-8563): the ai-dev07 hub's OSAC federation pieces that were
previously applied live-only, so Argo owns them, drift self-heals, and a
rebuilt hub can be restored. Deliberately **hub-only**; see "Spokes" below.

## What is in git

| File | Resource | Notes |
|---|---|---|
| `manifests/10-…crb…yaml` | `ClusterRoleBinding/ai-grid-osac-provider-admin` | Binds the osac realm's `ai-grid-provider-admins` group (IdP `groups` claim) to the provider-admin ClusterRole (owned by `apps/console`). |
| `manifests/20-…oauthclient…yaml` | `OAuthClient/ai-grid-proxy` | The BFF's hub-OAuth silent-login client. **Committed without its `secret` value.** |
| `manifests/30-hub-oauth.yaml` | `OAuth/cluster` identityProviders | The **complete** list — `googleidp` (pre-existing, kept so Argo owns the list) + `osac` — so Argo cannot fight live drift. IdP order is the login-page order. |

## What is deliberately NOT in git

Decision (2026-12-24): persist everything **except secrets and certificates** —
nothing sensitive is committed, and no Sealed Secrets are used for this app.

| Live-only resource | Kind | How to mint on a fresh hub |
|---|---|---|
| `openshift-config/osac-federation` | Secret (`clientSecret`) | `scripts/osac-single-login/hub-federation.sh` (production mode consumes `OSAC_FEDERATION_SECRET`), or copy from the Keycloak `openshift-oauth-osac` client |
| `openshift-config/osac-federation-ca` | ConfigMap (`ca.crt`) | The hub ingress serving chain (router-certs-default leaf + ingress-operator CA); `hub-federation.sh` extracts it |
| `maas-db/ai-grid-hub-federation` | Secret | `hub-federation.sh` |
| `maas-db/ai-grid-proxy-oauth` | Secret | `hub-federation.sh` (with `OSAC_PROXY_REDIRECTS` set) |
| `ai-grid-provider-console/ai-grid-hub-oauth` | Secret | `scripts/osac-single-login/bff-hub-oauth-secret.sh` |
| `OAuthClient/ai-grid-proxy` `spec.secret` | field | `hub-federation.sh` (with `OSAC_PROXY_REDIRECTS`), or `oc patch oauthclient ai-grid-proxy --type=merge` with the same value as `ai-grid-hub-oauth/clientSecret` |

Sync this app first: it creates `OAuthClient/ai-grid-proxy`; only its `secret`
is minted live. The Application's `ignoreDifferences` (see `application.yaml`)
keeps that field out of every sync, and the other values above are untracked
fields, left alone on the live cluster. The OAuth CR (`manifests/30-…`)
references them **by name only**.

## Spokes

The spoke portal OAuth (IdP `osac` with the tenant broker hint, `lab-admin`
break-glass, trust material) is **not** gitops-managed. Its source of truth is
`scripts/osac-single-login/spoke-portal-oauth.sh` (merge-based, non-destructive:
IdPs it does not manage are preserved). Since the spoke secrets and certs are
also live-only, a rebuilt spoke needs the script run regardless — a policy here
would duplicate it and create a second source of truth.

## Keycloak realm

The `osac` realm (clients, mappers, group, broker) lives in the running
Keycloak, not git. The declarative references are
`apps/keycloak/components/osac-federation/realm-osac.yaml` (KeycloakRealmImport
for operator-based Keycloak) and `docs/osac-single-login/README.md`.
