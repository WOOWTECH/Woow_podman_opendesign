#!/usr/bin/env bash
set -Eeuo pipefail

# Test credentials and page injection against nginx with stub upstreams.
REPO=$(cd "$(dirname "$0")/.." && pwd)
IMAGE=$(sed -n 's/^Image=//p' "$REPO/quadlet/open-design-nginx.container")
NAME=od-nginx-auth-test
PORT=${WOOW_OD_TEST_PORT:-17456}
WORK=$(mktemp -d)
trap 'podman rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

# Stage the actual files install.sh ships, with a made-up HTTPS origin.
PASEO_ORIGIN=https://od.example.com
(
  # shellcheck source=scripts/lib/quadlet-lib.sh
  . "$REPO/scripts/lib/quadlet-lib.sh"
  # shellcheck source=scripts/od-helpers.sh
  . "$REPO/scripts/od-helpers.sh"
  QL_ENV[OPENDESIGN_PASEO_ORIGIN]=$PASEO_ORIGIN
  QL_ENV[OD_ALLOWED_ORIGINS]=$PASEO_ORIGIN
  od_stage_nginx "$WORK" basic on
)
echo "t:$(openssl passwd -apr1 pw)" >"$WORK/htpasswd"
# Every upstream becomes a stub that echoes the request line, so a body shows the daemon was reached;
# the Paseo bridge's stub says PASEO.
python3 - "$WORK/nginx.conf" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
s = re.sub(r'proxy_pass http://(127\.0\.0\.1:(8081|7681)|unix:/run/od-mcp/admin\.sock:/);', 'proxy_pass http://127.0.0.1:7457;', s)
i = s.rstrip().rfind('}')
# Even an API, preview or WS path can return HTML. The path must decide whether to inject.
stub = ''.join(f"""server {{
    listen {port};
    location / {{
        default_type text/html;
        add_header Content-Security-Policy "default-src 'self'";
        if ($http_accept_encoding) {{ return 415; }}
        return 200 "<head><title>Page</title></head>{name} $request_method $request_uri\\n$http_host|$http_origin|$http_sec_fetch_site\\n";
    }}
}}\n""" for port, name in [(7457, 'UP'), (7460, 'PASEO')])
open(sys.argv[1], 'w').write(s[:i] + stub + '}\n')
PY
podman run -d --name "$NAME" -p "127.0.0.1:$PORT:7456" \
  -v "$WORK/nginx.conf:/etc/nginx/nginx.conf:ro,Z" \
  -v "$WORK/nginx-auth.conf:/etc/nginx/woow-auth.conf:ro,Z" \
  -v "$WORK/nginx-paseo.conf:/etc/nginx/woow-paseo.conf:ro,Z" \
  -v "$WORK/htpasswd:/etc/nginx/htpasswd:ro,Z" \
  -v "$WORK/od-export-bridge.js:/etc/nginx/od-export-bridge.js:ro,Z" \
  -v "$WORK/od-plugins.js:/etc/nginx/od-plugins.js:ro,Z" \
  -v "$WORK/od-plugins.css:/etc/nginx/od-plugins.css:ro,Z" \
  "$IMAGE" >/dev/null

B=http://127.0.0.1:$PORT
for _ in {1..30}; do curl -fs -o /dev/null "$B/api/health" && break; sleep 1; done

U=11111111-2222-3333-4444-555555555555
C=aaaaaaaa-2222-3333-4444-555555555555
failed=0
# check <description> <expected "status challenge"> <expected body substring or -> <curl args...>
check() {
  local what=$1 want=$2 body=$3 got
  shift 3
  curl -s -o "$WORK/b" -D "$WORK/h" "$@" || true
  got="$(awk 'NR==1{print $2}' "$WORK/h") $(grep -ci '^www-authenticate' "$WORK/h" || true)"
  if [[ $got != "$want" ]] || { [[ $body != - ]] && ! grep -qF -- "$body" "$WORK/b"; }; then
    echo "FAIL $what: got '$got', wanted '$want' body '$body'; body was: $(head -c 100 "$WORK/b")"
    failed=$((failed + 1))
  else
    echo "ok   $what"
  fi
}

# Open: reading a project's files.
check "raw GET"               "200 0" "UP GET /api/projects/$U/raw/a.png" "$B/api/projects/$U/raw/a.png"
check "preview GET"           "200 0" - "$B/api/projects/$U/preview/sc/a.png"
check "raw asset as image"    "200 0" - -H 'Sec-Fetch-Dest: image' "$B/api/projects/$U/raw/a.png"
check "health"                "200 0" - "$B/api/health"
# A thumbnail's relative asset goes to the file; the app's own /files/ route does not.
check "thumbnail asset"       "200 0" "UP GET /api/projects/$U/raw/logo.svg" -H 'Sec-Fetch-Dest: image' "$B/projects/$U/conversations/logo.svg"
check "thumbnail asset, dir"  "200 0" "/raw/assets/a.png" "$B/projects/$U/conversations/assets/a.png"
check "app route keeps path"  "200 0" "/conversations/$C/files/x.png" -u t:pw "$B/projects/$U/conversations/$C/files/x.png"

# Asks for the password.
check "app route"             "401 1" - "$B/projects/$U/conversations/$C/files/x.png"
check "root document"         "401 1" - -H 'Sec-Fetch-Dest: document' "$B/"
check "project list"          "401 1" - "$B/api/projects"
check "project metadata"      "401 1" - "$B/api/projects/$U"
check "models-config"         "401 1" - "$B/api/models-config"
check "raw PUT"               "401 1" - -X PUT "$B/api/projects/$U/raw/a.png"
check "raw POST"              "401 1" - -X POST "$B/api/projects/$U/raw/a.png"
check "preview renew"         "401 1" - -X POST "$B/api/projects/$U/preview/sc/renew"
check "raw, id is not a UUID" "401 1" - "$B/api/projects/abc/raw/a.png"
check "traversal"             "401 1" - --path-as-is "$B/api/projects/$U/raw/../../../models-config"
check "encoded traversal"     "401 1" - --path-as-is "$B/api/projects/$U/raw/%2e%2e/%2e%2e/%2e%2e/models-config"
check "encoded slash"         "401 1" - --path-as-is "$B/api/projects/$U/raw/..%2f..%2f..%2fmodels-config"
check "wrong password"        "401 1" - -u t:bad "$B/api/projects"

# Refused without a dialog: never reaches the daemon.
check "stray asset"           "401 0" - -H 'Sec-Fetch-Dest: image' "$B/logo.svg"
check "forged dest"           "401 0" - -H 'Sec-Fetch-Dest: image' "$B/api/models-config"

# Native chunks, export bridge and Paseo setup are fetched outside the
# directory in which a direct visit first established Basic authentication.
for resource in script:/od-export-bridge.js script:/paseo/assets/setup.js style:/paseo/assets/setup.css \
  script:/_next/static/chunks/0e~h_42373zif.js script:/_next/static/chunks/turbopack-0z6m13ah2c3ru.js \
  style:/_next/static/chunks/120kis1ga9jxt.css; do
  dest=${resource%%:*}
  path=${resource#*:}
  check "$path cold same-origin" "401 1" - -H "Sec-Fetch-Dest: $dest" -H 'Sec-Fetch-Site: same-origin' "$B$path"
  check "$path cross-site" "401 0" - -H "Sec-Fetch-Dest: $dest" -H 'Sec-Fetch-Site: cross-site' "$B$path"
  check "$path missing site" "401 0" - -H "Sec-Fetch-Dest: $dest" "$B$path"
  check "$path signed in" "200 0" - -u t:pw "$B$path"
done
for path in /_next/static/chunks/user.js /_next/static/chunks/folder/0e~h_42373zif.js \
  /_next/static/chunks/120kis1ga9jxt.css /_next/static/chunks/0e~h_42373zif.js.map /paseo/assets/other.js \
  /od-export-bridge.js/extra /api/models-config /frames/user.js; do
  check "$path quiet" "401 0" - -H 'Sec-Fetch-Dest: script' -H 'Sec-Fetch-Site: same-origin' "$B$path"
done
for path in /_next/static/chunks/120kis1ga9jxt.css /static/old.js /agent-icons/a.png /api/plugins/name/asset/a.png; do
  check "$path unauthorized" "401 1" - "$B$path"
  if grep -qiE '^Cache-Control:.*(public|max-age=[1-9]|immutable)' "$WORK/h"; then
    echo "FAIL $path 401 must not have long-lived caching"
    failed=$((failed + 1))
  fi
done
check "opaque chunk" "401 0" - -H 'Sec-Fetch-Dest: script' -H 'Sec-Fetch-Site: same-origin' \
  -H 'Origin: null' "$B/_next/static/chunks/0e~h_42373zif.js"
check "chunk cache signed in" "200 0" - -u t:pw "$B/_next/static/chunks/120kis1ga9jxt.css"
grep -qi '^Cache-Control:.*immutable' "$WORK/h" || { echo "FAIL lost immutable chunk cache"; failed=$((failed + 1)); }

# Signed in.
check "right password"        "200 0" "UP GET /api/projects" -u t:pw "$B/api/projects"
check "stray asset, signed in" "200 0" - -u t:pw -H 'Sec-Fetch-Dest: image' "$B/logo.svg"

# Paseo: behind the sign-in, a change needs the Paseo origin, and the bridge's health stays private.
check "paseo setup, no cred"     "401 1" - "$B/paseo/setup/"
check "paseo setup"              "200 0" "PASEO GET /paseo/setup/" -u t:pw "$B/paseo/setup/"
check "paseo setup, no slash"    "200 0" "PASEO GET /paseo/setup" -u t:pw "$B/paseo/setup"
check "paseo asset"              "200 0" "PASEO GET /paseo/assets/a.js" -u t:pw "$B/paseo/assets/a.js"
check "paseo asset, no cred"     "401 1" - "$B/paseo/assets/a.js"
check "paseo POST, its origin"   "200 0" "PASEO POST /api/paseo-bridge" -u t:pw -X POST -H "Origin: $PASEO_ORIGIN" "$B/api/paseo-bridge"
check "paseo POST, other origin" "403 0" - -u t:pw -X POST -H 'Origin: https://evil.example' "$B/api/paseo-bridge"
check "paseo POST, look-alike"   "403 0" - -u t:pw -X POST -H 'Origin: https://odxexample.com' "$B/api/paseo-bridge"
check "paseo POST, suffix"       "403 0" - -u t:pw -X POST -H "Origin: $PASEO_ORIGIN.evil" "$B/api/paseo-bridge"
check "paseo POST, no origin"    "403 0" - -u t:pw -X POST "$B/api/paseo-bridge"
check "paseo GET, other origin"  "403 0" - -u t:pw -H 'Origin: https://evil.example' "$B/api/paseo-bridge"
check "paseo GET, no origin"     "200 0" "PASEO GET /api/paseo-bridge" -u t:pw "$B/api/paseo-bridge"
check "paseo POST, no cred"      "401 1" - -X POST -H "Origin: $PASEO_ORIGIN" "$B/api/paseo-bridge"
check "bridge health not routed" "200 0" "UP GET /healthz" -u t:pw "$B/healthz"
check "other paseo path"         "200 0" "UP GET /paseo/other" -u t:pw "$B/paseo/other"

page() {
  local path=$1 kind=$2 flag=${3:-} bridge='' plugins=''
  if [[ $kind == od ]]; then bridge='<script src="/od-export-bridge.js"></script>'; fi
  if [[ $kind != untouched ]]; then
    plugins='<link rel="stylesheet" href="/_woow/od-plugins.css"><script defer src="/_woow/od-plugins.js"'"$flag"'></script>'
  fi
  check "$path ($kind)" "200 0" "<head>${bridge}<title>Page</title>${plugins}</head>" -u t:pw "${@:4}" "$B$path"
  if ! grep -qi "^Content-Security-Policy: default-src 'self'[[:space:]]*$" "$WORK/h"; then
    echo "FAIL $path lost its CSP"
    failed=$((failed + 1))
  fi
}
for path in / /index.html /settings /settings/omnigent '/settings/omnigent/?from=od' /projects \
  "/projects/$U" "/projects/$U/conversations/$C/files/index.html" /plugins /marketplace/example \
  /integrations /automations /design-systems/create /community /workspace-settings; do
  page "$path" od
done
for path in "/api/projects/$U/raw/index.html" "/api/projects/$U/preview/sc/page.html" \
  /api/plugin-previews/example/index.html /artifacts/index.html /frames/user.html \
  "/projects/$U/preview/index.html" /settings/omnigent/preview /other.html; do
  page "$path" untouched
done
for path in /console/ /mcp-admin/ /mcp-admin/overview /mcp-admin/tools /mcp-admin/backend \
  /mcp-admin/access /paseo/setup '/paseo/setup/?from=od'; do
  page "$path" plugin '' --compressed
done
for path in /console/token /console/ws /mcp-admin/api/state /mcp-admin/assets/ui.js \
  /mcp /api/paseo-bridge /paseo/assets/setup.js /paseo/setup/other; do
  page "$path" untouched
done
page /console/ untouched '' -H 'Connection: Upgrade' -H 'Upgrade: websocket'
page /settings/omnigent untouched '' -X POST
page "/api/projects/$U/raw/../../../../settings/omnigent" untouched '' --path-as-is
page /artifacts/%2e%2e/plugins untouched '' --path-as-is
check "Paseo setup refuses foreign Origin" "403 0" - -u t:pw -H 'Origin: https://evil.example' "$B/paseo/setup"

# The daemon validates the public Host and browser headers against OD_ALLOWED_ORIGINS.
omni=$B/api/integrations/omnigent
check "Omnigent needs sign-in" "401 1" - "$omni/status"
check "Omnigent status preserves Host and Fetch Metadata" "200 0" 'od.example.com||same-origin' \
  -u t:pw -H 'Host: od.example.com' -H 'Sec-Fetch-Site: same-origin' "$omni/status"
check "Omnigent actions preserve public port and Origin" "200 0" '127.0.0.1:27456|http://127.0.0.1:27456|same-origin' \
  -u t:pw -X POST -H 'Host: 127.0.0.1:27456' -H 'Origin: http://127.0.0.1:27456' -H 'Sec-Fetch-Site: same-origin' "$omni/actions"

for ext in js css; do
  asset=od-plugins.$ext
  mime=application/javascript
  [[ $ext == css ]] && mime=text/css
  check "$asset needs sign-in" "401 1" - "$B/_woow/$asset"
  # A fresh login on a subpath does not yet cover /_woow/. Only the two
  # same-origin subresources should get the normal Basic challenge.
  dest=script
  [[ $ext == css ]] && dest=style
  fetch=(-H "Sec-Fetch-Dest: $dest" -H 'Sec-Fetch-Site: same-origin')
  check "$asset cold same-origin" "401 1" - "${fetch[@]}" "$B/_woow/$asset"
  check "$asset incorrect password" "401 1" - "${fetch[@]}" -u t:bad "$B/_woow/$asset"
  for site in same-site cross-site none; do
    check "$asset $site" "401 0" - -H "Sec-Fetch-Dest: $dest" -H "Sec-Fetch-Site: $site" "$B/_woow/$asset"
  done
  check "$asset missing site" "401 0" - -H "Sec-Fetch-Dest: $dest" "$B/_woow/$asset"
  check "$asset opaque origin" "401 0" - "${fetch[@]}" -H 'Origin: null' "$B/_woow/$asset"
  check "$asset foreign origin" "401 0" - "${fetch[@]}" -H 'Origin: https://evil.example' "$B/_woow/$asset"
  check "$asset wrong destination" "401 0" - -H 'Sec-Fetch-Dest: image' -H 'Sec-Fetch-Site: same-origin' "$B/_woow/$asset"
  check "$asset POST" "401 0" - "${fetch[@]}" -X POST "$B/_woow/$asset"
  check "$asset subpath" "401 0" - "${fetch[@]}" "$B/_woow/$asset/extra"
  check "$asset ambiguous path" "401 0" - "${fetch[@]}" --path-as-is "$B/other/../_woow/$asset"
  check "$asset other resource" "401 0" - "${fetch[@]}" "$B/other/$asset"
  check "$asset signed in" "200 0" - -u t:pw "$B/_woow/$asset"
  if ! grep -qi "^Content-Type: ${mime}[[:space:]]*$" "$WORK/h" ||
     ! grep -qi '^Cache-Control: no-store' "$WORK/h" ||
     ! cmp -s "$WORK/b" "$REPO/config/$asset"; then
    echo "FAIL $asset must serve the packaged file with the right MIME type and no-store"
    failed=$((failed + 1))
  fi
done
page /_woow/od-plugins.js/extra untouched

# Paseo off: nginx accepts the include and answers without reaching anything.
cp "$REPO/config/nginx-paseo.off.conf" "$WORK/nginx-paseo.conf"
podman exec "$NAME" nginx -s reload >/dev/null 2>&1
sleep 1
check "paseo off"                "503 0" "Paseo is off" -u t:pw "$B/paseo/setup/"
check "paseo off, no slash"      "503 0" "Paseo is off" -u t:pw "$B/paseo/setup"
grep -qi '^Content-Type: text/plain' "$WORK/h" || { echo "FAIL expected plain text"; failed=$((failed + 1)); }
for path in /paseo/setup /paseo/setup/; do
  check "paseo off HTML $path" "503 0" "Paseo is off" -u t:pw -H 'Accept: text/html,application/xhtml+xml' "$B$path?token=sentinel"
  if ! grep -qi '^Content-Type: text/html' "$WORK/h" ||
     ! grep -qi "^Content-Security-Policy: default-src 'none'" "$WORK/h" ||
     ! grep -qF '<link rel="stylesheet" href="/_woow/od-plugins.css"><script defer src="/_woow/od-plugins.js" data-disabled="paseo"></script></head>' "$WORK/b" ||
     ! grep -qF 'href="/"' "$WORK/b" || grep -qF sentinel "$WORK/b"; then
    echo "FAIL disabled setup page must offer safe navigation"
    failed=$((failed + 1))
  fi
done
check "paseo off, bridge API"    "401 1" - "$B/api/paseo-bridge"
page / od ' data-disabled="paseo"'
page /settings/omnigent od ' data-disabled="paseo"'
page /console/ plugin ' data-disabled="paseo"'
page /mcp-admin/tools plugin ' data-disabled="paseo"'

((failed == 0)) || { echo "nginx-auth: $failed check(s) failed"; exit 1; }
echo "nginx-auth: all checks passed"
