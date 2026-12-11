#!/usr/bin/env bash
# Emits AI Grid provider-console BFF hub OAuth settings from this hub's live state
# (route, oauth-openshift domain, ai-grid-proxy OAuthClient secret, IdP name).
# Replaces the former grids.json handoff to the OSAC UI proxy (osac#2765 no longer
# mounts osac-ui-grids). Hand the client secret to the BFF via ./bff-hub-oauth-secret.sh
# and set Helm console.hubOAuth / HUB_OAUTH_*.
#
#   BFF_OUT=/tmp/bff-hub-oauth.env ./bff-hub-oauth-config.sh
#
# Without BFF_OUT, prints KEY=value lines to stdout (includes clientSecret — do not log).
# Optional BFF_CALLBACK_URL overrides the redirect derived from the console route
# (default https://<ai-grid-provider-console-host>/oauth/callback).
source "$(dirname "$0")/lib.sh"
# Lab often uses ai-grid-provider-console; stock docs use ai-grid.
console_ns=${CONSOLE_NAMESPACE:-ai-grid}
console_host=$(hoc get route ai-grid-provider-console -n "$console_ns" -o jsonpath='{.spec.host}' 2>/dev/null || true)
if [[ -z $console_host && $console_ns != ai-grid-provider-console ]]; then
  console_ns=ai-grid-provider-console
  console_host=$(hoc get route ai-grid-provider-console -n "$console_ns" -o jsonpath='{.spec.host}' 2>/dev/null || true)
fi
[[ -n $console_host ]] || die "route ai-grid-provider-console missing (tried ai-grid and ai-grid-provider-console): deploy the provider console first or set CONSOLE_NAMESPACE"
domain=$(hoc get ingresses.config cluster -o jsonpath='{.spec.domain}')
[[ -n $domain ]] || die "ingresses.config cluster domain missing: not an OpenShift hub?"
idp=$(hoc get configmap ai-grid-hub-info -n ai-grid-policies -o jsonpath='{.data.osacIdPName}')
idp=${idp:-osac}
ps=$(hoc get secret ai-grid-proxy-oauth -n $KEYCLOAK_NS -o jsonpath='{.data.clientSecret}' 2>/dev/null | base64 -d || true)
[[ -n $ps ]] || die "Secret ai-grid-proxy-oauth missing in $KEYCLOAK_NS: run hub-federation.sh with OSAC_PROXY_REDIRECTS=https://$console_host/oauth/callback first"
callback=${BFF_CALLBACK_URL:-https://$console_host/oauth/callback}
oauth_url="https://oauth-openshift.$domain"
out=$(printf '%s\n' \
  "HUB_OAUTH_URL=$oauth_url" \
  "HUB_OAUTH_CLIENT_ID=ai-grid-proxy" \
  "HUB_OAUTH_CLIENT_SECRET=$ps" \
  "HUB_OAUTH_IDP=$idp" \
  "HUB_OAUTH_REDIRECT_URL=$callback")
unset ps
if [[ -z ${BFF_OUT:-} ]]; then
  printf '%s\n' "$out"
  log "BFF hub OAuth env printed (OAuthClient redirect must include $callback)"
  exit 0
fi
printf '%s\n' "$out" >"$BFF_OUT"
chmod 600 "$BFF_OUT"
log "wrote $BFF_OUT; apply secret with BFF_OUT=$BFF_OUT ./bff-hub-oauth-secret.sh"
log "Helm example: console.hubOAuth.url=$oauth_url clientId=ai-grid-proxy redirectUrl=$callback idp=$idp existingSecret=<from secret script>"
