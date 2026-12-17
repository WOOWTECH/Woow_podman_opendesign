"""Verify and import only the published Agent Connect v0.3.2 for Podman."""
import argparse
import base64
import hashlib
import io
import json
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PASEO = ROOT / 'paseo'
RUNTIME = PASEO / 'runtime'
UPSTREAM = 'WOOWTECH/opendesign-paseo-plugin'
REPOSITORY = 'https://github.com/' + UPSTREAM
BASE, TARGET = '0.3.1', '0.3.2'
OLD_TAG, NEW_TAG = '4.5.1', '4.6.0'
OLD_REVISION = '0.17.5-r2-186f173be43b'
COMMIT = 'b49e27deb69b7c953c5867a4de91dd7f49310a93'
ARCHIVE = 'woowtech-opendesign-cli-image-0.3.2.tgz'
ARCHIVE_SHA = 'a98326718b0be7515bd5042bd3d083a5cfa58e0d2c3ba91737740975ced260fa'
SUMS_SHA = '37043407c15f1203693a10b19a16d4b0758e4c75d7353ad40f1d1dd2ebb31503'
MANAGED_SHA = '17794edecfc33f00ed663678eb50b3322aedf665d99a9e6e3eef2a83a13a1fb5'
NESTED = 'vendor/pi-paseo/runtime/package-lock.json'
LOCK = 'package-lock.json'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def check_spawn(lock, expected):
    versions = {pkg['version'] for name, pkg in lock['packages'].items()
                if name.endswith('node_modules/cross-spawn')}
    require(versions == {expected}, 'expected cross-spawn ' + expected + ' throughout both locks')


def check_revision(version, revision):
    require(re.fullmatch(r'0\.17\.5-r2-[a-f0-9]{12}', revision) and
            (revision == OLD_REVISION) == (version == BASE), 'unexpected managed runtime revision')


def validate(files, version):
    pkg = json.loads(files['package.json'])
    launcher = json.loads(files['launcher/open-design.json'])
    lock = json.loads(files[LOCK])
    nested = json.loads(files[NESTED])
    root = lock['packages']['']
    require(pkg['name'] == lock['name'] == root['name'] == '@woowtech/opendesign-cli-image'
            and version == pkg['version'] == lock['version'] == root['version'] == launcher['version']
            and pkg['repository']['url'] == REPOSITORY + '.git', 'mismatched package identity')
    require(launcher['title'] == 'Agent Connect' and launcher['name'] == 'woow-paseo'
            and launcher['od']['launch']['path'] == '/paseo/setup/', 'launcher mismatch')
    for data in (lock, nested):
        check_spawn(data, '7.1.2' if version == TARGET else '7.0.6')
    for name in ('cli', 'client', 'server', 'protocol'):
        require(nested['packages']['node_modules/@getpaseo/' + name]['version'] == '0.17.5',
                'unexpected Paseo dependency')
    digest = sha(files[NESTED])
    if version == TARGET:
        require(digest == MANAGED_SHA, 'different managed runtime lock')
        for control in (b'login-claude', b'login-codex', b'login-copy', b'login-reauth'):
            require(b'id="' + control + b'"' in files['ui/setup.html'], 'missing CLI sign-in control')
    provenance = json.loads(files['vendor/pi-paseo/PROVENANCE.json'])
    require(provenance['files']['runtime/package-lock.json']['vendoredSha256'] == digest,
            'vendor lock provenance mismatch')
    revision = '0.17.5-r2-' + digest[:12]
    check_revision(version, revision)
    for name in ('ui/setup.html', 'ui/setup.js', 'ui/setup.css', 'launcher/SKILL.md',
                 'scripts/prepare-managed-runtime.mjs', 'scripts/smoke-managed-runtime.mjs',
                 'vendor/pi-paseo/src/runtime-layout.mjs'):
        require(files[name], 'missing runtime file')
    return revision


def runtime_files():
    files = {}
    for path in RUNTIME.rglob('*'):
        require(not path.is_symlink(), 'symlink in runtime')
        if path.is_file():
            files[path.relative_to(RUNTIME).as_posix()] = path.read_bytes()
    return files


def manifest(files):
    sums = {'runtime/' + name: sha(data) for name, data in files.items()}
    for path in [PASEO / 'paseo-launch.py', *(PASEO / 'legal').rglob('*')]:
        if path.is_file():
            sums[path.relative_to(PASEO).as_posix()] = sha(path.read_bytes())
    return ''.join(f'{sums[name]}  {name}\n' for name in sorted(sums)).encode()


def check_checkout():
    files = runtime_files()
    require(manifest(files) == (PASEO / 'SOURCE.sha256').read_bytes(), 'paseo checksum list differs')
    source = json.loads(files.pop('SOURCE.json'))
    version = source['version']
    require(version in (BASE, TARGET) and source['repository'] == REPOSITORY
            and re.fullmatch('[0-9a-f]{40}', source['commit'])
            and re.fullmatch('[0-9a-f]{64}', source['npmArchiveSha256'])
            and source['files'] == {name: sha(data) for name, data in files.items()},
            'invalid runtime source manifest')
    if version == TARGET:
        require(source['commit'] == COMMIT and source['npmArchiveSha256'] == ARCHIVE_SHA,
                'unexpected v0.3.2 source')
    require((ROOT / 'VERSION').read_text().strip() == (NEW_TAG if version == TARGET else OLD_TAG),
            'Podman tag and Agent Connect release disagree')
    revision = validate(files, version)
    # Also check the revision the actual supervisor will resolve, without installing dependencies.
    result = subprocess.run(['node', '--input-type=module', '-e',
                             "import {RUNTIME_REVISION} from './vendor/pi-paseo/src/runtime-layout.mjs';"
                             "console.log(RUNTIME_REVISION)"], cwd=RUNTIME, capture_output=True, check=True)
    require(result.stdout.decode().strip() == revision, 'runtime layout uses a different revision')
    return version, revision


def verify_metadata(release):
    require(release.get('tag_name') == 'v' + TARGET
            and release.get('draft') is False and release.get('prerelease') is False
            and release.get('target_commitish') == COMMIT
            and release.get('html_url') == REPOSITORY + '/releases/tag/v' + TARGET,
            'published stable v0.3.2 required')
    assets = {a['name']: a for a in release['assets']}
    require(set(assets) == {ARCHIVE, LOCK, 'SHA256SUMS', 'runtime-provenance.json'}
            and len(release['assets']) == len(assets), 'expected the four published assets')
    return assets


def unpack(data):
    files = {}
    size = 0
    with tarfile.open(fileobj=io.BytesIO(data), mode='r:gz') as archive:
        for member in archive:
            size += member.size
            name = member.name.removeprefix('package/')
            require(member.isfile() and member.name.startswith('package/')
                    and re.fullmatch(r'[a-zA-Z0-9_@.+/-]+', name)
                    and not {'', '.', '..', '.git', 'node_modules'}.intersection(name.split('/'))
                    and name not in files and name != 'SOURCE.json'
                    and size <= 32 * 1024 * 1024 and len(files) < 512,
                    'invalid or oversized archive member')
            files[name] = archive.extractfile(member).read()
    return files


def read_release(directory, metadata):
    assets = verify_metadata(json.loads(metadata.read_bytes()))
    data = {}
    for name, asset in assets.items():
        path = directory / name
        require(path.is_file() and not path.is_symlink()
                and path.stat().st_size == asset['size'] <= 1024 * 1024, 'unexpected asset size')
        data[name] = path.read_bytes()
        require('sha256:' + sha(data[name]) == asset['digest'], 'release asset checksum mismatch')
    require(sha(data[ARCHIVE]) == ARCHIVE_SHA and sha(data['SHA256SUMS']) == SUMS_SHA,
            'release differs from reviewed archive or checksums')
    require(data['SHA256SUMS'].decode().splitlines() ==
            [f'{sha(data[name])}  {name}' for name in (ARCHIVE, LOCK, 'runtime-provenance.json')],
            'SHA256SUMS mismatch')
    proof = json.loads(data['runtime-provenance.json'])
    require(proof['package_commit'] == proof['release_target_commit'] == COMMIT
            and proof['repository'] == REPOSITORY and proof['version'] == TARGET
            and proof['package_and_release_trees_equal'] is True
            and proof['archive']['sha256'] == ARCHIVE_SHA and proof['lock']['sha256'] == sha(data[LOCK])
            and proof['archive']['npm_integrity'] ==
            'sha512-' + base64.b64encode(hashlib.sha512(data[ARCHIVE]).digest()).decode(),
            'release provenance mismatch')
    files = unpack(data[ARCHIVE])
    require(len(files) == proof['archive']['files'] and LOCK not in files, 'unexpected npm file list')
    files[LOCK] = data[LOCK]
    revision = validate(files, TARGET)
    source = dict(repository=REPOSITORY, commit=COMMIT, version=TARGET, npmArchiveSha256=ARCHIVE_SHA,
                  files={name: sha(files[name]) for name in sorted(files)})
    files['SOURCE.json'] = (json.dumps(source, indent=2) + '\n').encode()
    return files, revision


def version_plan():
    marks = {'VERSION': '', 'Dockerfile.full': 'ARG BUILD_VERSION=',
             'README.md': 'Podman ', 'README_zh-TW.md': 'Podman '}
    for unit in ('open-design', 'open-design-terminal', 'open-design-mcp'):
        marks['quadlet/' + unit + '.container'] = 'Image=localhost/woow-open-design:'
    current = (ROOT / 'VERSION').read_text().strip()
    require(current in (OLD_TAG, NEW_TAG), 'unsupported starting Podman version')
    plan = {}
    for path, prefix in marks.items():
        text = (ROOT / path).read_text()
        require(text.count(prefix + current) == 1, 'unexpected version in ' + path)
        plan[path] = text.replace(prefix + current, prefix + NEW_TAG).encode()
    return plan


def apply_release(files):
    old = runtime_files()
    if old == files:
        return
    require(json.loads(old['SOURCE.json'])['version'] == BASE, 'refusing to replace a different v0.3.2')
    require(not subprocess.run(['git', 'status', '--porcelain', '--', 'paseo'], cwd=ROOT,
                               capture_output=True, check=True).stdout, 'preserve local paseo edits first')
    plan = version_plan()
    plan['paseo/SOURCE.sha256'] = manifest(files)
    plan['paseo/SOURCE.md'] = f"""# Source of this directory

Agent Connect [v{TARGET}]({REPOSITORY}/releases/tag/v{TARGET}), tagged commit
`{COMMIT}`, Paseo CLI `0.17.5`.

`runtime/` contains the npm archive contents and the separate root lockfile from the same release.
`runtime/SOURCE.json` records the repository, commit, release asset SHA-256 and file hashes.
`legal/` and `paseo-launch.py` remain unchanged from the previous PaaS import.
`SOURCE.sha256` covers all three. See [the update procedure](../docs/agent-connect-upgrade.md).
""".encode()
    plan.update({'paseo/runtime/' + name: data for name, data in files.items()})
    for name in old.keys() - files.keys():
        plan['paseo/runtime/' + name] = None

    # Stage only changed files. Keep originals until the checkout passes validation.
    with tempfile.TemporaryDirectory(dir=ROOT, prefix='.align032-') as temp:
        staged = Path(temp)
        changed = []
        for name, data in plan.items():
            path = ROOT / name
            require(path.resolve() == path, 'symlink at update destination')
            if path.is_file() and path.read_bytes() == data:
                continue
            if data is not None:
                (staged / name).parent.mkdir(parents=True, exist_ok=True)
                (staged / name).write_bytes(data)
                (staged / name).chmod(0o644)
            changed.append(name)
        saved = {}
        try:
            for name in changed:
                path = ROOT / name
                backup = staged / 'old' / name
                if path.exists():
                    backup.parent.mkdir(parents=True, exist_ok=True)
                    path.rename(backup)
                saved[path] = backup
                if plan[name] is not None:
                    path.parent.mkdir(parents=True, exist_ok=True)
                    (staged / name).rename(path)
            check_checkout()
        except BaseException:
            for path, backup in reversed(saved.items()):
                if backup.exists():
                    backup.replace(path)
                else:
                    path.unlink(missing_ok=True)
            raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument('--preview', action='store_true', help='verify local release assets without writing')
    modes.add_argument('--apply', action='store_true', help='verify and update this checkout')
    modes.add_argument('--check', action='store_true', help='check the imported version offline')
    parser.add_argument('--assets', type=Path, help='directory containing the four GitHub release assets')
    parser.add_argument('--metadata', type=Path, help='GitHub release JSON with asset sizes and digests')
    args = parser.parse_args()
    version, revision = check_checkout()
    if args.check:
        require(version == TARGET, 'v0.3.2 has not been imported')
    else:
        if not args.assets or not args.metadata:
            parser.error('--preview and --apply require --assets and --metadata')
        files, revision = read_release(args.assets, args.metadata)
        version_plan()
        if version == TARGET:
            require(runtime_files() == files, 'checkout differs from published v0.3.2')
        if args.apply:
            apply_release(files)
    print('verified', NEW_TAG, 'Agent Connect', TARGET, 'Paseo runtime', revision)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, subprocess.SubprocessError, LookupError, TypeError, tarfile.TarError) as error:
        message = str(error) if type(error) is ValueError else 'check release files and metadata'
        sys.exit('Agent Connect verification failed: ' + message)
