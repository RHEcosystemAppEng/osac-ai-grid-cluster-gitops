# shellcheck shell=bash
# Shared helpers for OSAC single-login scripts. Hub via HUB_KUBECONFIG (or KUBECONFIG).
set -Eeuo pipefail
log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
hub_kubeconfig() {
  if [[ -n ${HUB_KUBECONFIG:-} ]]; then
    printf '%s\n' "$HUB_KUBECONFIG"
  elif [[ -n ${KUBECONFIG:-} ]]; then
    printf '%s\n' "$KUBECONFIG"
  else
    die "set HUB_KUBECONFIG (or KUBECONFIG) to the AI Grid ACM hub"
  fi
}
hoc() { oc --kubeconfig "$(hub_kubeconfig)" "$@"; }
export -f hoc hub_kubeconfig
# Keycloak / IdP namespace on the hub (lab often maas-db; gitops default keycloak).
KEYCLOAK_NS=${KEYCLOAK_NS:-keycloak}
