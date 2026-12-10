#!/usr/bin/env bash
# tests/app-settings.sh: the app settings contract of this package (protocol v2; Woow_cockpit app-settings/README.md),
# run the way the Cockpit page runs it (python3 -I scripts/settings.py <verb>, as the app's owner) against a
# throw-away home directory. systemctl, systemd-run and podman are PATH shims: nothing here touches the real systemd,
# Podman, the installed app or the owner's home directory. Needs bash, python3 (3.8+) and sha256sum only.
#
#   - scripts/lib/woow_app_settings.py is the pinned engine 2.0.4 candidate byte for byte, scripts/settings.py the unchanged
#     stub (Woow_cockpit app-settings/VERSIONS);
#   - config/settings.json passes the engine's validation: get on a fresh home whose env file is the example, every
#     field reads back its default without a "problem", secrets only as {"set": false};
#   - apply checks values, stores them (env file stays 0600, other lines kept) and hands the run to exactly one
#     transient unit (systemd-run argv); a runtime field try-restarts only its declared, running units;
#   - secrets never reach stdout, argv, the status files or the log;
#   - maintenance actions need their confirmation and start the same transient unit;
#   - doc guide/changelog serve the package's documents;
#   - (OpenDesign) the patterns of allowed_origins and agent_connect_origin refuse what install.sh's
#     od_check_origins and od_check_paseo refuse, and install.sh explains its Agent Connect refusals in Chinese.
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
cd "$REPO"

# Woow_cockpit app-settings/VERSIONS, engine 2.0.4. Upgrading the engine = copy both files again and change both lines.
ENGINE_SHA256=496c0dfbe182d2e13b663d3f78d11ef37b161eb131ac05338e9551f75a1d16b5
STUB_SHA256=5c7bd0a37490c10aa7caccb4b031130f44470ad69c2fc964aa977aef7e020ee7
printf '%s  %s\n' "$ENGINE_SHA256" scripts/lib/woow_app_settings.py "$STUB_SHA256" scripts/settings.py |
  sha256sum -c --quiet -
grep -qx "ENGINE_VERSION = '2.0.4'" scripts/lib/woow_app_settings.py
echo 'app-settings: ok: engine 2.0.4 and scripts/settings.py match the pinned candidate engine and stub'

python3 -I - "$REPO" <<'PY'
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile

REPO = Path(sys.argv[1])
MANIFEST = json.loads((REPO / 'config/settings.json').read_text(encoding='utf-8'))
APP = MANIFEST['app']
QUADLET_APP = MANIFEST.get('quadlet_app', APP)
ENV_REL = MANIFEST['env_file']

# ---- this package ---------------------------------------------------------------------------------------------
ENV_EXAMPLE = REPO / 'config/open-design.env.example'
EXTRA_FILES = {}                          # files install.sh creates next to the env file
FIELDS = ['agent_connect', 'agent_connect_origin', 'allowed_origins']  # in manifest order
ACTIONS = []
ORIGINS = 'http://127.0.0.1:7456,http://localhost:7456,https://od.example.com'
# One change per apply mode the package uses: (set, confirm, env lines expected afterwards in <file>).
INSTALL_CHANGE = ({'agent_connect': True, 'agent_connect_origin': 'https://od.example.com'}, ['agent_connect'],
                  {ENV_REL: ['WOOW_OD_PASEO=on', 'OPENDESIGN_PASEO_ORIGIN=https://od.example.com']})
RUNTIME_CHANGE = ({'allowed_origins': ORIGINS}, [], {ENV_REL: [f'OD_ALLOWED_ORIGINS={ORIGINS}']})
SECRET_FIELD = None                       # a password field stored in an env file, e.g. 'minimax_api_key'
RESERVED_ENV = None                       # a name the env_list must refuse (None: no env_list)
# Requests the engine refuses (beyond the generic ones), with the code: what install.sh would refuse is refused
# before anything is stored, and turning Agent Connect on or off needs its confirmation.
REFUSALS = [
    ({'set': {'allowed_origins': 'http://localhost:7456,https://od.example.com'}}, 'pattern'),  # no 127.0.0.1 origin
    ({'set': {'allowed_origins': 'http://127.0.0.1:7456/'}}, 'pattern'),                      # a path
    ({'set': {'allowed_origins': 'http://127.0.0.1:7456;https://od.example.com'}}, 'pattern'),  # not a comma
    ({'set': {'allowed_origins': 'http://127.0.0.1:7456, https://od.example.com'}}, 'unsafe-chars'),
    ({'set': {'allowed_origins': ''}}, 'required'),
    ({'set': {'agent_connect_origin': 'http://od.example.com'}}, 'pattern'),                  # not https
    ({'set': {'agent_connect_origin': 'https://od.example.com/paseo'}}, 'pattern'),
    ({'set': {'agent_connect_origin': 'https://OD.example.com'}}, 'pattern'),                 # install.sh: lower case
    ({'set': {'agent_connect': 'on'}}, 'type'),
    ({'set': {'agent_connect': True}}, 'confirm-required'),
]
ACTION = None
# ----------------------------------------------------------------------------------------------------------------

SHIM = r'''#!/usr/bin/python3 -I
"""systemctl, systemd-run, podman and git (symlinked under each name): appends each call to $SHIM_LOG (argv only,
never stdin) and answers from $SHIM_STATE. systemd-run runs the unit's command at once when state systemd_run is
"exec", else it only records it."""
import json, os, subprocess, sys
tool, args = os.path.basename(sys.argv[0]), sys.argv[1:]
with open(os.environ['SHIM_STATE'], encoding='utf-8') as handle:
    state = json.load(handle)


def record(**extra):
    with open(os.environ['SHIM_LOG'], 'a', encoding='utf-8') as handle:
        handle.write(json.dumps({'tool': tool, 'argv': args, **extra}) + '\n')


def save():
    with open(os.environ['SHIM_STATE'], 'w', encoding='utf-8') as handle:
        json.dump(state, handle)


if tool == 'systemctl':
    words = [word for word in args if word != '--user']
    record()
    if words[0] == 'is-active':
        sys.exit(0 if words[-1] in state.get('active', []) else 3)
    if words[0] == 'show':
        if '--property=LoadState' in words and '--property=ActiveState' in words:
            if state.get('show_exit'):
                sys.exit(state['show_exit'])
            unit = words[1]
            active = unit in state.get('active', [])
            print('LoadState=' + ('loaded' if active else 'not-found'))
            print('ActiveState=' + ('active' if active else 'inactive'))
            sys.exit(0)
        prop = next(word.split('=', 1)[1] for word in words if word.startswith('--property='))
        if prop == 'LoadState':
            print('loaded' if words[-1] in state.get('loaded', []) else 'not-found')
        else:
            print('active' if words[-1] in state.get('running', []) else 'inactive')
    sys.exit(0)
if tool == 'systemd-run':
    record()
    if state.get('systemd_run') == 'exec':
        with open(os.environ['SHIM_RUN_OUT'], 'a', encoding='utf-8') as out:
            subprocess.run(args[args.index('--') + 1:], stdin=subprocess.DEVNULL, stdout=out, stderr=out)
    sys.exit(0)
if tool == 'podman':
    secrets = state.setdefault('secrets', {})
    if args[:2] == ['secret', 'create']:
        record(stdin_bytes=len(sys.stdin.read()))
        secrets[args[-2]] = dict(args[i + 1].split('=', 1) for i, word in enumerate(args) if word == '--label')
        save()
        sys.exit(0)
    record()
    if args[:2] == ['secret', 'inspect']:
        if args[-1] not in secrets:
            print('Error: no secret with name or id: no such secret', file=sys.stderr)
            sys.exit(125)
        print(json.dumps([{'Spec': {'Name': args[-1], 'Labels': secrets[args[-1]]}}]))
    sys.exit(0)
record()
sys.exit(1)
'''


def fail(message):
    sys.exit(f'app-settings: FAIL: {message}')


def check(condition, message):
    if not condition:
        fail(message)


work = Path(tempfile.mkdtemp(prefix='app-settings.'))
home, shims = work / 'home', work / 'bin'
state_file, shim_log, run_out = work / 'shim-state.json', work / 'shim.log', work / 'run.out'


def set_state(**state):
    state_file.write_text(json.dumps(state), encoding='utf-8')


def calls(tool):
    if not shim_log.exists():
        return []
    entries = [json.loads(line) for line in shim_log.read_text(encoding='utf-8').splitlines()]
    return [entry['argv'] for entry in entries if entry['tool'] == tool]


def settings(*argv, request=None):
    """(exit code, the JSON answer on the last stdout line, the whole stdout) of scripts/settings.py."""
    env = {'HOME': str(home), 'PATH': f'{shims}:/usr/bin:/bin', 'LANG': 'C.UTF-8', 'SHIM_STATE': str(state_file),
           'SHIM_LOG': str(shim_log), 'SHIM_RUN_OUT': str(run_out)}
    data = None if request is None else json.dumps(request).encode('utf-8')
    done = subprocess.run(['python3', '-I', str(REPO / 'scripts/settings.py'), *argv], input=data,
                          stdin=subprocess.DEVNULL if data is None else None, capture_output=True, env=env,
                          cwd=str(work), timeout=120)
    out = done.stdout.decode('utf-8')
    lines = out.splitlines()
    check(lines, f'{" ".join(argv)}: no output (stderr: {done.stderr.decode("utf-8", "replace")[-500:]})')
    return done.returncode, json.loads(lines[-1]), out


def env_lines(rel):
    path = home / rel
    check(stat.S_IMODE(path.stat().st_mode) == 0o600, f'~/{rel} is not mode 0600')
    return path.read_text(encoding='utf-8').splitlines()


def expect_lines(expected):
    for rel, wanted in expected.items():
        lines = env_lines(rel)
        for line in wanted:
            check(line in lines, f'~/{rel} lacks {line!r}')


def expect_background(answer, *, install, restart):
    check(answer.get('ok') is True and answer.get('started') is True, f'apply did not start: {answer}')
    check(answer['install'] is install and answer['restart'] == restart, f'unexpected plan: {answer}')
    runs = calls('systemd-run')
    check(runs, 'no systemd-run call')
    argv = runs[-1]
    expected = ['--user', '--quiet', '--collect', f'--unit={APP}-settings-apply.service',
                f'--property=RuntimeMaxSec={MANIFEST.get("apply_timeout", 1800)}',
                f'--description=Apply {APP} settings ({answer["id"]})', '--']
    check(argv[:len(expected)] == expected, f'systemd-run argv: {argv}')
    tail = argv[len(expected):]
    check(tail[1:] == ['-I', str(REPO / 'scripts/lib/woow_app_settings.py'), 'run'], f'background command: {tail}')


try:
    shims.mkdir(parents=True)
    (shims / 'shim').write_text(SHIM, encoding='utf-8')
    (shims / 'shim').chmod(0o755)
    for tool in ('systemctl', 'systemd-run', 'podman', 'git'):
        (shims / tool).symlink_to('shim')
    env_path = home / ENV_REL
    env_path.parent.mkdir(parents=True)
    shutil.copyfile(ENV_EXAMPLE, env_path)
    env_path.chmod(0o600)
    for rel, text in EXTRA_FILES.items():
        (home / rel).parent.mkdir(parents=True, exist_ok=True)
        (home / rel).write_text(text, encoding='utf-8')
        (home / rel).chmod(0o600)
    quadlet = home / '.local/state/woow-quadlet' / QUADLET_APP
    quadlet.mkdir(parents=True)
    (quadlet / 'manifest').write_text('installed by tests/app-settings.sh\n', encoding='utf-8')
    set_state(systemd_run='record')

    # get on a fresh home: the manifest passes the engine's checks and every field reads its default.
    code, answer, _ = settings('get')
    check(code == 0 and answer.get('ok') is True, f'get failed: {answer}')
    check(answer['schema'] == 2 and answer['engine'] == '2.0.4' and answer['app'] == APP, f'get header: {answer}')
    check(answer['installed'] is True, 'get: not installed although the quadlet-lib manifest exists')
    check([field['key'] for field in answer['fields']] == FIELDS, f'fields: {[f["key"] for f in answer["fields"]]}')
    check([action['id'] for action in answer['actions']] == ACTIONS, f'actions: {answer["actions"]}')
    check('problems' not in answer, f'the example env file reads with problems: {answer.get("problems")}')
    check(set(answer['docs']) == {'guide', 'changelog', 'homepage'}, f'docs: {answer["docs"]}')
    check(answer['docs']['homepage'].startswith('https://github.com/WOOWTECH/'), f'homepage: {answer["docs"]}')
    check(answer['package_version'], 'get: no package_version')
    for field in answer['fields']:
        value = answer['values'][field['key']]
        if field['type'] == 'password':
            check(value == {'set': False}, f'{field["key"]}: a fresh secret reads {value}')
        elif field['type'] == 'env_list':
            check(value == [], f'{field["key"]}: {value}')
        elif 'default' in field:
            check(value == field['default'], f'{field["key"]}: example {value!r} differs from default {field["default"]!r}')
    print(f'app-settings: ok: get ({len(FIELDS)} fields, {len(ACTIONS)} actions, version {answer["package_version"]})')

    # Refusals: exit 1, one JSON line, nothing stored, nothing started.
    before = env_path.read_bytes()
    for request, code_wanted in [({'set': {'no_such_field': 'x'}}, 'unknown-field'),
                                 ({'set': {}, 'extra': 1}, 'input')] + REFUSALS:
        code, answer, _ = settings('apply', request=request)
        check(code == 1 and answer.get('code') == code_wanted, f'{request}: {answer}')
    check(env_path.read_bytes() == before and not calls('systemd-run'), 'a refused apply changed something')
    print('app-settings: ok: refusals')

    if INSTALL_CHANGE:
        wanted, confirm, lines = INSTALL_CHANGE
        names = [name for field in MANIFEST['fields'] if field['key'] in wanted
                 for name in ([field['env']] if isinstance(field.get('env'), str) else field.get('env', []))]
        kept = [line for line in env_path.read_text(encoding='utf-8').splitlines()
                if not any(line.startswith(f'{name}=') for name in names)]
        code, answer, _ = settings('apply', request={'set': wanted, 'confirm': confirm})
        check(code == 0, f'install apply: {answer}')
        expect_background(answer, install=True, restart=[])
        expect_lines(lines)
        check(all(line in env_lines(ENV_REL) for line in kept), 'apply lost a line of the env file')
        status = json.loads((home / '.local/state' / APP / 'settings-apply.json').read_text(encoding='utf-8'))
        check(status['state'] == 'queued' and status['changes'] == list(wanted), f'status: {status}')
        print(f'app-settings: ok: install apply of {", ".join(wanted)}')

    if RUNTIME_CHANGE:
        wanted, confirm, lines = RUNTIME_CHANGE
        units = MANIFEST['units']
        set_state(systemd_run='exec', loaded=units, running=units)
        code, answer, _ = settings('apply', request={'set': wanted, 'confirm': confirm})
        check(code == 0, f'runtime apply: {answer}')
        restart = sorted({unit for field in MANIFEST['fields'] if field['key'] in wanted
                          for unit in field.get('restart', [])}, key=units.index)
        expect_background(answer, install=False, restart=restart)
        expect_lines(lines)
        check(['--user', 'try-restart', *restart] in calls('systemctl'), f'try-restart: {calls("systemctl")}')
        check(not any(argv[1:2] in (['start'], ['restart']) for argv in calls('systemctl')), 'systemctl start/restart')
        status = json.loads((home / '.local/state' / APP / 'settings-apply.json').read_text(encoding='utf-8'))
        check(status['state'] == 'succeeded', f'background run: {status} {run_out.read_text(encoding="utf-8")}')
        print(f'app-settings: ok: runtime apply of {", ".join(wanted)} (try-restart {" ".join(restart)})')
        set_state(systemd_run='record')

    if RESERVED_ENV:
        env_list = next(field['key'] for field in MANIFEST['fields'] if field['type'] == 'env_list')
        code, answer, _ = settings('apply', request={'set': {env_list: [{'name': RESERVED_ENV, 'value': 'x'}]}})
        check(code == 1 and answer['code'] == 'env-reserved', f'{RESERVED_ENV} in {env_list}: {answer}')
        print(f'app-settings: ok: {env_list} refuses {RESERVED_ENV}')

    if SECRET_FIELD:
        secret = 'sk-test-' + os.urandom(12).hex()
        field = next(field for field in MANIFEST['fields'] if field['key'] == SECRET_FIELD)
        code, answer, out = settings('apply', request={'set': {SECRET_FIELD: secret}, 'confirm': []})
        check(code == 0 and answer.get('ok') is True, f'secret apply: {answer}')
        check(f'{field["env"] if isinstance(field["env"], str) else field["env"][0]}={secret}' in env_lines(
            field.get('storage', {}).get('file', ENV_REL)), 'the secret is not in the env file')
        code, answer, get_out = settings('get')
        check(answer['values'][SECRET_FIELD] == {'set': True}, f'{SECRET_FIELD} after apply: {answer["values"]}')
        leaks = [out, get_out, shim_log.read_text(encoding='utf-8')]
        leaks += [path.read_text(encoding='utf-8', errors='replace')
                  for path in (home / '.local/state' / APP).iterdir() if path.is_file()]
        check(not any(secret in text for text in leaks), 'a secret leaked into stdout, argv or the state files')
        print(f'app-settings: ok: {SECRET_FIELD} is stored 0600 and never printed')

    if ACTION:
        code, answer, _ = settings('action', ACTION, request={})
        action = next(entry for entry in MANIFEST['actions'] if entry['id'] == ACTION)
        if 'confirm' in action:
            check(code == 1 and answer['code'] == 'confirm-required', f'action without confirm: {answer}')
            code, answer, _ = settings('action', ACTION, request={'confirm': True})
        check(code == 0 and answer.get('started') is True and answer['action'] == ACTION, f'action: {answer}')
        argv = calls('systemd-run')[-1]
        check(argv[3] == f'--unit={APP}-settings-apply.service' and argv[-1] == 'run', f'action argv: {argv}')
        print(f'app-settings: ok: action {ACTION}')

    for name in ('guide', 'changelog'):
        code, answer, _ = settings('doc', name)
        check(code == 0 and answer['ok'] and answer['markdown'].strip(), f'doc {name}: {answer.get("error")}')
    print('app-settings: ok: doc guide and changelog')
finally:
    shutil.rmtree(work, ignore_errors=True)
print('app-settings: ok: the settings contract')
PY

# ---- this package: the page refuses what install.sh refuses -------------------------------------------------------
# allowed_origins is applied by restarting open-design.service alone, so install.sh's od_check_origins does not see
# it: every value its pattern takes must pass od_check_origins (scripts/od-helpers.sh), and the values below must be
# refused by both. agent_connect_origin is checked by both too, and install.sh's refusal of an Agent Connect origin
# missing from the allowed origins says why in Traditional Chinese (the page shows the apply log).
check_dir=$(mktemp -d)
trap 'rm -rf "$check_dir"' EXIT
engine_takes() { # engine_takes <field key> <value>: the field's pattern in config/settings.json takes the value
  python3 -I - "$REPO/config/settings.json" "$1" "$2" <<'PY'
import json
import re
import sys
fields = json.load(open(sys.argv[1], encoding='utf-8'))['fields']
sys.exit(0 if re.fullmatch(next(f for f in fields if f['key'] == sys.argv[2])['pattern'], sys.argv[3]) else 1)
PY
}
installer_takes() { # installer_takes <KEY=VALUE...>: od_check_origins and od_check_paseo pass on the example + these
  local kv
  (umask 077 && cp "$REPO/config/open-design.env.example" "$check_dir/check.env")
  for kv in "$@"; do sed -i "s|^${kv%%=*}=.*|$kv|" "$check_dir/check.env"; done
  (
    # shellcheck source=scripts/lib/quadlet-lib.sh
    . "$REPO/scripts/lib/quadlet-lib.sh"
    # shellcheck source=scripts/common.sh
    . "$REPO/scripts/common.sh"
    # shellcheck source=scripts/od-helpers.sh
    . "$REPO/scripts/od-helpers.sh"
    ql_env_load "$check_dir/check.env"
    od_check_origins 7456 127.0.0.1
    od_check_paseo "$(ql_env_get WOOW_OD_PASEO off)" basic "$check_dir/paseo.conf"
  ) >"$check_dir/check.out" 2>&1
}
fail() { printf 'app-settings: FAIL: %s\n' "$*" >&2; exit 1; }

for value in 'http://127.0.0.1:7456,http://localhost:7456' 'http://localhost:7456,http://127.0.0.1:7456' \
  'http://127.0.0.1:7456,https://od.example.com' 'http://127.0.0.1:7456,http://[::1]:7456,http://192.168.2.191:7456' \
  'http://127.0.0.1:7456,https://od.example.com:8443,http://od-host.tailnet.ts.net:7456'; do
  engine_takes allowed_origins "$value" || fail "allowed_origins refuses $value"
  installer_takes "OD_ALLOWED_ORIGINS=$value" || fail "od_check_origins refuses $value, which the page takes"
done
for value in 'http://localhost:7456' 'http://127.0.0.1:7456/' 'http://127.0.0.1:7456,https://od.example.com/x' \
  'http://127.0.0.1:7456,ftp://od.example.com' 'http://127.0.0.1:7456,od.example.com'; do
  engine_takes allowed_origins "$value" && fail "allowed_origins takes $value"
  installer_takes "OD_ALLOWED_ORIGINS=$value" && fail "od_check_origins takes $value"
done
installer_takes OD_ALLOWED_ORIGINS=http://localhost:7456 && fail "od_check_origins takes a list without the local origin"
grep -qF '「允許的來源網址」必須包含 http://127.0.0.1:7456' "$check_dir/check.out" \
  || fail "install.sh does not say in Chinese that the local origin is missing"
echo 'app-settings: ok: allowed_origins refuses what od_check_origins refuses'

for value in 'https://od.example.com' 'https://od.example.com:8443' 'https://od-1.tail0123.ts.net'; do
  engine_takes agent_connect_origin "$value" || fail "agent_connect_origin refuses $value"
  installer_takes WOOW_OD_PASEO=on "OPENDESIGN_PASEO_ORIGIN=$value" "OD_ALLOWED_ORIGINS=http://127.0.0.1:7456,$value" \
    || fail "od_check_paseo refuses $value, which the page takes"
done
for value in 'http://od.example.com' 'https://od.example.com/' 'https://od.example.com/x' 'https://OD.example.com'; do
  engine_takes agent_connect_origin "$value" && fail "agent_connect_origin takes $value"
  installer_takes WOOW_OD_PASEO=on "OPENDESIGN_PASEO_ORIGIN=$value" "OD_ALLOWED_ORIGINS=http://127.0.0.1:7456,$value" \
    && fail "od_check_paseo takes $value"
done
installer_takes WOOW_OD_PASEO=on OPENDESIGN_PASEO_ORIGIN=https://od.example.com \
  && fail "od_check_paseo takes an Agent Connect origin that is not an allowed origin"
grep -qF 'Agent Connect 網址 https://od.example.com 也必須列在「允許的來源網址」' "$check_dir/check.out" \
  || fail "install.sh does not say in Chinese that the Agent Connect origin must be an allowed origin"
installer_takes WOOW_OD_PASEO=on && fail "od_check_paseo takes Agent Connect without an origin"
grep -qF '開啟 Agent Connect 需要「Agent Connect 網址」' "$check_dir/check.out" \
  || fail "install.sh does not say in Chinese that Agent Connect needs its origin"
echo 'app-settings: ok: agent_connect_origin and the Agent Connect checks of install.sh agree'
echo 'app-settings: all checks passed'
