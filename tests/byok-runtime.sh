#!/usr/bin/env bash
# Offline contract for the installer's BYOK setting. No installed env file or Podman needed.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=../scripts/lib/quadlet-lib.sh
. "$REPO/scripts/lib/quadlet-lib.sh"
# shellcheck source=../scripts/common.sh
. "$REPO/scripts/common.sh"
# shellcheck source=../scripts/od-helpers.sh
. "$REPO/scripts/od-helpers.sh"

ENV_FILE=$(mktemp "${TMPDIR:-/tmp}/od-byok.XXXXXX")
trap 'rm -f -- "$ENV_FILE"' EXIT
QL_ENV_MODE_CHECK=0 ql_env_load "$ENV_EXAMPLE"
[[ $(ql_env_get OD_BYOK_RUNTIME) == pi ]] || ql_die "new installs must select Pi"

# Existing env files lack the selector. They inherit the image default, and the
# daemon's env file can still override it without rebuilding the image.
grep -qxF 'ENV OD_BYOK_RUNTIME=pi' "$REPO/Dockerfile.full" || ql_die "missing image default for upgrades"
grep -qxF 'EnvironmentFile=%h/.config/open-design/open-design.env' "$REPO/quadlet/open-design.container" \
  || ql_die "missing per-host override"
app_env_load
od_check_byok_runtime "$(ql_env_get OD_BYOK_RUNTIME pi)"
for runtime in opencode pi; do
  app_apply_sets "OD_BYOK_RUNTIME=$runtime"
  app_env_load
  [[ $(ql_env_get OD_BYOK_RUNTIME) == "$runtime" ]] || ql_die "runtime override lost"
  od_check_byok_runtime "$(ql_env_get OD_BYOK_RUNTIME)"
done
for bad in '' auto Pi 'pi|opencode'; do
  if (od_check_byok_runtime "$bad") >/dev/null 2>&1; then ql_die "bad env value accepted"; fi
  # Even with a dry run, input errors must precede host preflight and any --set writes.
  if result=$(HOME=/dev/null "$REPO/scripts/install.sh" --dry-run --set "OD_BYOK_RUNTIME=$bad" 2>&1); then
    ql_die "bad --set accepted"
  fi
  [[ $result == *'OD_BYOK_RUNTIME must be pi or opencode'* ]] || ql_die "missing runtime validation"
done
echo "ok   BYOK default, legacy env, reversible --set and invalid settings"

# Match the public id, availability and wire format together. A CLI elsewhere in the
# response must not hide a wrong engine, an unavailable BYOK agent or a duplicate id.
probe_code=$(<"$REPO/tests/check-byok.cjs")
probe() { node -e "${probe_code:?missing BYOK probe}" -- "$1" <<<"$2"; }
reject() {
  local output
  if output=$(probe "$1" "$2" 2>&1); then ql_die "bad agent response accepted"; fi
  [[ $output != *sentinel* ]] || ql_die "probe echoed response data"
}
pi='{"id":"byok-opencode","available":true,"streamFormat":"pi-rpc"}'
old='{"id":"byok-opencode","available":true,"streamFormat":"json-event-stream"}'
probe pi "{\"agents\":[$pi]}"
probe opencode "{\"agents\":[$old]}"
reject pi "{\"agents\":[{\"id\":\"pi\",\"available\":true,\"streamFormat\":\"pi-rpc\"},$old]}"
reject opencode "{\"agents\":[$pi]}"
reject pi "{\"agents\":[${pi/true/false}]}"
reject pi "{\"agents\":[$pi,$old]}"
reject pi '{"agents":[]}'
reject pi '{"agents":{}}'
reject pi 'invalid JSON sentinel'
reject other "{\"agents\":[$old]}"
echo "ok   BYOK API default, rollback and mismatched agent responses"
