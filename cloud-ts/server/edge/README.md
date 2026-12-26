# cloud-ts on the edge

The cloud-ts control plane as a Cloudflare Worker with one SQLite Durable Object per team. It is the same
platform the current Cloud API runs on (`backend/apps/api`: Workers and Durable Objects, deployed with wrangler),
so v2 can sit next to v1 under its own Worker name.

Nothing has been deployed to a real account. Everything below was checked in the local simulator
(`wrangler dev`, which runs the production runtime, workerd).

```
browser / CLI ──HTTP, WS /v1/live──┐
                                   ▼
static assets (web app)      Worker (stateless)  ── /v1/health answered here
served without the Worker      │  team lookup (teams.ts), then forward
                               ▼
                         TeamControl object, one per team      ◀── WS /v1/machine/<team> ── machine agents
                         Control + Store on the object's SQLite
                         hibernatable sockets, one alarm
```

| File | Role |
| --- | --- |
| `src/worker.ts` | Entry. Routes a request to its team's object. Edit `config` there to set the team resolver, features or driver. |
| `src/team.ts` | The Durable Object: builds the unchanged `Control`, serves HTTP through the shared route table, accepts both socket kinds as hibernatable, re-attaches them after a wake-up. |
| `src/teams.ts` | `TeamResolver` (request → team, optional principal). Default: one team. |
| `src/sql.ts` | `SqlDb` on `ctx.storage.sql` (synchronous, like bun:sqlite). |
| `src/alarms.ts` | `Runtime` for the edge: `timers.every` on the object's alarm, `waitUntil` keep-alive. |
| `src/cf.ts` | The slice of the platform API used, as local types (no global type package). |
| `scripts/stack.ts` | Local stack: `wrangler dev` plus a driver host that runs local machines. Used by dev, tests and bench. |
| `wrangler.jsonc` | Deploy config. No account id, route, domain or secret in it. |

## Run locally

```sh
cd cloud-ts && env -u BUN_OPTIONS bun install
cd server/edge
env -u BUN_OPTIONS bun run dev        # http://127.0.0.1:4781, data in ~/.cloud-ts-edge
env -u BUN_OPTIONS bun test test      # shared control suite + hibernation + alarms, in the simulator
env -u BUN_OPTIONS bun run bench      # cold start, warm, wake-up
env -u BUN_OPTIONS bun run check      # build the web app and bundle the Worker (dry run, no upload)
```

`bun run dev` starts three things: the Worker in the simulator, a watcher that rebuilds the web app into
`dist/web`, and a driver host (the local process driver behind HTTP, because the edge runtime cannot start
processes). Saving a file under `server/` reloads the Worker in about 0.4 s; the objects keep their SQLite, and
machine agents redial on their own. Saving a file under `apps/web` rebuilds the assets; refresh the page (there
is no HMR here; use the Bun runtime's `bun run dev` for web work). Environment: `PORT`, `CLOUD_TS_EDGE_DATA`,
`CLOUD_TS_POOL` (default `sm:1`), `CLOUD_TS_WARM`, `CLOUD_TS_IDLE_PAUSE_MS`, `CLOUD_TS_API_TOKEN`.

`GET /v1/edge/status` shows one team's object: its instance id (new after every cold start or wake-up), build
time, adopted sockets, the armed alarm and SQL row counts.

## Deploy

Not done yet by anyone; these are the steps the config is written for.

```sh
export CLOUDFLARE_ACCOUNT_ID=…           # or `wrangler login`; never commit it
cd cloud-ts/server/edge
bun run deploy                           # builds the web app, uploads Worker "cloud-ts-control"
bunx wrangler secret put CLOUD_TS_API_TOKEN
bunx wrangler secret put CLOUD_TS_DRIVER_TOKEN   # when CLOUD_TS_DRIVER_URL is set
bun run deploy:staging                   # same code as Worker "cloud-ts-control-staging"
```

Vars (`wrangler.jsonc` or `--var`): `CLOUD_TS_TEAM`, `CLOUD_TS_POOL` (`sm:1` by default: a pool is per team here,
so it keeps one small machine ready per team), `CLOUD_TS_WARM`, `CLOUD_TS_IDLE_PAUSE_MS`, `CLOUD_TS_DRIVER_URL`,
`CLOUD_TS_PUBLIC_WS` (base of the machine URL when it differs from the request's origin). Never set
`CLOUD_TS_DEV_TEAMS` on a deployed Worker. A custom domain goes on with `--route` or a private overlay config.
Adding a Durable Object class later needs a new entry in `migrations`.

A deploy replaces the code under every object: all sockets close, clients reconnect and resume by seq, machine
agents redial within 5 s.

## What was verified, with numbers

All in the local simulator on one Mac, loopback, 2026-12-01.

**Tests** (`bun test` at `cloud-ts/`, 16 pass): the shared control suite (`test/control-suite.ts`, 5 tests,
public HTTP and socket surface only) passes on both runtimes: pool start and refill, pipelined first prompt,
pause and resume, snapshot plus live tail plus resume by seq, exec and terminal. Edge-only tests
(`test/edge.test.ts`, 3 tests):

- A turn goes quiet for 13 s (longer than the 10 s hibernation delay). The object's memory is dropped (its
  instance id changes) while the client and machine sockets stay open. The first token then wakes it through
  the machine socket; the client, which did nothing, receives the whole rest of the turn on its old socket, with
  contiguous seqs, and its `*` subscription still delivers thread updates.
- After hibernation, a prompt sent on the old socket is answered starting at exactly `lastSeq + 1`, an open
  terminal still reaches its client, and a new client resuming with `since` gets exactly the missing events.
  With the `lastSeq` recovery in `db.ts` removed, this test fails (seq 10 is issued twice).
- Idle pause runs from an alarm; once no machine is left to sweep, no alarm stays armed.

**Control-plane cold start** (`bench/local-simulator.json`, client-side ms for one request):

| Case | p50 | p95 |
| --- | --- | --- |
| Worker only (`/v1/health`) | 0.75 | 1.2 |
| Warm object | 2.3 | 3.0 |
| Cold: first request ever to a team (object created, tables made, Control built), n=20 | 5.2 | 6.7 |
| Wake from hibernation, 0 / 200 / 1000 threads, n=3 each | 5.3 / 5.9 / 8.0 | 13 / 6.5 / 9.9 |
| Wake through a live socket: connect, list, subscribe, snapshot (200 / 1000 threads) | 11.8 / 9.6 | 14 / 16 |

Building the object (SQL load plus `Control`) takes 0, 1 and 3 ms for 0, 200 and 1000 threads. The Worker
bundle is 48.5 KiB (13.3 KiB gzip) with no work at module top level; the web app is 390 KiB of static assets.
Worker isolate start on the real network cannot be measured here.

## Why hibernation does not drop a chat

The object's memory can go whenever it has been idle for 10 s; its sockets stay connected. So:

1. An event is written to SQLite before it is sent to anyone (`Store` with `syncAppend`). The platform holds
   outgoing messages until the write is durable, so no client ever holds a seq the log does not have.
2. `lastSeq` comes from the log when threads are loaded (`db.ts`), not from the thread row, which appends do not
   rewrite. This also fixes seq reuse after a restart on Bun.
3. Each socket carries its re-attach state as its attachment: a machine socket its id and warm counts, a client
   socket its principal, subscriptions and open terminals. The constructor adopts every connected socket into
   the fresh `Control` (`adoptLink`, `adoptSubscriber`) without a new hello or snapshot.
4. A client socket whose state outgrows the attachment (about 2 KiB, some 60 thread subscriptions) is closed on
   the next wake-up with code 4001; the client library reconnects and re-subscribes with `since`.
5. If memory is lost for another reason (deploy, eviction, crash), sockets close and the same resume by seq
   applies. A thread whose placement was in flight at that moment gets an error event instead of staying
   "starting" forever.

## How the features that keep state run here

Every feature but `accounts` runs in the team object. What each needed:

- **Requests that name no team.** A machine's own HTTP calls (`/v1/folders/machine/*`, `/v1/move/machine/*`), a
  harness's model calls (`/v1/model/*`) and GitHub's redirect (`/v1/github/callback`) carry no sign-in. What
  the object issued for them (the machine's link token, the model route token, the connect `state`) ends in
  `~<team object>` (`FeatureCtx.routeTag`), and the Worker routes on that suffix alone (`taggedTeam` in
  `worker.ts`). The suffix is routing, never proof: the object still checks the whole value, and
  `TeamResolver.allowsMachineTeam` stops a made-up name from creating an object. A token issued before this
  (no suffix) is refused on these paths with 403; its machine gets a new one at its next boot or resume.
- **What a socket registered.** "I serve these folders", "I am a host", "I watch for moves" live in a feature's
  memory. A feature names such messages in `stickyExt`; the object stores a socket's latest one (table
  `edge_sticky`, at most a few kilobytes each) and hands it to the feature again after a wake-up.
- **Open streams.** A terminal, a tunnel or a client's file stream is a pair of channel numbers. They are stored
  (`stream_peers`) under the socket's name, so the first frame from either side after a wake-up finds its peer.
  Sockets carry binary frames here as they do on Bun.
- **Waits.** A host call, a folder question, an environment build, a move in flight, a turn on a person's own
  model login: each holds the object in memory with `ctx.waitUntil` (or is a request in flight) until it ends. If the object is evicted anyway, the
  caller gets the same error as after a restart of the Bun process.
- **Secrets that were memory only.** A person's own GitHub login and own model login were never written to
  disk, and on Bun are sent again after a restart. Here memory goes after 10 s, so with `CLOUD_TS_SEAL_KEY`
  set (a secret of the deployment) they are also stored encrypted with AES-256-GCM (`control/src/seal.ts`,
  table `sealed`). Without that key they last only while the object stays in memory (a turn on an
  own model login keeps it there, for 24 h at most), and the features answer as after a restart ("send it again").
- **Whose machine.** Every driver call carries `MachineOwner { machineId, teamId, ownerId }` from the stored
  machine record, so a driver needs no memory of its own to know on whose behalf it acts.
- **MCP.** A tool call goes back through the object's own API in process (`FeatureCtx.localFetch`), as the
  caller the front named; the object never calls back through the Worker.

Limits that remain, and where the work should move when they bite:

- The Worker reads a request body whole before it forwards it, and the object holds it too: an upload
  (`PUT …/files/content`) is bounded by the Worker's memory (128 MB), not streamed. Chunks of a move or a
  folder are 1 MiB each and are rows in the team's SQLite (10 GB per team).
- A model call streams through the team object. The object takes turns between awaits, so other requests of
  the team are served meanwhile, but every call of a team shares one object's CPU and memory, and the object
  is billed for the stream's whole life. At load this route belongs in the stateless Worker, with the token
  check as one call to the object.
- A long tool wait on `/mcp` and a file watch keep the object in memory for as long as they are open.
- A projected folder is mounted by the machine, which needs Linux; the local simulator's machines are
  processes on this computer, so the tests here cover the relay and not the mount.

## What is not edge-compatible in the feature seam

For feature authors. A feature runs on the edge unless it sets `runtimes: ["bun"]` (then the edge build skips
it; today only `accounts` does). Rules that differ from a long-lived Bun process:

- **`ctx.sql` is one team's database.** Global data cannot live there: accounts, sessions, token → team,
  GitHub App installation → team, billing totals across teams. The team must be known before the object is
  reached, so that lookup belongs in a `TeamResolver` backed by a global store (a directory object, KV or
  the existing Postgres). Inbound calls without a team (webhooks, OAuth callbacks) need the team in the URL or
  the `state` parameter. A feature's `authenticate` hook runs inside the already-chosen team.
- **Memory is dropped after 10 s idle.** A `Map` in a feature is a cache, not state. Keep state in SQL.
  `init` runs on every wake-up, so it must be cheap and idempotent: `CREATE TABLE IF NOT EXISTS`, no network
  calls, no full-table loads.
- **A feature object is shared by every team.** `FEATURES` is one module-level array, and many team objects
  run in the same isolate, each calling the same feature object with its own `ctx`. So a feature must hold no
  state of its own: nothing in module variables, nothing on the feature object, no `ctx` saved in `init` for
  later. Use the `ctx` each hook is given (every hook but `shutdown` gets one) and SQL. A feature that saves
  `ctx` in a closure will answer one team with another team's data. This is the rule most likely to be broken
  by code written against the Bun runtime; if per-team feature state is wanted, `FEATURES` should become a list
  of factories.
- **Timers.** Use `ctx.timers.every(ms, sweep, { when })`. A pending `setInterval`/`setTimeout` keeps the object
  awake (billed) and is lost with memory. Sweeps must be idempotent; they can run early or right after a wake.
  There is no durable one-shot timer: store the due time in SQL and sweep.
- **Work after the response.** Wrap it in `ctx.waitUntil(promise)` or it can be cut off when the object sleeps.
- **No child processes, no file system, no `bun:*` modules, no `Bun.*` globals.** `node:*` imports resolve
  (`nodejs_compat`), many as stubs. A provider SDK that shells out or needs Node sockets cannot run here: write
  the driver on `fetch`, or host it elsewhere and reach it through `RemoteDriver` (`drivers/remote.ts`). The
  local process driver only works through the driver host.
- **Long-lived outbound connections** (a provider WebSocket, an SSE stream from a model) keep the object in
  memory for their whole life and die on eviction. A streaming proxy such as the model route should run in the
  stateless Worker, not in the team object: the object handles one event at a time, so a long stream there
  would also sit in front of every other request of that team.
- **SQL dialect.** No `BEGIN`/`COMMIT`/`SAVEPOINT` (use `sql.transaction(fn)`), most `PRAGMA`s refused, no
  bigint precision, rows up to 2 MB, 10 GB per team. Files and large blobs belong in object storage.
- **Start marks.** The start time lives in memory, so marks that would be set after a wake-up are skipped; and
  the platform's clock only advances on I/O, so sub-millisecond marks are coarse when deployed.
- **Per-team pool.** `refillPool` runs per object; a global pool shared by teams needs its own object.

Open items: a real deploy and measurement on the network; signing the team into the machine URL (today
`allowsMachineTeam` decides which team names a machine may dial, and the default allows only the configured
team); `Control` loads the newest 1000 threads on every wake-up (3 ms now, worth making lazy later).
