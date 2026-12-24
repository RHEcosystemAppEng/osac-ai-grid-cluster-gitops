#!/usr/bin/env bash
# Exercises bootstrap.sh's add_console_plugin against a stub oc (no cluster).
set -Eeuo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin"
sed -n '/^add_console_plugin() {/,/^}/p' "$HERE/../bootstrap.sh" > "$T/fn.sh"
[ -s "$T/fn.sh" ] || { echo "add_console_plugin not found in bootstrap.sh" >&2; exit 1; }
cat > "$T/bin/oc" <<'END_STUB'
#!/usr/bin/env bash
# STUB_PLUGINS: the console's plugins, space-separated; STUB_GET_RC: exit status of the read.
# Every patch is recorded in STUB_LOG.
case "$1" in
  get) printf '%s' "${STUB_PLUGINS:-}"; exit "${STUB_GET_RC:-0}" ;;
  patch) shift; echo "$*" >> "$STUB_LOG" ;;
esac
END_STUB
chmod 700 "$T/bin/oc"; fails=0; total=0
t() { # name expected_rc plugins expected_patch [ENV=VAL ...]; expected_patch "" means no patch
  local name=$1 want=$2 plugins=$3 want_patch=$4; shift 4; local rc got; total=$((total+1)); : > "$T/log"
  (cd "$T" && env -i PATH="$T/bin:/usr/bin:/bin" STUB_PLUGINS="$plugins" STUB_LOG="$T/log" "$@" bash -c "source fn.sh; add_console_plugin gitops-plugin" >/dev/null 2>&1) && rc=0 || rc=$?
  got=$(cat "$T/log")
  if [ "$rc" -eq "$want" ] && [ "$got" = "$want_patch" ]; then printf '   ok   %-36s rc=%s\n' "$name" "$rc"
  else printf '   FAIL %-36s rc=%s wanted %s; patch [%s] wanted [%s]\n' "$name" "$rc" "$want" "$got" "$want_patch"; fails=$((fails+1)); fi
}
P='consoles.operator.openshift.io cluster --type=json -p'
t keeps-existing-plugins 0 "networking-console-plugin monitoring-plugin" \
  "$P [{\"op\":\"add\",\"path\":\"/spec/plugins/-\",\"value\":\"gitops-plugin\"}]"
t no-plugins-yet 0 "" "$P [{\"op\":\"add\",\"path\":\"/spec/plugins\",\"value\":[\"gitops-plugin\"]}]"
t already-enabled-no-patch 0 "acm gitops-plugin mce" ""
t similar-name-is-not-it 0 "gitops-plugin-extra" \
  "$P [{\"op\":\"add\",\"path\":\"/spec/plugins/-\",\"value\":\"gitops-plugin\"}]"
t unreadable-console-fails 1 "" "" STUB_GET_RC=1
echo "bootstrap-console-plugin tests: $((total-fails)) ok, $fails failed"; exit "$fails"
