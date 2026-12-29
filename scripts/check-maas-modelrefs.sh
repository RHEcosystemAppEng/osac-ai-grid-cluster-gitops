#!/usr/bin/env bash
# Verify every modelRefs entry in apps/acm-models/maas/policies/ names a
# MaaSModelRef this repository deploys or one in the shared catalog branch the
# tree pins, so a PR referencing a model the console deleted fails at review
# time instead of degrading tenants after Argo syncs (the OSAC-9639 drift).
# Usage: scripts/check-maas-modelrefs.sh [--catalog <catalog-checkout>]
#   Without --catalog, the shared catalog is fetched at the URL and revision
#   the Argo sources pin (set-tenant-repo.sh semantics), which needs network
#   access; --catalog validates against a checkout of that branch instead.
set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

policies_dir=apps/acm-models/maas/policies
catalog_family='ai-grid-shared-catalog'
workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

refs="$workdir/refs.tsv"
repo_models="$workdir/repo-models.txt"
catalog_models="$workdir/catalog-models.txt"

[[ -d $policies_dir ]] || { echo "error: no $policies_dir directory" >&2; exit 1; }

# Referenced names: every modelRefs list item in the policy manifests. Items
# sit at the key's indentation or two spaces deeper; a dedent below the key,
# or a non-list line at the key's indentation, ends the list.
find "$policies_dir" -type f -name '*.yaml' -print0 |
  while IFS= read -r -d '' file; do
    awk '
      function indent_of(line) {
        match(line, /[^ ]/)
        return RSTART - 1
      }
      /^[[:space:]]*#/ {next}
      /^[[:space:]]*$/ {next}
      {
        ind = indent_of($0)
        if (in_refs) {
          if (ind < refs_ind || (ind == refs_ind && $0 !~ /^[[:space:]]*-/)) {
            in_refs = 0
          } else if ($0 ~ /^[[:space:]]*-/) {
            if ((ind == refs_ind || ind == refs_ind + 2) &&
                $0 ~ /^[[:space:]]*-[[:space:]]*name:[[:space:]]*[^[:space:]]/) {
              line = $0
              sub(/^[[:space:]]*-[[:space:]]*name:[[:space:]]*/, "", line)
              gsub(/"/, "", line)
              print FILENAME "\t" line
            }
          }
        }
        if ($0 ~ /^[[:space:]]*modelRefs:[[:space:]]*$/) {
          in_refs = 1
          refs_ind = ind
        }
      }
    ' "$file"
  done > "$refs"

# Provided names: a YAML tree contributes the metadata.name of every document
# whose kind line directly follows a matching apiVersion line, at any
# indentation (ACM objectDefinition trees included). The whole catalog
# checkout is scanned, so a model file outside catalog/ingress still counts,
# over-approximating what the spokes deploy; drift that slips past this gate
# is still reported at runtime by the ai-grid-catalog-status policy.
collect_modelrefs() { # dir
  find "$1" -path '*/.git' -prune -o -type f -name '*.yaml' -print0 |
    while IFS= read -r -d '' file; do
      awk '
        function indent_of(line) {
          match(line, /[^ ]/)
          return RSTART - 1
        }
        /^[[:space:]]*#/ {next}
        /^[[:space:]]*$/ {next}
        {
          ind = indent_of($0)
          if ($0 ~ /^[[:space:]]*apiVersion:[[:space:]]*maas\.opendatahub\.io\/v1alpha1[[:space:]]*$/) {
            api_ind = ind
            expect_kind = 1
            in_doc = 0
            in_meta = 0
            next
          }
          if (expect_kind) {
            expect_kind = 0
            if (ind == api_ind && $0 ~ /^[[:space:]]*kind:[[:space:]]*MaaSModelRef[[:space:]]*$/) {
              in_doc = 1
              doc_ind = ind
            }
            next
          }
          if (in_doc) {
            if (ind < doc_ind) {
              in_doc = 0
              in_meta = 0
            } else if (ind == doc_ind) {
              if ($0 ~ /^[[:space:]]*metadata:[[:space:]]*$/) {
                in_meta = 1
              } else {
                in_doc = 0
                in_meta = 0
              }
            } else if (in_meta && ind == doc_ind + 2 && $0 ~ /^[[:space:]]*name:[[:space:]]*[^[:space:]]/) {
              line = $0
              sub(/^[[:space:]]*name:[[:space:]]*/, "", line)
              gsub(/"/, "", line)
              print line
              in_doc = 0
              in_meta = 0
            }
          }
        }
      ' "$file"
    done | sort -u
}

collect_modelrefs . > "$repo_models"

catalog_label=
if [[ ${1:-} == --catalog ]]; then
  [[ $# -eq 2 && -d $2 ]] || { echo "usage: $0 [--catalog <catalog-checkout>]" >&2; exit 1; }
  catalog_dir=$2
  catalog_label="local checkout $2"
elif [[ $# -ne 0 ]]; then
  echo "usage: $0 [--catalog <catalog-checkout>]" >&2
  exit 1
else
  # The catalog's pinned coordinates, read back the way set-tenant-repo.sh
  # pins them: the first source line naming the catalog family for the URL,
  # the revision following the first Argo repoURL naming that URL.
  catalog_url() {
    local f out
    while IFS= read -r f; do
      out=$(awk -v family="$catalog_family" '
        ($0 ~ /^[[:space:]]*(repoURL|url):/ || $0 ~ /^[[:space:]]*-[[:space:]]*/) &&
            index($0, family) {
          line = $0
          sub(/^[[:space:]]*(repoURL|url):[[:space:]]*/, "", line)
          sub(/^[[:space:]]*-[[:space:]]*/, "", line)
          print line
          exit
        }
      ' "$f") || true
      [[ -n $out ]] && { printf '%s\n' "$out"; return 0; }
    done < <(grep -rlF --include='*.yaml' "$catalog_family" . | sed 's|^\./||' | sort)
    return 1
  }

  catalog_revision() { # url
    local f rev
    while IFS= read -r f; do
      rev=$(awk -v url="repoURL: $1" '
        index($0, url) { want = 1; next }
        want {
          if ($0 ~ /^[[:space:]]*(targetRevision|revision):[[:space:]]*[^[:space:]]/) {
            line = $0
            sub(/^[[:space:]]*(targetRevision|revision):[[:space:]]*/, "", line)
            print line
            exit
          }
          want = 0
        }
      ' "$f") || true
      [[ -n $rev ]] && { printf '%s\n' "$rev"; return 0; }
    done < <(grep -rlF --include='*.yaml' -e "repoURL: $1" . | sed 's|^\./||' | sort)
    return 1
  }

  url=$(catalog_url) || true
  if [[ -n ${url:-} ]]; then
    revision=$(catalog_revision "$url") ||
      { echo "error: no Argo repoURL pins a revision for $url" >&2; exit 1; }
    catalog_dir="$workdir/catalog"
    if ! git clone --quiet --depth 1 --branch "$revision" "$url" "$catalog_dir"; then
      git clone --quiet "$url" "$catalog_dir"
      git -C "$catalog_dir" checkout --quiet "$revision"
    fi
    catalog_label="$url@$revision"
  else
    catalog_dir="$workdir/empty"
    mkdir -p "$catalog_dir"
    catalog_label="no catalog source pinned"
  fi
fi

collect_modelrefs "$catalog_dir" > "$catalog_models"

bad=0
while IFS=$'\t' read -r file name; do
  if ! grep -qFx "$name" "$repo_models" && ! grep -qFx "$name" "$catalog_models"; then
    echo "error: $file: modelRefs entry '$name' matches no MaaSModelRef in this repository or the catalog ($catalog_label)" >&2
    bad=1
  fi
done < "$refs"

if ((bad)); then
  exit 1
fi

refs_count=$(wc -l < "$refs" | tr -d ' ')
repo_count=$(grep -c . "$repo_models" || true)
catalog_count=$(grep -c . "$catalog_models" || true)
echo "ok: $refs_count modelRefs entries in $policies_dir resolve against $repo_count repository and $catalog_count catalog MaaSModelRefs ($catalog_label)"
