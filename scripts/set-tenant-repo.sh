#!/usr/bin/env bash
# Point every Argo source for this repository — and for the shared catalog —
# at a fork, and its revision.
# Usage: scripts/set-tenant-repo.sh <repo-url> [revision]        (revision defaults to HEAD)
#        scripts/set-tenant-repo.sh catalog <repo-url> [revision] (same default)
#        scripts/set-tenant-repo.sh --check
# The root ApplicationSet's generator names the current repository; every source
# naming it is rewritten, with the revision on the line after it. The shared
# catalog repository (the models the provider console publishes, consumed by
# apps/console and the acm-models catalog ApplicationSets) is a second anchor
# pinned the same way, so no source drifts back to upstream or another fork.
set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
anchor=bootstrap/applicationset.yaml
# Each anchor's repository-name family: current URL aside, no source may name
# any other copy of these repositories. Sources name a URL in three line forms:
# repoURL: <url>, a plain list item (- <url>, AppProject sourceRepos), or a
# plugin/catalog url: <url>; all three are pinned.
names_repo='(ai-grid-tenant|ai-grid-cluster-gitops)'
names_catalog='ai-grid-shared-catalog'

repo_current() {
  awk '/repoURL:/ {print $2; exit}' "$anchor"
}

# Files whose lines name the family, sorted for deterministic anchoring.
family_files() { # name-family
  grep -rlF --include='*.yaml' "$1" . | sed 's|^\./||' | sort
}

# The anchor URL: the first file naming the family's current URL in any of the
# three line forms wins.
family_current() { # name-family
  local f out
  while IFS= read -r f; do
    out=$(awk -v re="$1" '
      ($0 ~ /^[[:space:]]*(repoURL|url):/ || $0 ~ /^[[:space:]]*-[[:space:]]*/) && $0 ~ re {
        line = $0
        sub(/^[[:space:]]*(repoURL|url):[[:space:]]*/, "", line)
        sub(/^[[:space:]]*-[[:space:]]*/, "", line)
        print line
        exit
      }' "$f") || true
    [[ -n $out ]] && { printf '%s\n' "$out"; return 0; }
  done < <(family_files "$1")
  return 1
}

sources_of() { # current url
  grep -rlF --include='*.yaml' -e "repoURL: $1" -e "url: $1" -e "- $1" . |
    sed 's|^\./||' | sort
}

check_one() { # label, current url, name-family regex
  local label=$1 current=$2 names=$3 bad=0 stray
  # Every repoURL naming this repository carries a revision on the next line.
  while IFS= read -r f; do
    awk -v url="repoURL: $current" -v f="$f" '
      index($0, url) {want=1; next}
      want {if ($0 !~ /^[[:space:]]*(targetRevision|revision):[[:space:]]*[^[:space:]]+/) {print f": source without a revision after its repoURL"; bad=1}; want=0}
      END {exit bad}' "$f" || bad=1
  done < <(sources_of "$current")
  # No other copy of this repository is named anywhere, in any source line
  # form: not upstream, another fork, or (for the tenant repo) its old name
  # ai-grid-tenant. Lines naming the current URL are fine.
  stray=$(grep -rnE --include='*.yaml' "(repoURL:|url:|^[[:space:]]*- )[[:space:]]*\S*$names" . |
    grep -vF "$current" || true)
  [[ -z $stray ]] || { echo "error: sources name another copy of $label:" >&2; echo "$stray" >&2; bad=1; }
  ((bad == 0)) && echo "ok: $(sources_of "$current" | wc -l) files point $label at $current"
  return "$bad"
}

rewrite_one() { # current url, new url, revision
  local current=$1 url=$2 revision=$3 f
  while IFS= read -r f; do
    awk -v cur="$current" -v to="$url" -v rev="$revision" '
      index($0, "repoURL: " cur) {sub(cur, to); print; want=1; next}
      index($0, "url: " cur) || index($0, "- " cur) {sub(cur, to); print; want=0; next}
      want && /^[[:space:]]*(targetRevision|revision):/ {sub(/(targetRevision|revision):.*/, ($0 ~ /targetRevision:/ ? "targetRevision: " : "revision: ") rev)}
      {want=0; print}' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  done < <(sources_of "$current")
}

check_all() {
  local bad=0 current
  current=$(repo_current)
  [[ -n $current ]] || { echo "error: no repoURL in $anchor" >&2; exit 1; }
  check_one "this repository" "$current" "$names_repo" || bad=1
  if current=$(family_current "$names_catalog"); then
    check_one "the catalog repository" "$current" "$names_catalog" || bad=1
  else
    # Older trees consume no shared catalog; there is nothing to pin.
    echo "ok: no source names the catalog repository; nothing to pin"
  fi
  return "$bad"
}

if [[ ${1:-} == --check ]]; then
  check_all
  exit
fi

valid_url() {
  [[ $1 =~ ^(https?|git)://[^[:space:]]+\.git$ ]] || { echo "error: expected an http(s)|git URL ending in .git, got $1" >&2; exit 1; }
}

if [[ ${1:-} == catalog ]]; then
  url=${2:?usage: $0 catalog <repo-url> [revision]}
  valid_url "$url"
  revision=${3:-HEAD}
  current=$(family_current "$names_catalog") || { echo "error: no source names the catalog repository, so it has nothing to retarget" >&2; exit 1; }
  rewrite_one "$current" "$url" "$revision"
  check_all
  exit
fi

url=${1:?usage: $0 <repo-url> [revision] | catalog <repo-url> [revision] | --check}
valid_url "$url"
revision=${2:-HEAD}
current=$(repo_current)
[[ -n $current ]] || { echo "error: no repoURL in $anchor" >&2; exit 1; }
rewrite_one "$current" "$url" "$revision"
check_all
