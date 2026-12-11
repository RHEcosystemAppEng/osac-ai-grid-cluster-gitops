#!/usr/bin/env bash
# Exercises scripts/set-tenant-repo.sh --check on a throwaway tree (no cluster, no git).
set -Eeuo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
FORK=https://github.com/example/ai-grid-cluster-gitops.git
UPSTREAM=https://github.com/ai-grid-cloud/ai-grid-cluster-gitops.git
fails=0; total=0
t() { # name expected_rc anchor_url stray_repo_url ("" for none)
  local name=$1 want=$2 anchor=$3 stray=$4 rc d=$T/$1; total=$((total+1))
  mkdir -p "$d/scripts" "$d/bootstrap" "$d/apps/x"; cp "$HERE/../scripts/set-tenant-repo.sh" "$d/scripts/"
  printf 'spec:\n  generators:\n    - git:\n        repoURL: %s\n        revision: main\n' "$anchor" > "$d/bootstrap/applicationset.yaml"
  [ -z "$stray" ] || printf 'spec:\n  source:\n    repoURL: %s\n    targetRevision: HEAD\n' "$stray" > "$d/apps/x/application.yaml"
  bash "$d/scripts/set-tenant-repo.sh" --check >/dev/null 2>&1 && rc=0 || rc=$?
  if [ "$rc" -eq "$want" ]; then printf '   ok   %-36s rc=%s\n' "$name" "$rc"; else printf '   FAIL %-36s rc=%s wanted %s\n' "$name" "$rc" "$want"; fails=$((fails+1)); fi
}
t fork-clean 0 "$FORK" ""
t fork-with-upstream-left 1 "$FORK" "$UPSTREAM"
t fork-with-upstream-no-dotgit 1 "$FORK" "https://github.com/ai-grid-cloud/ai-grid-cluster-gitops"
t fork-with-old-tenant-name 1 "$FORK" "https://github.com/kahowell/ai-grid-tenant.git"
t upstream-itself 0 "$UPSTREAM" "$UPSTREAM"
t other-repository-ok 0 "$FORK" "https://github.com/opendatahub-io/odh-gitops.git"
echo "set-tenant-repo-check tests: $((total-fails)) ok, $fails failed"; exit "$fails"
