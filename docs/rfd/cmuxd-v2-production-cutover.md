# RFD: `cmuxd` v2 — Production Cutover & `CmuxNextApp` Parity Contract

- **Project:** Linear `P-CMUX-18` (Phase 2 Production Cutover)
- **Branch:** `feat-cmuxd-v2` (rebased onto `origin/feat-cmux-next`)
- **Status:** In Progress (`M1 -> M5`)
- **Hard Rule:** **ZERO silent fallback to v1** (`cmux` / `cmux-tui` / `acpmux`). When v2 is active (default on `feat-cmuxd-v2` after cutover; `CMUX_NEXT_DAEMON_V1=1` is the sole explicit A/B opt-out), every open terminal and every open agent chat runs directly on `cmuxd`.

---

## 1. Unified Single-Daemon Architecture

`cmuxd` v2 replaces **both** v1 daemons (`cmux-tui` and `acpmux`) with a **single unified microkernel daemon process** (`cmuxd`) backed by crash-safe durable storage and speaking three clean protocol surfaces over the same runtime:

| Surface | Transport | Consumers |
| --- | --- | --- |
| **Native v2 RPC + Stream** | Local Unix `0600` socket (macOS/Linux) / Named Pipe (Windows) + Noise XX TCP (`cmuxd-net`) | `cmuxd-cli`, remote Noise XX clients, native v2 tests |
| **App Control + Terminal Attach Seam** | Local Unix `0600` socket (`--session <S> --json server ensure`), NDJSON (`cmd` v12 + `cmux.protocol/2`) + binary `0xFF` `attach-frames-v1` | `CmuxNextDaemon` (`DaemonLauncher`, `DaemonConnection`, `TerminalAttachment`) → `CmuxNextTerminal` (Metal `libghostty`) |
| **Agent JSON-RPC 2.0 Seam** | Local Unix `0600` socket (`ACPMUX_SOCKET`) + loopback RFC 6455 WebSocket (`ws://127.0.0.1:<ephemeral>/`, Bearer token + Origin check, `--ready-fd 3`) | `CmuxNextAgentPane` (`AcpmuxDaemonLauncher`, `AgentPaneTransport`, `AcpmuxPaneSocket`, `AcpmuxApprovalAnswerer`), `ChatsFeed`, `AgentTurnStateFeed`, `webviews/src/agent-session` |

### Single-Process Coalescing (`cmuxd` PID Sharing)
- `CmuxNextDaemon` invokes `cmuxd --session <S> --json server ensure ...` (detaching one `cmuxd` process and returning `{status, session, socket, pid, generation}`).
- `CmuxNextAgentPane` invokes `cmuxd daemon run --ready-fd 3 [--person-key-fd 4] ...` with `ACPMUX_HOME` and `ACPMUX_SOCKET`.
- When a `cmuxd` instance for the app session is already running (discovered via `CMUX_NEXT_DAEMON_V2_CONTROL_SOCKET` / session marker), `cmuxd daemon run` asks that running `cmuxd` via internal RPC (`acp.ensure_endpoint`) to bind `ACPMUX_SOCKET` + loopback WebSocket and write the ready line to fd 3 — so **one single `cmuxd` PID** serves every terminal AND every chat! If invoked standalone, `cmuxd daemon run` runs the full unified daemon directly.

---

## 2. Exact `CmuxNextApp` Protocol Parity Contract

### 2.1 Handshake & Capabilities (`CmuxNextDaemon`)
- `DaemonHandshake` validates `identify` via `cmux-daemon-conn-core::handshake::verdict`:
  - Required fields: `app: "cmux-tui"` (wire compatibility key validated by `HandshakeVerdict`), `daemon: "cmuxd"`, `daemon_engine: "cmuxd-v2"`, `version`, `protocol: 12`, `min_protocol: 12`, `session`, `pid`, `registry_id` (stable durable UUID), `generation` (UUID per daemon boot), `workspace_revision`, `lifecycle_ready: true`, `cli_path`.
  - **All 7 required capabilities** (`cmux-tui/spec/gui-capabilities.json`):
    - `workspace-registry-v1`, `viewport-splits-v1`, `viewport-column-resize-v1`, `layout-undo-v1`, `view-attachment-lease-v1`, `view-attachment-detach-v1`, `attach-initial-size`.
  - **Production optional capabilities advertised & implemented**:
    - `attach-frames-v1` (binary `0xFF` 16-byte header + raw PTY payload)
    - `shared-sizing-v1`, `attach-visibility-v1`, `subscribe-scroll-on-attach-v1`
    - `conversation-tabs-v1`, `agent-session-tabs-v1`, `conversation-tab-split-v1`, `page-tabs-v1`
    - `terminal-env-v1`, `terminal-placement-env-v1`, `terminal-shell-args-v1`, `terminal-frontend-shell-integration-v1`
    - `split-client-keys-v1`, `split-client-split-id-v1`, `split-before-v1`, `split-around-v1`
    - `batch-close-v1`, `close-reason-v1`, `close-workspace-if-empty-v1`, `terminal-reap-v1`, `terminal-reaper-active-v1`
    - `notification-source-v1`, `notification-ack-v1`, `terminal-last-command-v1`, `tab-restart-v1`
    - `workspace-metadata-v1`, `tab-metadata-v1`, `session-identity-v1`, `tree-selection-deltas-v1`
- Handshake sequence handled seamlessly: `identify` → `client-hello` (optional HMAC install-key proof returning `verified: true, user_origin_allowed: true`) → `set-client-info` → `subscribe` (`tree_events: "deltas"`).

### 2.2 Workspace, Screen, Pane, Tab & Terminal RPCs (`CmuxNextDaemon` + `CmuxNextTerminal`)
- **Tree & Layout**: `get-tree`, `list-workspaces`, `create-workspace`, `rename-workspace`, `focus-workspace`, `close-workspace`, `set-workspace-metadata`, `new-screen`, `focus-screen`, `close-screen`, `split`, `new-pane`, `new-pane-right`, `focus-pane`, `close-pane`, `resize-split`, `set-column-widths`, `swap-pane`, `undo-layout`, `redo-layout`.
- **Tabs (Terminal, Conversation/Agent, Page)**: `new-tab`, `new-conversation-tab`, `bind-conversation-tab-session`, `focus-tab`, `select-tab`, `rename-tab`, `close-surface`, `close-tabs`, `reopen-closed-tab`, `move-tab`, `reorder-tabs`, `restart-tab`.
- **Per-Surface Terminal Attach (`TerminalAttachment` ↔ `cmuxd-term`)**:
  - Dedicated Unix socket connection per surface: `identify` → `set-client-info` (`attach-frames-v1`) → `attach-surface` (`{surface, cols, rows, mode: "bytes"}`) returning `{lease, participant, size_state}` + initial `vt-state` replay (`replay` base64 VT state / scrollback) + continuous live PTY output via binary `0xFF` `attach-frames-v1` frames (or JSON `output` fallback when client doesn't advertise `attach-frames-v1`).
  - Input & sizing: `send` (`{surface, bytes (base64) | text, no_reply}`), `send-key`, `resize-attached-view` (`{surface, lease, cols, rows}` → `{accepted: true, outcome: "applied"}`), `resize-surface`, `set-client-sizing`, `set-size-counts`, `set-attach-visibility`, `detach-attached-view`, `set-default-colors`.
  - Queries & metadata: `read-screen`, `read-scrollback`, `terminal-find`, `clear-history`, `terminal-last-command`, `list-notifications`, `ack-tab-notifications`, `terminal-clipboard-subscribe`, `terminal-clipboard-reply`, `create-terminal`, `close-terminal`, `set-terminal-keep`, `shutdown-daemon`.
- **Server-Pushed Control Events**: `tree-changed`, `selection-changed`, `title-changed`, `tab-changed`, `surface-resized`, `surface-exited`, `notification` (OSC 9/777/99), `bell`, `terminal-clipboard-read` (OSC 52 `?`).

### 2.3 Agent Chat & Feed RPCs (`CmuxNextAgentPane`, `ChatsFeed`, `AgentTurnStateFeed`, `webviews/src/agent-session`)
Spoken over **both** Unix socket NDJSON JSON-RPC 2.0 and loopback WebSocket (`Authorization: Bearer <token>`, `Origin: cmux-agent://pane`, `<ACPMUX_HOME>/run/localapp.token` accepted in `initialize._meta.acpmux.localAppToken`):
- **Handshake & Status**: `initialize`, `_acpmux/status`, `_acpmux/defaults`, `_acpmux/chat_settings`, `_acpmux/harnesses`, `_acpmux/models`, `catalog.get`, `catalog.refresh`, `_acpmux/person_prove`, `_acpmux/person_enroll`, `_acpmux/person_holds`, `_acpmux/start_mode`, `_acpmux/prewarm`, `_acpmux/shutdown`.
- **Session Lifecycle & Prompting**: `session/new` (stamping `_meta.acpmux.workspaceId`, harness `claude` / `codex` / `acp`), `_acpmux/attach` (gapless `afterSeq` replay + live subscription), `_acpmux/detach`, `_acpmux/events`, `_acpmux/info`, `_acpmux/history`, `_acpmux/native_history`, `_acpmux/view`, `_acpmux/seen`, `_acpmux/typing`, `session/prompt` (multi-turn + mid-turn steer/queue), `session/cancel` (JSON-RPC notification), `session/set_model`, `session/set_mode`, `session/set_config_option` (effort/thinking/fast), `_acpmux/rename`, `_acpmux/archive`, `_acpmux/kill`, `_acpmux/workspace_purge`, `_acpmux/draft_get`, `_acpmux/draft_set`, `_acpmux/retry`.
- **Interactive Tool Permissions**:
  - Push `_acpmux/permission_pending` + `_acpmux/event` (`kind: "permission_request"`).
  - RPC `_acpmux/permission_respond` (`allow_once` / `allow_always` / `reject_once`), `_acpmux/permission_groups`, `_acpmux/permission_group_respond`, `_acpmux/permission_chat_revoke`, `acp.trust.get`, `acp.trust.set`.
- **Feeds & Device-Wide Chat Index (`ChatsFeed` + `AgentTurnStateFeed`)**:
  - `_acpmux/watch`, `_acpmux/sessions`, `_acpmux/resolve`, `_acpmux/usage`
  - `_acpmux/chats_watch`, `_acpmux/chats_window`, `_acpmux/chats_window_close`, `_acpmux/chats`, `_acpmux/chats_search`, `_acpmux/chat_projects`, `_acpmux/chat_roots`, `_acpmux/chat_open`, `_acpmux/chat_resolve`, `_acpmux/chat_transcript`, `_acpmux/chat_transcript_find`, `_acpmux/chat_transcript_page`.
- **Push Notifications**: `_acpmux/event`, `session/update`, `_acpmux/session_changed`, `_acpmux/session_patch`, `_acpmux/permission_pending`, `_acpmux/chat_changed`, `_acpmux/chats_window_changed`, `_acpmux/presence`, `_acpmux/prompt_accepted`, `_acpmux/harnesses_changed`.

---

## 3. Durable Crash-Safe Storage Design

Zero C/FFI dependencies (`rusqlite` avoided to keep cold builds fast and Windows/Linux/macOS cross-builds 100% self-contained). All state under `<state_dir>`:
1. **Kernel Layout Store (`kernel.snapshot.json` + `kernel.journal.ndjson`)**:
   - Every committed `EventRecord` appended as NDJSON + `sync_data()`.
   - Automatic atomic compaction (`kernel.snapshot.json.tmp` → `sync_all()` → `rename()` → truncate journal) every 512 events and on clean shutdown.
   - Crash recovery tolerates an incomplete trailing line after `SIGKILL` without losing a single committed event before it.
2. **Agent Chat & Transcript Store (`agents/sessions.snapshot.json` + `agents/sessions.journal.ndjson` + `agents/transcripts/<session_id>.ndjson`)**:
   - Persists full `AgentSessionRecord` (id, kind, title, cwd, model, effort, permission_mode, external_session_id for Claude `--resume` / Codex `threadId` / ACP `sessionId`, workspace_id, tab_id, archived, timestamps, token/cost totals, preview, head_seq).
   - Persists every `TranscriptEntry` per session in append-only fsynced NDJSON with partial-trailing-line tolerance.
   - Rebuilds an in-memory lowercase trigram/token search index across titles, cwds, and transcript text on boot (`< 5 ms`) and updates incrementally on every mutation.

---

## 4. Production Terminal & Agent Subsystems

- **Terminal (`cmuxd-term`)**:
  - **macOS & Linux**: Real **`ghostty-vt`** (`Terminal` + `RenderState` + `Callbacks`) strictly isolated inside `cmuxd-term` behind `TerminalScreen`, with `10 MiB` byte-based scrollback budget, styled cell grids, dirty-row deltas, real cursor, alt-screen/mouse/bracketed-paste/kitty-keyboard modes, OSC 0/2/7/9/52/133/777 extraction, `on_pty_write` query answering, and bounded 4-pane 50 MB flood backpressure without OOM or RPC starvation (`status < 5 ms`).
  - **Windows**: Real **Win32 ConPTY** (`CreatePseudoConsole`, `ResizePseudoConsole`, `ClosePseudoConsole`, `PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE`, `CreateProcessW`, plus Win32 **Job Object** `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` for zero-orphan cleanup) + tokio Named Pipes (`cmuxd-net`).
- **Agents (`cmuxd-agent`)**:
  - **Claude Code**: Persistent `claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --replay-user-messages --permission-prompt-tool stdio [--resume <sid>]`, bidirectional `control_request`/`control_response` (`can_use_tool` with `allow_once` / `allow_session` / `deny`, `interrupt`, `set_model`, `set_permission_mode`, `apply_flag_settings`, `--mcp-config`), streaming thinking/text/tool_use/tool_result/usage/cost/error + stderr capture.
  - **Codex**: Persistent `codex app-server` JSON-RPC 2.0 (`initialize` → `initialized`, `thread/start`, `thread/resume`, `turn/start`, `turn/interrupt`, `turn/steer`, real `item/commandExecution/requestApproval` & `item/fileChange/requestApproval` & `item/permissions/requestApproval` round-trips, structured reasoning/text/diff/usage events, sandbox policies).
  - **ACP stdio**: Sequential `initialize` → `session/new` (capturing the agent's returned `sessionId`!) / `session/load` → `session/prompt` / `session/cancel` on a persistent child process, `session/request_permission` round-trip, `fs/read_text_file` & `fs/write_text_file` callbacks, stderr surfacing.
  - **Process & Sandbox Hygiene**: Isolated process groups (`setsid`/`process_group(0)`), graceful `SIGTERM` → `SIGKILL` group teardown, optional macOS `sandbox-exec` Seatbelt / Linux `bwrap` / Windows Job Object isolation.

---

## 5. Hard Budgets & CI Enforcement (`cmuxd-lint` + `arch-ratchet`)

| Guard | Limit | Enforced By |
| --- | --- | --- |
| Total prod Rust LOC (`cmuxd/crates/*/src`) | `<= 35,000` (hard fail `> 40,000`) | `cmuxd-lint` |
| Max prod LOC per crate | `<= 8,000` | `cmuxd-lint` |
| Max lines per `.rs` file | `<= 600` | `cmuxd-lint` |
| Inline `#[cfg(test)]` / `*_tests.rs` in `src/` | `0` | `cmuxd-lint` |
| `unwrap()` / `expect()` in prod daemon `src/` | `0` | `cmuxd-lint` |
| `clap` / `syn` in `cmuxd-proto` / `ghostty-vt` leak | `0` | `cmuxd-lint` |
| Duplicate major versions in `cmuxd/Cargo.lock` (direct runtime graph) | `0` | `cmuxd-lint` |
| `CmuxNextApp/` physical Swift line growth | `0` lines | `arch-ratchet` |
| Cold clean build (`cmuxd` + `cmuxd-cli` + `ghostty-vt`, cached archive) | `<= 35s` (warm `<= 5s`, RSS `<= 2.5 GiB`) | Azure Cobalt 200 |
| Stripped macOS ARM64 `cmuxd` + `cmuxd-cli` combined size | `<= 15 MiB` | Azure Cobalt 200 |
| Live idle RSS (10 terminals + 5 idle chats) | `<= 35 MiB` (`p50 < 100 µs`, `p99 < 1 ms`) | Reserved Mac E2E |
