#!/usr/bin/env bash
# Exercise the BYOK agent contract without touching a live installation.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=../scripts/lib/quadlet-lib.sh
. "$REPO/scripts/lib/quadlet-lib.sh"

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
