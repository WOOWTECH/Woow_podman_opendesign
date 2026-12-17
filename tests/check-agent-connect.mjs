// Run on stdin inside the daemon, even with Paseo off. Compare the installed
// files to this checkout, then check the baked runtime and launcher offline.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const [digest, mode] = process.argv.slice(2);
const checkout = mode === '--checkout';
const root = checkout ? process.cwd() : '/opt/opendesign-paseo';
const read = name => readFileSync(join(root, name));
const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const check = value => { if (!value) throw new Error('Agent Connect mismatch'); };

try {
  const source = read('SOURCE.json');
  check(sha(source) === digest);
  const {files, version} = JSON.parse(source);
  for (const [name, expected] of Object.entries(files)) check(sha(read(name)) === expected);
  const launcher = JSON.parse(read('launcher/open-design.json'));
  check(launcher.title === 'Agent Connect' && launcher.version === version);
  check(version === JSON.parse(read('package.json')).version);
  const layout = await import(join(root, 'vendor/pi-paseo/src/runtime-layout.mjs'));
  const lock = sha(read('vendor/pi-paseo/runtime/package-lock.json'));
  check(layout.RUNTIME_LOCK_SHA256 === lock && layout.RUNTIME_REVISION === '0.17.5-r2-' + lock.slice(0, 12));
  if (!checkout) {
    const {verifyBundledInstallation} = await import(join(root, 'host/standalone.mjs'));
    check(verifyBundledInstallation('/app/plugins/_official/woow/woow-paseo', root));
    const loc = {runtimeDir: join(root, 'managed-runtime')};
    check(layout.runtimeReady(loc));
    const managed = layout.runtimeDirectory(loc);
    check(sha(readFileSync(join(managed, 'package-lock.json'))) === lock);
    for (const dir of [root, managed]) {
      const installed = readFileSync(join(dir, 'node_modules/cross-spawn/package.json'));
      check(JSON.parse(installed).version === '7.1.2');
    }
  }
} catch {
  process.exitCode = 1;
}
