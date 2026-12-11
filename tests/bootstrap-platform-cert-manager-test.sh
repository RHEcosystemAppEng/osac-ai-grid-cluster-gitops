#!/usr/bin/env bash
# Exercises bootstrap.sh's check_platform_cert_manager against a stub oc (no cluster). It runs on a
# dedicated hub whose root doesn't install apps/cert-manager, so the hub must bring its own.
set -Eeuo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin"
sed -n '/^check_platform_cert_manager() {/,/^}/p' "$HERE/../bootstrap.sh" > "$T/fn.sh"
[ -s "$T/fn.sh" ] || { echo "check_platform_cert_manager not found in bootstrap.sh" >&2; exit 1; }
cat > "$T/bin/oc" <<'END_STUB'
#!/usr/bin/env bash
# STUB_CRD: what the certificates CRD read prints; STUB_ARGO_CRD: what the Argo Application CRD read
# prints; STUB_APP: what the cert-manager Application read prints; STUB_READY: ready replicas of
# cert-manager controller Deployments, one per line; STUB_OGS: OperatorGroups in cert-manager-operator
# as name|instance-label|tracking-id lines; STUB_RC: exit status of every read. Any write is logged.
case "$*" in
  *customresourcedefinitions*applications.argoproj.io*) printf '%s' "${STUB_ARGO_CRD-applications.argoproj.io}" ;;
  *customresourcedefinitions*) printf '%s' "${STUB_CRD:-}" ;;
  *"get applications.argoproj.io"*) printf '%s' "${STUB_APP:-}" ;;
  *"get deployments"*) printf '%b' "${STUB_READY-1\n}" ;;
  *operatorgroups*) printf '%b' "${STUB_OGS:-}" ;;
  *) echo "$*" >> "$STUB_LOG" ;;
esac
exit "${STUB_RC:-0}"
END_STUB
chmod 700 "$T/bin/oc"; fails=0; total=0
t() { # name expected_rc crd ogs expected_message_fragment [ENV=VAL ...]
  local name=$1 want=$2 crd=$3 ogs=$4 msg=$5; shift 5; local rc out; total=$((total+1)); : > "$T/log"
  out=$(cd "$T" && env -i PATH="$T/bin:/usr/bin:/bin" STUB_CRD="$crd" STUB_OGS="$ogs" STUB_LOG="$T/log" "$@" bash -c "source fn.sh; check_platform_cert_manager" 2>&1) && rc=0 || rc=$?
  if [ "$rc" -eq "$want" ] && [ ! -s "$T/log" ] && [[ "$out" == *"$msg"* ]]; then printf '   ok   %-40s rc=%s\n' "$name" "$rc"
  else printf '   FAIL %-40s rc=%s wanted %s; out: %s\n' "$name" "$rc" "$want" "$out"; fails=$((fails+1)); fi
}
CRD=customresourcedefinition.apiextensions.k8s.io/certificates.cert-manager.io
TRACK=cert-manager:operators.coreos.com/OperatorGroup:cert-manager-operator/openshift-cert-manager-operator
t platform-one-operatorgroup 0 "$CRD" 'cert-manager-operator-og||\n' ""
t platform-elsewhere-no-operatorgroup 0 "$CRD" "" ""
t no-cert-manager-at-all 1 "" "" "has no cert-manager"
t library-leftover-named 1 "$CRD" "cert-manager-operator-og||\nopenshift-cert-manager-operator||$TRACK\n" \
  "Delete OperatorGroup cert-manager-operator/openshift-cert-manager-operator"
t two-untracked-listed 1 "$CRD" 'a||\nb||\n' "cert-manager-operator/a, cert-manager-operator/b"
t unreadable-refuses 1 "" "" "Log in as cluster-admin" STUB_RC=1
t crds-left-without-controller 1 "$CRD" "" "no cert-manager controller" STUB_READY=""
t controller-not-ready 1 "$CRD" "" "no cert-manager controller" STUB_READY='0\n'
t library-application-still-there 1 "$CRD" 'cert-manager-operator-og||\n' \
  "Application openshift-gitops/cert-manager still exists" STUB_APP=application.argoproj.io/cert-manager
t no-argo-yet-fresh-hub 0 "$CRD" 'cert-manager-operator-og||\n' "" STUB_ARGO_CRD=""
echo "bootstrap-platform-cert-manager tests: $((total-fails)) ok, $fails failed"; exit "$fails"
