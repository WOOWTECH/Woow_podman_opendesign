# Agent Connect on Podman 4.6.1

Use `scripts/upgrade.sh` for an existing installation. Finish active runs first. The installer
reuses images with an existing tag. This feature release therefore moves the daemon, MCP and
Terminal together from 4.5.x or 4.6.0 to 4.6.1. Keep the old image and pre-upgrade backup until verification
is complete. The package change needs no manual changes to the data volume or provider homes.

| Component | Before | After |
|---|---|---|
| Agent Connect package and launcher | 0.3.1 | 0.3.2 |
| Paseo CLI | 0.17.5 | 0.17.5 |
| Managed runtime | `0.17.5-r2-186f173be43b` | `0.17.5-r2-17794edecfc3` |
| `cross-spawn` in both npm locks | 7.0.6 | 7.1.2 |

The managed revision uses the first 12 hex digits of the SHA-256 of
`paseo/runtime/vendor/pi-paseo/runtime/package-lock.json`. The release supplies the other
lock as a separate file beside the npm archive. Never regenerate either lock during import.

## Reproduce or audit the import

Use Python 3.9+ and Node 22.19+. Download the four [v0.3.2 release assets](https://github.com/WOOWTECH/opendesign-paseo-plugin/releases/tag/v0.3.2)
into one directory. Save the GitHub release JSON separately with tag, target commit, URL,
draft and prerelease flags and asset names, sizes and digests. Set `ASSETS` and `METADATA`
to these paths. From the Podman checkout run the following commands.

```bash
python3 -B scripts/align032_pod.py --preview --assets "$ASSETS" --metadata "$METADATA"
python3 -B scripts/align032_pod.py --apply --assets "$ASSETS" --metadata "$METADATA"
python3 -B scripts/align032_pod.py --check
(cd paseo && sha256sum --quiet -c SOURCE.sha256)
python3 -B tests/agent-connect.py
node tests/agent-login.mjs
python3 -B tests/plugin-mobile.py
tests/lint-repo.sh
tests/byok-runtime.sh
tests/app-settings.sh
tests/migrate-model.sh
```

Preview verifies the reviewed tag, archive, checksums, provenance and lock versions offline.
Apply updates a clean `paseo/` from the 4.5.1 checkout and aligns the local version references.
Repeating it on 4.6.1 compares every imported file with the release. The offline check works
without the asset directory. The mobile test needs Python Playwright with Chromium already
installed. It intercepts browser requests, exercises the bundled sign-in UI and MCP sources,
and uses small fixtures for ttyd and Omnigent. The login test substitutes the CLI processes
and uses a temporary home. Neither test contacts a provider.

## Image and host checks

On a build host with capacity, run the image job in `.github/workflows/repo-checks.yml`,
including the offline managed runtime check and both rootless lifecycle variants. Run
`tests/dryrun.sh` and `tests/nginx-auth.sh` on a Podman host. On an isolated upgrade host
with the previous version installed, run `scripts/upgrade.sh` with backups enabled.

- The full smoke test checks the running image IDs against the local tag and verifies
  the bundled package, launcher, baked revision and installed dependency versions even
  when Agent Connect is off. In that mode its setup page must return HTTP 503.
- On an enabled host with Basic authentication and an allowed HTTPS origin, confirm the
  setup files match the checkout. Check the two CLI cards on a phone. With a dedicated
  test account, verify cancellation, explicit reauthentication and the official login.
  Never record codes or sign-in links. Check model access separately. A live model test can incur charges.
- Check that existing projects, pairing and provider settings are intact. Keep a previously
  stopped service stopped. If an older managed daemon is still active, stop and start it
  from Agent Connect to pick up the new runtime. On failure, verify the prior units and
  image were restored. Follow the README restore procedure for a data-format rollback.

## Repin the core after approval

The approved core reference is the top-level `ARG BUILD_FROM` in `Dockerfile.full`. Replace
the tag and the full SHA-256 digest together. Check the approved image's OpenDesign, daemon
package, Claude Code, Codex, Pi and OpenCode versions against the six `CORE_*_VERSION`
arguments and check the Omnigent assertion. Keep the runtime-user build checks enabled.
Update the core reference in both READMEs and the changelog. Rebuild the candidate on a clean
build host and rerun the image and upgrade checks. If an earlier image with the same tag
is already deployed, allocate a fresh Podman version and update the three Quadlet image
references and `BUILD_VERSION` together to preserve rollback.
