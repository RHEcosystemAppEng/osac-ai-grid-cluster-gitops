#!/usr/bin/env bash
# Exercises bootstrap.sh's check_no_other_cert_manager against a stub oc (no cluster).
set -Eeuo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin"
sed -n '/^check_no_other_cert_manager() {/,/^}/p' "$HERE/../bootstrap.sh" > "$T/fn.sh"
[ -s "$T/fn.sh" ] || { echo "check_no_other_cert_manager not found in bootstrap.sh" >&2; exit 1; }
cat > "$T/bin/oc" <<'END_STUB'
#!/usr/bin/env bash
# STUB_OGS: OperatorGroups in cert-manager-operator as name|instance-label|tracking-id lines;
# STUB_CSVS: CSVs as namespace|name|olm.copiedFrom lines; STUB_RC: exit status of every read.
# Any write is recorded in STUB_LOG.
case "$*" in
  *operatorgroups*) printf '%b' "${STUB_OGS:-}" ;;
  *clusterserviceversions*) printf '%b' "${STUB_CSVS:-}" ;;
  *) echo "$*" >> "$STUB_LOG" ;;
esac
exit "${STUB_RC:-0}"
END_STUB
chmod 700 "$T/bin/oc"; fails=0; total=0
t() { # name expected_rc ogs csvs [ENV=VAL ...]
  local name=$1 want=$2 ogs=$3 csvs=$4; shift 4; local rc; total=$((total+1)); : > "$T/log"
  (cd "$T" && env -i PATH="$T/bin:/usr/bin:/bin" STUB_OGS="$ogs" STUB_CSVS="$csvs" STUB_LOG="$T/log" "$@" bash -c "source fn.sh; check_no_other_cert_manager" >/dev/null 2>&1) && rc=0 || rc=$?
  if [ "$rc" -eq "$want" ] && [ ! -s "$T/log" ]; then printf '   ok   %-40s rc=%s\n' "$name" "$rc"
  else printf '   FAIL %-40s rc=%s wanted %s; writes: %s\n' "$name" "$rc" "$want" "$(cat "$T/log")"; fails=$((fails+1)); fi
}
LIB_CSV='cert-manager-operator|cert-manager-operator.v1.21.0|\n'
t fresh-hub 0 "" ""
t platform-operatorgroup 1 'cert-manager-operator-og||\n' "$LIB_CSV"
t platform-cli-install-same-name 1 'openshift-cert-manager-operator||\n' "$LIB_CSV"
t library-rerun-by-label 0 'openshift-cert-manager-operator|cert-manager|\n' "$LIB_CSV"
t library-rerun-by-tracking-id 0 \
  'openshift-cert-manager-operator||cert-manager:operators.coreos.com/OperatorGroup:cert-manager-operator/openshift-cert-manager-operator\n' "$LIB_CSV"
t library-plus-platform-operatorgroup 1 \
  'cert-manager-operator-og||\nopenshift-cert-manager-operator|cert-manager|\n' "$LIB_CSV"
t csv-elsewhere-no-operatorgroup 1 "" 'openshift-operators|cert-manager-operator.v1.21.0|\n'
t copied-csv-only 0 "" 'default|cert-manager-operator.v1.21.0|openshift-operators\n'
t other-operator-csv 0 "" 'openshift-operators|some-operator.v1.0.0|\n'
t unreadable-refuses 1 "" "" STUB_RC=1
echo "bootstrap-cert-manager tests: $((total-fails)) ok, $fails failed"; exit "$fails"
