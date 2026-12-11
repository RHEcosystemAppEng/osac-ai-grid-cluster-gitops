# OSAC federation realm (stand-in)

A `KeycloakRealmImport` for the `osac` realm: the hub-side stand-in used when
the AI Grid hub federates OpenShift OAuth to Keycloak for
[OSAC-8173](https://redhat.atlassian.net/browse/OSAC-8173) single-login on the
provider-console BFF path.

This component is the slim hub-federation shape: the `openshift-oauth-osac`
client plus the `ai-grid-provider-admins` group. When the same Keycloak also
serves MaaS clients (`maas-osac` / `maas-api`), use
`apps/keycloak/components/examples/osac-realm.json` instead. Full details in
`docs/osac-single-login/README.md`.

Lab: enable this component on the hub Keycloak overlay, then run
`scripts/osac-single-login/hub-federation.sh`, which creates the
`Secret/ai-grid-hub-federation` placeholders the import needs. Register the
provider-console BFF callback (`…/oauth/callback`) and hand the OAuthClient
secret to the BFF with `bff-hub-oauth-config.sh` / `bff-hub-oauth-secret.sh`
(not `osac-ui-grids`).

Production: skip this component and point the hub IdP at the real OSAC realm
with `OSAC_ISSUER=...` (see `docs/osac-single-login/README.md`). Stock OSAC
installer installs are unchanged on the AI Grid path.
