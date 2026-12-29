#!/usr/bin/env bash
# OSAC single-login federation (Task: OSAC-6437 Phase 1; OSAC-8173): the hub's OAuth federates to
# the Keycloak realm osac, and the federated group's members are provider admins. Run
# hub-federation.sh first. The SSAR check impersonates the user, so it passes before
# anyone has signed in; the token chain itself (silent login through the OSAC UI proxy) is
# verified against a live deployment with the OSAC-8173 verification kit, not here.
#
# Stock shape: RHBK operator Keycloak in $KEYCLOAK_NS with Route maas-keycloak (override with
# KEYCLOAK_ROUTE). Labs that run a plain Deployment Keycloak (e.g. sno-01 F2-lab) or a different
# route name must set KEYCLOAK_ROUTE / KEYCLOAK_NS to match, or the same-host issuer assert below
# will fail even when federation is otherwise correct.
#
# Production mode (OSAC-8563): with OSAC_ISSUER set (the OSAC realm the hub federates to, on the
# OSAC management cluster's Keycloak), the same-host assert and the stand-in realm checks are
# dropped — the issuer must instead equal OSAC_ISSUER and the realm must answer discovery (over
# OSAC_CA_FILE when the OSAC Keycloak's certificate is not in system trust). The realm user/group
# checks are lab-only: production users live in the OSAC realm, not the hub's Keycloak.
source "$(dirname "$0")/lib.sh"
set +e
FAILS=0
uat() { local name=$1 hint=$2; shift 2
  if "$@" >/dev/null 2>&1; then echo "PASS $name"; else echo "FAIL $name"; echo "     likely: $hint"; FAILS=$((FAILS+1)); fi; }
export -f uat
summary() { [[ $FAILS -eq 0 ]] && { echo "ALL PASS"; exit 0; } || { echo "$FAILS FAILED"; exit 1; }; }
ns=$KEYCLOAK_NS idp=osac realm=osac user=provider-admin group=ai-grid-provider-admins
fsecret=${OSAC_FEDERATION_SECRET:-osac-federation}
kc_route=${KEYCLOAK_ROUTE:-maas-keycloak}
info=ai-grid-hub-info
issuer=$(hoc get configmap $info -n ai-grid-policies -o jsonpath='{.data.osacIssuer}')
export issuer   # bash -c subshells see only exported names (verify/03's pattern)
uat "federation info recorded" "run hub-federation.sh first" bash -c "[[ -n $issuer ]]"
if [[ -z ${OSAC_ISSUER:-} ]]; then
  uat "realm import done" "keycloakrealmimport/$realm not Done: Argo CD app keycloak out of sync, or Secret ai-grid-hub-federation missing (hub-federation.sh)" \
    bash -c "[[ \$(hoc get keycloakrealmimport/$realm -n $ns -o jsonpath='{.status.conditions[?(@.type==\"Done\")].status}') == True ]]"
fi
uat "IdP name present on the hub" "IdP $idp not in oauth cluster (hub-federation.sh)" \
  bash -c "hoc get oauth cluster -o json | jq -e '.spec.identityProviders[] | select(.name == \"$idp\" and .type == \"OpenID\")' >/dev/null"
# Same-Keycloak-host precondition for silent SSO (OSAC-8173): the hub OAuth IdP issuer must equal
# the recorded osacIssuer AND (lab mode) that issuer must be this hub's Keycloak route +
# /realms/$realm. If they diverge, the browser's OSAC session cookies will not apply and
# single-login degrades to a login form. Production mode replaces the same-host assert: the
# issuer must equal OSAC_ISSUER, whatever host the OSAC realm lives on.
uat "IdP issuer matches recorded osacIssuer" "IdP $idp openID.issuer != ConfigMap $info osacIssuer ($issuer): rerun hub-federation.sh" \
  bash -c "hoc get oauth cluster -o json | jq -e --arg i \"\$issuer\" '.spec.identityProviders[] | select(.name == \"$idp\") | .openID.issuer == \$i' >/dev/null"
if [[ -n ${OSAC_ISSUER:-} ]]; then
  uat "IdP issuer is OSAC_ISSUER" "IdP $idp openID.issuer != OSAC_ISSUER ($OSAC_ISSUER): rerun OSAC_ISSUER=$OSAC_ISSUER ./hub-federation.sh" \
    bash -c "hoc get oauth cluster -o json | jq -e --arg i \"\$OSAC_ISSUER\" '.spec.identityProviders[] | select(.name == \"$idp\") | .openID.issuer == \$i' >/dev/null"
  uat "OSAC realm discovery answers" "realm at $OSAC_ISSUER is not serving (or its CA is not in system trust / OSAC_CA_FILE): check the OSAC management cluster's Keycloak" \
    bash -c "curl -fsS \${OSAC_CA_FILE:+--cacert \"\$OSAC_CA_FILE\"} \"\$OSAC_ISSUER/.well-known/openid-configuration\" | jq -e --arg i \"\$OSAC_ISSUER\" '.issuer == \$i' >/dev/null"
else
  uat "osacIssuer is this hub's Keycloak realm" "osacIssuer ($issuer) is not https://<route $kc_route in $ns>/realms/$realm: same-host SSO precondition fails (set KEYCLOAK_ROUTE if the lab route is not maas-keycloak)" \
    bash -c "[[ \$issuer == https://\$(hoc get route $kc_route -n $ns -o jsonpath='{.spec.host}')/realms/$realm ]]"
  uat "realm discovery answers" "realm $realm is not serving: check the Keycloak deployment" \
    bash -c "curl -fsS \"\$issuer/.well-known/openid-configuration\" | jq -e --arg i \"\$issuer\" '.issuer == \$i' >/dev/null"
fi
uat "authentication operator available" "clusteroperator authentication not Available after the OAuth patch" \
  bash -c "[[ \$(hoc get clusteroperator authentication -o jsonpath='{.status.conditions[?(@.type==\"Available\")].status}') == True ]]"
uat "IdP client secret on the hub" "Secret $fsecret missing in openshift-config (hub-federation.sh; in production mode, the OSAC-side handoff)" \
  bash -c "hoc get secret $fsecret -n openshift-config -o json | jq -e '.data.clientSecret' >/dev/null"
uat "provider-admin role exists" "ClusterRole ai-grid-provider-admin missing: the provider console isn't deployed (provider-console deploy)" \
  bash -c "hoc get clusterrole ai-grid-provider-admin >/dev/null"
uat "federated group bound" "ClusterRoleBinding ai-grid-osac-provider-admin missing (hub-federation.sh)" \
  bash -c "hoc get clusterrolebinding ai-grid-osac-provider-admin >/dev/null"
# The binding subjects the Group the IdP's groups claim syncs at login (OSAC-8563), so membership
# in the realm group — not a per-user subject — is what grants provider admin.
uat "binding subjects the provider-admin group" "ClusterRoleBinding ai-grid-osac-provider-admin does not subject Group $group (hub-federation.sh)" \
  bash -c "hoc get clusterrolebinding ai-grid-osac-provider-admin -o json | jq -e --arg g '$group' '.subjects[]? | select(.kind == \"Group\" and .name == \$g)' >/dev/null"
if [[ -z ${OSAC_ISSUER:-} ]]; then
  uat "federated user is a provider admin" "oc auth can-i post /ai-grid/provider-console --as=$user says no: $user must be a member of realm group $group (the binding's subject)" \
    bash -c "[[ \$(hoc auth can-i post /ai-grid/provider-console --as=$user) == yes ]]"
  # The group and membership check queries the realm itself (not just the OpenShift Group the
  # login would sync): a missing realm group would otherwise pass until someone signs in. Admin
  # login follows bootstrap/37's pattern — password piped, not argv.
  kh=$(hoc get route $kc_route -n $ns -o jsonpath='{.spec.host}')
  admin_secret=${KEYCLOAK_ADMIN_SECRET:-maas-keycloak-initial-admin}
  admin_user_key=${KEYCLOAK_ADMIN_USER_KEY:-username}
  admin_pass_key=${KEYCLOAK_ADMIN_PASS_KEY:-password}
  if ! hoc get secret "$admin_secret" -n $ns >/dev/null 2>&1; then
    admin_secret=keycloak-secrets
    admin_user_key=KC_BOOTSTRAP_ADMIN_USERNAME
    admin_pass_key=KC_BOOTSTRAP_ADMIN_PASSWORD
  fi
  au=$(hoc get secret "$admin_secret" -n $ns -o jsonpath="{.data.$admin_user_key}" | base64 -d)
  ap=$(hoc get secret "$admin_secret" -n $ns -o jsonpath="{.data.$admin_pass_key}" | base64 -d)
  vtok=$(printf %s "$ap" | curl -fsS -d grant_type=password -d client_id=admin-cli --data-urlencode "username=$au" \
    --data-urlencode password@- "https://$kh/realms/master/protocol/openid-connect/token" | jq -r .access_token); unset ap
  export vtok
  uat "test user exists in the realm" "user $user missing in realm $realm (hub-federation.sh); the password is in Secret ai-grid-test-users" \
    bash -c "[[ -n \$vtok && \$vtok != null ]] && curl -fsS -H @<(printf 'Authorization: Bearer %s\n' \"\$vtok\") \"https://$kh/admin/realms/$realm/users?username=$user&exact=true\" | jq -e --arg u '$user' '.[0].username == \$u' >/dev/null"
  uat "realm group exists" "group $group missing in realm $realm (hub-federation.sh)" \
    bash -c "[[ -n \$vtok && \$vtok != null ]] && curl -fsS -H @<(printf 'Authorization: Bearer %s\n' \"\$vtok\") \"https://$kh/admin/realms/$realm/groups?search=$group\" | jq -e --arg g '$group' '.[] | select(.name == \$g)' >/dev/null"
  uat "test user is in the realm group" "user $user is not a member of $group in realm $realm (hub-federation.sh), so their login syncs no group and the binding grants nothing" \
    bash -c "[[ -n \$vtok && \$vtok != null ]] && uid=\$(curl -fsS -H @<(printf 'Authorization: Bearer %s\n' \"\$vtok\") \"https://$kh/admin/realms/$realm/users?username=$user&exact=true\" | jq -r '.[0].id') \
      && curl -fsS -H @<(printf 'Authorization: Bearer %s\n' \"\$vtok\") \"https://$kh/admin/realms/$realm/users/\$uid/groups\" | jq -e --arg g '$group' 'any(.[]; .name == \$g)' >/dev/null"
  unset vtok au
fi
if hoc get oauthclient ai-grid-proxy >/dev/null 2>&1; then
  uat "proxy OAuthClient has redirects" "OAuthClient ai-grid-proxy has no redirectURIs: apps/osac-federation owns them; check the app's sync and manifests/20-hub-oauthclient-ai-grid-proxy.yaml" \
    bash -c "hoc get oauthclient ai-grid-proxy -o json | jq -e '.redirectURIs | length > 0' >/dev/null"
  uat "proxy OAuthClient secret kept" "Secret ai-grid-proxy-oauth missing in $ns (hub-federation.sh)" \
    bash -c "hoc get secret ai-grid-proxy-oauth -n $ns -o json | jq -e '.data.clientSecret' >/dev/null"
  uat "proxy OAuthClient secret set" "OAuthClient ai-grid-proxy has an empty .secret: rerun OSAC_PROXY_REDIRECTS=<console-callback> ./hub-federation.sh (it patches; an apply that includes the secret gets stripped by the next Argo sync)" \
    bash -c "hoc get oauthclient ai-grid-proxy -o json | jq -e '.secret | length > 0' >/dev/null"
  # The OAuthClient must match both stores: ai-grid-proxy-oauth is what
  # hub-federation.sh seeds from, ai-grid-hub-oauth (console namespace) is
  # what the BFF presents. Empty never counts as a match.
  uat "proxy OAuthClient secret matches the store" "OAuthClient ai-grid-proxy .secret != Secret ai-grid-proxy-oauth clientSecret: rerun OSAC_PROXY_REDIRECTS=<console-callback> ./hub-federation.sh" \
    bash -c "s=\$(hoc get oauthclient ai-grid-proxy -o jsonpath='{.secret}'); [[ -n \$s && \$s == \$(hoc get secret ai-grid-proxy-oauth -n $ns -o jsonpath='{.data.clientSecret}' | base64 -d) ]]"
  bff_ns=${CONSOLE_NAMESPACE:-ai-grid-provider-console}
  if hoc get secret ai-grid-hub-oauth -n "$bff_ns" >/dev/null 2>&1; then
    uat "proxy OAuthClient secret matches the BFF's" "OAuthClient ai-grid-proxy .secret != Secret ai-grid-hub-oauth clientSecret in $bff_ns: rerun BFF_OUT=<env> CONSOLE_KUBECONFIG=<console-kubeconfig> CONSOLE_NAMESPACE=$bff_ns ./bff-hub-oauth-secret.sh" \
      bash -c "s=\$(hoc get oauthclient ai-grid-proxy -o jsonpath='{.secret}'); [[ -n \$s && \$s == \$(hoc get secret ai-grid-hub-oauth -n $bff_ns -o jsonpath='{.data.clientSecret}' | base64 -d) ]]"
  fi
  # BFF hub OAuth callback must be registered on the OAuthClient
  # (https://<provider-console-route>/oauth/callback).
  uat "OAuthClient has BFF /oauth/callback" "no redirectURI of ai-grid-proxy contains /oauth/callback: update apps/osac-federation/manifests/20-hub-oauthclient-ai-grid-proxy.yaml in git and let Argo resync" \
    bash -c "hoc get oauthclient ai-grid-proxy -o json | jq -e 'any(.redirectURIs[]; contains(\"/oauth/callback\"))' >/dev/null"
fi
summary
