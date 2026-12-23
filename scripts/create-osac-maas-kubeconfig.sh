#!/usr/bin/env bash
set -Eeuo pipefail

readonly SA_NAMESPACE=open-cluster-management
readonly POLICY_NAMESPACE=ai-grid-policies

usage() {
  cat <<'EOF'
Create or update an OSAC MaaS ServiceAccount on the connected ACM hub and write
a kubeconfig for it. Re-running the command issues a fresh token and replaces
the output file.

Usage:
  scripts/create-osac-maas-kubeconfig.sh <service-account-name> <token-duration> <output-file>

Examples:
  scripts/create-osac-maas-kubeconfig.sh osac-maas-operator 720h /secure/osac-hub.kubeconfig

Token duration uses whole-hour/minute/second Go duration units (for example,
720h or 1h30m). The hub may cap the requested duration.
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

if [[ "$#" -eq 1 && ( "$1" == -h || "$1" == --help ) ]]; then
  usage
  exit 0
fi
if [[ "$#" -ne 3 ]]; then
  usage >&2
  exit 2
fi

sa_name="$1"
token_duration="$2"
output_file="$3"

[[ "$sa_name" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] \
  || die "ServiceAccount name must be a lowercase DNS label"
(( ${#sa_name} <= 63 )) || die "ServiceAccount name must be 63 characters or fewer"
[[ "$token_duration" =~ ^([0-9]+(h|m|s))+$ ]] \
  || die "token duration must use whole h, m, or s units, such as 720h or 1h30m"
[[ -n "$output_file" && "$output_file" != / ]] || die "output file path is required"

for command_name in oc base64; do
  command -v "$command_name" >/dev/null 2>&1 || die "required command not found: $command_name"
done

umask 077
tmp_dir=$(mktemp -d)
trap 'rm -rf -- "$tmp_dir"' EXIT

# Read the current merged config once, then use the private copy for all later
# oc commands so config changes cannot reach the user's kubeconfig.
oc config view --raw --flatten > "$tmp_dir/source-kubeconfig" \
  || die "could not read the current kubeconfig"
export KUBECONFIG="$tmp_dir/source-kubeconfig"

oc config current-context >/dev/null 2>&1 || die "no current oc context; connect to the ACM hub first"
oc get crd managedclusters.cluster.open-cluster-management.io >/dev/null 2>&1 \
  || die "ManagedCluster CRD is unavailable; this context does not appear to be an ACM hub"
oc get clusterrole global-search-user >/dev/null 2>&1 \
  || die "ACM Search ClusterRole global-search-user is unavailable"
oc get namespace "$SA_NAMESPACE" >/dev/null 2>&1 \
  || die "required namespace $SA_NAMESPACE is missing"
oc get namespace "$POLICY_NAMESPACE" >/dev/null 2>&1 \
  || die "required namespace $POLICY_NAMESPACE is missing"
api_server=$(oc config view --minify --output='jsonpath={.clusters[0].cluster.server}')
ca_data=$(oc config view --minify --raw --flatten \
  --output='jsonpath={.clusters[0].cluster.certificate-authority-data}')
insecure_tls=$(oc config view --minify \
  --output='jsonpath={.clusters[0].cluster.insecure-skip-tls-verify}')
[[ -n "$api_server" ]] || die "current context has no API server URL"

output_dir=$(dirname -- "$output_file")
output_name=$(basename -- "$output_file")
[[ "$output_name" != . && "$output_name" != .. ]] || die "invalid output file path"
mkdir -p -- "$output_dir"
output_dir=$(cd -- "$output_dir" && pwd)
output_file="$output_dir/$output_name"
[[ ! -d "$output_file" ]] || die "output path is a directory: $output_file"

cluster_name="${sa_name}-managedclusters"
search_binding_name="${sa_name}-global-search-user"
policy_role_name="${sa_name}-ai-grid-ready"
routes_role_name="${sa_name}-search-routes"
ingress_role_name="${sa_name}-search-ingresscontrollers"
token_role_name="${sa_name}-token-request"
if [[ -n "$ca_data" ]]; then
  printf '%s' "$ca_data" | base64 -d > "$tmp_dir/ca.crt" \
    || die "current context CA data is invalid"
elif [[ "$insecure_tls" == true ]]; then
  printf 'warning: current context skips API TLS verification; generated kubeconfig will do the same\n' >&2
fi

cat > "$tmp_dir/rbac.yaml" <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: $sa_name
  namespace: $SA_NAMESPACE
  labels:
    app.kubernetes.io/part-of: ai-grid
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: $cluster_name
rules:
  - apiGroups: [cluster.open-cluster-management.io]
    resources: [managedclusters]
    verbs: [get, list, watch, patch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: $cluster_name
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: $cluster_name
subjects:
  - kind: ServiceAccount
    name: $sa_name
    namespace: $SA_NAMESPACE
---
# ACM's global-search-user grants access to all ACM-indexed managed-cluster
# resources through Search, not just Nodes. Keep this broad grant explicit.
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: $search_binding_name
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: global-search-user
subjects:
  - kind: ServiceAccount
    name: $sa_name
    namespace: $SA_NAMESPACE
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: $policy_role_name
  namespace: $POLICY_NAMESPACE
rules:
  # List/watch callers must select metadata.name=ai-grid-ready.
  - apiGroups: [policy.open-cluster-management.io]
    resources: [policies]
    resourceNames: [ai-grid-ready]
    verbs: [get, list, watch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: $policy_role_name
  namespace: $POLICY_NAMESPACE
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: $policy_role_name
subjects:
  - kind: ServiceAccount
    name: $sa_name
    namespace: $SA_NAMESPACE
---
# TokenRequest is namespaced; pin the subresource to this ServiceAccount.
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: $token_role_name
  namespace: $SA_NAMESPACE
rules:
  - apiGroups: [""]
    resources: ["serviceaccounts/token"]
    resourceNames: ["$sa_name"]
    verbs: ["create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: $token_role_name
  namespace: $SA_NAMESPACE
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: $token_role_name
subjects:
  - kind: ServiceAccount
    name: $sa_name
    namespace: $SA_NAMESPACE
EOF

oc get namespace openshift-ingress-operator >/dev/null 2>&1 \
  || die "required namespace openshift-ingress-operator is missing"
cat >> "$tmp_dir/rbac.yaml" <<EOF
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: $routes_role_name
  namespace: $SA_NAMESPACE
rules:
  - apiGroups: [route.openshift.io]
    resources: [routes]
    verbs: [list]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: $routes_role_name
  namespace: $SA_NAMESPACE
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: $routes_role_name
subjects:
  - kind: ServiceAccount
    name: $sa_name
    namespace: $SA_NAMESPACE
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: $ingress_role_name
  namespace: openshift-ingress-operator
rules:
  - apiGroups: [operator.openshift.io]
    resources: [ingresscontrollers]
    verbs: [get]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: $ingress_role_name
  namespace: openshift-ingress-operator
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: $ingress_role_name
subjects:
  - kind: ServiceAccount
    name: $sa_name
    namespace: $SA_NAMESPACE
EOF

oc apply -f "$tmp_dir/rbac.yaml" >/dev/null

token=$(oc create token "$sa_name" -n "$SA_NAMESPACE" --duration="$token_duration") \
  || die "could not create a token for $SA_NAMESPACE/$sa_name"
case "$token" in
  *.*.*) ;;
  *) die "API did not return a JWT token; refusing to write kubeconfig" ;;
esac

cluster_args=(--server="$api_server")
if [[ -n "$ca_data" ]]; then
  cluster_args+=(--certificate-authority="$tmp_dir/ca.crt" --embed-certs=true)
elif [[ "$insecure_tls" == true ]]; then
  cluster_args+=(--insecure-skip-tls-verify=true)
fi
oc config set-cluster acm-hub "${cluster_args[@]}" \
  --kubeconfig="$tmp_dir/kubeconfig" >/dev/null
user_name="system:serviceaccount:$SA_NAMESPACE:$sa_name"
context_name="acm-hub-$sa_name"
oc config set-credentials "$user_name" --token="$token" \
  --kubeconfig="$tmp_dir/kubeconfig" >/dev/null
oc config set-context "$context_name" --cluster=acm-hub --user="$user_name" \
  --kubeconfig="$tmp_dir/kubeconfig" >/dev/null
oc config use-context "$context_name" --kubeconfig="$tmp_dir/kubeconfig" >/dev/null
unset token

chmod 600 "$tmp_dir/kubeconfig"
mv -f -- "$tmp_dir/kubeconfig" "$output_file"
printf 'Applied ServiceAccount and RBAC for %s/%s.\n' "$SA_NAMESPACE" "$sa_name"
printf 'Wrote kubeconfig: %s (context: %s)\n' "$output_file" "$context_name"
printf 'Requested token duration: %s (the hub may cap it). Re-run this script to rotate the token.\n' "$token_duration"
