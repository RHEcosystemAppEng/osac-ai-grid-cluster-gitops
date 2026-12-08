# OSAC federation realm (stand-in)

`KeycloakRealmImport` for realm `osac` — the hub-side stand-in used when the AI Grid
hub federates OpenShift OAuth to Keycloak for [OSAC-8173](https://redhat.atlassian.net/browse/OSAC-8173)
single-login (provider-console BFF path).

This component is the **slim** hub-federation shape (`openshift-oauth-osac` +
`ai-grid-provider-admins`). For a full lab realm that also includes MaaS clients
(`maas-osac` / `maas-api`), use `apps/keycloak/components/examples/osac-realm.json`
instead (or as well, if that import path is how the hub Keycloak is built). See
`docs/osac-single-login/README.md`.

**Lab:** enable this component on the hub Keycloak overlay, then run
`scripts/osac-single-login/hub-federation.sh` (creates `Secret/ai-grid-hub-federation`
placeholders the import needs). Register the provider-console BFF callback
(`…/oauth/callback`) and hand the OAuthClient secret to the BFF with
`bff-hub-oauth-config.sh` / `bff-hub-oauth-secret.sh` (not `osac-ui-grids`).

**Production:** skip this component; point the hub IdP at the real OSAC realm with
`OSAC_ISSUER=...` (see `docs/osac-single-login/README.md`). Stock OSAC installer
installs are unchanged for this AI Grid path.
