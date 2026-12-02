# OSAC hub federation

One sign-in for OSAC, MaaS, and the provider console, with the hub's OpenShift
OAuth trusting the same `osac` Keycloak realm everything else uses. This is the
operator-facing record of the design validated end to end on the lab hub
(OSAC-8563, 2026-12-02).

## What runs where

Two halves, both in this repo:

- **Realm side** — `apps/keycloak/components/examples/osac-realm.json`: the
  `osac` realm with clients `maas-osac`, `maas-api`, `osac-ui`, and
  `openshift-oauth-osac`. The relying-party client carries the
  `oidc-group-membership-mapper` (flat `groups` claim, `full.path: false`,
  id_token + UserInfo) and the realm defines the group
  `ai-grid-provider-admins`: the claim the hub IdP reads and the group its
  ClusterRoleBinding subjects. Membership lives in the realm, managed by the
  realm admin, not in git.
- **Hub side** — `apps/keycloak/components/examples/osac-hub-federation.yaml`:
  a PostSync Job (Argo installs) or an install.sh step (direct installs) that
  copies the IdP's client secret from the generated `keycloak-secrets` into
  `openshift-config`, publishes the router CA as the `osac-federation-ca`
  ConfigMap, preflights realm discovery, and merges exactly one `osac`
  entry into `oauth cluster` `spec.identityProviders` — other providers are
  left alone. It then binds the ClusterRole `ai-grid-provider-admin` (created
  by the provider console) to the OpenShift Group `ai-grid-provider-admins`,
  which the IdP's groups claim materializes at first member login
  (`mappingMethod: claim`).

The issuer is derived from the Keycloak route at runtime, so the host that
carries the browser's `osac-ui` session cookie also carries the hub's token
exchange — that shared host is what makes the exchange silent (no second
prompt) while the Keycloak session is live.

## Operator validation

After a sync that includes the federation Job (or the install.sh step), check:

1. `oc get oauth cluster -o jsonpath='{.spec.identityProviders}'` contains one
   `osac` entry with `clientSecret.name=osac-federation` and
   `ca.name=osac-federation-ca`.
2. `oc get clusteroperator authentication` is `Available=True` (the Job waits
   for this; a rerun that changes nothing may never report `Progressing` —
   that is warned, not failed).
3. `oc get clusterrolebinding ai-grid-osac-provider-admin` subjects the Group.
4. Log in as a member of `ai-grid-provider-admins`; the hub syncs the group at
   login. Verify with a user and group, not group-only impersonation:
   `oc auth can-i post /ai-grid/provider-console --as=<user> --as-group=ai-grid-provider-admins`
   must answer `yes` (group-only `--as=Group:` is misleading for non-resource
   URLs).

## Semantics worth knowing

- **Groups sync at login only.** A user removed from the realm group keeps
  their hub token until it expires and their Group membership until their next
  login, bounded by token TTLs.
- **Migrating a hub between realms: the identity collision.** With
  `mappingMethod: claim`, a username already mapped to an Identity from
  another realm fails login with "Could not create user". Deleting the stale
  Identity is not enough; the User keeps the reference:

  ```sh
  oc delete identity <idp>:<old-uuid>
  oc patch user <name> --type json -p '[{"op":"remove","path":"/identities"}]'
  ```

- **Console image floor.** Provider console images before upstream
  `5bae8ed` admit every authenticated user on ACM hubs (the admin gate asked
  "may the caller patch ManagedClusters", which ACM grants to
  `system:authenticated`). Deploy `sha-5bae8ed` or later.
- **Known gap: the realm's hub callback is lab-specific.** The
  `openshift-oauth-osac` client's `redirectUris` in `osac-realm.json`
  currently names the lab hub's `oauth-openshift` host. The realm imports
  create-only and has no sync path yet, so until one exists (the
  `keycloak-redirect-uris` CronJob pattern is the model), pointing the
  federation at a different hub also means editing that URI in the realm.

## Embedder contract (the grids single-login path)

The OSAC UI (`osac-ui` proxy) fronts each grid's provider console:

- One login: the UI's own OIDC login against the `osac` realm.
- Silent exchange: `https://<osac-ui>/api/grids/<grid>/login?redirect=/`
  completes with no second prompt while the Keycloak session is live;
  revoking the realm sessions (admin API
  `POST /admin/realms/osac/users/<id>/logout`) makes the prompt return.
- The console BFF fronts its own API (`/api/v1/*`, Perses at
  `/perses/api/*`), **not** the Kubernetes API — embedders must call those
  paths. `GET /api/grids/<grid>/api/v1/user` returns the signed-in provider
  with their groups and `isProviderAdmin`.
- 403 passthrough: a caller without the provider-admin role gets a clean 403
  from the console BFF; the proxy passes it through (only 401 triggers
  re-login). The BFF's unknown paths serve the SPA index — a blank page under
  an unexpected prefix means a wrong path, not a federation failure.
