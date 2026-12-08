#!/usr/bin/env bash
# Compatibility wrapper: applies the BFF hub OAuth secret, not osac-ui-grids.
# Prefer ./bff-hub-oauth-secret.sh. OSAC UI no longer mounts grids inventory.
echo "grids-secret.sh is deprecated: use bff-hub-oauth-secret.sh (no osac-ui-grids)" >&2
if [[ -n ${GRIDS_OUT:-} && -z ${BFF_OUT:-} ]]; then
  export BFF_OUT="$GRIDS_OUT"
fi
if [[ -n ${OSAC_KUBECONFIG:-} && -z ${CONSOLE_KUBECONFIG:-} ]]; then
  export CONSOLE_KUBECONFIG="$OSAC_KUBECONFIG"
fi
if [[ -n ${OSAC_NAMESPACE:-} && -z ${CONSOLE_NAMESPACE:-} ]]; then
  export CONSOLE_NAMESPACE="$OSAC_NAMESPACE"
fi
if [[ -n ${OSAC_GRIDS_SECRET:-} && -z ${BFF_OAUTH_SECRET:-} ]]; then
  export BFF_OAUTH_SECRET="$OSAC_GRIDS_SECRET"
fi
exec "$(dirname "$0")/bff-hub-oauth-secret.sh"
