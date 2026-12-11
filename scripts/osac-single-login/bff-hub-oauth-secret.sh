#!/usr/bin/env bash
# Applies the BFF hub OAuth client secret (from ./bff-hub-oauth-config.sh) as a
# Kubernetes Secret for ai-grid-provider-console Helm console.hubOAuth.existingSecret.
# Does NOT create osac-ui-grids — hub OAuth lives on the BFF, not the OSAC UI proxy.
#
#   BFF_OUT=/tmp/bff-hub-oauth.env \
#   CONSOLE_KUBECONFIG=/path/to/console.kubeconfig \
#   CONSOLE_NAMESPACE=ai-grid \
#   ./bff-hub-oauth-secret.sh
#
# Optional: BFF_OAUTH_SECRET (default ai-grid-hub-oauth). Key: clientSecret.
# Never commit BFF_OUT; it carries the OAuthClient clientSecret.
source "$(dirname "$0")/lib.sh"
[[ -n ${BFF_OUT:-} ]] || die "BFF_OUT is required: path from ./bff-hub-oauth-config.sh"
[[ -s $BFF_OUT ]] || die "$BFF_OUT missing or empty: run BFF_OUT=$BFF_OUT ./bff-hub-oauth-config.sh first"
[[ -n ${CONSOLE_KUBECONFIG:-} ]] || die "CONSOLE_KUBECONFIG is required: kubeconfig where ai-grid-provider-console runs"
[[ -n ${CONSOLE_NAMESPACE:-} ]] || die "CONSOLE_NAMESPACE is required: namespace of the provider console (e.g. ai-grid)"
# shellcheck disable=SC1090
set -a
# shellcheck source=/dev/null
source "$BFF_OUT"
set +a
[[ -n ${HUB_OAUTH_CLIENT_SECRET:-} ]] || die "$BFF_OUT must define HUB_OAUTH_CLIENT_SECRET"
secret=${BFF_OAUTH_SECRET:-ai-grid-hub-oauth}
oc --kubeconfig "$CONSOLE_KUBECONFIG" -n "$CONSOLE_NAMESPACE" create secret generic "$secret" \
  --from-literal=clientSecret="$HUB_OAUTH_CLIENT_SECRET" \
  --dry-run=client -o yaml | oc --kubeconfig "$CONSOLE_KUBECONFIG" apply -f - >/dev/null
log "Secret $secret applied in $CONSOLE_NAMESPACE (key clientSecret)"
log "Set console.hubOAuth.existingSecret=$secret (and url/clientId/redirectUrl/idp from $BFF_OUT)"
log "OAuthClient redirectURIs must include HUB_OAUTH_REDIRECT_URL=${HUB_OAUTH_REDIRECT_URL:-<from env file>}"
