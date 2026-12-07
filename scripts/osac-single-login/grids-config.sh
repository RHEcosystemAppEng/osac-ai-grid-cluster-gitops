#!/usr/bin/env bash
# Compatibility wrapper: hub OAuth config is for the AI Grid BFF, not OSAC grids.json.
# Prefer ./bff-hub-oauth-config.sh. This script forwards to it.
#
# Legacy GRID_ID / GRIDS_OUT are ignored; use BFF_OUT instead.
echo "grids-config.sh is deprecated: hub OAuth belongs on the AI Grid BFF (see docs/osac-single-login/README.md)" >&2
if [[ -n ${GRIDS_OUT:-} && -z ${BFF_OUT:-} ]]; then
  export BFF_OUT="$GRIDS_OUT"
  echo "note: using GRIDS_OUT as BFF_OUT=$BFF_OUT (env file, not grids.json)" >&2
fi
exec "$(dirname "$0")/bff-hub-oauth-config.sh"
