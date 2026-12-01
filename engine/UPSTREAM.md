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

## cmux additions (not upstream)

| Path | Purpose |
|---|---|
| `apps/web/src/cmux/bridgeTransport.ts` | Page side of the WKWebView bridge (`cmuxEngine` handler, virtual origin `engine.cmux.invalid`). |
| `apps/web/src/cmux/embed.ts` | Embedded mode (`?embed=cmux` or bridge): hides the sidebar and sign-in, relay, onboarding hosts; follows the cmux theme. |
| `apps/web/src/cmux/theme.css` | Maps the 61 `--app-theme-*` roles and fonts to the cmux page theme in embedded mode. |
| `apps/web/src/cmux/signedOutAuth.tsx` | Stub for the hosted sign-in SDK; the engine never signs in to an upstream account. |
| `scripts/build-bundle.sh`, `scripts/stage-runtime.ts` | Sidecar bundle: pinned Node, bundled server, web client, target native addons. |
| `scripts/smoke-bundle.mjs` | Launches a bundle like the app (fd 3/4/5) and checks `serverReady` and the descriptor route. |
| `scripts/port-upstream/rename.py` | The rename map. |
| `packages/contracts/src/threadSessionOptions.ts` | `thread.create.sessionOptions`: per-thread system prompt, environment (values in the server secret store), Claude `settingSources`, stop condition (Claude prompt Stop hook). Applied in `ClaudeAdapterV2.makeClaudeQueryOptions`. |
| `packages/client-runtime/src/state/threadTagFilter.ts` `isChiefThread` | Threads tagged `cmux.chief=...` are never listed; `ThreadTag` max length is 512 (`threadTags.ts`). |
| `apps/web/public/boot.js`, `boot-progress.js` | The boot scripts, out of `index.html`, so the page runs under CSP `script-src 'self'`. |
| `apps/server/src/preview/ServerBrowser.ts` | Stub: no server preview browser (`playwright-core`, `preview_*`, `html_preview`, `cmux-engine browser` removed). |

Phone-home removed or redirected: analytics (cmux project, opt-in), model manifest (bundled only),
npm/CLI release lookups (off; `TODO(lane S)` at the SSH release download), relay and hosted
sign-in (off), server preview browser (removed), GitHub star prompt, upstream docs/legal links.
`../scripts/check-engine-no-upstream.sh` fails on any upstream host, scope or key.
