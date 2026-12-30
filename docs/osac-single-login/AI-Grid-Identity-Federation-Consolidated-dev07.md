---
title: "AI Grid / OSAC Identity Federation on ai-dev07"
subtitle: "Deployment Record and Production Runbook"
date: "December 24, 2026"
---

# AI Grid / OSAC Identity Federation on ai-dev07

**Deployment Record · Production Runbook**

This document covers the ai-dev07 identity work in two sections:

| Section | Content | Purpose |
|---|---|---|
| 1 | What was deployed on ai-dev07 — gitops rollout (PRs), hub federation, MaaS OIDC smoke test, spoke portal OAuth, logins and URLs | *What* — the current state |
| 2 | Auth setup runbook for a real OSAC installation — prerequisites, hub federation, BFF login, MaaS AITenant, spoke tenant login, verification, gotchas | *How* — what to do next time |

Once a real OSAC installation is wired in, the same overall shape applies, but the direction of trust flips: OSAC **owns** the `osac` realm, and the AI Grid only **consumes** trust material handed over by the OSAC team. Nothing is minted; nothing in the OSAC realm is patched. **An OSAC deployment now exists on ai-dev05** (not yet accessible from the dev07 work); it is the intended target for the section-2 runbook.

This runbook (section 2) walks through that wiring, step by step, in the order the pieces depend on each other. It assumes familiarity with OpenShift, Keycloak, OIDC, and Argo CD gitops, and it bakes in the lessons learned bringing the stand-in up in the lab — the gotchas in §2.10 all cost real debugging time there.

Everything the runbook uses lives in the `osac-ai-grid-cluster-gitops` repository (§2.1, *Reference documents*). Setting the `OSAC_ISSUER` environment variable is what switches the scripts from lab mode (mint a stand-in realm) to production mode (consume a real one) — each step below notes what changes between the two.

*All repository paths in this document are relative to [`osac-ai-grid-cluster-gitops` branch `deploy/ai-dev07`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops/tree/deploy/ai-dev07) — the most consolidated branch, matching what is deployed on ai-dev07.*

## Contents

1. **What Was Deployed on ai-dev07**
    1.1 The big picture
    1.2 What's live on dev07 (verified 2026-12-24)
    1.3 How it landed (gitops)
    1.4 Hub federation — what it is, and why it works without OSAC
    1.5 Status & next steps
    1.6 MaaS OIDC smoke test (2026-12-24)
    1.7 Hub federation on dev07 — what was actually done
    1.8 Spoke portal OAuth — what was actually done (2026-12-24)
    1.9 Checking model status and debugging models/subscriptions
2. **Runbook: Auth Setup with a Real OSAC Installation**
    2.1 Reference documents
    2.2 What changes vs a lab stand-in
    2.3 Prerequisites — get from the OSAC team before touching anything
    2.4 Hub: pre-create the trust material
    2.5 Hub: federate the hub's OpenShift OAuth
    2.6 Provider console BFF: silent hub login (now complete)
    2.7 MaaS on ingress spokes: AITenant → OSAC realm
    2.8 Spoke tenant login (optional, per tenant)
    2.9 Full verification checklist
    2.10 Gotchas learned in lab deployments (all apply in production)
3. **Quick Reference — Commands and Gotchas**
    3.1 Commonly used commands
    3.2 Gotchas cheat sheet

---

## 1. What Was Deployed on ai-dev07

How ai-dev07 gets the Keycloak → OSAC realm (`osac`) auth setup that was validated on the .45/.46 bastion labs — what's done, how it works, and what's next.

Section 2 of this document is the runbook for repeating this with a real OSAC installation.

---

### 1.1 The big picture

In production, **OSAC owns identity** — it ships its own Keycloak with an `osac` realm, and everything on the grid trusts that issuer. An OSAC deployment now exists on **ai-dev05** (access pending as of this writing), which will provide that identity plane. Until dev07 federates to it, dev07 (like the .45/.46 labs) has **no reachable OSAC installation**, so the Keycloak running in the `maas-db` namespace **stands in for the OSAC identity plane**. Its `osac` realm has exactly the shape a real OSAC deployment would provide:

| Realm client | Purpose |
|---|---|
| `maas-api` | Token **audience** MaaS validates — the AITenant OIDC points at this |
| `maas-osac` | Client the consumer portal auth proxy / gateway uses to log users in |
| `openshift-oauth-osac` | Client the **hub's OpenShift OAuth** uses to federate logins |
| `osac-ui` | OSAC console/UI client |

The realm also carries brokered tenant IdPs (`grid-tenant-1-idp`, `grid-tenant-2-idp`) so tenant users hop through their own provider's login page.

This is deliberate: when a real OSAC exists later, you swap the issuer URL (`OSAC_ISSUER`) and **nothing downstream changes**.

```
Provider console                          MaaS consumer / gateway
────────────────                          ───────────────────────
osac realm ──► hub OpenShift OAuth        osac realm ──► AITenant OIDC
               IdP `osac` + OAuthClient                   client maas-osac
               `ai-grid-proxy`                           audience maas-api
                                                        issuer …/realms/osac
                        │                                         │
               BFF secret `ai-grid-hub-oauth`           Authorino + maas-gateway-auth
               console.hubOAuth.*                       consumer-portal auth proxy
```

---

### 1.2 What's live on dev07 (verified 2026-12-24)

- **Keycloak** runs in `maas-db`, route `keycloak-maas-db.apps.ai-dev07.kni.syseng.devcluster.openshift.com`, with the full `osac` realm (all four clients + `grid-tenant-1-idp` broker) and both tenant IdP realms
- **AITenant `models-as-a-service`** points at the `osac` realm — `issuerUrl …/realms/osac`, `clientId maas-osac`, `audience maas-api` — and is now **gitops-managed** (was previously manual)
- **Sealed Secrets controller** deployed; `maas-osac-client-secret` re-sealed against dev07's own key with the *real* realm client secret and dev07's ingress CA
- **`tenant-demo-oidc-client`** secret in `models-as-a-service` now matches the realm's actual `maas-osac` secret (a stale value had silently broken MaaS OIDC before — see How it landed (gitops) below)
- **`rhoai` Argo app**: Synced/Healthy, automated sync with prune + selfHeal
- Spokes `acm-cl1` / `acm-cl2` joined and available

**MaaS OIDC end-to-end works. No hub federation needed for this part.**

---

### 1.3 How it landed (gitops)

All changes went through PRs from the `johnson2500` fork into [RHEcosystemAppEng/osac-ai-grid-cluster-gitops](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops):

**⚠️ Argo merge-order trap (from `docs/osac-single-login/README.md`)** `rhoai` and `acm-models` run automated sync with **prune + selfHeal**. Merge gitops that matches live state **before** letting sync run, or self-heal reverts manually-applied AITenant OIDC wiring back to `saas`/`tenant-demo`. On dev07 this was safe because the merged git state matched the live AITenant field-for-field.


**⚠️ Argo sync-wave gotcha** The SealedSecret is wave 2 and the OIDC ConfigMap is wave 3. An undecryptable SealedSecret blocks *everything behind it* — the `rhoai` app sits Degraded until the ciphertext actually decrypts on that cluster. (Same trap in reverse: Argo self-heal will revert a manually-applied fixed SealedSecret if git still holds the wrong ciphertext.)


---

### 1.4 Hub federation — what it is, and why it works without OSAC

**❓ Since we have no OSAC installation, what is hub federation actually doing?** 


**Hub federation** teaches the **hub cluster's OpenShift OAuth** to trust the `osac` realm as an identity provider, so hub logins can come from Keycloak. It's what powers **provider console single-login**.

#### What gets created

1. **OAuth IdP `osac` on the hub** — an `OpenIDIdentityProvider` added to `OAuth/cluster`, pointing at `…/realms/osac`, using the realm's `openshift-oauth-osac` client, its secret, and the hub ingress CA bundle. The OpenShift login page gains an `osac` option alongside `googleidp`.
2. **ClusterRoleBinding** — maps a realm group (e.g. `ai-grid-provider-admins` from the token's `groups` claim) to a cluster role, so realm users actually get permissions.
3. **OAuthClient `ai-grid-proxy`** — the provider console's BFF uses this for its PKCE flow against the hub OAuth.
4. **BFF secret `ai-grid-hub-oauth`** — Helm values/secret so the console knows the hub OAuth endpoints (`console.hubOAuth.existingSecret`).

#### The login flow it enables

```
Browser → provider console
  → BFF redirects to hub OAuth (/oauth/authorize, PKCE, client ai-grid-proxy)
  → hub OAuth offers the "osac" IdP
  → Keycloak osac realm (direct login, or hop to a grid-tenant-* broker)
  → token comes back with groups claims
  → hub issues its identity → BFF stores it → console silently calls hub APIs
```

Without it, the provider console has no silent hub login — every hub API call (Perses dashboards, usage logs) needs a separately-obtained token.

#### How to run it (all in `scripts/osac-single-login/`)

| Script | Purpose |
|---|---|
| `hub-federation.sh` | Creates IdP, CRB, OAuthClient. Env: `HUB_KUBECONFIG=<dev07 context>`, `KEYCLOAK_NS=maas-db`, `KEYCLOAK_ROUTE=keycloak-maas-db`. Idempotent. |
| `verify-hub-federation.sh` | Checks IdP / binding / BFF callback on the OAuthClient |
| `bff-hub-oauth-config.sh` | Emits `HUB_OAUTH_*` env from live hub state |
| `bff-hub-oauth-secret.sh` | Applies the Secret for `console.hubOAuth.existingSecret` |

**ℹ️ Not run as-is on dev07** The scripts assume a Keycloak **operator** (`KeycloakRealmImport` CR) and the SNO-01 lab defaults. dev07's Keycloak is a plain deployment, so the same steps were applied by hand (kcadm + kubectl) — see Hub federation on dev07 — what was actually done. The scripts remain the reference for a real OSAC/production setup.


**✅ Applied on dev07 (2026-12-24)** Hub federation is live. Details in Hub federation on dev07 — what was actually done below.


---

### 1.5 Status & next steps

- [x] Realm + Keycloak live on dev07 (full lab realm, matching .46)
- [x] MaaS OIDC wired to the `osac` realm, gitops-managed, secret mismatch fixed
- [x] Sealed Secrets deployed and the client secret re-sealed for dev07
- [x] **Hub federation** — applied live 2026-12-24, then gitops-persisted by PR #13 (`apps/osac-federation`; secrets stay live-only) (see below)
- [x] **MaaS OIDC smoke test** (2026-12-24) — identity path passes end-to-end; inference blocked by a grid-side gap (see below)
- [x] **Spoke portal OAuth** (2026-12-24) — both spokes wired to the osac realm (see below)
- [ ] **Federate to the real OSAC deployment on ai-dev05** — an OSAC install now exists there (access pending). Once reachable, follow the runbook in section 2: get the hand-off (issuer, client secret, CA), pre-create `osac-federation` trust material, run `hub-federation.sh` with `OSAC_ISSUER`, re-point the AITenant, verify the claim contract. Until then dev07's stand-in realm keeps working unchanged.
- [ ] Grid serving setup: register inference models in the redhat-ai grid (separate workstream) — `grid-gateway` currently has no serving candidates, so MaaS inference requests die at the sovereignty fence (`zone_required`)

---

### 1.6 MaaS OIDC smoke test (2026-12-24)

Ran `docs/maas-oidc-smoke/scripts/maas-oidc-smoke.sh` (patched copy: `realms/saas` → `realms/osac`, client secret read from `tenant-demo-oidc-client` since `keycloak-secrets/KEYCLOAK_CLIENT_SECRET` still holds the stale saas value, `BROKER_HINT=grid-tenant-1-idp`) as **alice** via the `grid-tenant-1-idp` broker:

| Stage | Result |
|---|---|
| Broker login (osac realm → grid-tenant-1-idp) | ✅ 200 |
| Token claims | ✅ `aud=maas-api`, `azp=maas-osac`, `token_use=access`, **top-level `org_id`**, `groups=[ai-grid-users]` — the claim contract from the README warning is met |
| `GET /v1/me` | ✅ 200 — Alice Tenant |
| `GET /v1/models` (OIDC) | ✅ 200 — facebook-opt-125m |
| `GET /v1/subscriptions` | ✅ 200 — org-scoped subscription matched |
| API key create/search/use | ✅ 201 / 200 / 200 |
| `POST /v1/chat/completions` | ❌ 404 `no_route` — see below |

**Fixes needed to run it (realm-side, live):**
- `saas-broker` client in `grid-tenant-1-idp` only allowed the **saas**-realm broker callback — added `/realms/osac/broker/grid-tenant-1-idp/endpoint`
- Added `http://localhost:8000/callback` to `maas-osac`'s redirectUris (the smoke flow's redirect)

**Inference blocker (pre-existing, not auth):** the request routes correctly through MaaS to `grid-gateway.redhat-ai-grid`, whose **sovereignty fence** refuses it (`cause: zone_required`) — the grid has **zero serving candidates** (`provider.json` candidates empty, no `InferenceProvider` CRs). Serving models into the grid is the rh-ai (praxis) workstream, separate from this auth consolidation.

---

### 1.7 Hub federation on dev07 — what was actually done

All of the pieces above were applied **live on dev07** on 2026-12-24. Since PR #13 (same day) the structural pieces are **gitops-managed** by the `apps/osac-federation` Argo app: the OAuth IdP, the CRB, and the `ai-grid-proxy` OAuthClient. Everything sensitive stays **live-only** — `openshift-config/osac-federation` (client secret), `osac-federation-ca` (CA bundle), `maas-db/ai-grid-hub-federation`, `maas-db/ai-grid-proxy-oauth`, and `ai-grid-provider-console/ai-grid-hub-oauth`. `apps/osac-federation/README.md` in the repo lists how each is minted on a fresh hub.

| Piece | Detail |
|---|---|
| Realm group | `ai-grid-provider-admins` created, with test user `provider-admin` (password in the change workspace) |
| IdP client fix | `openshift-oauth-osac` redirect → dev07's `oauth2callback/osac`, plus a `groups` **ID-token mapper** (access-token claim stays off, direct-access grants stay disabled) |
| Hub OAuth | IdP `osac` (OpenID, `mappingMethod: claim`) added to `OAuth/cluster` alongside `googleidp`; oauth pods rolled |
| RBAC | CRB `ai-grid-osac-provider-admin` binds group → ClusterRole `ai-grid-provider-admin` |
| Secrets | `openshift-config/osac-federation` (clientSecret), `openshift-config/osac-federation-ca` (dev07 router chain), `maas-db/ai-grid-hub-federation`, `maas-db/ai-grid-proxy-oauth` |
| OAuthClients | `ai-grid-proxy` created with the console `/oauth/callback` redirect (for the BFF flow, unused until OSAC exists) |
| BFF secret | `ai-grid-provider-console/ai-grid-hub-oauth` (key `clientSecret`) applied for `console.hubOAuth.existingSecret` |

**Verified:** the hub login page offers `osac`; `/oauth/authorize?...&idp=osac` 302s to the Keycloak realm; a password-grant login as `provider-admin` yields `groups: ['ai-grid-provider-admins']` in the ID token.

**What this means for the console:** `kube-auth-proxy` already fronts the console with `--provider=openshift`, so console sign-in now offers the `osac` IdP automatically — that *is* single-login on dev07. The BFF `console.hubOAuth` Helm block was deliberately **not** set: its `returnDefault` requires an OSAC plugin URL, which doesn't exist without an OSAC UI. When OSAC arrives, set `console.hubOAuth.*` in `apps/console/application.yaml` and everything else is already in place.

**⚠️ Two gotchas hit during setup** 1. **Client uuid mix-up** — `97f4ef3b…` is the `maas-osac` client, **not** `openshift-oauth-osac` (`5e807934…`). Editing by uuid briefly pointed `maas-osac`'s redirect at the hub callback; restored from the realm source. 2. **`provider-admin` login failed with "Account is not fully set up"** until `firstName`/`lastName` were set — the realm's user profile requires them.


---

### 1.8 Spoke portal OAuth — what was actually done (2026-12-24)

`scripts/osac-single-login/spoke-portal-oauth.sh` run for both spokes, so tenant users can sign in at each spoke's **rh-ai portal** (`rh-ai.apps.acm-cl1/cl2…`) through the brokered tenant IdP:

| Piece (per spoke) | Detail |
|---|---|
| OAuth IdP `osac` | OpenID against the hub realm, `kc_idp_hint=grid-tenant-1-idp` (sends users straight to the tenant broker login) |
| HTPasswd IdP `lab-admin` | Cluster-admin break-glass + CRB `lab-admin-cluster-admin`; one-time passwords stored in the change workspace `notes/` |
| Trust material | Secret `osac-oidc-client-secret` + ConfigMap `osac-keycloak-ca` in `openshift-config` (hub router chain) |
| Keycloak side | `openshift-oauth-osac` redirectUris gained each spoke's `/oauth2callback/osac` |

**Verified on both spokes:** `oauth/authorize?...&idp=osac` → 302 → osac realm with `kc_idp_hint=grid-tenant-1-idp` and the correct spoke callback; oauth pods healthy.

**dev07-specific notes:**
- The Keycloak route is named `keycloak` (host `keycloak-maas-db…`) → `KEYCLOAK_ROUTE=keycloak KEYCLOAK_NS=maas-db`
- Only the tenant-1 broker exists, so `OSAC_TENANT_IDPS="osac=grid-tenant-1-idp"` (single IdP; `lab-admin` supplies the second required one)
- The script's final `oc wait` times out spuriously — pods roll fine; verify with `kubectl get pods -n openshift-authentication`
- The script's built-in probe hardcodes the sno-02 redirect URI — verify manually with dev07 spoke routes
- Spoke kubeconfigs come from the ACM `*-admin-kubeconfig` secrets on the hub
- ⚠️ On dev07 the script ran with the **old destructive behavior** (it replaced the spoke's entire IdP list). Since PR #12 it merges instead: IdPs it manages are replaced in place, everything else is preserved; `OSAC_PRUNE_IDPS=1` restores the old drop-everything behavior.

Still script-managed and live-only, not in git — deliberate, per `apps/osac-federation/README.md`: spoke trust material is live-only anyway, so a policy here would duplicate the script as a second source of truth.

---

### 1.9 Checking model status and debugging models/subscriptions

A model served through MaaS has three layers, and each reports readiness separately: the **inference runtime** on the spokes that run models, the **MaaS objects** on the spokes that run MaaS, and the **grid gateway** routing between them. A model can be fully Ready at the first two layers and still fail inference at the third. Work through them in order.

#### Status checks

| Layer | Where | How to check |
|---|---|---|
| Inference runtime | `ai-grid-internal-models` on each `inference`/`combined` spoke | `oc get llminferenceservice -n ai-grid-internal-models` — look for the `Ready` condition |
| MaaS objects | `models-as-a-service` on each `ingress`/`combined` spoke | `oc get externalmodel,maasmodelref -n models-as-a-service` (want `Ready`) and `oc get maassubscription,maasauthpolicy -n models-as-a-service` (want `Active`) |
| Hub-side rollup | hub, per spoke | Two inform-only policies report spoke state back: `ai-grid-models-status` (every LLMInferenceService Ready) and `ai-grid-catalog-status` (MaaSModelRef/ExternalModel Ready, MaaSSubscription/MaaSAuthPolicy Active). The per-cluster copies live in namespace `<cluster>`, name `ai-grid-policies.<policy>` — that's the contract the provider console's backend reads |
| Argo delivery | hub | `acm-models-catalog-{models,ingress,subscriptions}` and `acm-models-maas-<cluster>` apps; Argo only proves it *applied* the files, not that a model came up |

#### Debug order, with what each failure looks like

1. **Argo sync first.** A catalog file that collides with an object another Application owns (e.g. the sample model) stops that cluster's catalog sync entirely (`FailOnSharedResource`). The provider backend refuses to create a model that would collide, and names the offending Application.
2. **LLMInferenceService not Ready** → pod/runtime problem on the inference spoke. Common cause: a base model with no chat template — every model must serve `/v1/chat/completions`, shipped or via vLLM's `--chat-template`.
3. **MaaSModelRef reports the reference unavailable** → the model it names doesn't exist yet. This happens by design mid-way through moving a sample model into the catalog (removed from git, not yet published by the console) — see `apps/acm-models/README.md`.
4. **Everything Ready but inference returns 404 `no_route` / `zone_required`** → the grid gateway has no serving candidates for that zone. This is dev07's *current* state (§1.6): zero `InferenceProvider` CRs, empty `provider.json` candidates. Model readiness does not prove requests can reach it — the gateway backend entries in the RHOAI values must also match the providers each gateway serves.
5. **Subscription-level auth problems** → usually not the model. `GET /v1/subscriptions` with a fresh token: empty list means the MaaSSubscription's group/org doesn't match the token's `groups`/`org_id` claims — decode the token per §2.7 before touching anything else. With several subscriptions, pin one in the smoke test via `SUBSCRIPTION='<subscription>' docs/maas-oidc-smoke/scripts/maas-oidc-smoke.sh`.

**End-to-end check:** run the smoke test (§2.7). It exercises broker login, the claim contract, `/v1/models`, subscriptions, API keys, and inference in one pass, so a failure names its layer for you.

---

## 2. Runbook: Auth Setup with a Real OSAC Installation

### 2.1 Reference documents

All paths are relative to the [`osac-ai-grid-cluster-gitops`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops) repository unless noted.

| Reference | What it is | Used in |
|---|---|---|
| [`docs/osac-single-login/README.md`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops/blob/deploy/ai-dev07/docs/osac-single-login/README.md) | **The canonical reference** for the single-login design: what each script does, the production ("real OSAC realm") mode, the MaaS claim contract, and the multi-tenant spoke recipe. This runbook is a guided, ordered walkthrough of the same material — when in doubt, the README wins. | Throughout |
| [`scripts/osac-single-login/lib.sh`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops/blob/deploy/ai-dev07/scripts/osac-single-login/lib.sh) | Shared helpers; hub/spoke `oc` wrappers driven by `HUB_KUBECONFIG` / `SPOKE_KUBECONFIG`. | All scripts |
| [`scripts/osac-single-login/hub-federation.sh`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops/blob/deploy/ai-dev07/scripts/osac-single-login/hub-federation.sh) | Federates the hub's OpenShift OAuth to the `osac` realm: OAuth IdP, admin group CRB, OAuthClient, trust material. | §2.5 |
| [`scripts/osac-single-login/verify-hub-federation.sh`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops/blob/deploy/ai-dev07/scripts/osac-single-login/verify-hub-federation.sh) | Post-federation verification; in production mode also checks the issuer and OIDC discovery. | §2.5 |
| [`scripts/osac-single-login/bff-hub-oauth-config.sh`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops/blob/deploy/ai-dev07/scripts/osac-single-login/bff-hub-oauth-config.sh) / [`-secret.sh`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops/blob/deploy/ai-dev07/scripts/osac-single-login/bff-hub-oauth-secret.sh) | Emit the provider-console BFF hub-OAuth env, then apply it as a Secret in the console namespace. | §2.6 |
| [`scripts/osac-single-login/spoke-portal-oauth.sh`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops/blob/deploy/ai-dev07/scripts/osac-single-login/spoke-portal-oauth.sh) | Legacy spoke flow: wires a spoke's OpenShift OAuth to the realm with per-tenant broker hints plus a break-glass HTPasswd IdP. | §2.8 |
| [`docs/maas-oidc-smoke/scripts/maas-oidc-smoke.sh`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops/blob/deploy/ai-dev07/docs/maas-oidc-smoke/scripts/maas-oidc-smoke.sh) | End-to-end MaaS OIDC smoke test: brokered login, token claims, `/v1/me`, subscriptions, API keys, inference. | §2.7, §2.9 |
| [`apps/rhoai/hub/02-ingress-clusters-policy.yaml`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops/blob/deploy/ai-dev07/apps/rhoai/hub/02-ingress-clusters-policy.yaml) | ACM policy that enforces the AITenant OIDC configuration on each ingress spoke. | §2.7 |
| [`apps/console/application.yaml`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops/blob/deploy/ai-dev07/apps/console/application.yaml) | Provider-console Helm values, including `console.hubOAuth`. | §2.6 |
| [ai-grid-provider-console](https://github.com/ai-grid-cloud/ai-grid-provider-console) | The BFF that implements the hub-OAuth silent login (`bff/internal/hubauth`). Separate repo — referenced, not modified here. | §4 |

---

### 2.2 What changes vs a lab stand-in

| Aspect | Lab stand-in | With real OSAC |
|---|---|---|
| Keycloak host | AI Grid's own (`keycloak-maas-db.apps.<hub>`) | OSAC management cluster's Keycloak — **a different host from the hub's** |
| Realm content | Imported by us (examples `osac-realm.json` / slim `realm-osac.yaml`) | Owned and managed by OSAC — **do not import or patch it** |
| `openshift-oauth-osac` secret + CA | Minted by the script from the local Keycloak | **Handed off** by the OSAC team; pre-created in `openshift-config` |
| Test users (`provider-admin`, alice) | Created by us | Provisioned by OSAC/tenants — script skips them |
| BFF `console.hubOAuth.returnDefault` | Impossible (no OSAC UI) | **Now the point** — the console exchanges an OSAC session for a hub token |
| AITenant OIDC | Stand-in realm issuer | OSAC realm issuer; claim contract must be re-verified |

The scripts already know the difference: setting `OSAC_ISSUER` switches `hub-federation.sh` and `verify-hub-federation.sh` into **production mode**.

```
OSAC mgmt cluster                     AI Grid hub                        Spokes
────────────────                      ────────────                        ──────
Keycloak, realm `osac` ◄── federation ─ hub OAuth IdP `osac`               spoke OAuth IdP(s)
  clients: openshift-oauth-osac,        OAuthClient ai-grid-proxy          rh-ai portal login
           maas-osac, maas-api,         BFF secret ai-grid-hub-oauth
           osac-ui                      console.hubOAuth.returnDefault → osac-ui
```

---

### 2.3 Prerequisites — get from the OSAC team before touching anything

Everything downstream trusts material the AI Grid does not control, so the runbook starts with a hand-off. The steps below cannot proceed without all of these:

- [ ] **Issuer URL**: `https://<osac-keycloak>/realms/osac` (`OSAC_ISSUER`)
- [ ] **Hub federation client secret**: the `openshift-oauth-osac` client's secret (used by the hub's OpenShift OAuth)
- [ ] **CA bundle** for the OSAC Keycloak endpoint (`ca.crt` PEM) if it is not publicly signed
- [ ] Confirmation the realm contains the four clients with the right shape:
	- `openshift-oauth-osac` — confidential, redirect allow-list extensible (the scripts add hub + spoke callbacks)
	- `maas-osac` — confidential, **must emit the MaaS claim contract** (see §5)
	- `maas-api` — the audience
	- `osac-ui` — the OSAC console (the BFF's `returnDefault` target)
- [ ] The `ai-grid-provider-admins` group exists in the realm (or an agreed group name) and provider admins are members
- [ ] Tenant brokers (`grid-tenant-*-idp`) exist if spoke tenant login is wanted — see §2.8

**⚠️ Claim contract is the OSAC team's responsibility.** A live preview token was once seen with `aud: account` and a *nested* `organization.tenant1.id` — no top-level `org_id`. **Wiring AITenant to the new issuer alone will not fix MaaS** if the realm's mappers don't emit the contract. Verify with a decoded token (§2.7) *before* flipping any policy.

### 2.4 Hub: pre-create the trust material

In production mode the scripts consume rather than mint, so the hub needs the OSAC client secret and CA bundle **before** federation runs. On the hub, in `openshift-config`:

```bash
# The openshift-oauth-osac client secret handed off by OSAC
oc -n openshift-config create secret generic osac-federation \
  --from-literal=clientSecret='<handoff secret>'
#   (name/key overridable: OSAC_FEDERATION_SECRET / key clientSecret)

# The OSAC Keycloak CA bundle (if not publicly signed)
oc -n openshift-config create configmap osac-federation-ca --from-file=ca.crt=<handoff-ca.pem>
#   (name/key overridable: OSAC_FEDERATION_CA / key ca.crt)
```

If you prefer, seal both into gitops (Sealed Secrets) so they're durable — **seal per cluster** (ciphertext sealed on one cluster can never decrypt on another).

### 2.5 Hub: federate the hub's OpenShift OAuth

This makes the `osac` realm an identity provider on the hub cluster, so hub console logins (and the provider console behind it) go through OSAC. The provider console must be deployed first — its route feeds the OAuthClient callback:

```bash
export HUB_KUBECONFIG=/path/to/hub.kubeconfig
export OSAC_ISSUER=https://keycloak.example.com/realms/osac

# The provider console must be deployed first (ClusterRole ai-grid-provider-admin)
# and its route must exist (the OAuthClient callback is derived from it):
export OSAC_PROXY_REDIRECTS="https://ai-grid-provider-console-<ns>.apps.<hub-domain>/oauth/callback"

OSAC_ISSUER=$OSAC_ISSUER OSAC_PROXY_REDIRECTS=$OSAC_PROXY_REDIRECTS \
  scripts/osac-single-login/hub-federation.sh
```

Production mode differences (automatic when `OSAC_ISSUER` is set):
- The IdP points at `OSAC_ISSUER`; the secret and CA come from the pre-created Secret/ConfigMap
- No stand-in realm import, no test user creation
- Still creates: OAuth IdP `osac`, the CRB `ai-grid-osac-provider-admin` (realm group → ClusterRole), and — with `OSAC_PROXY_REDIRECTS` — the `ai-grid-proxy` OAuthClient

Verify:

```bash
OSAC_ISSUER=$OSAC_ISSUER scripts/osac-single-login/verify-hub-federation.sh
```

Production-mode verification additionally checks that the IdP issuer equals `OSAC_ISSUER` and that the OSAC realm answers OIDC discovery (set `OSAC_CA_FILE` if the endpoint needs a custom CA).

**⚠️ Existing IdPs.** `hub-federation.sh` in production mode adds the `osac` IdP — check what's already on `OAuth/cluster` first. On a lab hub a full merge-patch was needed to keep an existing `googleidp`. Preserve any existing IdPs.

### 2.6 Provider console BFF: silent hub login (now complete)

With the hub federated, the provider console's BFF can exchange a hub session for a silent OSAC login — the piece that is **impossible with a stand-in realm**, because it needs the OSAC UI's plugin URL:

```bash
# Emit HUB_OAUTH_* env from live hub state
BFF_OUT=/tmp/bff-hub-oauth.env scripts/osac-single-login/bff-hub-oauth-config.sh

# Apply the BFF secret
BFF_OUT=/tmp/bff-hub-oauth.env \
CONSOLE_KUBECONFIG=/path/to/console.kubeconfig \
CONSOLE_NAMESPACE=ai-grid-provider-console \
  scripts/osac-single-login/bff-hub-oauth-secret.sh
```

Then set the Helm values in `apps/console/application.yaml`:

```yaml
console:
  hubOAuth:
    url: https://oauth-openshift.apps.<hub-domain>
    clientId: ai-grid-proxy
    existingSecret: ai-grid-hub-oauth      # key clientSecret
    idp: osac
    redirectUrl: https://ai-grid-provider-console-<ns>.apps.<hub-domain>/oauth/callback
    returnDefault: https://<osac-ui-host>/ai-grid    # ← only possible with real OSAC
```

- `kube-auth-proxy` must `skip-auth` on `/oauth/callback` (chart default — don't override it away)
- Never commit `/tmp/bff-hub-oauth.env` — it carries the OAuthClient secret

### 2.7 MaaS on ingress spokes: AITenant → OSAC realm

MaaS validates incoming tokens against an AITenant's OIDC configuration, enforced onto each ingress/combined spoke by the `rhoai-aitenant` policy (`apps/rhoai/hub/02-ingress-clusters-policy.yaml`). Pointing it at the OSAC realm is what makes MaaS API requests authenticate with OSAC identity:

| AITenant field | Value |
|---|---|
| `issuerUrl` | `OSAC_ISSUER` (the OSAC realm, not the grid's stand-in) |
| `clientId` | `maas-osac` |
| `audience` | `maas-api` |

Client secret handling:
- Retrieve the `maas-osac` client secret from the OSAC Keycloak admin UI (the grid's `keycloak-client-secrets` Secret has **no** `maas-osac` key)
- Mint it into `maas-db/maas-osac-client-secret` on each hub (hidden prompt, `oc apply`); it is runtime material like the realm CA, so it is never committed
- **Re-mint per cluster after the realm rotates the client secret** — the MaaS chain stays Compliant only while this Secret matches the realm

**Verify the claim contract on a live token before flipping the policy:**

```bash
curl -sS --cacert <osac-ca.pem> -d grant_type=password \
  -d client_id=maas-osac -d client_secret='<secret>' \
  --data-urlencode username=<osac-user> --data-urlencode "password=…" \
  "$OSAC_ISSUER/protocol/openid-connect/token" | jq -R 'split(".")[1] | @base64d | fromjson | {aud, azp, token_use, org_id, groups}'
```

Required: `aud` contains `maas-api`, `azp=maas-osac`, `token_use=access`, **top-level** `org_id`, `groups`. A token with `aud: account` or a nested org fails MaaS — fix the realm mappers with the OSAC team, don't work around it.

Post-merge smoke (authorized operator):
- Fresh `osac`-realm token → `GET /v1/me` 200
- Old `saas`/`tenant-demo` token → 401 (expected after cutover)
- Run `docs/maas-oidc-smoke/scripts/maas-oidc-smoke.sh` (retarget `realms/saas` → `realms/osac`, `OIDC_CLIENT_ID=maas-osac`, secret from `tenant-demo-oidc-client`)

**Rollback**: revert the AITenant policy commit; the policy re-enforces `saas`/`tenant-demo` and the gateway follows.

**⚠️ Argo merge-order trap.** If a spoke's `rhoai` app was set to create-only/manual sync to protect live AITenant changes: merge the gitops policy change **first**, restore auto-sync **second**. If sync comes back first, self-heal reverts the AITenant to `saas`/`tenant-demo`.

### 2.8 Spoke tenant login (optional, per tenant)

If tenant users should log in at a spoke's rh-ai portal through their own tenant identity, four pieces are needed per tenant (from the README's multi-tenant recipe):

1. **Broker in the `osac` realm** — an OIDC IdP instance mirroring `grid-tenant-1-idp`: tenant realm's URLs, `saas-broker` client + secret, `hideOnLogin: true`, `syncMode: FORCE`. The tenant realm's `saas-broker` must trust the osac broker endpoint redirect.
2. **Spoke OAuth IdP** — `spoke-portal-oauth.sh` with `OSAC_TENANT_IDPS="name[=broker][,...]"`:

```bash
HUB_KUBECONFIG=<hub> SPOKE_KUBECONFIG=<spoke> \
KEYCLOAK_NS=<ns> KEYCLOAK_ROUTE=<route> \
OSAC_TENANT_IDPS="osac=grid-tenant-1-idp,osac-tenant-2=grid-tenant-2-idp" \
  scripts/osac-single-login/spoke-portal-oauth.sh
```

   ⚠️ The script merges its IdPs into the spoke's existing list — IdPs it manages are replaced in place, everything else is preserved (`OSAC_PRUNE_IDPS=1` restores the old drop-everything behavior). It reads the Keycloak from the hub grid (`KEYCLOAK_NS`/`KEYCLOAK_ROUTE`); with real OSAC the trust material should instead come from the OSAC handoff — treat this script as the legacy spoke flow and pre-check what it will write.
3. **OCP Group + policies file** per tenant (`24-osac-portal-users-tenant-2-maas-policies.yaml` is the template); the group starts empty, add the claim-mapped user after first login.
4. **Tenant user credentials** in the tenant realm.

**Note — which spoke flow do you want?** `spoke-portal-oauth.sh` is the **legacy** flow (rh-ai BFF forwards OpenShift identity). The *direct* OSAC OIDC path is the consumer portal at `https://maas.apps.<site>/maas-portal/`, built from the AITenant's `spec.oidc` — no spoke OAuth involvement. The direct rh-ai Dashboard `/maas-portal` OIDC proxy (`apps/rhoai/portal-auth`) conflicts with the Dashboard's `kube-auth-proxy` and stays disabled.

### 2.9 Full verification checklist

Work through this top-to-bottom once every piece is in place; each item depends on the ones above it:

- [ ] `OSAC_ISSUER/.well-known/openid-configuration` answers (with the handoff CA)
- [ ] `verify-hub-federation.sh` passes in production mode
- [ ] Hub login page offers `osac`; a realm user gets a hub session with the right group → ClusterRole
- [ ] Provider console: BFF callback returns through `kube-auth-proxy` `skip-auth`; `console.hubOAuth.returnDefault` lands on the OSAC plugin
- [ ] MaaS: decoded token meets the claim contract; smoke test passes; `saas` tokens get 401
- [ ] Spokes (if configured): `authorize?idp=<tenant>` redirects carry `kc_idp_hint` and land on the tenant login form
- [ ] Break-glass access exists on every cluster whose OAuth you touched (e.g. `lab-admin` HTPasswd) — **before** you need it

### 2.10 Gotchas learned in lab deployments (all apply in production)

1. **Sealed Secrets are cluster-scoped** — re-seal per cluster; undecryptable SealedSecrets block all later Argo sync-waves.
2. **`redirectUris` are exact-match per hop** — hub callback, each spoke callback, the BFF callback, and the broker endpoint all have to be registered on the right clients, and only OSAC can add them on the real realm.
3. **Decode the token the consumer actually reads** (ID token vs access token vs userinfo).
4. **The realm user profile may require `firstName`/`lastName`** — "Account is not fully set up" means missing profile fields, not a bad password.
5. **OAuth CR IdP changes are merged, not replaced** — the spoke script preserves IdPs it doesn't manage; use `OSAC_PRUNE_IDPS=1` only if you genuinely want a declared full list.
6. **Argo self-heal reverts manual fixes** — durable fixes must land in git, merge-order matters.
7. **Stale Keycloak session cookies** can mask `kc_idp_hint` — fresh private window before assuming the hint is broken.

---

## 3. Quick Reference — Commands and Gotchas

Day-to-day commands for the dev07 setup, plus the traps that cost the most debugging time. §2.10 has the full production gotchas list; §3.2 is the short list to keep open while working.

### 3.1 Commonly used commands

Unless noted, run on the **hub** with the dev07 context. Spoke kubeconfigs come from the ACM `*-admin-kubeconfig` secrets on the hub.

**Keycloak and the `osac` realm**

```bash
# Realm's Keycloak (plain deployment, not operator-managed, on dev07)
oc -n maas-db get pods | grep keycloak
oc -n maas-db get route keycloak   # keycloak-maas-db.apps.ai-dev07.kni.syseng.devcluster.openshift.com

# kcadm inside the pod (plain deployment, selector app.kubernetes.io/name=keycloak)
KC_POD=$(oc -n maas-db get pod -l app.kubernetes.io/name=keycloak -o name | head -1)
oc -n maas-db exec "$KC_POD" -- \
  opt/keycloak/bin/kcadm.sh get clients -r osac --no-config \
  --server https://localhost:8443 --realm master -u admin -p '<admin-pw>'

# Read the maas-osac client secret that MaaS actually uses
oc -n models-as-a-service get secret tenant-demo-oidc-client \
  -o jsonpath='{.data.clientSecret}' | base64 -d; echo
# (NOT keycloak-secrets/KEYCLOAK_CLIENT_SECRET — that one still holds the stale saas value)
```

**Logins and test users**

All lab personas and their passwords are recorded in one file on my machine:
`~/Documents/work/projects/osac-keycloak-consolidation-OSAC-8563/notes/dev07-logins.md`.
If that file isn't available, every password is recoverable from the cluster (below) or via the Keycloak admin console.

| User | Realm / IdP | Where they log in | Password |
|---|---|---|---|
| `provider-admin` | `osac` (member of `ai-grid-provider-admins`) | Provider console, hub OCP console — pick the `osac` IdP | `dev07-logins.md` (created live; not in any secret) |
| `tenant-admin` | `grid-tenant-1-idp`, via the osac broker | Spoke rh-ai portals / spoke consoles | `dev07-logins.md` |
| `alice` | `grid-tenant-1-idp`, via the osac broker | Spoke rh-ai portals / spoke consoles | `GRID_TENANT_1_TEST_USER_PASSWORD` in secret `maas-db/keycloak-secrets`, also in `dev07-logins.md` |
| `bob` | `grid-tenant-2-idp`, via the osac broker | Spoke rh-ai portals (tenant-2) | `GRID_TENANT_2_TEST_USER_PASSWORD` in `maas-db/keycloak-secrets` |
| `lab-admin` | HTPasswd break-glass, one per spoke | Spoke OCP consoles (cluster-admin) | Per-spoke values in `dev07-logins.md` |
| Keycloak `admin` | `master` | Keycloak admin console (`…/admin`) | `KC_BOOTSTRAP_ADMIN_PASSWORD` in `maas-db/keycloak-secrets` |

```bash
# Recover alice's / bob's / the Keycloak admin password from the cluster
oc -n maas-db get secret keycloak-secrets \
  -o jsonpath='{.data.GRID_TENANT_1_TEST_USER_PASSWORD}' | base64 -d; echo   # alice
oc -n maas-db get secret keycloak-secrets \
  -o jsonpath='{.data.GRID_TENANT_2_TEST_USER_PASSWORD}' | base64 -d; echo   # bob
oc -n maas-db get secret keycloak-secrets \
  -o jsonpath='{.data.KC_BOOTSTRAP_ADMIN_PASSWORD}' | base64 -d; echo        # Keycloak admin
```

Keycloak admin console: `https://keycloak-maas-db.apps.ai-dev07.kni.syseng.devcluster.openshift.com/admin` — from there you can reset any user's password, so no persona is ever locked out.

None of these carry over to a real OSAC installation: its realm provisions its own users, and the smoke test's `alice` flow is the lab equivalent. Note `tenant-admin` and `alice` are both plain realm users — the tenant realm has no admin/user role split yet, so "tenant admin" is a naming distinction only.

**Hub federation**

```bash
# Is the osac IdP on OAuth/cluster, next to googleidp?
oc get oauth cluster -o jsonpath='{.spec.identityProviders[*].name}'; echo

# Verify IdP / CRB / OAuthClient / BFF callback in one pass
OSAC_ISSUER=$OSAC_ISSUER scripts/osac-single-login/verify-hub-federation.sh

# Quick login-flow probe: authorize should 302 into the osac realm
curl -sI "https://oauth-openshift.apps.<hub>/oauth/authorize?client_id=ai-grid-proxy&response_type=code&idp=osac" | grep -i location

# The gitops-persisted pieces live in the osac-federation Argo app
oc get application osac-federation -n openshift-gitops
```

**MaaS tokens and the claim contract**

```bash
# Get a token and check the claims MaaS validates (aud/azp/token_use/org_id/groups)
curl -sS --cacert <osac-ca.pem> -d grant_type=password \
  -d client_id=maas-osac -d client_secret='<secret>' \
  --data-urlencode username=<user> --data-urlencode "password=…" \
  "$OSAC_ISSUER/protocol/openid-connect/token" \
  | jq -r .access_token | cut -d. -f2 | base64 -d | jq '{aud, azp, token_use, org_id, groups}'

# MaaS API sanity with that token
curl -sS -H "Authorization: Bearer $TOKEN" https://maas.apps.<site>/v1/me
curl -sS -H "Authorization: Bearer $TOKEN" https://maas.apps.<site>/v1/subscriptions | jq .
```

**AITenant (gitops-managed, enforced by the `rhoai-aitenant` policy)**

```bash
# What MaaS validates against on an ingress spoke
oc --kubeconfig <spoke.kubeconfig> -n models-as-a-service get aitenant \
  -o custom-columns='NAME:.metadata.name,ISSUER:.spec.oidc.issuerUrl,CLIENT:.spec.oidc.clientId,AUD:.spec.oidc.audience'
```

**Models and subscriptions** (details in §1.9)

```bash
# On an inference/combined spoke
oc --kubeconfig <spoke.kubeconfig> get llminferenceservice -n ai-grid-internal-models

# On an ingress/combined spoke
oc --kubeconfig <spoke.kubeconfig> -n models-as-a-service get externalmodel,maasmodelref,maassubscription,maasauthpolicy

# Hub-side rollup the provider console reads (per-cluster copies)
oc get configurationpolicy -n <cluster> ai-grid-policies.ai-grid-models-status \
  -o jsonpath='{.status.compliant}{"\n"}'
```

**Argo**

```bash
oc -n openshift-gitops get applications | grep -E 'rhoai|acm-models|osac-federation'
oc -n openshift-gitops get applicationset | grep acm-models-catalog
```

**End-to-end smoke test**

```bash
SUBSCRIPTION='<subscription-id>' docs/maas-oidc-smoke/scripts/maas-oidc-smoke.sh alice
# dev07 patches baked into the live copy: realms/saas → realms/osac,
# secret read from tenant-demo-oidc-client, BROKER_HINT=grid-tenant-1-idp
```

### 3.2 Gotchas cheat sheet

The ones that bite fastest, with the fix. Full list in §2.10.

- **Stale secret breaks MaaS silently.** `keycloak-secrets/KEYCLOAK_CLIENT_SECRET` still holds the old `saas` value; MaaS reads `tenant-demo-oidc-client`. If OIDC suddenly 401s, compare both before touching the realm.
- **Argo self-heal reverts manual fixes.** `rhoai` and `acm-models` run prune + selfHeal. Merge gitops that matches live state *before* letting sync run, or manual AITenant/SealedSecret work is undone (§1.3).
- **Sealed Secrets block sync-waves.** An undecryptable SealedSecret (wrong cluster's key) degrades the whole `rhoai` app, not just its own resource. Re-seal per cluster.
- **Two Keycloak clients, similar uuids.** `openshift-oauth-osac` and `maas-osac` are different clients. Editing by uuid has already pointed one at the wrong callback once (§1.7). Match on clientId, and keep the realm source in the repo as the restore point.
- **"Account is not fully set up" is not a password problem.** The realm user profile requires `firstName`/`lastName`.
- **Exact-match `redirectUris` per hop.** Hub callback, each spoke callback, the BFF callback, and the broker endpoint each must be registered on the right client. The `saas-broker` client in the tenant realm also needs the osac broker endpoint or brokered login 400s (§1.6).
- **Stale Keycloak cookies mask `kc_idp_hint`.** Fresh private window before debugging the hint.
- **Model Ready ≠ inference works.** dev07's `chat/completions` returns 404 `zone_required` with every model Ready — the grid gateway has no serving candidates. Check `InferenceProvider` CRs before suspecting auth (§1.6, §1.9).
- **The spoke script's waits lie on dev07.** `spoke-portal-oauth.sh`'s final `oc wait` times out spuriously and its probe hardcodes a lab redirect; verify with `kubectl get pods -n openshift-authentication` and the real spoke routes (§1.8).
- **Break-glass first.** Every cluster whose OAuth you touched needs an independent admin path (`lab-admin` HTPasswd) *before* something goes wrong with the IdP.

---

**Reference:** the canonical write-up of this design is [`docs/osac-single-login/README.md`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops/blob/deploy/ai-dev07/docs/osac-single-login/README.md) in [`osac-ai-grid-cluster-gitops`](https://github.com/RHEcosystemAppEng/osac-ai-grid-cluster-gitops). Where this runbook and the README disagree, follow the README.

