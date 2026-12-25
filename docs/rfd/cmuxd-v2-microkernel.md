# RFD: `cmuxd` v2 — First-Principles Unified Microkernel Architecture

- **Project:** Linear `P-CMUX-18` (`CMUX-2557` .. `CMUX-2564`)
- **Status:** Active Implementation (`feat-cmuxd-v2`)
- **Owner:** cmux Core Runtime

## 1. Problem Statement

The v1 runtime (`cmux-tui/` + `acpmux/`) organically grew to ~250 crates and >925k LOC across two overlapping daemons (`cmux-tui` and `acpmux`), 6 redundant transport stacks, a 184-variant `#[serde(tag = ...)]` `server::Command` enum (250k+ LLVM IR lines), a 4,541-line `dispatch_method` async state machine (64.3k LLVM IR lines, 22.1 GB peak `rustc` RSS), and 403k LOC of `clap`-derived CLI surfaces.

Consequences:
1. **Compile latency & memory:** Single-crate edits trigger multi-minute rebuilds and >20 GB RSS spikes.
2. **State divergence:** Workspace trees (`cmux-tui-core`) and agent sessions (`acpmux::hub` + SQLite) maintain split brains that require ad-hoc sync bridges.
3. **Tight coupling:** `ghostty-vt-sys` (Zig build), `clap`, and build-identity crates leak into core state/protocol crates, invalidating incremental caches across the tree.
4. **Protocol drift:** Swift/TypeScript bindings rely on source scraping rather than a runtime/build-time method catalog.

## 2. First-Principles Design Goals

`cmuxd` v2 collapses `cmux-tui` (daemon), `acpmux`, and the 6 carrier stacks into ONE lean, event-sourced microkernel workspace (`cmuxd/`) with hard automated compile-time & structural budgets enforced from commit #1 by `cmuxd-lint`:

| Budget Guard | Hard Limit | Rationale |
| --- | --- | --- |
| Production non-blank LOC per crate | `<= 15,000` (stricter per-crate caps: `proto <= 3k`, `cli <= 5k`, `term/net <= 10k`, `kernel <= 12k`) | Forces clean module boundaries and fast single-crate compiles |
| Any `async fn` body length | `<= 150` lines | Prevents quadratic generator state-machine LLVM IR & RSS blowup |
| Inline `*_tests.rs` in `src/` | `0` files | Keeps production compilation units lean; tests live in `tests/` |
| `#[serde(tag = ...)]` enum variants | `<= 32` variants | Eliminates monolithic serde deserializer codegen explosions |
| `ghostty-vt` / `ghostty-vt-sys` deps | ONLY `cmuxd-term` | Isolates Zig/C FFI behind `TerminalScreen` trait |
| `clap` deps | ONLY `cmuxd-cli` (target: `0`) | Schema-driven CLI with zero macro bloat |
| `tokio` deps in pure core | `0` in `cmuxd-proto`, `cmuxd-kernel` | Enables deterministic millisecond simulation & replay tests |
| `build-id` deps in core crates | `0` | Leaf-only build stamp avoids cache invalidation on commit bumps |

## 3. Workspace Dependency DAG

```text
cmuxd-proto  (0 async, 0 I/O: IDs, wire envelopes, codecs, JSON method catalog)
   ├── cmuxd-kernel  (0 async, 0 I/O: pure event-sourced state, split tree, undo, journal)
   ├── cmuxd-rpc     (typed HashMap<&'static str, BoxedHandler> router + JSON/binary framing)
   ├── cmuxd-term    (isolated POSIX PTY + TerminalScreen trait; optional `ghostty` feature)
   ├── cmuxd-agent   (unified AgentAdapter for ACP stdio, Claude Code, Codex + turn/approval FSM)
   └── cmuxd-net     (single FrameTransport trait: Unix 0600 socket + Noise XX + EventSeq resume)
          │
          ▼
       cmuxd         (unified daemon binary wiring all subsystems + live stats)
     cmuxd-cli       (thin schema-driven CLI over Unix socket, zero clap)
     cmuxd-lint      (CI budget guard suite)
```

## 4. Key Architectural Decisions

### 4.1 Schema-First Wire Protocol & Flat Handler Registry (`cmuxd-proto` + `cmuxd-rpc`)
- Wire requests use `{ id, method, params: Value }`, responses use `{ id, ok, result?, error? }`, and streaming notifications use compact `StreamFrame` and `KernelEvent` enums (<= 24 variants).
- Every RPC method is registered independently in `RpcRouter` (`HashMap<&'static str, RegisteredMethod>`) alongside its `MethodSpec { name, group, summary, params_schema, result_schema }`.
- Adding or modifying one RPC endpoint touches only one small handler function and compiles in <2s.
- `methods.list` exposes the authoritative schema at runtime for `cmuxd-cli`, shell completions, and Swift/TypeScript clients.

### 4.2 Pure Deterministic Event-Sourced Kernel (`cmuxd-kernel`)
- Canonical state hierarchy: `Workspace -> Screen -> SplitNode tree -> Pane -> Tab(Terminal | Agent)`.
- Single mutation path: `KernelState::apply(cmd, &mut ids, &clock) -> Result<Vec<EventRecord>, KernelError>` generates typed `EventRecord`s and applies each via `KernelState::replay(&mut self, record)`.
- Snapshots + append-only NDJSON journal replay guarantee crash-recovery equivalence and deterministic property/fuzz testing over hundreds of randomized command sequences with zero I/O.
- Bounded in-memory `EventLog` supports `events_after(EventSeq)` cursor replay for live subscribers and reconnecting remote clients.

### 4.3 Isolated Terminal Runtime (`cmuxd-term`)
- Real POSIX PTY (`openpty`, `TIOCSWINSZ`, `setsid`, `TIOCSCTTY`, `SIGWINCH`, safe non-zombie reaping).
- Pluggable `TerminalScreen` trait with `PlainAnsiScreen` as the zero-Zig default (fast headless builds & tests) and an optional `ghostty` feature strictly confined to `cmuxd-term`.
- Backpressure-bounded scrollback ring buffer and broadcast delta stream.

### 4.4 Unified Agent Engine (`cmuxd-agent`)
- Replaces the 925k-LOC `acpmux` daemon with one `AgentAdapter` trait implemented for ACP stdio JSON-RPC 2.0, Claude Code (`--output-format stream-json`), Codex CLI (`app-server`), and a deterministic `MockAgentAdapter`.
- Unified FIFO turn queue, tool-call permission approval state machine (`Pending -> Approved | Denied`), structured transcript journal with `after_seq` replay, graceful cancel, and `_acpmux/*` compatibility RPC endpoints.

### 4.5 Single Unified Transport (`cmuxd-net`)
- Replaces 6 overlapping carrier stacks with ONE 4-method `FrameTransport` trait:
  1. **Local Unix domain socket:** `0600` file permissions, active probe before stale socket unlink (never clobbers a live owner).
  2. **Encrypted remote link:** `Noise_XX_25519_ChaChaPoly_BLAKE2s` (`snow`) with static X25519 key-lock peer pinning (`PeerAuthStore`) and resumable `EventSeq` reconnect replay guaranteeing zero dropped and zero duplicated frames.

## 5. First-Class Cross-Platform Portability (Windows / Linux Debian / macOS)

`cmuxd` is a pure-Rust, zero-Apple-dependency microkernel designed from day 1 to run natively across **macOS (Apple Silicon & Intel)**, **Linux / Debian (glibc & musl, ARM64 & x86_64)**, and **Windows (x86_64 & ARM64)**:

| Subsystem | Linux / Debian (`#[cfg(unix)]`) | macOS (`#[cfg(target_os = "macos")]`) | Windows (`#[cfg(windows)]`) |
| --- | --- | --- | --- |
| Local IPC (`cmuxd-net`) | Unix Domain Socket (`0600` perms, active stale-socket probe) | Unix Domain Socket (`0600` perms, active stale-socket probe) | Windows Named Pipe (`tokio::net::windows::named_pipe`, `first_pipe_instance(true)`, `reject_remote_clients(true)`) |
| Remote Transport (`cmuxd-net`) | `Noise_XX_25519_ChaChaPoly_BLAKE2s` over TCP/relay (OS-agnostic) | Same | Same |
| Default Endpoint | `$XDG_RUNTIME_DIR/cmuxd/cmuxd-v2.sock` or `~/.local/state/cmuxd/cmuxd-v2.sock` | `~/Library/Application Support/cmuxd/cmuxd-v2.sock` | `\\.\pipe\cmuxd-v2-<USERNAME>` |
| Default State Dir | `$XDG_STATE_HOME/cmuxd` or `~/.local/state/cmuxd` | `~/Library/Application Support/cmuxd` | `%LOCALAPPDATA%\cmuxd` |
| Terminal Runtime (`cmuxd-term`) | POSIX `openpty` + `TIOCSWINSZ` + `SIGWINCH` (`pty_unix.rs`) | POSIX `openpty` + `TIOCSWINSZ` + `SIGWINCH` (`pty_unix.rs`) | `PtySession` Windows backend (`pty_windows.rs`, zero-bloat piped process / ConPTY seam) |
| Live Process RSS (`daemon.stats`) | `/proc/self/status` `VmRSS` | `getrusage(RUSAGE_SELF)` | `K32GetProcessMemoryInfo` (`WorkingSetSize`) |
| Signals | `SIGINT` + `SIGTERM` | `SIGINT` + `SIGTERM` | `Ctrl-C` (`tokio::signal::ctrl_c`) |
| CI Guard (`cmuxd-lint`) | Zero unguarded `std::os::unix` outside `#![cfg(unix)]` modules | Same | Verified via `cargo check --workspace --target x86_64-pc-windows-gnu` |

## 6. Strangler-Fig Rollout & v1 Deletion Contract

1. **M1 — Side-by-Side Coexistence (current):**
   - `cmuxd` and `cmuxd-cli` build as standalone `aarch64-apple-darwin` binaries bundled alongside v1 in `cmux NEXT.app/Contents/Resources/bin/{cmuxd,cmuxd-cli}`.
   - Default app launch remains 100% v1. Setting `CMUX_DAEMON_V2=1` (or `CMUX_NEXT_DAEMON_V2=1`) activates `CmuxDaemonV2Bridge` in `CmuxNextDaemon` to launch/probe `cmuxd` side-by-side.
2. **M2 — Terminal & Agent Shadow Parity:**
   - Enable `cmuxd-term` `--features ghostty` for native Metal render snapshots; route new agent sessions (`_acpmux/*`) and workspaces through `cmuxd` behind feature flag with dual-OS (`macOS 26.5.1` + `macOS 27.0`) 15/15 GUI smoke verification.
3. **M3 — Default Flip & v1 Deletion Checklist:**
   - Flip `CMUX_DAEMON_V2=1` on by default for nightly/dev builds.
   - Delete `cmux-tui/crates/acpmux*` (~925k LOC), redundant carrier crates (`cmux-tailnet*`, `cmux-wg*`, `chatmux-relay`), and legacy 184-variant `cmux-tui-core::server::Command` enum once parity telemetry shows 0 regressions across 2 release cycles.

## 7. Target & Measured Performance Budgets (Azure Cobalt 200, Official LLVM `rustc 1.95.0`)

| Metric | v1 Monolith (`cmux-tui` + `acpmux`) | v2 Target | v2 Measured (`CMUX_DISABLE_CCACHE=1`) |
| --- | --- | --- | --- |
| Total production non-blank LOC | > 925,000 LOC (250+ crates) | Modular `<= 15k`/crate | **7,491 LOC** across 9 crates (Win/Linux/macOS) |
| Cold cross-compile (`aarch64-apple-darwin`, release) | > 180s | `< 30s` | **8.40s** (Linux ARM64 ELF: **6.70s**) |
| 1-file edit warm rebuild (`aarch64-apple-darwin`) | 25s – 60s | `< 3s` | **2.27s** (`ci-dev`) / **2.74s** (`release`) |
| Peak `rustc` RSS (`/usr/bin/time -v`) | 22.1 GB | `< 2.5 GB` | **590.6 MiB** (`macOS`) / **623.6 MiB** (`Linux`) / **542.3 MiB** (`Win64` codegen) |
| Stripped `aarch64-apple-darwin` binary (`llvm-strip -x`) | ~68 MiB+ | `< 25 MiB` | **1.61 MiB** (`cmuxd`) + **938 KiB** (`cmuxd-cli`) |
| Stripped `aarch64-unknown-linux-gnu` ELF (`llvm-strip -s`) | — | `< 25 MiB` | **1.38 MiB** (`cmuxd`) + **837 KiB** (`cmuxd-cli`) |
| Cross-OS check (`Linux x86_64` + `Windows x86_64`) | — | 0 errors | **5.98s** (`x86_64-linux-gnu`) / **5.71s** (`x86_64-windows-gnu`), 0 warnings |
| `cmuxd-proto` + `cmuxd-rpc` LLVM IR | > 314,000 lines | `< 100,000` lines | **69,021 lines** (`36,222` + `32,799`) |
| `cmuxd-agent` LLVM IR vs `acpmux` | 25,300,000 lines | — | **191,833 lines** (132× smaller) |
| Idle daemon RSS & Unix-socket RPC latency | — | — | **3.44 MiB RSS**, **p50 12 µs / p99 14 µs** (500 iters) |
