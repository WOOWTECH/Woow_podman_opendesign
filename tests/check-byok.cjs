// Run with node -e in the daemon container. Only the requested engine is in argv.
// Never print the response or a JSON parse exception (it can include response text).
const runtime = process.argv[1];
const format = runtime === 'pi' ? 'pi-rpc' : runtime === 'opencode' ? 'json-event-stream' : null;
try {
  const { agents } = JSON.parse(require('node:fs').readFileSync(0, 'utf8'));
  const matches = agents.filter(agent => agent?.id === 'byok-opencode');
  if (!format || matches.length !== 1 || matches[0].available !== true || matches[0].streamFormat !== format) {
    process.exitCode = 1;
  }
} catch {
  process.exitCode = 1;
}
