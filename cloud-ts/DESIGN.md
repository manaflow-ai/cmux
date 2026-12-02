# cloud-ts: cmux Cloud in TypeScript (experimental)

Status: experiment on branch `cloud-ts-rewrite`, 2026-12-01. Self-contained in `cloud-ts/`: it imports nothing
from `cmux-tui/`, `backend/`, `web/` or `workers/`, and nothing there imports it.

## Goal

A second implementation of cmux Cloud with the same features, written in TypeScript end to end (control plane,
machine agent, web client, protocol). Two aims:

1. **Iteration speed.** One language and one runtime (Bun) for every part. `bun --hot` reloads the control plane
   and the web app in place. The protocol is plain TS types, with no codegen step. The machine agent is one file
   that `bun build --compile` turns into a single binary for a Linux image.
2. **Startup time.** Make each of these as short as the platform allows: machine start, agent start, first
   token, and chat load. Every start records the same marks as the current Cloud's `--timings`, so the two can
   be compared run for run.

## Architecture

```mermaid
flowchart LR
  W[Web / CLI client] -- "HTTP: POST /v1/threads\nWS /v1/live: sub, snapshot+tail, prompt, term" --> C
  subgraph C[Control plane: Bun now, edge Worker + per-team Durable Object later]
    S[(SQLite: machines, threads, event log)]
    P[Warm pool]
  end
  C -- "driver: create / pause / resume / snapshot / destroy" --> D[Machine provider]
  M[Machine agent on each machine] -- "one outbound WS /v1/machine\nhello, session.event, term.data" --> C
  M --> A[ACP harnesses: claude-agent-acp, codex-acp\nwarm pool per harness]
  M --> T[PTYs, exec]
```

| Part | Path | Role |
| --- | --- | --- |
| Protocol | `packages/protocol` | Message types for client↔control and control↔machine, chat events, start marks. JSON over WebSocket. |
| Control plane | `apps/control` | Owns machines, threads and the event log. Runs the start path, the warm pool and idle pause. Serves the web app. |
| Drivers | `apps/control/src/drivers` | `MachineDriver`: create, pause, resume, snapshot, destroy. `local` runs each machine as a process for development and benches. A real provider driver is next (see Next steps). |
| Machine agent | `apps/machine` | Dials out to the control plane and hosts ACP harnesses with a warm pool, plus PTYs and exec. |
| Web | `apps/web` | React with Bun HTML imports and HMR: threads, chat, machines, terminal. |
| Bench | `bench/` | `bench.ts` (cloud-ts paths), `baseline-current.ts` (the same marks on the current Cloud through the app). |

Design rules:

- **One owner per piece of state.** The control plane owns machine records and thread logs. The machine owns
  live agent processes and PTYs. A client only mirrors and caches.
- **Outbound only from the machine.** The machine agent dials the control plane, so there is no carrier, relay
  slot, tunnel or link token to set up before the first byte. Its first `hello` is the readiness signal.
- **The control plane relays without changing anything.** Events from the machine are given a seq, appended to
  the log (one transaction per tick) and fanned out to subscribers in the same tick.
- **Harnesses speak ACP**, the boundary the current Cloud's acpmux uses too, so claude, codex and any other ACP
  agent work without per-harness code.

## Where startup time is won

The current Cloud's numbers come from its own `--timings` (measured here on 2026-12-01) and from figures in this
repo's plans and code comments:

| Phase | Current Cloud | cloud-ts approach |
| --- | --- | --- |
| Client to placement | The client drives each step (list, place/create, wait for upsert, link token, dial). A warm-machine `start-session` took 2.0 s, including `approvals` 798 ms and `start` 897 ms (run 3 below). | One `POST /v1/threads`. It answers once the thread row exists (sub-ms), so the page opens and subscribes at once. Placement runs on the server. |
| Machine start | Spare claim 3.2–5.8 s. Production creates p50 50 s, p95 125 s, waiting mostly for the daemon to register (`cmux-tui/crates/cmux-tui/src/cli/cloud_start_chat/fresh.rs`). | Pool of booted machines whose agent is already linked: a claim is a map lookup and its first byte goes out on an open socket. Paused spares come next (provider resume is about 0.1–0.2 s per `plans/cmux-next/vm-image.md`). |
| Link | Noise session through a relay, with a dial token per connect (0.1–0.25 s warm, up to 69 s waiting for registration on a cold start). | None: the machine's socket is already open. |
| Agent start | acpmux reserved pool. First `session/new` on a spare p50 0.94 s (fresh) to 2.98 s (stale). Measured `session_start` to `session_ready` 0.9–2.0 s. | Warm ACP sessions: process spawned, `initialize` done, `session/new` done in a fresh `~/chats/<id>`. A hit costs a map shift. A cold Claude Code harness costs 4.5 s locally (`sdk-initialize`), which the pool hides. |
| Prompt send | A separate `cloud exec` / link push after the session is ready: 0.75–1.3 s from `session_ready` to `sent`. | Pipelined: the first prompt rides in `session.start`, so there is no round trip between ready and send. |
| First token | Model TTFT plus the hops above: `sent` to `first_text` 1.46–1.67 s on Haiku 5.5. | Same model; the platform adds under 1 ms of relay. |
| Chat load | Budget: attach to transcript painted, p95 ≤ 707 ms. | Snapshot plus live tail in one message on the already-open socket, with text deltas merged server side. A 10k-event thread loads in about 2 ms locally. |

## Measurements so far

Results are in `bench/results/`. They are local-driver numbers: a machine "boot" is a process start on this Mac,
so the cold path here measures the platform's own work, not a provider VM boot.

**Current Cloud, warm machine (already running), Claude Code with Haiku 5.5, measured with
`cmux cloud start-chat --timings`:**

| run | connect | session_ready | sent | first_text | reply |
| --- | --- | --- | --- | --- | --- |
| 1 | 251 | 3948 | 5252 | 5921 | 6158 |
| 2 | 110 | 2258 | 3526 | 4739 | 4934 |
| 3 | 82 | 2009 | 2949 | 4413 | 4630 |

A new machine could not be measured on 2026-12-01: the installed app sends `cloud.machine.place`, and the
deployed backend answers `unknown op`. Re-run `bench/baseline-current.ts --name cmux-test-ts-…` once it works.

**cloud-ts, echo agent (platform overhead only), n=20, ms p50/p95:**

| path | machine_ready | session_ready | prompt_sent | first_text |
| --- | --- | --- | --- | --- |
| pool | 1.1/7.4 | 2.0/9.8 | 1.2/8.2 | 2.4/10.3 |
| warm | 0.2/0.5 | 0.5/0.9 | 0.3/0.7 | 0.6/1.0 |
| resume (SIGSTOP/SIGCONT) | 0.4/0.8 | 0.8/1.4 | 0.6/1.1 | 0.9/1.7 |
| cold (local process boot) | 13.7/15.8 | 14.7/19.8 | 13.8/15.9 | 14.9/31.5 |

**cloud-ts, Claude Code (claude-agent-acp 0.114) with Haiku 5.5, local driver, one warm harness per machine,
n=5, ms p50/p95.** Each reply is checked: a run counts only if the answer is exactly `ok`.

| path | machine_ready | session_ready | prompt_sent | first_text | turn_end |
| --- | --- | --- | --- | --- | --- |
| pool | 0.8/1.4 | 2.4/2.9 | 0.9/1.4 | 2076/3228 | 2082/3241 |
| warm | 0.1/0.2 | 0.9/1.1 | 0.2/0.3 | 2147/3298 | 2152/3306 |
| resume | 0.2/0.6 | 0.9/1.4 | 0.2/0.6 | 2093/3617 | 2099/3622 |
| cold (no warm harness) | 12.4/108 | 502/617 | 12.6/108 | 1617/4819 | 1627/4825 |

Reading the two side by side (warm machine, same harness and model):

- **Platform time before the prompt leaves:** current Cloud 2,949–5,252 ms (request to `sent`). cloud-ts
  0.2–0.3 ms (the prompt rides in `session.start`).
- **Request to first text:** current 4,413–5,921 ms; cloud-ts p50 2,147 ms. In cloud-ts that time is almost all
  the harness's first model call.
- **The model leg itself is not like for like.** Current Cloud goes through its model route; this bench uses the
  Mac's own Claude Code login. Current `sent` to `first_text` was 1.46–1.67 s, against cloud-ts's 1.6–2.1 s p50.
  Part of that gap may be work Claude Code does on its first turn that the current Cloud does at session start.
  Next measurement: the same model route on both sides.
- **Cold harness start** (Claude Code `sdk-initialize`) is 0.4–4.5 s depending on the disk cache. The warm pool
  takes it off the path.
- **Harness login:** several Claude Code processes that refresh one OAuth login at the same moment failed with
  "OAuth session expired" and answered that error as ordinary text. One run is discarded for it. That is why the
  bench now checks replies, and why the model route (no login on the machine) is a parity item.

## Parity checklist

Legend: ✅ working in cloud-ts · 🟡 partial · ⬜ not started. The list follows the current Cloud's features (Cloud
machines, Cloud chat, and the cmux.cloud web app).

| Area | Feature | Status | Notes |
| --- | --- | --- | --- |
| Machines | create, list, delete | 🟡 | Local driver only; the provider driver is next. |
| | sizes sm–2xl | 🟡 | Recorded on the machine; the local driver ignores them. |
| | pause / resume | 🟡 | Local SIGSTOP/SIGCONT; resume on demand when a thread or prompt needs the machine. |
| | idle auto-pause | ✅ | `idlePauseMs`; never pauses a machine with a running turn. |
| | snapshot / restore / fork | 🟡 | Local copy of the home folder; restore is `create({snapshot})`, with no API route yet. |
| | resize | ⬜ | |
| | warm pool (spares) | ✅ | Per size, with agents warm and the link up; refills on claim. |
| | environments (repo + setup → snapshot) | ⬜ | |
| | rename, keep, TTL, caps | ⬜ | |
| Chat | start a chat with a first prompt | ✅ | One request; the prompt is pipelined. |
| | send, cancel | ✅ | WS `prompt`, `cancel`. |
| | streaming text, thinking, tool calls | ✅ | ACP `session/update` mapped to chat events. |
| | permission cards | ✅ | ACP `session/request_permission`, answered from the client. |
| | harnesses: claude, codex | 🟡 | claude verified; codex needs `codex-acp` on the machine. |
| | model, effort, mode pickers | 🟡 | Model via `session/set_model`; effort and mode not yet. |
| | history load, resume by seq | ✅ | Snapshot (compacted) plus tail; `since`. |
| | `cd` to a repo / clone, start in a repo | ⬜ | |
| | Move to Cloud / Bring Back, AutoCloud | ⬜ | |
| | durable transcript copy for restore | 🟡 | The event log lives in the control plane, so it already survives the machine. |
| Terminals | PTY open, input, resize, close | ✅ | Bun PTY on the machine; bytes relayed. The web view is a plain line terminal for now. |
| | exec | ✅ | `POST /v1/machines/:id/exec`. |
| | files, SSH/SCP, desktop | ⬜ | |
| Auth | API token | 🟡 | One bearer token for now. |
| | accounts, teams, sessions, CLI sign-in | ⬜ | |
| | GitHub App connect, repo tokens on the machine | ⬜ | |
| | model route (no key on the machine) | ⬜ | The machine uses its own harness login today. |
| Web app | threads list, new thread, chat view | ✅ | |
| | machines list | ✅ | |
| | projects, Chief, activity, knowledge, skills, usage, integrations, settings | ⬜ | |
| | CLI / MCP | ⬜ | The HTTP API is CLI-ready. |
| Host calls | VM calls into the person's Mac | ⬜ | |

## Next steps

1. A provider driver for real VMs, plus a Linux image with the machine agent compiled in (`bun build --compile
   --target=bun-linux-x64`) and started directly at boot (not through systemd-run, which costs about 1.8 s on
   resume per `vm-image.md`). Then measure the cold and resume paths against the current Cloud on the same provider.
2. A pool of paused spares (cheap to keep), next to the running ones.
3. Accounts and teams, and the model route, so no key sits on the machine.
4. A deployed control plane: the `Store` interface on a per-team Durable Object's SQLite, `Bun.serve` routes on a
   Worker's `fetch`, and the web app as static assets.
5. Repos and GitHub, files, then the rest of the checklist in order of use.

## Open question: where this code lives

`cloud-ts/` sits in the public cmux repository because that is where the task put it. The repository's rules say
new Cloud backend code goes to the private platform repository, and that hosts, vendors, costs and backend
internals stay out of the public tree. The client, web app and protocol parts fit here; the control plane and
provider drivers would move to the private repository before anything is pushed publicly. This doc stays
vendor-neutral for that reason.
