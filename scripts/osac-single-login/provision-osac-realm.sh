#!/usr/bin/env bash
# Idempotently apply the AI Grid federation surface declared in
# osac-realm-federation.json to the OSAC realm's Keycloak through the Admin
# API: the openshift-oauth-osac, maas-osac and maas-api clients, the
# ai-grid-provider-admins group, and the grid-tenant-*-idp brokers with their
# mappers. Only these objects are touched; an existing client keeps its live
# secret, a created one gets a generated one, and Secret
# OSAC_FEDERATION_SECRET is reconciled on every apply to mirror them for the
# hub federation hand-off. Redirect URIs are
# derived live from the grid, never stored in git, and all TLS, including the
# target Keycloak's outbound broker calls, is certificate-verified.
# Full flow: docs/osac-single-login/README.md.
#
# Environment:
#   GRID_KUBECONFIG       kubeconfig of the AI Grid hub (required)
#   GRID_CONTEXT          optional context within GRID_KUBECONFIG
#   OSAC_KUBECONFIG       kubeconfig of the OSAC management cluster
#                         (default: the current oc context)
#   OSAC_CONTEXT          optional context within OSAC_KUBECONFIG
#   OSAC_KEYCLOAK_NS      Keycloak namespace on the target (default keycloak)
#   OSAC_KEYCLOAK_ROUTE   Keycloak route name (default keycloak)
#   OSAC_KEYCLOAK_DEPLOY  Keycloak deployment name (default keycloak-service)
#   OSAC_REALM            realm name (default osac)
#   OSAC_ADMIN_SECRET     admin credential secret in OSAC_KEYCLOAK_NS
#                         (default keycloak-admin-credentials with keys
#                         username/admin-password; falls back to keycloak-secrets
#                         with KC_BOOTSTRAP_ADMIN_USERNAME/PASSWORD)
#   OSAC_FEDERATION_SECRET  Secret storing generated client secrets
#                         (default ai-grid-osac-federation, in OSAC_KEYCLOAK_NS)
#   OSAC_CA_FILE          CA bundle verifying the target route (default:
#                         derived from the cluster's serving chain)
#   GRID_KEYCLOAK_NS      grid Keycloak namespace (default maas-db)
#   GRID_KEYCLOAK_ROUTE   grid Keycloak route name (default keycloak)
#   GRID_ADMIN_SECRET     grid Keycloak admin secret (default keycloak-secrets,
#                         keys KC_BOOTSTRAP_ADMIN_USERNAME/PASSWORD)
#   GRID_CA_FILE          CA bundle verifying the grid route (default: derived)
#
# Usage: provision-osac-realm.sh [--dry-run] [--render-only] [--verify-only]
#                                [--smoke-login USER]
#   --dry-run      print the planned changes, change nothing
#   --render-only  print the rendered desired state with secrets redacted
#   --verify-only  check the realm against the desired state, change nothing
#   --smoke-login USER  after provisioning, complete a brokered login as USER
#                       (alice via tenant-1, bob via tenant-2) and assert the
#                       MaaS claim contract on the token. The password is read
#                       from the grid keycloak-secrets Secret.
#
# Safe to rerun. See docs/osac-single-login/README.md.
set -Eeuo pipefail

here=$(cd "$(dirname "$0")" && pwd)
template=$here/osac-realm-federation.json
ns=${OSAC_KEYCLOAK_NS:-keycloak}
route_name=${OSAC_KEYCLOAK_ROUTE:-keycloak}
deploy_name=${OSAC_KEYCLOAK_DEPLOY:-keycloak-service}
realm=${OSAC_REALM:-osac}
admin_secret_default=keycloak-admin-credentials
fed_secret=${OSAC_FEDERATION_SECRET:-ai-grid-osac-federation}
grid_ns=${GRID_KEYCLOAK_NS:-maas-db}
grid_route_name=${GRID_KEYCLOAK_ROUTE:-keycloak}
grid_admin_secret=${GRID_ADMIN_SECRET:-keycloak-secrets}
smoke_redirect='http://localhost:8000/callback'

dry_run=0 render_only=0 verify_only=0 smoke_user=
while [[ $# -gt 0 ]]; do
  case $1 in
    --dry-run) dry_run=1 ;;
    --render-only) render_only=1 ;;
    --verify-only) verify_only=1 ;;
    --smoke-login) smoke_user=$2; shift ;;
    *) printf 'unknown argument: %s\n' "$1" >&2; exit 2 ;;
  esac
  shift
done

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
note_failure() { printf '  FAIL %s\n' "$1" >&2; ((failures++)) || true; }
report_ok() { printf '  OK %s\n' "$1" >&2; }

[[ -n ${GRID_KUBECONFIG:-} ]] || die "set GRID_KUBECONFIG to the AI Grid hub kubeconfig"
grid_kubeconfig=$GRID_KUBECONFIG
osac_kubeconfig=${OSAC_KUBECONFIG:-}
command -v oc >/dev/null || die "oc is required"
command -v curl >/dev/null || die "curl is required"
command -v jq >/dev/null || die "jq is required"
command -v python3 >/dev/null || die "python3 is required"
[[ -f $template ]] || die "missing $template"

goc() {
  local -a args=(--kubeconfig "$grid_kubeconfig")
  [[ -n ${GRID_CONTEXT:-} ]] && args+=(--context "$GRID_CONTEXT")
  oc "${args[@]}" "$@"
}
ooc() {
  if [[ -n $osac_kubeconfig ]]; then
    local -a args=(--kubeconfig "$osac_kubeconfig")
    [[ -n ${OSAC_CONTEXT:-} ]] && args+=(--context "$OSAC_CONTEXT")
    oc "${args[@]}" "$@"
  else
    oc "$@"
  fi
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
chmod 700 "$work"
plan=()

# ---------------------------------------------------------------- target cluster
log "target: reading the OSAC Keycloak route"
kchost=$(ooc get route "$route_name" -n "$ns" -o jsonpath='{.spec.host}')
[[ -n $kchost ]] || die "route $route_name missing in $ns (set OSAC_KEYCLOAK_ROUTE/OSAC_KEYCLOAK_NS)"
issuer="https://$kchost/realms/$realm"

# CA bundle verifying the target route: operator override, or derived from the
# cluster (the Keycloak TLS secret's ca.crt for passthrough routes, the router
# chain for edge routes). The first bundle that verifies discovery wins.
target_ca=$work/target-ca.pem
if [[ -n ${OSAC_CA_FILE:-} ]]; then
  cp "$OSAC_CA_FILE" "$target_ca"
else
  : >"$target_ca"
  ooc get secret keycloak-tls-cert -n "$ns" -o jsonpath='{.data.ca\.crt}' 2>/dev/null | base64 -d >>"$target_ca" 2>/dev/null || true
  ooc get secret router-certs-default -n openshift-ingress -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d >>"$target_ca" 2>/dev/null || true
  ooc get secret router-ca -n openshift-ingress-operator -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d >>"$target_ca" 2>/dev/null || true
fi
curl -sS --cacert "$target_ca" -o "$work/disc.json" "$issuer/.well-known/openid-configuration" \
  || die "realm discovery failed with the derived CA bundle; set OSAC_CA_FILE to a PEM that verifies $issuer"
jq -e . "$work/disc.json" >/dev/null || die "discovery at $issuer did not return JSON"
log "target: realm discovery OK at $issuer"

# Keycloak admin credentials, never echoed: the password reaches curl through a pipe.
admin_secret=$admin_secret_default
admin_user=$(ooc get secret "$admin_secret" -n "$ns" -o jsonpath='{.data.admin-username}' 2>/dev/null | base64 -d || true)
[[ -n $admin_user ]] || admin_user=$(ooc get secret "$admin_secret" -n "$ns" -o jsonpath='{.data.username}' 2>/dev/null | base64 -d || true)
admin_pass=$(ooc get secret "$admin_secret" -n "$ns" -o jsonpath='{.data.admin-password}' 2>/dev/null | base64 -d || true)
if [[ -z $admin_user || -z $admin_pass ]]; then
  admin_secret=keycloak-secrets
  admin_user=$(ooc get secret "$admin_secret" -n "$ns" -o jsonpath='{.data.KC_BOOTSTRAP_ADMIN_USERNAME}' 2>/dev/null | base64 -d || true)
  admin_pass=$(ooc get secret "$admin_secret" -n "$ns" -o jsonpath='{.data.KC_BOOTSTRAP_ADMIN_PASSWORD}' 2>/dev/null | base64 -d || true)
fi
[[ -n $admin_user && -n $admin_pass ]] || die "no Keycloak admin credentials in $ns (set OSAC_ADMIN_SECRET)"

admin_token=""
admin_login() {
  admin_token=$(
    printf %s "$admin_pass" | curl -sS --cacert "$target_ca" -d grant_type=password -d client_id=admin-cli \
      --data-urlencode "username=$admin_user" --data-urlencode password@- \
      "https://$kchost/realms/master/protocol/openid-connect/token" | jq -r .access_token
  )
  [[ -n $admin_token && $admin_token != null ]] || die "Keycloak admin login failed"
  # The Authorization header reaches curl through a file, never argv. A real
  # file: a process substitution breaks --data-binary @- (the body arrives
  # empty and Keycloak answers 500 with a null GroupRepresentation).
  printf 'Authorization: Bearer %s\n' "$admin_token" >"$work/admin.hdr"
  chmod 600 "$work/admin.hdr"
}
admin_login
api() {
  curl -sS --cacert "$target_ca" -H @"$work/admin.hdr" "$@"
}
admin_base="https://$kchost/admin/realms/$realm"
client_id_of() { api "$admin_base/clients?clientId=$1" | jq -r 'if type == "array" then .[0].id // empty else empty end'; }

# ------------------------------------------------------------------ grid cluster
log "grid: reading the AI Grid Keycloak route, broker secrets and spoke callbacks"
grid_kchost=$(goc get route "$grid_route_name" -n "$grid_ns" -o jsonpath='{.spec.host}')
[[ -n $grid_kchost ]] || die "route $grid_route_name missing in $grid_ns (set GRID_KEYCLOAK_ROUTE/GRID_KEYCLOAK_NS)"
grid_base="https://$grid_kchost"

grid_ca=$work/grid-ca.pem
if [[ -n ${GRID_CA_FILE:-} ]]; then
  cp "$GRID_CA_FILE" "$grid_ca"
else
  : >"$grid_ca"
  goc get secret router-certs-default -n openshift-ingress -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d >>"$grid_ca" 2>/dev/null || true
  goc get secret router-ca -n openshift-ingress-operator -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d >>"$grid_ca" 2>/dev/null || true
fi

grep -q -- '-----BEGIN CERTIFICATE-----' "$grid_ca" \
  || die "could not derive the grid Keycloak serving chain; set GRID_CA_FILE to a PEM that verifies $grid_base"
curl -sS --cacert "$grid_ca" -o /dev/null "$grid_base/realms/grid-tenant-1-idp/.well-known/openid-configuration" \
  || die "grid realm discovery failed with the derived CA; set GRID_CA_FILE to a PEM that verifies $grid_base"
# Broker flows cross both clusters: authorize on the target, login form on the
# grid. Flow curls verify with both chains; admin API calls stay per-cluster.
combined_ca=$work/combined-ca.pem
cat "$target_ca" "$grid_ca" >"$combined_ca"
broker_secret_1=$(goc get secret keycloak-secrets -n "$grid_ns" -o jsonpath='{.data.GRID_TENANT_1_BROKER_CLIENT_SECRET}' | base64 -d)
broker_secret_2=$(goc get secret keycloak-secrets -n "$grid_ns" -o jsonpath='{.data.GRID_TENANT_2_BROKER_CLIENT_SECRET}' | base64 -d)
[[ -n $broker_secret_1 && -n $broker_secret_2 ]] || die "GRID_TENANT_[12]_BROKER_CLIENT_SECRET missing in $grid_ns/keycloak-secrets"

oauth_host=$(goc get route oauth-openshift -n openshift-authentication -o jsonpath='{.spec.host}')
[[ -n $oauth_host ]] || die "route oauth-openshift missing on the grid hub: not an OpenShift hub?"

# The hub registers one OSAC IdP; each spoke registers two
# (osac=grid-tenant-1-idp, osac-tenant-2=grid-tenant-2-idp), so both spoke
# callbacks must be allow-listed on the shared openshift-oauth-osac client.
oauth_redirects="https://$oauth_host/oauth2callback/osac"
maas_redirects=$smoke_redirect
maas_origins=""
goc get managedclusters -l ai-grid/enabled=true -o json >"$work/clusters.json"
add_line() {
  if grep -qxF "$2" <<<"$1"; then printf '%s' "$1"; else printf '%s\n%s' "$1" "$2"; fi
}
while IFS=$'\t' read -r role apps_domain; do
  [[ -n $apps_domain ]] || continue
  oauth_redirects=$(add_line "$oauth_redirects" "https://oauth-openshift.apps.$apps_domain/oauth2callback/osac")
  oauth_redirects=$(add_line "$oauth_redirects" "https://oauth-openshift.apps.$apps_domain/oauth2callback/osac-tenant-2")
  if [[ $role == ingress || $role == combined ]]; then
    maas_redirects=$(add_line "$maas_redirects" "https://maas.apps.$apps_domain/oauth2/callback")
    maas_origins=$(add_line "$maas_origins" "https://maas.apps.$apps_domain")
  fi
done < <(jq -r '.items[] | [.metadata.labels["ai-grid/role"] // "",
  (.status.clusterClaims[]? | select(.name == "consoleurl.cluster.open-cluster-management.io").value
    | sub("^https://console-openshift-console\\.apps\\."; ""))] | @tsv' "$work/clusters.json")
log "grid: oauth callbacks: ${oauth_redirects//$'\n'/ }"
log "grid: maas callbacks: ${maas_redirects//$'\n'/ }"

# ------------------------------------------------- generated client secrets
# An existing confidential client keeps its live secret, read back through
# the admin API; a client that must be created reuses the stored value or
# gets a generated one. Secret OSAC_FEDERATION_SECRET is reconciled on every
# apply to mirror whichever the clients use, so the hub federation hand-off
# never drifts from Keycloak; --verify-only and --render-only never write it.
live_client_secret() {
  api "$admin_base/clients/$1/client-secret" | jq -r 'if type == "object" then .value // empty else empty end'
}
osac_hub_secret= maosac_secret=
hub_id=$(client_id_of openshift-oauth-osac)
maas_id=$(client_id_of maas-osac)
if [[ -n $hub_id ]]; then
  osac_hub_secret=$(live_client_secret "$hub_id")
  [[ -n $osac_hub_secret ]] || die "cannot read the live secret of client openshift-oauth-osac"
fi
if [[ -n $maas_id ]]; then
  maosac_secret=$(live_client_secret "$maas_id")
  [[ -n $maosac_secret ]] || die "cannot read the live secret of client maas-osac"
fi
if [[ -z $hub_id ]]; then
  osac_hub_secret=$(ooc get secret "$fed_secret" -n "$ns" -o jsonpath='{.data.hub-oauth-client-secret}' 2>/dev/null | base64 -d || true)
  [[ -n $osac_hub_secret ]] || osac_hub_secret=$(openssl rand -hex 32)
fi
if [[ -z $maas_id ]]; then
  maosac_secret=$(ooc get secret "$fed_secret" -n "$ns" -o jsonpath='{.data.maas-client-secret}' 2>/dev/null | base64 -d || true)
  [[ -n $maosac_secret ]] || maosac_secret=$(openssl rand -hex 32)
fi
stored_hub=$(ooc get secret "$fed_secret" -n "$ns" -o jsonpath='{.data.hub-oauth-client-secret}' 2>/dev/null | base64 -d || true)
stored_maas=$(ooc get secret "$fed_secret" -n "$ns" -o jsonpath='{.data.maas-client-secret}' 2>/dev/null | base64 -d || true)
if [[ $stored_hub == "$osac_hub_secret" && $stored_maas == "$maosac_secret" ]]; then
  log "secrets: Secret $fed_secret matches the clients' credentials"
else
  if [[ $dry_run -eq 1 ]]; then
    plan+=("reconcile Secret $fed_secret in $ns with the clients' credentials")
  elif [[ $verify_only -eq 1 || $render_only -eq 1 ]]; then
    log "secrets: Secret $fed_secret in $ns is out of sync; a full apply reconciles it"
  else
    S1=$osac_hub_secret S2=$maosac_secret NS=$ns NAME=$fed_secret jq -n \
      '{apiVersion: "v1", kind: "Secret", type: "Opaque",
        metadata: {name: env.NAME, namespace: env.NS},
        stringData: {"hub-oauth-client-secret": env.S1, "maas-client-secret": env.S2}}' \
      | ooc apply -f - >/dev/null
    log "secrets: reconciled Secret $fed_secret in $ns"
  fi
fi

# ------------------------------------------------------------------------ render
render() {
  OPENSHIFT_OAUTH_REDIRECT_URIS=$oauth_redirects \
  MAAS_PORTAL_REDIRECT_URIS=$maas_redirects \
  MAAS_PORTAL_WEB_ORIGINS=${maas_origins:=$smoke_redirect} \
  GRID_KEYCLOAK_BASE_URL=$grid_base \
  GRID_TENANT_1_BROKER_CLIENT_SECRET=$broker_secret_1 \
  GRID_TENANT_2_BROKER_CLIENT_SECRET=$broker_secret_2 \
  OSAC_HUB_OAUTH_SECRET=$osac_hub_secret \
  MAAS_OSAC_CLIENT_SECRET=$maosac_secret \
  python3 - "$template" "$work/desired.json" <<'PY'
import json, os, re, sys

src, dst = sys.argv[1], sys.argv[2]
desired = json.load(open(src))
LIST_SUFFIXES = ("_URIS", "_ORIGINS")
# Only these placeholders are rendered (render-realm.sh's allowlist pattern);
# Keycloak literals such as the ${UUID} username template pass through.
NAMES = (
    "OPENSHIFT_OAUTH_REDIRECT_URIS", "MAAS_PORTAL_REDIRECT_URIS", "MAAS_PORTAL_WEB_ORIGINS",
    "GRID_KEYCLOAK_BASE_URL", "GRID_TENANT_1_BROKER_CLIENT_SECRET",
    "GRID_TENANT_2_BROKER_CLIENT_SECRET", "OSAC_HUB_OAUTH_SECRET", "MAAS_OSAC_CLIENT_SECRET",
)

def resolve(node):
    if isinstance(node, dict):
        return {k: resolve(v) for k, v in node.items()}
    if isinstance(node, list):
        out = []
        for entry in node:
            value = resolve(entry)
            out.extend(value) if isinstance(value, list) else out.append(value)
        return out
    if isinstance(node, str):
        whole = re.fullmatch(r"\$\{([A-Z0-9_]+)\}", node)
        if whole and whole.group(1) in NAMES:
            name = whole.group(1)
            value = os.environ[name]
            return value.splitlines() if name.endswith(LIST_SUFFIXES) else value
        for name in NAMES:
            node = node.replace("${" + name + "}", os.environ[name])
        return node
    return node

json.dump(resolve(desired), open(dst, "w"), indent=1)
PY
  chmod 600 "$work/desired.json"
}
render

if [[ $render_only -eq 1 ]]; then
  jq 'walk(if type == "string" and test("^[A-Za-z0-9_-]{32,}$") then "***" else . end)' "$work/desired.json"
  exit 0
fi

# -------------------------------------------------------- drop unknown scopes
# A named client scope missing from the realm would fail the client create or
# update; drop it with a warning instead (a stock realm's defaults decide).
api "$admin_base/client-scopes" >"$work/scopes.json" || die "cannot list client scopes"
scope_names=$(jq -r '.[].name' "$work/scopes.json")
python3 - "$work/desired.json" "$scope_names" <<'PY'
import json, sys

rep = json.load(open(sys.argv[1]))
known = set(sys.argv[2].split())
for client in rep["clients"]:
    for key in ("defaultClientScopes", "optionalClientScopes"):
        missing = [s for s in client.get(key, []) if s not in known]
        if missing:
            print(f"warning: dropping unknown client scopes from {client['clientId']}: {', '.join(missing)}", file=sys.stderr)
            client[key] = [s for s in client[key] if s in known]
json.dump(rep, open(sys.argv[1], "w"), indent=1)
PY

# ------------------------------------------------------------------- trust phase
# The grid serving chain must reach the target Keycloak's KC_TRUSTSTORE_PATHS
# through the OSAC installer's trust-manager Bundle (ca-bundle): a Secret
# labelled osac.openshift.io/ca-bundle=additional is merged into the mounted
# ca-bundle ConfigMap. Without a configured truststore outbound HTTPS is not
# verified and the operator must wire one first.
if [[ $verify_only -eq 0 ]]; then
  trust_paths=$(ooc get deploy "$deploy_name" -n "$ns" -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="KC_TRUSTSTORE_PATHS")].value}' 2>/dev/null || true)
  if [[ -z $trust_paths ]]; then
    log "WARNING: $deploy_name sets no KC_TRUSTSTORE_PATHS; broker TLS calls are not certificate-verified. Configure a truststore (docs/osac-single-login/README.md)."
  else
    log "trust: target truststore at $trust_paths"
    goc get secret router-certs-default -n openshift-ingress -o jsonpath='{.data.tls\.crt}' | base64 -d >"$work/grid-chain.pem"
    goc get secret router-ca -n openshift-ingress-operator -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d >>"$work/grid-chain.pem" || true
    # Writing the ConfigMap directly would be reverted by trust-manager.
    ooc get bundle ca-bundle >/dev/null 2>&1 \
      || die "Bundle ca-bundle not found: no trust-manager extension point for the Keycloak truststore (docs/osac-single-login/README.md)"
    ca_secret=${OSAC_GRID_CA_SECRET:-grid-keycloak-ca}
    # Selector sources are read only from trust-manager's trust namespace
    # (--trust-namespace flag), not from the ConfigMap's namespace.
    trust_ns=$(ooc get deploy -A -o json 2>/dev/null | jq -r '
      .items[] | select(.metadata.name == "trust-manager")
      | .spec.template.spec.containers[].args[]? | select(startswith("--trust-namespace="))
      | sub("^--trust-namespace="; "")' | head -1)
    [[ -z $trust_ns ]] && trust_ns=$(ooc get bundle ca-bundle -o jsonpath='{.metadata.namespace}' 2>/dev/null)
    [[ -z $trust_ns ]] && trust_ns=cert-manager
    live_chain=$(ooc get secret "$ca_secret" -n "$trust_ns" -o jsonpath='{.data.ca\.crt}' 2>/dev/null | base64 -d || true)
    if [[ -n $live_chain ]] && diff <(printf '%s\n' "$live_chain") "$work/grid-chain.pem" >/dev/null 2>&1; then
      log "trust: Secret $ca_secret already carries the grid serving chain"
    else
      if [[ $dry_run -eq 1 ]]; then
        plan+=("store the grid serving chain in Secret $ca_secret in $trust_ns (label osac.openshift.io/ca-bundle=additional)")
      else
        CA=$(cat "$work/grid-chain.pem") NS=$trust_ns NAME=$ca_secret jq -n \
          '{apiVersion: "v1", kind: "Secret", type: "Opaque",
            metadata: {name: env.NAME, namespace: env.NS,
                       labels: {"osac.openshift.io/ca-bundle": "additional"}},
            data: {"ca.crt": env.CA | @base64}}' | ooc apply -f - >/dev/null
        log "trust: stored the grid serving chain in $ca_secret"
      fi
    fi

    # The Secret matching is not proof that Keycloak trusts the grid chain: a
    # previous run may have died between the Secret write and the bundle sync
    # or the restart, and a rerun used to skip both. Verify the live bundle on
    # every run and restart only when the running pod predates its content.
    bundle_has_chain() {
      ooc get cm ca-bundle -n "$ns" -o jsonpath='{.data.bundle\.pem}' >"$work/bundle-live.pem" 2>/dev/null || true
      python3 - "$work/bundle-live.pem" "$work/grid-chain.pem" <<'PY'
import sys

bundle = open(sys.argv[1]).read()
chain = open(sys.argv[2]).read()
certs = [c for c in chain.split("-----END CERTIFICATE-----") if "BEGIN CERTIFICATE" in c]
sys.exit(0 if any(cert in bundle for cert in certs) else 1)
PY
    }
    pod_selector=$(ooc get deploy "$deploy_name" -n "$ns" -o json 2>/dev/null \
      | jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")' || true)
    # Keycloak loads the truststore at startup. trust-manager (field manager
    # "trust-manager") skips no-op writes, so its managedFields timestamp on
    # cm/ca-bundle is when the current bundle content landed; the running pod
    # trusts the grid chain only if it started after that.
    trust_current() {
      local bundle_write pod_start
      [[ -n $pod_selector ]] || return 1
      bundle_write=$(ooc get cm ca-bundle -n "$ns" -o json --show-managed-fields 2>/dev/null \
        | jq -r '[.metadata.managedFields[]? | select(.manager == "trust-manager") | .time] | max // empty' || true)
      [[ -n $bundle_write ]] || return 1
      pod_start=$(ooc get pods -n "$ns" -l "$pod_selector" -o json 2>/dev/null \
        | jq -r '[.items[].status.startTime] | max // empty' || true)
      [[ -n $pod_start && $pod_start > $bundle_write ]]
    }
    if [[ $dry_run -eq 1 ]]; then
      if ! bundle_has_chain; then
        plan+=("wait for trust-manager to merge $ca_secret into cm/ca-bundle and restart $deploy_name")
      elif ! trust_current; then
        plan+=("restart $deploy_name to load the current ca-bundle")
      fi
    else
      synced=0
      for _ in $(seq 1 60); do
        if bundle_has_chain; then synced=1; break; fi
        sleep 5
      done
      [[ $synced -eq 1 ]] || die "trust-manager did not merge $ca_secret into cm/ca-bundle within 300s"
      if trust_current; then
        log "trust: $deploy_name already runs with the current ca-bundle"
      else
        ooc rollout restart "deploy/$deploy_name" -n "$ns" >/dev/null
        log "trust: restarting $deploy_name for the new truststore"
        ooc rollout status "deploy/$deploy_name" -n "$ns" --timeout=300s >/dev/null
        ok=0
        for _ in $(seq 1 60); do
          if curl -sS --cacert "$target_ca" -o /dev/null "$issuer/.well-known/openid-configuration"; then
            ok=$((ok + 1)); [[ $ok -ge 3 ]] && break
          else
            ok=0
          fi
          sleep 5
        done
        [[ $ok -ge 3 ]] || die "realm did not come back after the truststore rollout"
        admin_pass=$(ooc get secret "$admin_secret" -n "$ns" -o jsonpath='{.data.admin-password}' 2>/dev/null | base64 -d || true)
        [[ -z $admin_pass ]] && admin_pass=$(ooc get secret keycloak-secrets -n "$ns" -o jsonpath='{.data.KC_BOOTSTRAP_ADMIN_PASSWORD}' 2>/dev/null | base64 -d || true)
        [[ -n $admin_pass ]] || die "cannot re-login after rollout: admin secret changed"
        admin_login
        log "trust: realm healthy with the grid CA trusted"
      fi
    fi
  fi
fi

# ------------------------------------------------------------------ apply pieces
split_rep() {
  python3 - "$work/desired.json" "$work" <<'PY'
import json, sys

rep = json.load(open(sys.argv[1]))
for i, client in enumerate(rep["clients"]):
    json.dump(client, open(f"{sys.argv[2]}/client-{i}.json", "w"))
for i, idp in enumerate(rep["identityProviders"]):
    json.dump(idp, open(f"{sys.argv[2]}/idp-{i}.json", "w"))
print(len(rep["identityProviders"]))
PY
}
idp_count=$(split_rep)

if [[ $verify_only -eq 0 ]]; then
  for i in 0 1 2; do
    cid=$(jq -r .clientId "$work/client-$i.json")
    id=$(client_id_of "$cid")
    secret=
    [[ $cid == openshift-oauth-osac ]] && secret=$osac_hub_secret
    [[ $cid == maas-osac ]] && secret=$maosac_secret
    if [[ -z $id ]]; then
      plan+=("create client $cid")
      if [[ $dry_run -eq 0 ]]; then
        if [[ -n $secret ]]; then
          jq --arg s "$secret" '.secret = $s' "$work/client-$i.json" >"$work/rep.json"
        else
          cp "$work/client-$i.json" "$work/rep.json"
        fi
        api -X POST -H 'Content-Type: application/json' --data-binary @"$work/rep.json" "$admin_base/clients" \
          || die "creating client $cid failed"
      fi
    else
      plan+=("update client $cid (secret preserved)")
      if [[ $dry_run -eq 0 ]]; then
        jq 'del(.secret)' "$work/client-$i.json" >"$work/rep.json"
        api -X PUT -H 'Content-Type: application/json' --data-binary @"$work/rep.json" "$admin_base/clients/$id" \
          || die "updating client $cid failed"
      fi
    fi
  done

  # Group: created when missing; membership is operational.
  for gname in $(jq -r '.groups[].name' "$work/desired.json"); do
    found=$(api "$admin_base/groups?search=$gname" | jq -r --arg n "$gname" 'if type == "array" then [.[] | select(.name == $n)] | length else 0 end')
    if [[ $found -ge 1 ]]; then
      plan+=("group $gname present")
    else
      plan+=("create group $gname")
      if [[ $dry_run -eq 0 ]]; then
        jq -n --arg n "$gname" '{name: $n, path: "/\($n)"}' | api -X POST -H 'Content-Type: application/json' --data-binary @- "$admin_base/groups" >/dev/null \
          || die "creating group $gname failed"
      fi
    fi
  done

  # Brokers: created or updated in place; their mappers reconciled by name.
  for i in $(seq 0 $((idp_count - 1))); do
    alias=$(jq -r .alias "$work/idp-$i.json")
    existing=$(api "$admin_base/identity-provider/instances/$alias" 2>/dev/null | jq -r 'if type == "object" then .alias // empty else empty end')
    if [[ -z $existing ]]; then
      plan+=("create broker $alias")
      [[ $dry_run -eq 0 ]] && { api -X POST -H 'Content-Type: application/json' --data-binary @"$work/idp-$i.json" "$admin_base/identity-provider/instances" || die "creating broker $alias failed"; }
    else
      plan+=("update broker $alias")
      [[ $dry_run -eq 0 ]] && { api -X PUT -H 'Content-Type: application/json' --data-binary @"$work/idp-$i.json" "$admin_base/identity-provider/instances/$alias" || die "updating broker $alias failed"; }
    fi
    python3 - "$work/desired.json" "$work/mappers-$alias.json" "$alias" <<'PY'
import json, sys

rep = json.load(open(sys.argv[1]))
mappers = [m for m in rep["identityProviderMappers"] if m["identityProviderAlias"] == sys.argv[3]]
json.dump(mappers, open(sys.argv[2], "w"))
PY
    while IFS= read -r mapper; do
      mname=$(jq -r .name <<<"$mapper")
      mid=$(api "$admin_base/identity-provider/instances/$alias/mappers" | jq -r --arg n "$mname" 'if type == "array" then [.[] | select(.name == $n)] | .[0].id // empty else empty end')
      if [[ -n $mid ]]; then
        plan+=("mapper $mname on $alias present")
      else
        plan+=("create mapper $mname on $alias")
        [[ $dry_run -eq 0 ]] && { printf %s "$mapper" | api -X POST -H 'Content-Type: application/json' --data-binary @- "$admin_base/identity-provider/instances/$alias/mappers" >/dev/null || die "creating mapper $mname failed"; }
      fi
    done < <(jq -c '.[]' "$work/mappers-$alias.json")
  done

  # The grid tenant realms' saas-broker clients must trust this realm's broker
  # endpoints, or brokered login fails with invalid_redirect_uri.
  log "trust: adding $issuer broker endpoints to the grid tenant realms' saas-broker clients"
  grid_admin_user=$(goc get secret "$grid_admin_secret" -n "$grid_ns" -o jsonpath='{.data.KC_BOOTSTRAP_ADMIN_USERNAME}' | base64 -d)
  grid_admin_pass=$(goc get secret "$grid_admin_secret" -n "$grid_ns" -o jsonpath='{.data.KC_BOOTSTRAP_ADMIN_PASSWORD}' | base64 -d)
  grid_token=$(
    printf %s "$grid_admin_pass" | curl -sS --cacert "$grid_ca" -d grant_type=password -d client_id=admin-cli \
      --data-urlencode "username=$grid_admin_user" --data-urlencode password@- \
      "$grid_base/realms/master/protocol/openid-connect/token" | jq -r .access_token
  )
  unset grid_admin_pass
  [[ -n $grid_token && $grid_token != null ]] || die "grid Keycloak admin login failed"
  printf 'Authorization: Bearer %s\n' "$grid_token" >"$work/grid.hdr"
  chmod 600 "$work/grid.hdr"
  gapi() { curl -sS --cacert "$grid_ca" -H @"$work/grid.hdr" "$@"; }
  for tenant in grid-tenant-1-idp grid-tenant-2-idp; do
    endpoint="$issuer/broker/$tenant/endpoint"
    grid_admin_base="$grid_base/admin/realms/$tenant"
    bid=$(gapi "$grid_admin_base/clients?clientId=saas-broker" | jq -r 'if type == "array" then .[0].id // empty else empty end')
    [[ -n $bid ]] || die "saas-broker client missing in grid realm $tenant"
    gapi "$grid_admin_base/clients/$bid" >"$work/broker-rep.json"
    redirects=$(jq -r 'if type == "object" then .redirectUris[] else empty end' "$work/broker-rep.json")
    [[ -n $redirects ]] || die "cannot read saas-broker redirectUris in grid realm $tenant"
    if grep -qxF "$endpoint" <<<"$redirects"; then
      plan+=("saas-broker in $tenant already trusts $endpoint")
    else
      plan+=("add $endpoint to saas-broker in $tenant")
      if [[ $dry_run -eq 0 ]]; then
        REDIRECTS=$(printf '%s\n%s' "$redirects" "$endpoint")
        jq --arg r "$REDIRECTS" '.redirectUris = ($r | split("\n"))' "$work/broker-rep.json" >"$work/broker-rep-new.json"
        st=$(gapi -X PUT -H 'Content-Type: application/json' --data-binary @"$work/broker-rep-new.json" \
          -o /dev/null -w '%{http_code}' "$grid_admin_base/clients/$bid")
        [[ $st == 2* ]] || die "updating saas-broker redirects in $tenant failed with HTTP $st"
        saved=$(gapi "$grid_admin_base/clients/$bid" | jq -r 'if type == "object" then .redirectUris[] else empty end')
        grep -qxF "$endpoint" <<<"$saved" \
          || die "saas-broker in $tenant did not persist $endpoint (redirectUris: $(printf '%s ' $saved))"
      fi
    fi
  done
fi

if [[ $dry_run -eq 1 ]]; then
  log "dry run; planned changes:"
  printf '  - %s\n' "${plan[@]}"
  exit 0
fi

# ------------------------------------------------------------------------ verify
failures=0
log "verify: realm contents"
for cid in maas-api maas-osac openshift-oauth-osac; do
  if [[ -n $(client_id_of "$cid") ]]; then report_ok "client $cid present"; else note_failure "client $cid missing"; fi
done
for pair in 'maas-osac:token_use groups org_id MaaS audience' 'openshift-oauth-osac:groups'; do
  cid=${pair%%:*}; expect=${pair#*:}
  cid_uuid=$(client_id_of "$cid")
  got=$(api "$admin_base/clients/$cid_uuid/protocol-mappers/models" | jq -r 'if type == "array" then [.[].name] | join(",") else "" end')
  all_present=1
  for m in $expect; do [[ $got == *$m* ]] || all_present=0; done
  if [[ $all_present -eq 1 ]]; then report_ok "mappers on $cid ($expect)"; else note_failure "mappers on $cid: got [$got]"; fi
done
if [[ $(api "$admin_base/groups?search=ai-grid-provider-admins" | jq -r 'if type == "array" then [.[] | select(.name == "ai-grid-provider-admins")] | length else 0 end') -ge 1 ]]; then
  report_ok "group ai-grid-provider-admins"
else
  note_failure "group ai-grid-provider-admins missing"
fi
for alias in grid-tenant-1-idp grid-tenant-2-idp; do
  got_issuer=$(api "$admin_base/identity-provider/instances/$alias" | jq -r 'if type == "object" then .config.issuer // empty else empty end')
  if [[ $got_issuer == "$grid_base/realms/$alias" ]]; then report_ok "broker $alias -> $got_issuer"; else note_failure "broker $alias issuer: got [$got_issuer]"; fi
done
expected_redirects=$(jq -r '.clients[] | select(.clientId == "openshift-oauth-osac") | .redirectUris | sort | join(",")' "$work/desired.json")
oo_id=$(client_id_of openshift-oauth-osac)
live_redirects=""
[[ -n $oo_id ]] && live_redirects=$(api "$admin_base/clients/$oo_id" | jq -r 'if type == "object" then .redirectUris | sort | join(",") else "" end')
if [[ $live_redirects == "$expected_redirects" ]]; then report_ok "openshift-oauth-osac redirect URIs"; else note_failure "openshift-oauth-osac redirect URIs: got [$live_redirects]"; fi

log "verify: broker redirect probes"
first_redirect=$(jq -r '.clients[] | select(.clientId == "maas-osac") | .redirectUris[0]' "$work/desired.json")
for alias in grid-tenant-1-idp grid-tenant-2-idp; do
  probe_url="$issuer/protocol/openid-connect/auth?client_id=maas-osac&response_type=code&redirect_uri=$(python3 -c "import urllib.parse;print(urllib.parse.quote('$first_redirect',safe=''))")&kc_idp_hint=$alias"
  # The authorize hop goes to the realm's own broker endpoint first; the
  # broker then redirects to the tenant realm's login page.
  landed=""
  probe_jar=$work/probe-$alias.jar
  : >"$probe_jar"
  for _ in $(seq 1 5); do
    location=$(curl -sS --cacert "$combined_ca" -c "$probe_jar" -b "$probe_jar" -o /dev/null -D - "$probe_url" | awk 'tolower($1)=="location:"{print $2}' | tr -d '\r')
    [[ -n $location ]] || break
    case $location in
      "$grid_base/realms/$alias"*) landed=$location; break ;;
    esac
    probe_url=$location
  done
  if [[ -n $landed ]]; then
    report_ok "authorize with kc_idp_hint=$alias redirects to the tenant realm"
  else
    note_failure "authorize with kc_idp_hint=$alias: did not reach $grid_base/realms/$alias (last: ${probe_url})"
  fi
done

if [[ -n $smoke_user ]]; then
  log "verify: brokered login as $smoke_user"
  case $smoke_user in
    alice) tenant=grid-tenant-1-idp; pass_key=GRID_TENANT_1_TEST_USER_PASSWORD ;;
    bob) tenant=grid-tenant-2-idp; pass_key=GRID_TENANT_2_TEST_USER_PASSWORD ;;
    *) die "--smoke-login accepts alice or bob" ;;
  esac
  smoke_pw=$(goc get secret keycloak-secrets -n "$grid_ns" -o jsonpath="{.data.$pass_key}" | base64 -d)
  [[ -n $smoke_pw ]] || die "$pass_key missing in $grid_ns/keycloak-secrets"
  maas_secret=$(ooc get secret "$fed_secret" -n "$ns" -o jsonpath='{.data.maas-client-secret}' 2>/dev/null | base64 -d || true)
  if [[ -z $maas_secret ]]; then
    maas_secret=$(api "$admin_base/clients/$(client_id_of maas-osac)/client-secret" | jq -r 'if type == "object" then .value // empty else empty end')
  fi
  [[ -n $maas_secret ]] || die "cannot read the maas-osac client secret for the token exchange"
  jar=$work/jar; touch "$jar"
  RUE=$(python3 -c "import urllib.parse;print(urllib.parse.quote('$first_redirect',safe=''))")
  url="$issuer/protocol/openid-connect/auth?client_id=maas-osac&redirect_uri=$RUE&response_type=code&scope=openid&kc_idp_hint=$tenant"
  for _ in $(seq 1 6); do
    curl -sS --cacert "$combined_ca" -c "$jar" -b "$jar" -D "$work/h" -o "$work/body" "$url"
    grep -q '<form' "$work/body" && break
    url=$(awk 'tolower($1)=="location:"{print $2}' "$work/h" | tr -d '\r')
    [[ -n $url ]] || die "login flow stalled before a form"
  done
  action=$(grep -o 'action="[^"]*"' "$work/body" | head -1 | sed 's/action="//;s/"$//' | sed 's/&amp;/\&/g')
  [[ -n $action ]] || die "no login form action in the flow"
  st=$(printf %s "$smoke_pw" | curl -sS --cacert "$combined_ca" -c "$jar" -b "$jar" -X POST \
    --data-urlencode "username=$smoke_user" --data-urlencode password@- \
    --data-urlencode credentialId= --data-urlencode 'login=Sign In' \
    -D "$work/h" -o /dev/null -w '%{http_code}' "$action")
  unset smoke_pw
  [[ $st == 2* || $st == 3* ]] || die "login POST failed with HTTP $st"
  loc=$(awk 'tolower($1)=="location:"{print $2}' "$work/h" | tr -d '\r')
  for _ in $(seq 1 10); do
    [[ $loc == "$first_redirect"* ]] && break
    [[ -n $loc ]] || die "broker login stopped before the callback"
    curl -sS --cacert "$combined_ca" -c "$jar" -b "$jar" -D "$work/h" -o /dev/null "$loc"
    loc=$(awk 'tolower($1)=="location:"{print $2}' "$work/h" | tr -d '\r')
  done
  [[ $loc == "$first_redirect"* ]] || die "broker login did not reach the callback (last: ${loc:-none})"
  code=$(sed -n 's/.*[?&]code=\([^&]*\).*/\1/p' <<<"$loc")
  [[ -n $code ]] || die "callback carried no authorization code"
  token_json=$work/token.json
  st=$(curl -sS --cacert "$target_ca" -X POST -H 'Content-Type: application/x-www-form-urlencoded' \
    -d grant_type=authorization_code -d client_id=maas-osac \
    --data-urlencode "client_secret=$maas_secret" --data-urlencode "code=$code" \
    --data-urlencode "redirect_uri=$first_redirect" -o "$token_json" -w '%{http_code}' \
    "$issuer/protocol/openid-connect/token")
  [[ $st == 2* ]] || { jq . "$token_json" >&2 2>/dev/null || cat "$token_json" >&2; die "token exchange failed with HTTP $st"; }
  claims=$(jq -r '.access_token' "$token_json" | cut -d. -f2 | python3 -c "import base64,sys; s=sys.stdin.read().strip(); s+='='*(-len(s)%4); print(base64.urlsafe_b64decode(s).decode())" | jq -c '{aud, azp, token_use, org_id, groups}')
  printf '  token claims: %s\n' "$claims" >&2
  if [[ $(jq -r '.aud | if type == "array" then join(",") else . end' <<<"$claims") == *maas-api* ]]; then report_ok "claim contract: aud contains maas-api"; else note_failure "claim contract: aud"; fi
  if [[ $(jq -r .azp <<<"$claims") == maas-osac ]]; then report_ok "claim contract: azp=maas-osac"; else note_failure "claim contract: azp"; fi
  if [[ $(jq -r .token_use <<<"$claims") == access ]]; then report_ok "claim contract: token_use=access"; else note_failure "claim contract: token_use"; fi
  if [[ -n $(jq -r .org_id <<<"$claims") ]]; then report_ok "claim contract: top-level org_id"; else note_failure "claim contract: org_id"; fi
  if [[ -n $(jq -r '.groups | if type == "array" then join(",") else . end' <<<"$claims") ]]; then report_ok "claim contract: groups"; else note_failure "claim contract: groups"; fi
fi

if [[ $failures -gt 0 ]]; then
  die "$failures verification failure(s)"
fi
log "done. Generated client secrets (if any) are in Secret $fed_secret in $ns; hand them off for hub federation (docs/osac-single-login/README.md)."
