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

# The catalog anchor: a second set of sources, pinned the same way. The
# bootstrap anchor stays on the fork so the two anchors are checked together.
CAT_FORK=https://github.com/example/ai-grid-shared-catalog.git
CAT_UPSTREAM=https://github.com/ai-grid-cloud/ai-grid-shared-catalog.git
mk_catalog_tree() { # dir catalog_url extra_catalog_url ("" for none) [url-form for the extra: repoURL (default) or url]
  printf 'spec:\n  generators:\n    - git:\n        repoURL: %s\n        revision: main\n' "$FORK" > "$1/bootstrap/applicationset.yaml"
  printf 'spec:\n  sourceRepos:\n    - %s\n' "$2" > "$1/apps/acm-models/hub/catalog-03-appprojects.yaml"
  if [ -n "${3:-}" ]; then
    if [ "${4:-repoURL}" = url ]; then
      printf 'spec:\n  url: %s\n' "$3" > "$1/apps/console/application.yaml"
    else
      printf 'spec:\n  source:\n    repoURL: %s\n    targetRevision: main\n' "$3" > "$1/apps/console/application.yaml"
    fi
  fi
}
tc() { # name expected_rc catalog_url extra_catalog_url [extra line form]
  local name=$1 want=$2 catalog=$3 extra=$4 rc d=$T/$1; total=$((total+1))
  mkdir -p "$d/scripts" "$d/bootstrap" "$d/apps/acm-models/hub" "$d/apps/console"; cp "$HERE/../scripts/set-tenant-repo.sh" "$d/scripts/"
  mk_catalog_tree "$d" "$catalog" "$extra" "${5:-repoURL}"
  bash "$d/scripts/set-tenant-repo.sh" --check >/dev/null 2>&1 && rc=0 || rc=$?
  if [ "$rc" -eq "$want" ]; then printf '   ok   %-36s rc=%s\n' "$name" "$rc"; else printf '   FAIL %-36s rc=%s wanted %s\n' "$name" "$rc" "$want"; fails=$((fails+1)); fi
}
trew() { # name expected_url after retarget
  local name=$1 want=$2 rc got d=$T/$1; total=$((total+1))
  mkdir -p "$d/scripts" "$d/bootstrap" "$d/apps/acm-models/hub" "$d/apps/console"; cp "$HERE/../scripts/set-tenant-repo.sh" "$d/scripts/"
  printf 'spec:\n  generators:\n    - git:\n        repoURL: %s\n        revision: main\n' "$UPSTREAM" > "$d/bootstrap/applicationset.yaml"
  printf 'spec:\n  sourceRepos:\n    - %s\n' "$CAT_UPSTREAM" > "$d/apps/acm-models/hub/catalog-03-appprojects.yaml"
  bash "$d/scripts/set-tenant-repo.sh" catalog "$CAT_FORK" lab-catalog >/dev/null 2>&1 && rc=0 || rc=$?
  got=$(grep -h "ai-grid-shared-catalog" "$d/apps/acm-models/hub/catalog-03-appprojects.yaml" | tr -d ' ')
  if [ "$rc" -eq 0 ] && [ "$got" = "-$want" ]; then printf '   ok   %-36s rc=%s\n' "$name" "$rc"
  else printf '   FAIL %-36s rc=%s url [%s] wanted [%s]\n' "$name" "$rc" "$got" "$want"; fails=$((fails+1)); fi
}
tc catalog-fork-clean 0 "$CAT_FORK" ""
tc catalog-with-upstream-left 1 "$CAT_UPSTREAM" "$CAT_FORK"
tc catalog-with-other-fork 1 "$CAT_FORK" "https://github.com/someone/ai-grid-shared-catalog.git"
tc catalog-with-other-fork-url-form 1 "$CAT_FORK" "https://github.com/someone/ai-grid-shared-catalog.git" url
tc catalog-not-present-ok 0 "" ""
trew catalog-retarget-rewrites "$CAT_FORK"
echo "set-tenant-repo-check tests: $((total-fails)) ok, $fails failed"; exit "$fails"
