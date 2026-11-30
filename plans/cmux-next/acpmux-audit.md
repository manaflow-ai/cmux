# acpmux performance audit (rules D1-D8, A1-A3)

New notices to PL-acpmux go in [acpmux-audit/](acpmux-audit/), one file per change named `YYYY-MM-DD-<slug>.md` (from 2026-11-09, so that parallel PRs do not conflict here); this file keeps the older ones.

Status: audit landed 2026-10-23 (session cmux-4f, PL-acpmux); fixes in progress in the same
session (the lead moved acpmux ownership here: nobody in cmux-b6 owns acpmux code). Rules and
targets: [perf-lead.md](perf-lead.md), "Daemon and acpmux targets". Every acpmux op < 2 ms p95
send to reply, light and STRESS; 0 idle CPU.

Scope: the agent session daemon `cmux-tui/crates/acpmux` (201k lines: hub, server, store, agent
hosts, MCP helpers) and its app-side client (`Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane`,
`webviews/src/agent-session`). Code citations are `file:line` at `eef9f48b4fb` (base of this
audit), paths under `cmux-tui/crates/acpmux/` unless they say otherwise.

## Measurement

Bench: `cmux-tui/crates/acpmux/tests/perf_ops.rs` (new). It runs the real daemon binary, its file
store and its agent hosts with a streaming stand-in agent (`tests/fake_stream_agent.py`: no
model; each token is stamped on `CLOCK_UPTIME_RAW` when written). It fails when a budget is
missed, and prints `ACPMUX-PERF` lines plus `.build/acpmux-perf/perf_ops.json`.

- **light**: one chat, one attached client. Six ops timed 100 times each, send to reply:
  `_acpmux/status`, `_acpmux/sessions`, `_acpmux/draft_set`, `_acpmux/rename`, `_acpmux/attach`
  (50 records), `_acpmux/events` (50 records). Also prompt to `_acpmux/prompt_accepted`,
  `session/new`, and token to client for 400 tokens at 500/s.
- **STRESS** (the daemon's share of the app's STRESS session): 16 chats streaming at once
  (300 tokens at 200/s each, 3,200 tokens/s) to two attached clients (app and viewer) while a
  third connection times the six ops.
- **many**: 72 chats (more than the store keeps open, `OPEN_LOGS` 64; an agent chat in each of 60
  workspaces) streaming 40 tokens at 40/s each at once.
- **idle**: after STRESS, every agent alive, both clients attached: daemon context switches and
  CPU per 5 s window (median of 3), and the same for its agent hosts and agents.
- Run: `cmux-ci run --class isolated --script scripts/ci/cmux-tui-rust-check.sh --ref SHA --os macos
  --arg test --arg acpmux_ops_and_streaming --artifact .build/acpmux-perf/perf_ops.json`
  (AWS M4 Pro minis, macOS 27; the step's worker is named in the numbers below).

Numbers: section "Results". The ranked list below gives each finding's measured number where the
bench covers it, else the cost read from the code (marked "est.").

## Ranked findings

| # | Rule | Finding (evidence) | Number | Principled fix | Owner (git log) | Status |
|---|---|---|---|---|---|---|
| 1 | D1 | Every session-record save is a durable in-place write on the request path: `Hub::save_meta` (`src/hub/mod.rs:1131`) runs `LocalStore::save`, `config::write_atomic` (`src/config.rs:1214`): `sync_all` (F_FULLFSYNC on macOS, `:1234`), rename, folder `sync_all` (`:1258`), plus two ancestor-walk checks (`private_state_dir`). 46 callers, on tokio workers: `_acpmux/draft_set` (`set_composer_draft`, `:949`), rename, tag, archive, side, rules, policy, bookmarks, mark-unread and attach (`hub/seen.rs:57,73`), every status change (`set_status`: prompt start and end, `turns.rs`), mode/model changes (2 saves). `settle_permission` (`hub/permissions.rs:595`) holds the session's permissions lock across it, so the agent's permission answer and every summary of that chat wait | see Results (light.op.draft_set, light.op.rename) | One background record writer: the request takes a versioned snapshot under the meta lock and returns; the thread writes the newest snapshot of each session (a burst is one write; an older snapshot never replaces a newer one, which two racing saves could do before); a purge drops the queued save and waits out a write in flight; flush at shutdown and before a restart reads | Lawrence (agents) 102, Leo 97 (`hub/mod.rs`); Leo 25, Lawrence 23 (`store.rs`) | fix written, batch 1 (`hub/meta_writer.rs`) |
| 2 | A1, D1 | Each streamed token is a `write(2)` on the agent's reader task under ONE store-wide mutex (`store.rs:991`, `:1023`, from `hub/mod.rs:886`): every chat's tokens serialize on it. Past 64 written logs (`OPEN_LOGS`), each append that opens a log first closes the least recently written one with `sync_data` (F_FULLFSYNC) under that same lock (`store.rs:665`): with more than 64 chats streaming, nearly every token pays a device-wide flush and stalls every other chat. Each host entry is then acked by one frame per token (`agent.rs:971`) | see Results (many.token_to_client) | One log-writer thread: an append queues its line; each session's queue is one write; nothing syncs on the write path (closed and evicted logs stay dirty and `flush` syncs them all). A read of a log first waits for that session's queue. A host entry is acked once its record is written (ticket against the writer's per-session progress), one ack per batch | Leo 25, Lawrence 23 (`store.rs`); Lawrence 41 (`agent.rs`) | fix written, batch 1 (`store/log_writer.rs`, `agent::WriteTicket`) |
| 3 | D1 | `config.json` saves hold the config write lock across two fsyncs: model and effort picks (`hub/start_defaults.rs:242`), mode picks (`hub/start_mode.rs:547,712`, plus `start-mode.json`), default policy and defaults (`server/requests.rs:700,836`), presets. Every `config.read()` (a prompt's `child_for`, `session/new`, permission answers, `_acpmux/harnesses`) waits behind it | est. 20-50 ms per pick, on every reader | Make the bytes under the lock, write them on a config writer thread (newest bytes per file); a catalog reload drains it before reading the file back. Web-token rotation and peer add/remove stay synchronous: their callers read the file back at once | Lawrence 56, lawrencecchen 34 (`config.rs`) | fix written, batch 1 (`hub/config_writer.rs`) |
| 4 | D5 | A full connection queue (4,096 lines) drops replies and notifications silently: `Conn::send` ignores `try_send`'s error (`server/mod.rs:159`). A slow client loses tokens with no notice, and a dropped reply leaves its caller waiting forever | correctness | A reply waits for room (only its own request task waits); a dropped notification is counted and reported as `_acpmux/lagged {dropped}` once room returns, and the clients (app page, TUI, iOS, cmux-tui) already read again on it | Lawrence 47, Leo 36 (`server/mod.rs`) | fix written, batch 1 |
| 5 | D6 | Idle polling: each watched transcript polls every 400 ms forever (`hub/watch.rs:35`): open, fstat, two meta clones, 2.5 wakes/s per watched chat; `_acpmux/wait` re-reads every 1 s (`server/wait.rs:156`) and re-evaluates on EVERY hub event, building every session's summary (`:117`) once per streamed token while an orchestrator waits; each direct agent's reader polls `try_wait` every 500 ms (`agent.rs:309`; direct agents: `ACPMUX_AGENT_HOSTS=0`, Windows, model probes) | idle daemon with 20 hosted chats: ~0.1 wakes/s (default hosts on); +2.5/s per watched chat, +1/s per waiter, +2/s per direct agent | Watched chats follow file events on their folder and end on a take-over/close signal; `wait` evaluates only its sessions and wakes only on their state records (a peer session keeps a bounded 1 s re-read while waited for); direct readers wake on SIGCHLD | lawrencecchen, Leo (`watch.rs`); Lawrence 5 (`wait.rs`, `agent.rs`) | fix written, batch 1 |
| 6 | D1, D8 | `session/new` replies only after the harness started and initialized (`hub/lifecycle.rs:230-231`), after a synchronous `store.save` fsync (`:201`) and `canonicalize` on the worker (`:108`). `session/fork` copies the parent's whole log record by record before its reply (`hub/fork.rs:360`) and spawns before it (`:400`) | see Results (light.op.session_new) | Reply after the in-memory create with a client-minted id (D8); the spawn and the first durable write follow in the background (the pool claim path does this already); fork copies on a background job and replies with a copying state | Lawrence 73, Leo 26 (`lifecycle.rs`) | open (batch 2) |
| 7 | D2 | Session lists are O(all sessions) per request: `all_session_summaries` (`hub/peers.rs:763`) clones every session's full `SessionMeta` (`hub/views.rs:266`: drafts up to 1M characters, tool and model lists, config options), clones the parent's meta for `spawnedBy`, sorts, then pages. `_acpmux/sessions`, `_acpmux/watch`, and each watcher's `session_changed` per state record | see Results (op.sessions); est. 5-50 ms at hundreds of chats | One summary value per session, rebuilt when its state version changes (the record write already bumps `state_seq`); page before building; readers take the cached values | Leo 38, Lawrence 16 (`views.rs`) | open (batch 2) |
| 8 | D1 | Each prompt from the app or Web reads and parses `~/.claude.json` (often MBs), the Codex `config.toml` and the trust record, canonicalizes the cwd and walks `.git`, three times per prompt (`server/trust_gate.rs:264,292`, `web_control.rs`), in `spawn_blocking` but on the reply path; a cold chat adds folder-profile reads under the config read lock (`hub/worktree_care.rs:280`) | est. 2-5 ms x 3 per prompt | Cache the trust verdict per (cwd, harness family), invalidated by a file watch on the three files | Lawrence 6, Leo 5 (`trust_gate.rs`) | open (batch 2) |
| 9 | D7 | Start reads every open session's whole log twice and gates attach, prompts, queue edits and host adoption on it: `load_logs` (`hub/mod.rs:622`) runs `mark_unknown_outcomes` (one session after another, `:639`) and `restore_queues` (`:640`); `_acpmux/attach` waits for it (`server/requests.rs:995`). Before the ready line `LocalStore::list` runs twice, with two ancestor walks per session | est. 26.8 s for 3.9 GB of logs (the code's own note) | Keep the open-turn marker and the queue in the session record; start applies only the tail past `lastSeq` (`catch_up` reads it already); load a session's state on its first open or prompt (a per-session gate, not one global gate); adopt hosts in parallel; one `list` | Lawrence, Leo (`hub/mod.rs`, `hub/queue.rs`: Leo 21) | open (batch 2) |
| 10 | A3 | No process per tool call (A3 holds). Per chat: 5-8 processes and ~40-80 threads: the agent host (3 threads: runtime, a `waitid` thread, a record-watch thread, `agent_host/host.rs:931`), the harness, `cmux mcp serve`, and one `acpmux *-mcp` process each for forum, subsessions, secrets, offers, each a multi-thread tokio runtime (12-16 idle threads) started eagerly at the harness's first `tools/list` (`agent_tools.rs`), each opening a new daemon connection per call | see Results (stress.tree: processes and threads per chat) | One MCP helper per chat with a single-thread runtime (or `cmux mcp serve` calls the daemon socket itself), fixed tool lists in the server spec, a server starts on its first call; one daemon connection per helper; host exit and record watch on the runtime (kqueue), no extra threads | Lawrence 25, Leo 11 (`agent_tools.rs`); `cmux mcp serve` is cmux-tui (cmux-b6 PL-daemon) | partly fixed 2026-11-11: acpmux's own five servers (secrets, offers, sub-sessions, forum, acpmux) run in one `acpmux tools-mcp` process per chat on a 1-worker runtime with one daemon connection (`tools_mcp.rs`; `cmux mcp serve` starts it once for every upstream naming the same `shared` launch). Still open: the agent host's extra threads |

Further findings (smaller, or app side):

| # | Rule | Finding | Fix | Owner | Status |
|---|---|---|---|---|---|
| 11 | A1 | Per token per connection: the record's params are deep-cloned, `sessionId` and `_meta` set and the line encoded again for every attached connection (`server/mod.rs:946`); `append_at` deep-clones each record for the broadcast. Every connection's fan-out task wakes for every record of every session (one hub broadcast of 8,192, `hub/mod.rs:449`, `server/fanout.rs:10`) | Encode the standard `session/update` line once per record and share it among raw connections; route records to the connections subscribed to that session | Leo (`fanout.rs`), Lawrence 47 (`server/mod.rs`) | open (batch 2) |
| 12 | A1 | Tool calls: `add_canonical_paths` runs `realpath` and one `getattrlist` per path part for every `tool_call`/`tool_call_update` on the agent's reader (`hub/tool_paths.rs:14`, called at `hub/mod.rs:872`) | Cache per (session folder, path), resolve on a blocking thread | Leo (`tool_paths.rs`) | open |
| 13 | A1 | Claude workflow progress re-reads up to 4 MiB of the journal per progress line (`claude_stdio/workflows.rs:17`): quadratic in the run's length | Read from the last offset | Leo, Lawrence (`workflows.rs`) | open |
| 14 | D6 | The pool's RSS cap runs `ps -A` (fork, exec, full table) once per pooled entry every 60 s while the pool is warm (`hub/pool/reaper.rs:23`); the idle reaper re-arms 300 s for every attached chat (`hub/idle.rs`); 6 h and 24 h timers (catalog fetch, harness `--version` probes, upload sweep) | `proc_pidinfo`/`/proc` for the known pids, measured on pool events; arm the idle deadline only when the last client detaches | Lawrence 5 (`reaper.rs`) | open |
| 15 | A2 | The WebSocket handshake runs in each connection's own task (A2 holds: a slow client never blocks another), but `accept_hdr_async` has no deadline after the 5 s peek (`server/mod.rs:489`): a client that stalls mid-upgrade holds a task and a descriptor forever | One handshake deadline | Lawrence, Leo (`server/mod.rs`) | open |
| 16 | D1 | `_acpmux/status` locks each session's child mutex in turn and may wait for a host-pressure sample (`hub/views.rs:423`); close and kill scan the process table and `remove_dir_all` on the worker | Status reads a snapshot; the scans and the delete run off the worker (the purge's delete moved off it in batch 1) | Leo 38 (`views.rs`) | partly (batch 1) |
| 17 | A1 (app) | `AcpmuxPaneSocket` decodes and re-encodes every `session/update` on its inbound queue (`Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AcpmuxRequestIds.swift:94-131`); the main thread JSON-escapes each batch, up to 4 MB, into the bridge script (`AgentPaneTransport.swift:328-350`, `AgentPaneTransportTypes.swift:77-80`); the page parses each frame twice (`webviews/src/agent-session/acpmux/wire.ts:118`, `direct.ts:1703`) and rebuilds the whole snapshot each frame (`direct.ts:3566`, `App.tsx:5921`, about 15 row-wide memos). Swift already coalesces to one main-thread hop per display frame (`AgentPaneFramePacer.swift`) | Pass the checked bytes through; build the batch script off main with raw JSON objects; parse once; a per-row store for the streaming row so the app component does not re-render each frame | Lawrence Chen 19, Leo 9 (Swift); Leo 29 (`App.tsx`), Leo 26 (`direct.ts`) | open (app batch) |
| 18 | D5, D6 (app) | `direct.ts:2535` keeps every token chunk in `this.events` for the attached chat (no cap; a rebuild replays all); the page writes its whole snapshot to `sessionStorage` every 250 ms while streaming (`App.tsx:547-569`); hidden panes keep reconnecting with no end (`direct.ts:1688`) and tick 1 Hz timers (`ActivityLine.tsx`, `WorkingFor.tsx`); each pane open does two libproc scans of every socket of every process (`AcpmuxServerPeer.swift:100-192`) and an extra unix-socket connection | Fold chunks into rows; save on hide or turn end; stop timers and reconnects while hidden; cache the peer check per daemon pid | Leo, Lawrence Chen | open (app batch) |

## Results

Filled from the bench runs (host, macOS, build sha). Light and STRESS side by side; ms, p50 / p95.
The nextest runs time the daemon as the dev profile builds it (acpmux at opt-level 0, its
dependencies at 3), so CPU-bound costs (a summary's build) read high; release numbers come from
`scripts/measure/acpmux-overhead.sh bench=daemon` (exclusive class, queued).

After batch 1 (`8649b1f6f95`, aws-m4pro-1, M4 Pro, macOS 27, nextest dev profile, run twice;
second run in brackets where it differs):

| Op | light (1 chat) | STRESS (27 chats, 16 streaming, 2 clients) | many (88 chats, 72 streaming) | Budget |
|---|---|---|---|---|
| `_acpmux/status` | 0.09 / 0.10 | 0.16 / 0.22 | 0.25 / 0.31 | ok |
| `_acpmux/sessions` | 0.14 / 0.15 | 4.03 / 4.19 | 13.3 / 13.8 | over: O(chats), finding 7 |
| `_acpmux/draft_set` | 0.03 / 0.04 | 0.04 / 0.09 | 0.05 / 0.06 | ok |
| `_acpmux/rename` | 0.15 / 0.18 | 0.26 / 0.33 | 0.33 / 0.38 | ok |
| `_acpmux/attach` (50 records) | 0.72 / 0.76 | 0.89 / 1.04 | 1.07 / 1.15 (max 11.2) | ok |
| `_acpmux/events` (50 records) | 0.52 / 0.54 | 0.77 / 0.89 | 0.82 / 0.86 (max 26.7) | ok |
| prompt to `prompt_accepted` | 0.11 / 0.15 | - | - | ok |
| `session/new` | 37.6 / 40.4 | - | - | over: spawn before reply, finding 6 |
| token to client | 0.32 / 0.41 | 1.14 / 2.33 (app), 1.14 / 2.39 (viewer) | 0.22 / 2.14 [1.99] | STRESS over by 0.3-0.4 ms |
| idle (5 s, 16 live agents, 2 clients) | - | daemon 0 switches, 0 ms CPU; hosts and agents 0, 0 | - | ok |
| processes / threads per chat | - | 54 processes for 27 chats (host + agent each), 108 threads; daemon 28-30 threads | 166 processes, 337 threads; daemon RSS 76 MB, processes 2.1 GB | stand-in agent: real harnesses add their MCP helpers (finding 10) |

Before (`f5e344a64bf`, the same bench without batch 1): queued on the fleet; filled in when it
lands.

## Decisions made here

- Session records, settings files and event logs become best-effort background writes, as the
  lead's daemon decision does for the journal: a crash can lose the last few milliseconds of a
  record; the log stays the source of truth (`catch_up`), and agent host entries are acked only
  once written, so a hosted agent's output is never lost.
- Web-token rotation and peer add/remove keep their synchronous `config.json` save: their callers
  (ssh peers, `cmux host add`) read the file back at once, and they are rare.
- `session/new` (finding 6) is not changed in batch 1: replying before the spawn changes the
  create contract for every client and needs D8 ids end to end.

## Notice to PL-acpmux: new chat typing prewarm (2026-10-27)

Landed 16a6e86a783..f1e15ab50ab (Lawrence 2026-10-26, "warm it up while the person types").
- `pool.hintedPerHarness` (default 1): at most that many hinted entries per harness across
  folders; the newest hint wins (`hub/pool/policy.rs` `cap_hinted`).
- `_acpmux/prewarm` `release: true`: takes the hint back for that harness and cwd, and ends the
  entry unless last-used wants it. It starts nothing, so the trust gate skips it.
- The pane (`webviews/.../newChatPrewarm.ts`) hints on the first typed character of a
  sessionless chat or the New Tab page. It releases after 3 s empty, on a harness or folder
  change, and on pagehide.
- Bench: `scripts/measure/acpmux-overhead.sh --arg=bench=prewarm` (step dfa8f76a94c17cd46da31210,
  cmux-austin-mini-0, Apple M4, macOS 27.0.1, n=6, stand-in model). Enter to first output p50,
  cold -> prewarmed: claude 263.7 -> 105.5 ms, codex 256.8 -> 92.0 ms, opencode 1028.9 -> 343.4 ms;
  pool hits 6/6 each. Typing in 5 folders without sending leaves 1 warm agent per harness
  (claude 212.8 MB, codex 266.8 MB, opencode 220.6 MB). With `before=` the step was killed at
  about 20 minutes twice (steps 741faa1f55b79c53e3f0fb01, 86de6fc13bfbbde592007912).
- Base debt seen: `_acpmux/typing` is in Swift `knownParams` but not in
  `cmux-agent-pane-policy/policy.json`.

## Notice to PL-acpmux: JSON writes use cmux-json JsonSet (2026-10-29)

Landed f6dd9d4d2afc..2ab17f8e245d (panic-free JSON writes; lint (linux) green, run 40937358124).
- New leaf crate `cmux-tui/crates/cmux-json`: `JsonSet::set(key, Value) -> bool`, `set_path`,
  `object_mut`. A null value becomes an object; any other non-object stays unchanged and `set`
  returns `false`. `no_panic::JsonExt` is now `pub use cmux_json::JsonSet as JsonExt`.
- 362 acpmux `v["key"] = x` writes moved to `v.set("key", x)` (`set_path` for nested keys);
  also `hub/fallback_start.rs` (failover note) and `session_scope.rs` (`without_swap` uses
  `pair.get(1)`; its test passes the systemctl path by value).
- The panic ratchet has no slack: acpmux `indexing_slicing` 1021 -> 697. A new `v["k"] = x` or
  slice index turns lint (linux) red. Use `v.set("k", x)` or `get_mut` in new code.

## Notice to PL-acpmux: Windows daemon start and the prompt-path stack (2026-10-29)

Landed 04bb1db58d91..5a5ea9f488f2 (a837, red Rust tests on base; test (windows) green, run 40954644050).
- Windows daemon start: since #27216, `daemon::run` called
  `retain_own_machine_consent_requirement`, which resolves the OS account home first. On
  Windows that lookup always fails, so every daemon exited "OS account home unavailable" before
  its ready line (10 of 13 `windows_daemon` tests). It now resolves the account-wide authority
  only when this daemon's own state holds `machine-credential.json` or `consent.json`
  (`machine_consent::has_own_requirement`, `cli/cloud_join.rs`).
- Prompt-path stack: #27484 put a second `child_for_since` and the fallback route checks inline
  in the prompt future (`hub/turns.rs`). A debug daemon overflowed its 2 MiB tokio worker stack on
  the first prompt ("fatal runtime error: stack overflow"; 9 `durable_agents` mdm-off tests and
  `repeated_transcript_construction_has_bounded_peak_memory` saw "daemon closed the socket").
  Those starts, `back_from_fallback` and `route_refusal` are now `Box::pin`ned, like
  `reach_or_start` in `lifecycle.rs`. Keep new awaits on that path boxed.

## Notice to PL-acpmux: test (linux) reds on base fixed (2026-10-29)

a839, test (linux) green on run 40985398560. Product fixes in acpmux:
- `hub/turns.rs`: since #27170 a Stop before a retry's or continuation's turn starts gave the
  generic "stopped before this prompt reached the agent"; a prompt with `after_turn` now gets the
  `auto_resume.stopped` refusal (`retry.stopped`) again.
- `hub/own_host.rs`: #27018's early refusal for a key under a peer's name said
  `no local session with the id …`, which told a peer this host's peer names and broke the
  `no session matches` withdraw check in cmux-tui-core. It says `no session matches …` again;
  routing is unchanged (old text still matched in `cli/run/launch.rs` for skewed daemons).
- `cli/run/standard.rs`: #27255 sent a bare `@` (the caller's own session) to team messaging;
  only `@name` goes there now.
- `hub/turn_cap.rs` tests are `cfg(unix)` (mkfifo); 12 new `v["k"] = x` / index / slice hits from
  #26447, #27512, #26108 use `set`/`get` (indexing_slicing back to 697).
Test-only: fake agent sends `totalTokens` (#27132), session_pool expects a crashed daemon's
pooled host to end itself (c7e99bd), remote_guard_modes expects the VM-boundary ambiguity
refusal (#26276), agent_tools and tailnet_embedded_logout use the hermetic helper.

## Notice to PL-acpmux: chat guidance and the person's skills (2026-11-05)

Design: [agent-guidance-DESIGN.md](agent-guidance-DESIGN.md). What changed in acpmux:
- `agent_guidance.rs` (new): cmux's built-in chat guidance (plan list, side sessions, session
  links, closing recap, editing cmux live) and the person's skills from `~/.config/cmux/skills`.
- First-turn context: a new part `cmux-guidance` (`context_inventory::snapshot_for`, sent as
  `<cmux-guidance-context>`), beside the default/user/project rule, never replacing it. Claude
  Code gets a short pointer to the skill; Codex and other harnesses get the compact guidance and
  an index of the person's skills. Fresh forks get it too (`hub/fork.rs`).
- Skills: `cmux:cmux-chat` joins `SKILL_FILES`; the person's skills are a second session plugin,
  `cmux-user`, written per content hash under `agent-tools/user-<hash>` (regular files only) and
  passed as a second `--plugin-dir` (`AgentTools::user_plugin_dir`).
- Settings `agents.guidance.{claude,codex,otherAgents,userSkills}` (default on, user-only), read
  when a chat is created. The test fakes treat `<cmux-guidance-context>` as hidden guidance.

## Notice to PL-acpmux: Claude chats start in Auto, and a set_mode answer keeps the mode option (2026-11-06)

Landed on feat-cmux-next as `fc0f7c63..4de1fcdf` (a1022; red test first, `787bd5f5`). The user
asked for it: workers stuck in Manual were "a huge blocker". What changed in acpmux:
- `claude_stdio::OWN_MODE` (new, `"auto"`): the mode a Claude chat starts in when acpmux sets
  no other. Before, the fallback was `default` (Manual), and every tool call then waited on the
  person. That fallback was used at the `standard` start level ("Harness Default"), for pooled
  chats (`hub/pool/start.rs`), for chats with no recorded mode (`hub/lifecycle.rs`), and in
  `spawn_plan` when Claude Code cannot take bypassPermissions (as root without a sandbox). Not
  changed: a Web start is Manual until the remote guard settles it, and a resumed full-access
  chat with `sessions.allowFullAccess` off goes back to Manual (`resumable_mode(.., "default",
  ..)`). Chief's turn preset and a person's preset now start in Auto, not Manual
  (`tests/start_mode.rs`).
- `Hub::may_move_without_person` (`hub/start_mode.rs`, called from `hub/person.rs` where
  `is_start_full_access` was): a running chat may move to Auto without the person when it is a
  Claude chat (family `claude`, or a profile that offers all of Claude Code's modes), its start
  level is `fullAccess` or `standard`, it has no policy narrower than approve-all, and it is not
  a Web start. Under `ask` Auto still needs the person, and every other mode that does not ask
  (`acceptEdits`, `dontAsk`) does too. `agents.defaultPermissionMode` stays user-only.
- `hub/turns.rs`, `session/set_mode` answer: the hub now keeps the `configOptions` Claude Code
  returns as well as `currentModeId`. Before, the chat's `mode` option kept showing its start
  mode after a switch. Starting in Manual hid this
  (`tests/hub_integration/fork_before.rs`).
- Tests: `tests/person_auto_start.rs` (two new), `tests/start_mode.rs` (now expects Auto, and an
  agent's switch to Auto is allowed while `acceptEdits` is refused). Full Linux suite: the 10
  failures it shows also fail on the base tip by itself (cross_host_send_cli,
  hermetic_daemon_guard, request_stack, send_async x2, tool_inventory, plus cmux-tui
  cli/snapshot/terminal_host_recovery), so they are not from this change.
- Open for the owner: whether the Settings choice "Harness Default" should be renamed for Claude
  (it now means Auto), and whether Codex needs a similar "own mode" fallback.

## Notice to PL-acpmux: a Claude Code subagent's MCP calls and task ends route to it; agents drop cmux-tui plugin folders (2026-11-08)

1. W5-M, #38952 (merged `8c39afa3`), and its follow-up PR `acpmux-subagent-bg-end` (this
   notice's PR). A Claude Code subagent that reaches acpmux through MCP tools now gets the
   replies and task ends it asked for, not its lead's chat. What changed in acpmux:
   - `subagent_call.rs` (new): `<home>/run/subagent-calls/<session>/<tool_use_id>.json` =
     `{id, type}`. Claude Code puts one tool use id in the hook input and in the MCP request
     (`_meta["claudecode/toolUseId"]`); acpmux's PreToolUse hook writes the record
     (`bg_hook.rs` `MCP_CALLS`), PostToolUse / PostToolUseFailure / SubagentStop and a session
     close remove it. cmux's MCP proxy passes that one `_meta` key upstream, for direct calls and
     inside `cmux_exec`.
   - `agent_tools.rs` `bg_hooks()`: new MCP PreToolUse and PostToolUseFailure entries.
     PostToolUse, PostToolUseFailure, SubagentStop and the MCP PreToolUse run through a shell
     filter (`subagent_hook_command`): the binary starts only when the input names `agent_id`.
     The Bash PreToolUse entry is unchanged.
   - `acpmux_mcp.rs`, `acpmux_mcp_send.rs`: MCP `send` names the subagent (`PromptId.subagent`).
     `bg_start` and `run_wait` pass `callerSubagent`; `Hub::bg_start` takes it, sets
     `ACPMUX_CALLER_SUBAGENT` in the task env and keeps it in `bg_run::Spec` / `Record`
     (`subagent`).
   - `hub/bg_notify.rs`: such a task's end is left for the subagent with the lane-report rule
     (`Hub::subagent_notice_leave`, shared with `lane_report_to_subagent`), handed over after its
     next Bash or acpmux MCP call, marked sent once left. One it never took goes to the chat at
     the sweep, with `forSubagent` and "This task end is for your TYPE subagent ID".
   - `cli/sender.rs`: the subagent `sending as` line, English and Japanese by locale env.
   - Not covered: cmux workflow scripts (no tool use id) and sends handed to the send relay.
     Known limits: delivery waits for the subagent's next Bash or acpmux MCP call; a subagent
     that ends with no SubagentStop keeps its notices until no subagent of the lead runs.
2. W5-N, #38967 (open when written; the acpmux part is in its fix commit). `agent/command.rs`
   and new `agent_tools/claude_plugin_dirs.rs`: a local agent no longer inherits cmux-tui plugin
   folders (by place or manifest) in `CLAUDE_CODE_PLUGIN_DIRS` from a daemon started in a
   cmux-tui pane. Other folders and a profile's own value stay; a remote harness base is not
   touched. Before, such an agent loaded the pane's plugin and reported into that pane.

## Notice to PL-acpmux: an old or unproven acpmux CLI is never the person (2026-11-08)

Security item from bench round 4 (tui-parity A5 defect 1, owner W5-S). An agent's Bash ran the
user's old `~/.local/bin/acpmux` 0.1.0, which sends no caller token, and `owner_terminal`
(`server/requests.rs`) recorded its send as `origin: {actor: "person", verified: true}`. What
changed, with no process scanning (`plans/cmux-next/pty-holder.md` section 4):
- `src/cli_caller.rs` (new): from caller protocol 1 the CLI declares at `initialize`
  (`_meta.acpmux.callerProtocol`, `callerKind`) whether it runs in an acpmux session's
  environment (`agent`: `ACPMUX_SESSION_ID` or `ACPMUX_SESSION_TOKEN` set) or not (`terminal`).
  `Conn::bind_person` keeps the declaration of a first unix `initialize`.
- `owner_terminal` now needs `Conn::may_be_owner_terminal`: a `terminal` declaration, or a
  client that is no acpmux CLI and declares nothing (scripts, other tools: the rule before). An
  `acpmux-cli` with no caller protocol (every older CLI) and an `agent` declaration whose token
  proved nothing are `unverified`; an old CLI is named in `claimed.client` ("acpmux-cli 0.1.0").
- `Conn::agent_side` replaces `caller || unproven_caller` at the person-only checks (inbox
  read/reply of another chat, turn cap, `waitStart`, person presence). An old CLI refused the
  turn cap gets `caller.old_client` with the daemon's version and which CLI to run.
- The outbox keeps it (`Delivery::not_terminal`): a kept send replays with an agent
  declaration, so it is no owner's terminal send either (as `unproven_caller`, #38260 F1).
- Each session's harness gets `ACPMUX_BIN` (`agent/command.rs`), one absolute path that runs the
  daemon's own acpmux CLI (`cli_caller::own_bin`, `bin_choice`); a profile cannot set it.
  Standalone it is the executable, without Linux's ` (deleted)` (N4). Under cmux (`<cmux> acp
  daemon run`, review 2 B1: the executable alone named cmux, whose `send` is cmux's own verb) it is
  the `acpmux` alias beside cmux when that is the same file (cmux-tui runs acpmux when argv0 is
  `acpmux`; the alias's own path), else `<acpmux home>/bin/acpmux`, a wrapper script the daemon
  writes (0700, atomic, again only when its text changes): `exec '<cmux>' 'acp' "$@"`. The guide
  and the old-client refusal say to run `"$ACPMUX_BIN" send ...`.
- Limits: a declaration is a claim of the same user's process. It closes the accident (an agent
  that runs an old or foreign CLI), not a forgery, as the trust boundary in `owner_terminal`
  says. A person who runs an old CLI at their terminal is now unverified until they update.
- Tests: `tests/caller_declared_cli.rs` (real binary and a raw old client; red first).
- After review (claude-17-review-w5s, BLOCK at 2131886f): the same rule now holds for team
  messaging (`server/team.rs`: send, inbox and `may_read`), the person's standalone workflow runs
  (`server/workflow_runs.rs`: list, check, pause, start) and another chat's inbox, through
  `Conn::unproven_agent` (no proven session, and maybe an agent behind it). An old CLI that proved
  no session gets the one `caller.old_client` refusal everywhere (`Conn::refusal`); a proven agent
  on an old CLI is refused as any agent. `acpmux stdio` adds the caller declaration and, in a
  session, the caller token to the editor's `initialize` (`cli/stdio.rs` `declare_caller`).
- The owner control of the test sends with the CLI's terminal hello: on the macOS runner, which
  runs below a harness, the CLI names that harness (`sender_harness.rs`) and its send is no
  person's. The daemon rule is the same on both systems.
- N5 (an owner started from an agent's shell keeps `ACPMUX_SESSION_TOKEN`, so the person's CLI in
  its terminals declares `agent`): fixed by W5-R #39027 (`startup_env.rs` drops every
  `ACPMUX_SESSION_*`), not duplicated here.
- Decision for PL-acpmux (review N6): an `owner_terminal` send is still stamped
  `origin {actor: person, verified: true}` (`prompt_provenance.rs` `marked`), though nothing proves
  it: same-uid socket trust and the client's own declaration only. An agent that types into the
  person's terminal, or a raw client that declares `terminal`, makes the same record. Proposal:
  stamp `verified: false, basis: "same_uid_socket"` for it, and keep `verified: true` for the
  proven person (`hub/person.rs`). PL-acpmux decides; W5-S did not change it.
- Follow-ups, not in this change: `acpmux-move` and `acpmux-transfer` raw clients declare
  nothing (N8; they send no prompt as the person today). N4 (the ` (deleted)` path) is fixed by
  `bin_choice` above.
- Notice (review 2 of #39020, not changed here): mesh controls (`server/mesh_control_send.rs:76`
  and the mesh lifecycle enqueue) still send with this daemon's identity for any local connection
  with no caller, an unproven agent included. It is older code and never was a person-only check
  (proven agents use it under their own name), but it is the same class as review 1's B1. Proposed
  follow-up: `conn.unproven_agent()` -> `conn.refusal("mesh controls", ...)`.

## Notice to PL-acpmux: a no-wait question's reply goes back to its asker (2026-11-08)

From bench round 4 (tui-parity A5 defect 2, owner W5-S). A subagent sent `--no-wait --class
question` to a session it did not start; the reply reached no one, and the receiver's notice said
the subagent was "waiting for it" (the outbox's delivery keeps a request open, so
`answer.receiver_count() > 0` was true). What changed:
- `PromptOptions::reply_reader` (new): the connection's end watch of a caller that reads the reply
  (`readsReply` or `wakeOrFail`, `server/requests.rs`); the inbox `Item` keeps it (`reader`).
  `inbox::reader_waits` needs it, so "waiting for it" is said only of a caller that waits.
- `hub/question_replies.rs` (new): when a notice that carried a question or block from a session
  ends and no caller reads its reply, the receiver's turn reports to
  the asker as a lane report (`lane_capture_reply`, `lane_report_to_parent`), or to the asking
  subagent's notice folder (`lane_report_to_subagent(.., question: true)`); a sweep hands an
  untaken one to the lead through `question_reply_deliver`, not `lane_deliver` (no lane link).
  A steered notice reports at the end of the turn it went into (`Inbox::replies_due`, by turn id).
- The receiver's notice says "End your turn with your answer: acpmux sends this turn's reply to
  X when it ends". Guide table row added.
- Limits: replies due at a turn end are memory only (a daemon restart drops them); one report per
  asker and subagent per notice; an asker on another machine gets no reply (local sessions only).
- Tests: `tests/question_replies.rs` (red first).
- Review of #39055 (BLOCK at f051c4be, lead decisions):
  - B1, the asker: `question_replies::asker_of` takes it only from the daemon-bound sender, the
    `fromSessionId` of a verified `session_message` (a kind only the daemon writes) or of a
    verified provenance whose `from` names that same session. `Item::asker` keeps it. A forged
    `from: <victim>` routes no reply (the victim got a hub-made `lane_report` turn before).
    `inbox::controls` and the transcript still read `from` as before (not changed here).
  - B2, the turn: `ReplyDue` carries the prompt id and, once known, the turn id. It is due under
    the prompt (its own, or the notice) until that prompt's turn starts (`turns.rs`, after every
    refusal; joined digest parts too) or its steer is written (`steer_end.rs`); only that turn's
    end sends it (`inbox_turn_ended(session, turn_id, turn, started)`), captured with `started`.
    A prompt that reached no turn drops it (`PendingReply` guard; `question_replies_settled` at
    a notice's end), and so does a steer refused or taken back unread after a Stop, also when it
    was tied to the turn it was written into. At most 64 due per session.
  - Also: the lane-link parent gets no question reply on the inbox path either; a caller still
    reading the reply on its send gets no report; a dropped reply is logged at debug; the MCP
    `send` tool says a question or block's answer comes back as a report.
  - Tests: `w5s_a_forged_from_routes_no_reply_to_the_session_it_names` and
    `hub/question_replies_tests.rs` (red first each), `w5s_a_waited_question_gets_its_reply_on_the_
    call_and_no_report`, `w5s_a_question_steered_into_a_running_turn_reports_at_that_turns_end`.

## Notice to PL-acpmux: CLI friction from bench round 4 (2026-11-08)

From tui-parity bench round 4, friction 6-10 (owner W5-S). CLI only; no daemon change.
- Policy note (`question_answer.rs` `app_allow_note`): a chat on a daemon default of ask,
  approve-reads or approve-edits, in a mode that runs every tool unasked
  (`web_modes::runs_everything_unasked`, keyed by the harness's mode family: Claude
  `bypassPermissions`, Codex `agent-full-access`), said it "asks before some tools run". It does
  not (chats start in full access, `hub/policy_gate.rs`). The note now says so and gives `acpmux
  session set NAME policy=P`; Japanese for a Japanese locale. The other non-asking modes
  (`acceptEdits`, `dontAsk`, `auto`, Codex `read-only` and `agent`, opencode `build`, which
  still asks outside the project, for `*.env` and for repeated calls) and a mode of the same
  name in another harness keep the asking note: they still ask for or deny some tools, and the
  default answers those (review of #39057). Not a refusal: W5-L's rule
  refuses a chat's own unenforceable policy, and a default is not the chat's own.
- Host warning (`cli/host_budget.rs`): once per caller (session or person) and host per 10
  minutes, kept in `ACPMUX_HOME/host-warnings` (one file per caller and host, named by a stable
  FNV-1a hash; only that folder is made, 0700, never a missing home); `--json` prints none, as
  before.
- `ls --fields` / `session info --fields --json` (`cli/select.rs` `project_fields`): a selected
  field the record lacks is null, not dropped. `startedBy` is not added: the creator is
  `createdBy`, and `subsession.startedBy` is a sub-session's parent (flagged to the lead).
- Guide: a complete private-daemon recipe (unset every `ACPMUX_*` and `CLAUDE_CODE_MESSAGING_*`,
  an absolute acpmux path, `defaults claude prefer=claude-pool,claude` for a new home).

## Notice to PL-acpmux: the Chief reads an agent's ACPMUX_BIN wrapper (2026-11-09)

F3 of #39020 (owner W5-S), PR #39552. An agent's `ACPMUX_BIN` can be acpmux's wrapper script
(`cli_caller::bin_choice`, `BinChoice::Wrapper`: a host prefix with no `acpmux` alias). A Chief
started from that agent's shell inherits it, and its socket peer check compared the daemon with
the script. `optchat-chief` `acpmux_wrapper.rs` now reads the exact wrapper shape and checks the
peer against the binary it runs. The wrapper text is now a contract: a change to its shape in
`cli_caller.rs` must change `acpmux_wrapper.rs` too (the `BinChoice::Wrapper` doc says so).
Next (F3b): the Swift app's `ACPMUX_BIN` override and `mux/host` `acpmux-daemon.ts` must not
take the wrapper as the daemon binary either.

## Notice to PL-acpmux: terminal children say TERM_PROGRAM=cmux; acpmux launches keep ghostty (2026-11-12)

- cmux terminals now say `TERM_PROGRAM=cmux` with cmux's `TERM_PROGRAM_VERSION`
  (`cmux_pty::TERMINAL_IDENTITY`, replacing `UNSET_IN_TERMINAL_CHILDREN`).
- In acpmux only a doc comment changed: `cli/cli_agent.rs` `attach_tty` now names
  `TERMINAL_IDENTITY`. That protocol-adapter PTY still sets no terminal identity.
- The acpmux daemon launches on Cloud (`web/services/vms/drivers/acpmuxPersonKey.ts`,
  `backend/apps/api/src/cloud-acpmux-guest.ts`) are unchanged: `TERM_PROGRAM=ghostty` and the
  baked Ghostty version. Agents keep the Ghostty identity, matching the `claude`/`codex` wrappers
  in cmux-tui (`agent_terminal_identity.rs`): Claude Code and Codex key notifications, links and
  the progress bar on `ghostty`, and a Ghostty version turns their copy-on-select off (cmux#22585).
- Nothing needed from you unless an acpmux path starts a person-facing terminal; that one must
  call `PtyCommand::terminal_identity()`.

## Notice to PL-acpmux: Codex provider catalogs and speed changes (2026-11-20)

The live probe uses the native bridge profile’s executable, global arguments and environment. The bridge selects the configured provider on its own connection and reads the remaining model pages before validating tiers. The CLI regression `running_chat_uses_its_own_providers_later_model_page` exercises two profiles sharing one executable. `cli_changes_codex_speed_without_switching_model` alternates the tier ten times and checks the model on each answer.
