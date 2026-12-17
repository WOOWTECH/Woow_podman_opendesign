// No provider process or network. Exercise the release's real bridge and
// native login state machine using only private, throwaway provider homes.
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { PassThrough } from 'node:stream';
import { validateAction } from '../paseo/runtime/host/security.mjs';
import { createAuthFlow } from '../paseo/runtime/src/auth-flow.mjs';
import { runtimeContext } from '../paseo/runtime/src/runtime-context.mjs';

const dataDir = mkdtempSync(join(tmpdir(), 'od-cli-'));
try {
  const home = join(dataDir, 'home');
  const context = runtimeContext({dataDir, home, env: {}});
  const account = join(home, '.codex', 'auth.json');
  assert.equal(context.env.CODEX_HOME, join(home, '.codex'));
  assert.equal(context.env.CLAUDE_CONFIG_DIR, join(home, '.claude'));
  let child, stage;
  const flow = createAuthFlow(context, {
    settleMs: 1,
    discover: name => name,
    launch(name, args, {env, shell, cwd}) {
      assert.equal(shell, false);
      assert.equal(cwd, home);
      assert.deepEqual(args, name === 'claude' ? ['auth', 'login'] : ['login', '--device-auth']);
      child = Object.assign(new EventEmitter(), {
        stdout: new PassThrough(), stderr: new PassThrough(), stdin: new PassThrough(),
        kill() { queueMicrotask(() => this.emit('close', 1)); },
      });
      if (name === 'codex') stage = env.CODEX_HOME;
      return child;
    },
  });
  const login = (provider, step, extra = {}) => {
    const action = validateAction({action: 'login', provider, step, ...extra});
    return flow.login(action.step, action.provider, action);
  };
  assert.throws(() => login('codex', 'complete', {code: 'example'}), /INVALID_BODY/);
  assert.throws(() => login('claude', 'complete', {code: 'https://example.invalid'}), /INVALID_BODY/);
  assert.throws(() => login('pi', 'start', {confirmReauth: true}), /INVALID_BODY/);
  await login('claude', 'start');
  child.stdout.write('https://claude.ai/');
  assert.ok((await login('claude', 'status')).requiresCode);
  await login('claude', 'complete', {code: 'example'});
  assert.ok(child.stdin.read()?.length);
  child.emit('close', 0);
  assert.equal((await login('claude', 'status')).phase, 'authorization_completed');
  console.log('ok   Claude code direction, native commands and invalid login inputs');

  for (const outcome of ['cancel', 'failure', 'concurrent change', 'success']) {
    writeFileSync(account, 'original');
    stage = undefined;
    assert.equal((await login('codex', 'start')).phase, 'credential_present');
    assert.equal(stage, undefined);
    await login('codex', 'start', {confirmReauth: true});
    assert.notEqual(stage, context.env.CODEX_HOME);
    child.stderr.write('https://auth.openai.com/ TEST-ONLY');
    assert.ok((await login('codex', 'status')).deviceCode);
    assert.ok(flow.publicStatus().every(row => !row.deviceCode && !row.authorizationUrl));
    writeFileSync(join(stage, 'auth.json'), 'candidate');
    if (outcome === 'concurrent change') writeFileSync(account, 'changed elsewhere');
    if (outcome === 'cancel') await login('codex', 'cancel');
    else child.emit('close', outcome === 'failure' ? 1 : 0);
    const status = await login('codex', 'status');
    assert.ok(!status.deviceCode && !status.authorizationUrl);
    const expected = outcome === 'success' ? 'candidate' : outcome === 'concurrent change' ? 'changed elsewhere' : 'original';
    assert.equal(readFileSync(account, 'utf8'), expected);
    assert.ok(!existsSync(stage));
  }
  console.log('ok   Codex consent, transient data, cancellation, failure, concurrent change and success');
} finally {
  rmSync(dataDir, {recursive: true, force: true});
}
