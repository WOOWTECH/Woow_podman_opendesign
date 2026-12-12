#!/usr/bin/env bash
# tests/lint-repo.sh: static repository checks for CI (.github/workflows/repo-checks.yml) and local
# use. Creates nothing and needs no podman.
#
#   1. no plaintext credentials or well-known default passwords in tracked files
#   2. the compose deployment is gone (decision D1: Docker users use the compose-final tag)
#   3. both READMEs lead with the Quadlet install and point Docker users to compose-final
#   4. repo-specific checks (lint_local, at the end of this file): VERSION parity, the nginx
#      credential boundary, the loopback bind and the pids limits
#
# Matches are reported as file:line only; the matched text is never printed.
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
cd "$REPO"
fails=0
fail() { printf 'FAIL %s\n' "$*"; fails=$((fails + 1)); }
ok() { printf 'ok   %s\n' "$*"; }
# where <hits>: print file:line only, never the matched text
where() { cut -d: -f1,2 | sed 's/^/     /'; }

# The vendored library, the pinned MCP runtime (checked against its sha256 list at build time) and
# this script itself carry the patterns by nature.
mapfile -t files < <(git ls-files --cached --others --exclude-standard \
  | grep -vE '^(scripts/lib/quadlet-lib\.sh|tests/lint-repo\.sh|mcp-runtime/ha/.*|paseo/runtime/.*)$' || true)
text=()
for f in "${files[@]}"; do [[ -f $f ]] && grep -Iq . "$f" 2>/dev/null && text+=("$f"); done

# ---- 1. credentials ------------------------------------------------------------------------------
# KEY=value lines whose key names a credential and whose value is a literal (not empty, not a
# $VAR / @@TOKEN@@ / <placeholder> / *_FILE path).
cred_re='(^|[^A-Za-z0-9_])[A-Z0-9_]*(PASSWORD|PASSWD|SECRET|TOKEN|_KEY)=[^[:space:]$@<"'\''`{}(%]'
# Obvious placeholders (dummy/example/placeholder/changeme/redacted values) are not credentials.
hits=$(grep -nHE "$cred_re" "${text[@]}" 2>/dev/null \
  | grep -vE '(_FILE|_PATH)=' \
  | grep -viE '=[A-Za-z0-9_-]*(dummy|example|placeholder|changeme|redacted|your[_-]?)[A-Za-z0-9_-]*([[:space:]]|$)' || true)
if [[ -n $hits ]]; then fail "literal credential assignments at:"; where <<<"$hits"; else ok "no literal credential assignments"; fi
# Well-known defaults and token formats.
known='admin_passwd[[:space:]]*=[[:space:]]*admin([[:space:]]|$)|DEFAULT_PASSWORD[=:][[:space:]]*public|DASHBOARD_PASSWORD[=:][[:space:]]*(public|admin)([[:space:]]|$)'
known+='|ghp_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|sk-[A-Za-z0-9_-]{32,}|xox[abprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}'
known+='|-----BEGIN [A-Z ]*PRIVATE KEY-----|eyJhbGciOi[A-Za-z0-9_-]{20,}\.'
hits=$(grep -nHE "$known" "${text[@]}" 2>/dev/null || true)
if [[ -n $hits ]]; then fail "default passwords or token-shaped strings at:"; where <<<"$hits"; else ok "no default passwords or token-shaped strings"; fi

# ---- 2. D1: compose files are gone ---------------------------------------------------------------
left=$(printf '%s\n' "${files[@]}" | grep -E '(^|/)(docker|podman)-compose[^/]*\.ya?ml$|^compose/|^\.env\.example$' || true)
if [[ -n $left ]]; then fail "compose deployment files remain (D1):"; while IFS= read -r l; do printf "     %s\n" "$l"; done <<<"$left"; else ok "no compose files (D1)"; fi

# ---- 3. READMEs --------------------------------------------------------------------------------
for r in README.md README_zh-TW.md; do
  if [[ ! -f $r ]]; then fail "$r is missing"; continue; fi
  grep -q 'scripts/install.sh' "$r" || fail "$r does not document scripts/install.sh"
  grep -q 'compose-final' "$r" || fail "$r does not point Docker users to the compose-final tag"
  if grep -qi 'portainer' "$r"; then fail "$r still mentions Portainer"; fi
done
ok "README checks done"

# ---- 4. repo-specific ----------------------------------------------------------------------------
lint_local() {
  # The local image tag must equal VERSION, so an upgrade builds a new tag and the previous image
  # stays available for a rollback.
  local version unit_img
  version=$(cat VERSION)
  unit_img=$(sed -n 's/^Image=//p' quadlet/open-design.container)
  [[ $unit_img == "localhost/woow-open-design:$version" ]] \
    || fail "quadlet/open-design.container pins $unit_img, but VERSION says $version"
  for f in quadlet/open-design-mcp.container quadlet/open-design-terminal.container; do
    grep -qxF "Image=localhost/woow-open-design:$version" "$f" || fail "$f does not use the image of VERSION $version"
    grep -qE '^PublishPort=' "$f" && fail "$f publishes a port; only the daemon publishes nginx's port"
  done
  # The MCP server keeps its own uid 10001 in podman's default mapping. keep-id would run it as this
  # account on the host and make podman keep one more chowned copy of the image; :U gives it its volumes.
  f=quadlet/open-design-mcp.container
  grep -qxF 'User=10001:10001' "$f" || fail "$f does not run as 10001:10001"
  grep -qE '^UserNS=' "$f" && fail "$f sets UserNS=; the MCP server uses the default mapping"
  for v in open-design-mcp-data.volume:/data/mcp:U open-design-mcp-run.volume:/run/od-mcp:U; do
    grep -qxF "Volume=$v" "$f" || fail "$f does not mount $v"
  done
  # The core is pinned by digest, and the image's own version label agrees with VERSION.
  grep -qE '^ARG BUILD_FROM=ghcr\.io/woowtech/open-design-core:[^@]+@sha256:[0-9a-f]{64}$' Dockerfile.full \
    || fail "Dockerfile.full does not pin open-design-core by digest"
  for fragment in \
    '.agent-connect-build build-base' \
    'python3' \
    'node scripts/prepare-managed-runtime.mjs /opt/opendesign-paseo/managed-runtime' \
    'apk del .agent-connect-build'
  do
    grep -Fq "$fragment" Dockerfile.full || fail "missing Agent Connect build contract: $fragment"
  done
  ! grep -Fq 'markRuntimeReady(loc)' Dockerfile.full \
    || fail 'Dockerfile.full must use the candidate preparer, not inline ready receipts'
  grep -Fq "npm_config_build_from_source: 'true'" paseo/runtime/scripts/prepare-managed-runtime.mjs \
    || fail 'candidate preparer must force node-pty source build on musl'
  grep -Fq "['ci', '--prefix', root, '--omit=dev', '--ignore-scripts'" paseo/runtime/scripts/prepare-managed-runtime.mjs \
    || fail 'candidate preparer must suppress dependency lifecycle scripts'
  grep -Fq "['rebuild', '--prefix', root, 'node-pty', '--ignore-scripts=false'" paseo/runtime/scripts/prepare-managed-runtime.mjs \
    || fail 'candidate preparer must allow lifecycle scripts only for explicit node-pty rebuild'
  grep -Fq "pty.spawn('/bin/sh'" paseo/runtime/scripts/prepare-managed-runtime.mjs \
    || fail 'candidate preparer must run a real PTY before marking ready'
  node -e 'const p=require("./paseo/runtime/package.json"),m=require("./paseo/runtime/launcher/open-design.json");if(m.title!=="Agent Connect"||m.version!==p.version)process.exit(1)' \
    || fail 'Agent Connect launcher title/version must align with the package candidate'
  grep -qxF "ARG BUILD_VERSION=$version" Dockerfile.full || fail "Dockerfile.full BUILD_VERSION differs from VERSION $version"
  # The registry image is pinned by digest.
  unit_img=$(sed -n 's/^Image=//p' quadlet/open-design-nginx.container)
  [[ $unit_img == *@sha256:* ]] || fail "image not pinned by digest: $unit_img"
  # The credential boundary: nginx checks credentials, the exemptions are /api/health and GET of a
  # project's files by UUID, and the export bridge is still injected.
  grep -qF 'include /etc/nginx/woow-auth.conf;' config/nginx.conf || fail "config/nginx.conf lost the credential include"
  grep -qF 'auth_basic_user_file /etc/nginx/htpasswd;' config/nginx-auth.basic.conf || fail "the basic auth variant no longer asks for a password"
  # shellcheck disable=SC2016 # literal nginx variable
  grep -qF 'auth_basic $od_auth_realm;' config/nginx-auth.basic.conf || fail "the basic auth variant no longer uses the mapped realm"
  grep -qF '"~^(GET|HEAD):/api/projects/[0-9a-f-]{36}/(raw|preview)/" off;' config/nginx.conf || fail "config/nginx.conf widened or lost the read-only file exemption"
  # shellcheck disable=SC2016 # literal nginx variables
  [[ $(grep -c ' off;$' <(sed -n '/map "$request_method:$uri"/,/^    }$/p' config/nginx.conf)) == 1 ]] || fail "config/nginx.conf has another realm exemption"
  # shellcheck disable=SC2016 # literal nginx variable
  grep -qF 'proxy_set_header Origin     $http_origin;' config/nginx.conf || fail "config/nginx.conf rewrites the Origin ttyd checks"
  grep -qF 'sub_filter' config/nginx.conf || fail "config/nginx.conf lost the export-bridge injection"
  # shellcheck disable=SC2016 # literal shell text
  grep -qxF 'export OD_CODEX_SANDBOX="${OD_CODEX_SANDBOX:-danger-full-access}"' rootfs/usr/local/bin/podman-opendesign \
    || fail "the launcher no longer defaults OD_CODEX_SANDBOX, and Codex cannot write files"
  # Paseo: a pinned, unedited copy, off by default, and its routes stay behind the sign-in.
  (cd paseo && sha256sum --quiet -c SOURCE.sha256) || fail "paseo/ differs from paseo/SOURCE.sha256"
  [[ $(cd paseo && find legal runtime paseo-launch.py -type f | wc -l) == $(wc -l <paseo/SOURCE.sha256) ]] || fail "paseo/ has files SOURCE.sha256 does not list"
  grep -qxF 'WOOW_OD_PASEO=off' config/open-design.env.example || fail "the shipped default is no longer WOOW_OD_PASEO=off"
  grep -qF 'include /etc/nginx/woow-paseo.conf;' config/nginx.conf || fail "config/nginx.conf lost the Paseo include"
  grep -qF 'auth_basic' config/nginx-paseo.on.conf && fail "config/nginx-paseo.on.conf changes the sign-in"
  [[ $(grep -c 'return 403;' config/nginx-paseo.on.conf) == $(grep -c 'proxy_pass http://127.0.0.1:7460;' config/nginx-paseo.on.conf) ]] || fail "a Paseo location has no Origin check"
  grep -q 'healthz' config/nginx-paseo.on.conf && fail "config/nginx-paseo.on.conf routes the bridge's /healthz"
  grep -qF 'WOOW_OD_PASEO=on requires WOOW_OD_AUTH=basic' scripts/od-helpers.sh || fail "install.sh no longer requires the sign-in for Paseo"
  # The Cockpit settings page (config/settings.json) turns Paseo on or off by re-running install.sh, and the
  # launcher reads WOOW_OD_PASEO only at start: a changed Paseo include must restart the daemon as well.
  # shellcheck disable=SC2016 # literal shell text
  grep -qxF 'grep -qxF config/nginx-paseo.conf <<<"$changed" && restart_daemon=1' scripts/install.sh \
    || fail "install.sh no longer restarts the daemon when Paseo is turned on or off"
  grep -qF '/package-dir"' scripts/install.sh || fail "install.sh no longer records the checkout for the Cockpit settings page"
  grep -qxF 'WOOW_OD_AUTH=basic' config/open-design.env.example || fail "the shipped default is no longer WOOW_OD_AUTH=basic"
  # The daemon keeps its loopback bind and the limits podman-compose dropped.
  grep -qxF 'Environment=OD_BIND_HOST=127.0.0.1' quadlet/open-design.container || fail "the daemon no longer binds loopback only"
  grep -qxF 'PidsLimit=512' quadlet/open-design.container || fail "the daemon has no PidsLimit"
  grep -qxF 'PidsLimit=128' quadlet/open-design-nginx.container || fail "nginx has no PidsLimit"
  # The dropped compose-era env names must not come back.
  if grep -rqE 'OPEN_DESIGN_(IMAGE|DISABLE_API_AUTH|MEM_LIMIT|ALLOWED_ORIGINS)' config quadlet scripts 2>/dev/null; then
    fail "a compose-era OPEN_DESIGN_* variable is back (use OD_ALLOWED_ORIGINS and the WOOW_OD_* knobs)"
  fi
  ok "OpenDesign checks done"
}
lint_local

((fails == 0)) && echo "lint-repo: all checks passed" || echo "lint-repo: $fails check(s) failed"
((fails == 0))
