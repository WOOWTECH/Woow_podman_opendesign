#!/usr/bin/env bash
# tests/smoke.sh: post-install checks for Woow OpenDesign, run on the host where it is installed
# (install.sh, upgrade.sh and restore.sh call it too). Full checks include write probes and a POST.
#
#   tests/smoke.sh [--quick]
#
#   --quick   units, health, published ports and the health endpoint only
#
# The API token is read with `podman secret inspect --showsecret` into a variable and reaches curl
# through a 0600 netrc-style config file, so it never appears in a process argument.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=../scripts/lib/quadlet-lib.sh
. "$REPO/scripts/lib/quadlet-lib.sh"
# shellcheck source=../scripts/common.sh
. "$REPO/scripts/common.sh"
export QL_LOG_PREFIX=smoke

quick=0
while (($#)); do
  case $1 in
    --quick) quick=1 ;;
    -h | --help) sed -n '2,10p' "$0"; exit 0 ;;
    *) ql_die "unknown option $1 (see --help)" ;;
  esac
  shift
done

npass=0 nfail=0 nwarn=0
pass() { printf 'PASS %s\n' "$*"; npass=$((npass + 1)); }
fail() { printf 'FAIL %s\n' "$*"; nfail=$((nfail + 1)); }
warn() { printf 'WARN %s\n' "$*"; nwarn=$((nwarn + 1)); }
TMP=$(mktemp -d "${TMPDIR:-/tmp}/od-smoke.XXXXXX")
chmod 700 "$TMP"
trap 'rm -rf "$TMP"' EXIT

[[ -f $ENV_FILE ]] || ql_die "$ENV_FILE not found; is OpenDesign installed?"
app_env_load
bind=$(ql_env_get WOOW_OD_BIND)
port=$(ql_env_get WOOW_OD_PORT)
auth=$(ql_env_get WOOW_OD_AUTH basic)
host=$(app_local_host "$bind")
url=http://$host:$port

# A1 units
for u in open-design.service open-design-nginx.service open-design-mcp.service open-design-terminal.service; do
  if systemctl --user is-active --quiet "$u"; then pass "A1 $u is active"; else fail "A1 $u is not active"; fi
done

# A2 health of both containers (podman's health timer runs under Quadlet)
for c in open-design open-design-nginx open-design-mcp open-design-terminal; do
  if ql_wait_container_healthy "$c" 300 2>/dev/null; then pass "A2 $c is healthy"; else fail "A2 $c is not healthy"; fi
done

# A3 only nginx's port is published, and the daemon's 7457 is not on the host at all
want="7456/tcp -> $bind:$port"
[[ $bind == all ]] && want="7456/tcp -> 0.0.0.0:$port"
got=$(podman port open-design 2>/dev/null || true)
if [[ $got == "$want" ]]; then pass "A3 open-design publishes only $want"; else fail "A3 open-design publishes '${got//$'\n'/, }', want '$want'"; fi
# NOT `ss ... | grep -q`: grep -q exits at the first match, ss is then killed by
# SIGPIPE and pipefail makes that the pipeline's status. Latent only while ss's
# output fits the 64 KiB pipe buffer.
host_listeners=$(ss -Htln 2>/dev/null || true)
if grep -qE '[:.]7457[[:space:]]' <<<"$host_listeners"; then fail "A3 something listens on host port 7457"; else pass "A3 the daemon port 7457 is not on the host"; fi

# A4 the health endpoint is reachable without credentials (nginx exempts it)
code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 "$url/api/health" || true)
if [[ $code == 200 ]]; then pass "A4 /api/health returns 200 without credentials"; else fail "A4 /api/health returned $code"; fi

if ((quick)); then
  printf '%s passed, %s failed, %s warnings (quick)\n' "$npass" "$nfail" "$nwarn"
  ((nfail == 0))
  exit
fi

# A5 the limits podman-compose dropped are really applied
read -r pids_d mem_d cpu_d < <(podman inspect --format '{{.HostConfig.PidsLimit}} {{.HostConfig.Memory}} {{.HostConfig.NanoCpus}}' open-design 2>/dev/null || echo "? ? ?")
read -r pids_n mem_n cpu_n < <(podman inspect --format '{{.HostConfig.PidsLimit}} {{.HostConfig.Memory}} {{.HostConfig.NanoCpus}}' open-design-nginx 2>/dev/null || echo "? ? ?")
if [[ $pids_d == 512 && $pids_n == 128 ]]; then pass "A5 pids limits are 512 / 128"; else fail "A5 pids limits are $pids_d / $pids_n, want 512 / 128"; fi
if [[ $mem_d -gt 0 && $cpu_d -gt 0 && $mem_n == 134217728 && $cpu_n == 500000000 ]]; then
  pass "A5 memory and cpu limits are applied (daemon $mem_d bytes / $cpu_d nanocpus)"
else
  fail "A5 memory/cpu limits: daemon $mem_d/$cpu_d, nginx $mem_n/$cpu_n"
fi

# A6 rootless, read-only root filesystem, writable data volume, host-owned volume (keep-id)
uid=$(podman exec open-design id -u 2>/dev/null || true)
if [[ $uid == 1001 ]]; then pass "A6 the daemon runs as uid 1001"; else fail "A6 the daemon runs as uid '${uid:-?}'"; fi
if podman exec open-design sh -c 'touch /woow-smoke-readonly' >/dev/null 2>&1; then
  fail "A6 the root filesystem is writable"
  podman exec open-design rm -f /woow-smoke-readonly >/dev/null 2>&1 || true
else
  pass "A6 the root filesystem is read-only"
fi
for dir in /app/.od /app/.od/home; do
  if podman exec open-design sh -c "touch $dir/.woow-smoke && rm -f $dir/.woow-smoke" >/dev/null 2>&1; then
    pass "A6 $dir is writable"
  else
    fail "A6 $dir is not writable"
  fi
done
mp=$(podman volume inspect --format '{{.Mountpoint}}' open-design_open_design_data 2>/dev/null || true)
owner=$(stat -c %U "$mp" 2>/dev/null || true)
if [[ $owner == "$(id -un)" ]]; then pass "A6 the data volume is owned by $owner on the host (keep-id)"; else fail "A6 the data volume is owned by '${owner:-?}'"; fi

# A7 the credential boundary
token=$(app_secret_read open-design-api-token || true)
(umask 077 && printf 'user = "open-design:%s"\n' "$token" >"$TMP/curlrc")
code_anon=$(curl -s -o /dev/null -w '%{http_code}' -m 15 "$url/" || true)
code_auth=$(curl -s -o /dev/null -w '%{http_code}' -m 15 -K "$TMP/curlrc" "$url/" || true)
code_models=$(curl -s -o /dev/null -w '%{http_code}' -m 15 "$url/api/models-config" || true)
if [[ $auth == basic ]]; then
  if [[ $code_anon == 401 ]]; then pass "A7 / without credentials returns 401"; else fail "A7 / without credentials returned $code_anon, want 401"; fi
  if [[ $code_auth == 200 ]]; then pass "A7 / with the token returns 200"; else fail "A7 / with the token returned $code_auth"; fi
  if [[ $code_models == 401 ]]; then pass "A7 /api/models-config needs credentials"; else fail "A7 /api/models-config returned $code_models without credentials (it can contain provider keys)"; fi
  hdr=$(curl -s -o /dev/null -D- -m 15 "$url/" 2>/dev/null | grep -i '^www-authenticate' || true)
  if [[ -n $hdr ]]; then pass "A7 the browser gets a sign-in dialog"; else fail "A7 no WWW-Authenticate header"; fi
else
  warn "A7 WOOW_OD_AUTH=off: the UI and /api/models-config are served without a credential check"
  if [[ $code_anon == 200 ]]; then pass "A7 / returns 200 (auth off)"; else fail "A7 / returned $code_anon with auth off"; fi
fi

# A8 the daemon's origin guard
evil=$(curl -s -o "$TMP/evil.out" -w '%{http_code}' -m 15 -K "$TMP/curlrc" -X POST \
  -H 'Content-Type: application/json' -H 'Origin: http://evil.example' --data '{}' "$url/api/projects" || true)
good=$(curl -s -o /dev/null -w '%{http_code}' -m 15 -K "$TMP/curlrc" -X POST \
  -H 'Content-Type: application/json' -H "Origin: http://127.0.0.1:$port" --data '{}' "$url/api/projects" || true)
if [[ $evil == 403 ]] && grep -qi 'cross-origin' "$TMP/evil.out"; then
  pass "A8 a foreign Origin is refused (403 cross-origin)"
else
  fail "A8 a foreign Origin returned $evil (want 403 with a cross-origin message)"
fi
if [[ $good != 403 ]]; then pass "A8 an allowed Origin is not refused ($good)"; else fail "A8 the allowed local Origin was refused"; fi

# A9 the export bridge and plugin navigation are injected and served.
paseo=$(ql_env_get WOOW_OD_PASEO off)
disabled=''
[[ $paseo == off ]] && disabled=' data-disabled="paseo"'
plugin_head='<link rel="stylesheet" href="/_woow/od-plugins.css"><script defer src="/_woow/od-plugins.js"'"$disabled"'></script></head>'
plugin_page() {
  local section=$1 path=$2 status
  status=$(curl -s -o "$TMP/page" -w '%{http_code}' -m 15 -K "$TMP/curlrc" "$url$path" || true)
  if [[ $status != 200 ]]; then
    fail "$section $path with the sign-in returned $status"
  elif grep -qF "$plugin_head" "$TMP/page"; then
    pass "$section $path serves plugin navigation (Paseo $paseo)"
  else
    fail "$section $path returned 200 without the expected plugin navigation (Paseo $paseo)"
  fi
}
body=$(curl -s -m 20 -K "$TMP/curlrc" "$url/" || true)
if grep -q '<script src="/od-export-bridge.js"></script>' <<<"$body"; then pass "A9 the export bridge is injected into the page"; else fail "A9 the export bridge is not injected (the PDF button would return 501)"; fi
ctype=$(curl -s -o /dev/null -w '%{content_type}' -m 15 -K "$TMP/curlrc" "$url/od-export-bridge.js" || true)
if [[ $ctype == application/javascript* ]]; then pass "A9 /od-export-bridge.js is served as JavaScript"; else fail "A9 /od-export-bridge.js content type is '${ctype:-none}'"; fi
if [[ $body == *"$plugin_head"* ]]; then pass "A9 / loads plugin navigation"; else fail "A9 / lacks plugin navigation"; fi
plugin_page A9 /settings/omnigent
for asset in od-plugins.js od-plugins.css; do
  mime=application/javascript
  [[ $asset == *.css ]] && mime=text/css
  if ctype=$(curl -fs -o "$TMP/asset" -w '%{content_type}' -m 15 -K "$TMP/curlrc" "$url/_woow/$asset") &&
     [[ $ctype == "$mime"* ]] && cmp -s "$TMP/asset" "$REPO/config/$asset"; then
    pass "A9 /_woow/$asset matches the release"
  else
    fail "A9 /_woow/$asset is missing, has the wrong content type or differs from the release"
  fi
done

# A10 the headless renderer and the four bundled agents (README claims)
ver=$(curl -s -m 15 -K "$TMP/curlrc" "$url/api/version" || true)
if grep -q '"slideRenderer" *: *true' <<<"$ver"; then pass "A10 /api/version reports the slide renderer"; else warn "A10 /api/version does not report slideRenderer: true"; fi
# The first call after a start probes every agent CLI, which takes longer than a plain request.
agents=$(curl -s -m 120 -K "$TMP/curlrc" "$url/api/agents" || true)
byok=$(ql_env_get OD_BYOK_RUNTIME pi)
probe=$(<"$REPO/tests/check-byok.cjs")
if [[ -n $probe ]] && podman exec -i open-design node -e "$probe" -- "$byok" <<<"$agents"; then
  pass "A10 byok-opencode is available through $byok"
else
  fail "A10 byok-opencode unavailable or wrong stream format for OD_BYOK_RUNTIME"
fi
for agent in claude codex pi opencode; do
  if grep -q "\"$agent\"" <<<"$agents"; then pass "A10 /api/agents lists $agent"; else fail "A10 /api/agents does not list $agent"; fi
  if podman exec open-design "$agent" --version >/dev/null 2>&1; then pass "A10 $agent runs in the container"; else fail "A10 $agent does not run in the container"; fi
done

# A11 gzip and immutable caching for a hashed asset
asset=$(grep -oE '/_next/static/[A-Za-z0-9._/-]+\.(js|css)' <<<"$body" | head -n1 || true)
if [[ -n $asset ]]; then
  hdrs=$(curl -s -o /dev/null -D- -m 15 -K "$TMP/curlrc" -H 'Accept-Encoding: gzip' "$url$asset" || true)
  if grep -qi '^content-encoding: gzip' <<<"$hdrs"; then pass "A11 hashed assets are gzipped"; else fail "A11 $asset is not gzipped"; fi
  if grep -qi 'cache-control:.*immutable' <<<"$hdrs"; then pass "A11 hashed assets are cached immutably"; else fail "A11 $asset has no immutable Cache-Control"; fi
else
  warn "A11 no /_next/static asset found in the page; skipped"
fi

# A12 nginx joined the daemon's namespace cleanly.
# NOT `journalctl | grep -qi`: grep -q exits at the first match, journalctl is then killed by
# SIGPIPE (141) and pipefail makes that the pipeline's status -- so the branch that reports a
# bind error could never be taken and this check always passed. Read the journal first, the
# way A13 below already does.
nginx_journal=$(journalctl --user -u open-design-nginx.service -o cat --no-pager 2>/dev/null || true)
if grep -qiE 'bind\(\) to .* failed|Address (already in use|not available)' <<<"$nginx_journal"; then
  fail "A12 nginx reported a bind error in the shared namespace"
else
  pass "A12 nginx bound both listeners in the shared namespace"
fi

# A13 secret hygiene
journal=$(journalctl --user -u open-design.service -u open-design-nginx.service -o cat --no-pager 2>/dev/null || true)
nginx_inspect=$(podman inspect open-design-nginx 2>/dev/null || true)
if [[ -n $token && ( $journal == *"$token"* || $nginx_inspect == *"$token"* ) ]]; then
  fail "A13 the API token appears in the journal or in the nginx container config"
else
  pass "A13 the API token is not in the journal or the nginx container config"
fi
if [[ -n $token && $(podman inspect open-design 2>/dev/null || true) == *"$token"* ]]; then
  warn "A13 podman inspect shows the env-type token of the daemon (podman behaviour)"
fi
unset token

# A14 the built-in MCP server: the gateway refuses a missing token, the admin page needs the sign-in,
# and neither the daemon nor the terminal can reach its sockets or its state
code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 -X POST -H 'Content-Type: application/json' --data '{}' "$url/mcp" || true)
if [[ $code == 401 ]]; then pass "A14 /mcp without a token returns 401"; else fail "A14 /mcp without a token returned $code"; fi
plugin_page A14 /mcp-admin/
plugin_page A14 /mcp-admin/tools
for c in open-design open-design-terminal; do
  if podman exec "$c" sh -c 'test -e /run/od-mcp/admin.sock || test -e /data/mcp/state' >/dev/null 2>&1; then
    fail "A14 $c can see the MCP sockets or state"
  else
    pass "A14 $c cannot see the MCP sockets or state"
  fi
done
# Default mapping: uid 10001 is a subordinate uid on the host. Under keep-id it would be this account.
pid=$(podman inspect --format '{{.State.Pid}}' open-design-mcp 2>/dev/null || true)
huid=''
[[ $pid =~ ^[1-9][0-9]*$ ]] && huid=$(awk '/^Uid:/ { print $3 }' "/proc/$pid/status" 2>/dev/null || true)
if [[ -n $huid && $huid != "$(id -u)" ]]; then
  pass "A14 the MCP server runs as host uid $huid, not as $(id -un)"
else
  fail "A14 the MCP server runs as host uid '${huid:-?}'"
fi

# A15 the web terminal: behind the sign-in, and it refuses a cross-site WebSocket even with the sign-in
ws=(-H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: c21va2Utd29vdy10ZXN0IQ==' -H 'Sec-WebSocket-Protocol: tty')
plugin_page A15 /console/
if [[ $auth == basic ]]; then
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 "$url/console/" || true)
  if [[ $code == 401 ]]; then pass "A15 /console/ without credentials returns 401"; else fail "A15 /console/ without credentials returned $code"; fi
fi
code=$(curl -s -o /dev/null -w '%{http_code}' -m 5 -K "$TMP/curlrc" "${ws[@]}" -H 'Origin: http://evil.example' "$url/console/ws" || true)
if [[ $code != 101 ]]; then pass "A15 a foreign Origin cannot open the terminal WebSocket ($code)"; else fail "A15 a foreign Origin opened the terminal WebSocket"; fi
code=$(curl -s -o /dev/null -w '%{http_code}' -m 5 -K "$TMP/curlrc" "${ws[@]}" -H "Origin: $url" "$url/console/ws" || true)
if [[ $code == 101 ]]; then pass "A15 the local Origin opens the terminal WebSocket"; else fail "A15 the local Origin got $code on the terminal WebSocket"; fi
if podman exec open-design-terminal sh -c 'test -z "${OD_API_TOKEN:-}"' >/dev/null 2>&1; then pass "A15 the terminal has no API token"; else fail "A15 the terminal has the API token"; fi

# A16 Omnigent: the core's host is installed and the daemon reports it, before and after a login
status=$(curl -s -m 15 -K "$TMP/curlrc" -H 'Sec-Fetch-Site: same-origin' "$url/api/integrations/omnigent/status" || true)
if [[ $status == *'"installed":true'* ]]; then
  pass "A16 the daemon reports the Omnigent host as installed"
else
  fail "A16 /api/integrations/omnigent/status does not report an installed host"
fi
if podman exec open-design omnigent --version >/dev/null 2>&1; then pass "A16 omnigent runs in the container"; else fail "A16 omnigent does not run in the container"; fi

# After upgrade all three services must use the new local image. Verify the
# baked Agent Connect files and runtime even when the bridge is switched off.
image_id=$(podman image inspect --format '{{.Id}}' "$OD_IMAGE" 2>/dev/null || true)
for c in open-design open-design-mcp open-design-terminal; do
  running_id=$(podman inspect --format '{{.Image}}' "$c" 2>/dev/null || true)
  if [[ -n $image_id && ${running_id#sha256:} == "${image_id#sha256:}" ]]; then
    pass "A17 $c uses the image for $OD_VERSION"
  else
    fail "A17 $c image does not match $OD_VERSION"
  fi
done
source_hash=$(sha256sum "$REPO/paseo/runtime/SOURCE.json")
if podman exec -i open-design node --input-type=module - "${source_hash%% *}" <"$REPO/tests/check-agent-connect.mjs"; then
  pass "A17 Agent Connect launcher, package and baked runtime match the release"
else
  fail "A17 Agent Connect source, dependencies or managed runtime differ from the release"
fi

# A17 Paseo: off answers "Paseo is off"; on is behind the sign-in, refuses a foreign Origin on a
# change, and keeps the bridge's own /healthz private
if [[ $paseo == on ]]; then
  if [[ $auth == basic ]]; then
    code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 "$url/paseo/setup/" || true)
    if [[ $code == 401 ]]; then pass "A17 /paseo/setup/ without credentials returns 401"; else fail "A17 /paseo/setup/ without credentials returned $code"; fi
  fi
  plugin_page A17 /paseo/setup/
  plugin_page A17 /paseo/setup
  for asset in setup.js setup.css; do
    if curl -fs -m 15 -o "$TMP/asset" -K "$TMP/curlrc" "$url/paseo/assets/$asset" &&
       cmp -s "$TMP/asset" "$REPO/paseo/runtime/ui/$asset"; then
      pass "A17 Agent Connect $asset matches the release"
    else
      fail "A17 Agent Connect $asset missing or stale"
    fi
  done
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 -K "$TMP/curlrc" -X POST -H 'Origin: https://evil.example' -H 'Content-Type: application/json' --data '{}' "$url/api/paseo-bridge" || true)
  if [[ $code == 403 ]]; then pass "A17 a foreign Origin cannot change Paseo"; else fail "A17 a foreign Origin got $code from /api/paseo-bridge"; fi
  if curl -s -m 15 -K "$TMP/curlrc" "$url/healthz" | grep -q opendesign-paseo; then
    fail "A17 the bridge's /healthz is reachable through nginx"
  else
    pass "A17 the bridge's /healthz is not routed"
  fi
  if podman exec open-design sh -c 'for p in /proc/[0-9]*; do tr "\0" "\n" <"$p/environ" 2>/dev/null | grep -q "^OPENDESIGN_PASEO_PORT=" && ! tr "\0" "\n" <"$p/environ" | grep -q "^OD_API_TOKEN=" && exit 0; done; exit 1' >/dev/null 2>&1; then
    pass "A17 the Paseo bridge runs without the API token"
  else
    fail "A17 no Paseo bridge without the API token was found"
  fi
else
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 -K "$TMP/curlrc" "$url/paseo/setup/" || true)
  if [[ $code == 503 ]]; then pass "A17 Paseo is off and /paseo/setup/ says so"; else fail "A17 Paseo is off but /paseo/setup/ returned $code"; fi
  code=$(curl -s -o "$TMP/page" -w '%{http_code}' -m 15 -K "$TMP/curlrc" -H 'Accept: text/html' "$url/paseo/setup" || true)
  if [[ $code == 503 ]] && grep -qF "$plugin_head" "$TMP/page" && grep -qF 'href="/"' "$TMP/page"; then
    pass "A17 disabled Paseo offers navigation and a return link"
  else
    fail "A17 expected a 503 page with disabled Paseo and a return link"
  fi
fi

printf '%s passed, %s failed, %s warnings\n' "$npass" "$nfail" "$nwarn"
((nfail == 0))
