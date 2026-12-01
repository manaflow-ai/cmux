# Upstream

`engine/` is a copy (not a subtree) of the MIT-licensed upstream server and web client.
The upstream copyright notice is in `LICENSE` and in the repository's `THIRD_PARTY_LICENSES.md`.

- Upstream repository: https://github.com/pingdotgg/t3code
- Imported commit: `85471b3681d842ea464be60cb2f759d34f418114` (main, 2026-12-01)
- License: MIT (see `LICENSE`)

## What was imported

| Upstream path | engine path |
|---|---|
| `apps/server` | `apps/server` |
| `apps/web` | `apps/web` |
| `packages/*` except `provider-testing`, `source-control-testing` | `packages/*` |
| `scripts/lib/{cli-external-packages,public-config,tagged-source-version,third-party-licenses}.ts` | `scripts/lib/` |
| `patches/*` (only patches for packages in this workspace) | `patches/` |
| root `package.json`, `pnpm-workspace.yaml`, `pnpm-lock.yaml`, `tsconfig.*.json`, `vite.config.ts`, `.pnpmfile.cjs` | trimmed copies |

## What was left out

`apps/desktop`, `apps/mobile`, `apps/marketing`, `infra/*` (relay, task cache), `native/*`,
`assets/`, `evals/`, `oxlint-plugin-*`, `packaging/`, `docs/`, the repo-level `scripts/`
(release, desktop, mobile tooling), `.repos/`, all `*.test.ts(x)`, `*.testkit.ts`,
`testkit/`, `testUtils/`, `integration/`, test fixtures, replay recorders, `apps/web/vercel.ts`,
the web browser-test project, and the server `build-exe`/`publish` commands.

## Porting an upstream fix

1. Find the upstream commit and the files it touches.
2. Map each upstream path with the table above and each identifier with the rename map below.
3. Apply the change by hand (or `git apply` after running the rename map over the patch with
   `sed`), then run `scripts/check-engine-no-upstream.sh` from the repository root.
