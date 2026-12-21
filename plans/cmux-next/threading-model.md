# cmux-next threading model (enforced)

Owner: Performance Lead (PL-blocking, 2026-10-24; the detector's one process-wide table approved by the
Performance Lead with PL-arch). Chrome's model is the reference: the UI thread never
blocks (`base::ScopedBlockingCall`, `base::ThreadRestrictions`), each thread owns its state, work moves
between threads as messages, and every queue has a bound and a back-pressure rule.
The short how-to for agents (the seams, `BackgroundWork`, the `NonisolatedNonsendingByDefault` trap, a worked
conversion): [skills/cmux-architecture/references/main-thread-model.md](../../skills/cmux-architecture/references/main-thread-model.md).

How it is enforced:
- **Runtime (the real guard).** The checked seams in `CmuxNextCompat/Threading` wrap the blocking primitives
  (`FileManager.checked`, `Data(blockingContentsOf:)`,
  `String(blockingContentsOf:)`, `URL.blockingResourceValues`, `FileHandle.blocking*`,
  `blockingRead/Recv/Write/Send`, `DispatchSemaphore/DispatchGroup/NSCondition/DispatchWorkItem.blockingWait`,
  `DispatchQueue.blockingSync`, `Process.blockingWaitUntilExit`, `Process.blockingRun` and `blockingPosixSpawn`
  (a process spawn: screen.close stalled main 807 ms on one, 2026-10-24), `blockingXPCSendWithReply`, and a contended
  `Mutex` wait over 2 ms); code that calls them is checked, and slice (c) moves the raw calls onto them (see
  the next item). On the main thread outside `allowBlocking(<reason>)` a seam call is a violation, recorded once
  per call site (`#fileID:#line`; two seam calls on one line share a site). Debug: one unified-log line per call site
  (`log stream --predicate 'category == "blocking"'`), the Debug menu's "Main-Thread Blocking (N)" and the
  `debug.blocking` socket command; launch with `CMUX_BLOCKING_TRAP=1` to stop at the call (a contended `Mutex`
  wait is always recorded only: it is measured on the wall clock). Bench builds (`reload.sh --config bench`,
  `-DCMUX_BLOCKING_CHECKS`): recorded for `debug.blocking`, never a trap. cmux NEXT Nightly (track
  `nightly-next`): built with `-DCMUX_BLOCKING_CHECKS` (`scripts/cmux-next/lib/nightly-swift-defines.sh`, read
  by `nightly.yml` and `check-release-compile.sh --nightly`); it records each new site once, never traps, has
  no menu, and writes one public unified-log line per site with the kind and the image UUID + offset frames
  only (`BlockingLogSink`, category `blocking`; no path, file or symbol). The opt-in hang reports do not carry
  the sites yet (a report schema change with PL-telemetry). Release: compiled out.
- **What the detector does not see yet** (slice (c): migrate to a seam, or the probe below finds it): every
  raw call that does not go through a seam (today almost all of them: `FileManager.default`, `Data(contentsOf:)`
  and so on), `NSXPCConnection.synchronousRemoteObjectProxy`, `DispatchQueue.asyncAndWait`, semaphore and group
  `wait(wallTimeout:)`, `Operation`/`OperationQueue` waits, `NSConditionLock`, `pthread_cond_wait`,
  `pthread_join`, raw `os_unfair_lock`/`OSAllocatedUnfairLock`/`NSLock` contention, raw writes
  (`Data.write(to:)`, `String.write(to:)`),
  `NSData`/`NSString`/`NSDictionary`/`NSArray`/`NSImage(contentsOf:)`, `FileHandle.readData(ofLength:)`,
  `open`/`stat`/`fsync`/`connect`/`accept`/`poll`, `getaddrinfo`, synchronous Security and Launch Services
  calls, and blocking inside Apple frameworks. `scripts/measure/blocking-probe.sh` (a measurement-only
  interposer on the fleet) finds these in a running app.
- **Pre-push (the early warning).** `scripts/cmux-next/guardrails.py` refuses, in added lines only:
  `main-blocking` (a blocking call, raw or seam, directly in main-actor code: explicit `@MainActor` code and
  the function bodies of main-actor-by-default UI targets, not closures inside them, which may run later or
  elsewhere; `DispatchQueue.main.sync`, `Thread.sleep` and `usleep` anywhere), `raw-blocking` (a raw blocking
  primitive elsewhere in Sources: use the seam, so the runtime check sees it if it ever runs on main) and
  `thread-doc` (a new thread, queue or `BlockingAllowance` whose literal label this page's "Registered threads
  and queues" does not list; a label that is a variable is not judged). A `.wait(` with `await` before it in its
  statement is an async wait and is not refused. Escape: `// blocking-allow: <why>` (to be counted by the arch
  ratchet's `blocking_allow_escapes` row: to come, PL-arch). It also refuses `main-hop` (cmux-ad m35): a new
  direct hop onto the main actor (`Task { @MainActor in`, `MainActor.run {`) in a UI target, which runs outside
  the main-thread scheduler; use `FrameBatchQueue.enqueue`, `MainDelivery().run`, `AfterFrameCommit().run` or an
  `await` of an `@MainActor` function. Escape: `// main-hop-allow: <why no scheduler path fits and what bounds
  the work>`. Old hops are not refused; the count only goes down. `guardrails.py --main-thread-counts [REV]`
  prints the hop, scheduler-entry, raw-blocking and checked-seam counts.
  `main-actor-url-append` also refuses new URL joins without explicit directory hints in main-actor
  scopes, including a hint removed from a wrapped call. Foundation can call `lstat` to infer the type:
  supply `.isDirectory`/`.notDirectory` (or `.inferFromPath` when unknown), never `.checkFileSystem` on
  main. Lexical isolation cannot follow synchronous `nonisolated` helpers back to their main-actor
  callers: move actual path searches and signature checks onto `BackgroundWork`'s `.files` lane,
  as `HarnessIconBook` does. An `@concurrent` task alone still blocks the cooperative pool.
- **The count (the debt left to pay down).** `scripts/cmux-next/guardrails.py --sites main-blocking` judges the
  whole tree (base debt included) and prints every main-blocking site and their count: 70 at 61b432d048a
  (feat-cmux-next). Any rule id works.

## Threads and queues

The QoS column is what the code sets today; the target model is "QoS and task priority" below (PL-qos owns it
and changes both with the code).

| Thread / queue | Owns | May block on | QoS | Bound and back-pressure |
|---|---|---|---|---|
| **Main thread** (AppKit, SwiftUI, CEF UI thread via the external message pump `CEFMessagePump`, Ghostty app tick) | All UI state, `@MainActor` models, CA commits, CEF browser-process UI work | Nothing. Only reviewed `allowBlocking` reasons below. CEF's `CefDoMessageLoopWork` slice is 2 ms (`cmux-pump-time-slice-us`). | user-interactive (system) | Input first; everything else through the scheduler below |
| **Main-thread scheduler** (`CmuxNextWakeups`: `MainWorkClass` input > frame > visible > automation > background; `MainFrameBudget`; `FrameBatchQueue`; `MainActorWorkQueue` for control-socket work; owner PL-main) | Order and per-frame budget of main-thread work | Never | main | Budgets per frame: visible 2.5 ms, automation 1 ms, background 0.5 ms (4 ms of an 8 ms target); over budget: the rest runs next frame (no drop). `MainActorWorkQueue`: 1024 pending, 256 per connection; full: the request fails `busy`; expired: `timeout`, never runs |
| **Frame clock** (`FrameScheduler`: one `CADisplayLink` per window on the main run loop; `MotionClock`, `DisplayLinkDriver`, `DemandTimer` on it) | Frame ticks for clients | Never | main | One link per window, dropped when no client is active; rebuilt after 3 stalls of 100 ms |
| **Main-thread watchdog** thread `cmux-next main-thread watchdog` | Stall/hang detection and stack samples | Its own kqueue (`MainThreadWatchdogAlarm`: a one-shot timer the main thread arms when its run loop wakes and deletes before it sleeps, and a user event for stop and task starts); a main turn shorter than the timer wakes it never | user-interactive | Rings of 128 hangs and 128 over-budget entries |
| **Daemon connection** reader thread `cmux-tui reader <path>`; writer queue `com.cmuxterm.next.daemon.write`; `actor DaemonConnection`; `EventInbox` pump task | Socket read and line split; outbox drain; handshake and reconnect; off-main event buffer | Blocking `read(2)` (reader); `write` (writer) | user-interactive (reader), default (writer) | Line over 64 MiB closes the connection; outbox 64 MiB, past it `write` fails `.backlog`; inbox 4096 events, field events coalesced, overflow collapses to one resync; main drains 32 per slice under the visible budget |
| **Cloud link credentials** `cmux.cloud.link-credential` (CloudLinkLauncher) | Listener lifecycle; Mutex protects peer generation and owned request tasks | Bind and peer inspection on the serial queue; socket reads/writes on utility dispatch workers, never the cooperative pool | utility | At most 32 requests including Worker calls; excess connections close. One 64 KiB line, 5 s read deadline and 5 s write timeout. Stop cancels owned tasks and invalidates the generation; each request closes its descriptor |
| **Remote-localhost peer scan** `com.cmuxterm.next.remote-localhost.peer-scan` (`PeerProcess.isTrustedOffPool`) | Whether a machine listener's peer is this app or a helper | `proc_pidinfo`/`proc_pidfdinfo` over the app's and its children's sockets, one scan at a time | user-initiated | A caller waits at most 2 s, or less if cancelled, then counts as untrusted and its queued scan is skipped; at most 32 scans pending, past that a caller is untrusted at once |
| **Remote-localhost direct DNS** `com.cmuxterm.next.remote-localhost.dns` (`DirectAddressResolver`) | Pre-connect DNS resolution for direct proxy routes so refused local/private IPs never get a TCP SYN | Blocking `getaddrinfo(3)` off the cooperative pool | user-initiated | Bounded by `RemoteLocalhostProxy.maxConnections` (256 open proxy connections); returns numeric IPv4/IPv6 endpoints only |
| **Terminal attach** (`TerminalAttachment` reader → `TerminalEventQueue`) | One terminal's output stream | The reader waits above 8 MiB queued, resumes below 2 MiB | user-interactive | The daemon's attach mailbox overflows and ends the stream |
| **Terminal output lane** `com.cmuxterm.next.terminal.output`; local PTY `com.cmuxterm.next.localpty.read` / `.write` | Feeding `ghostty_surface_process_output`; local PTY I/O | PTY read/write | user-interactive | 2 MiB high water: the consumer task suspends |
| **Ghostty renderer and IO threads** (per surface, inside GhosttyKit) | Rendering; termio | Renderer mailbox (64, latest-value-wins, never waits); termio queue 64 | focused user-interactive, visible user-initiated, hidden utility | cmux runs surfaces in manual IO mode: no Ghostty read thread |
| **Swift cooperative pool and actors** (`actor`s that own I/O: daemon, cloud, remote, stores; `Task.detached` at `.utility`/`.userInitiated`) | Async I/O and domain state off main | Nothing (never a blocking call on the pool; blocking work belongs on a dedicated thread or queue) | the task's priority | Each actor's own stream bounds (`AsyncStream` with a buffering policy, never `.unbounded`) |
| **DispatchSource handlers** (control socket `com.cmuxterm.next.control.accept`, `com.cmuxterm.next.control.<id>`; file watchers; process and signal sources) | Event delivery only | Non-blocking reads | as the queue | Coalesced by the source; main-queue sources only hop |
| **Blocking detector drain** `com.cmuxterm.app.next.blocking-drain` | Resolving violations to image UUID + offset; the Debug log line; the sink | Nothing | utility | Ring of 64 new sites, 128 sites per launch; past either: counted in `overflow` |
| **cmux-tui daemon (Rust)** request path: `mux-server` accept, one `mux-conn` thread per connection (max 64; over: `server.busy`), `mux-control-dispatch` per connection (terminal creates go to the terminal pool, `wait-for` to a `mux-control-wait` thread, so neither holds it), `mux-line-out` writer; the git lane (`server/git_lane.rs`): one `mux-git` thread per running git request (`git.*`, `diff.comments.*`), which waits for the git child so that no `mux-conn` thread does | Requests, model, snapshots | Socket read on its own thread | default; user-interactive for the three threads of a connection that carries the person's keys to a terminal it can type into (not a read-only viewer; server/input_qos.rs) | Per connection 256 requests / 16 MiB (over: error, not run); `wait-for` and v2 `terminal.wait` workers 8 per connection / 64 per daemon (over: error, not run); git lane: 4 reads (at most 3 of them long: a diff, a file list or search, the branches, a checkpoint list with its candidates, so a short read such as `git.status` has a place) and 2 mutations run at one time in the whole daemon, 512 waiting runs per connection (over: error, not run; a run is one request and the equal reads that share it, 65 at most), equal waiting reads of a connection share one run (the copies of its reply wait for room in the connection's control queue, 10 s at most for all of them and then the connection closes; the wait is on the `mux-git` thread after it gave its place back, so it holds no place; it holds back only that connection's next shared run and its next mutation with the reads behind it; such threads are at most 4 per connection beside the 6 that run git), a mutation keeps its connection's order, a request that still waits when the shutdown or a handoff begins is refused as not executed, a broken connection's waiting reads are dropped and its waiting mutations run; outbound 256 per stream, 4096 per connection (over: the largest stream ends); write timeout 2 s; event bus 4096 per subscriber, then disconnect. Rules D1-D8 in perf-lead.md |
| **Journal writer** `mux-session-journal-writer` (+ `-fanout`, maintenance, hook workers) | Durable session journal | Disk | not set | `sync_channel(1024)` terminal, `(256)` durable: the producer waits for space; durable wait deadline 30 s |
| **Agent roster owner** `cmux-agent-roster` (cmux-tui `mux/agent_roster_worker.rs`) | Every fold of the journal into the agent roster, its snapshot saves and plugin roster deltas; a request (agent hook, terminal close, direct report echo) only records its work and wakes it | Disk: its own read-only journal reader, the snapshot save on the journal writer's connection; the roster lock while it applies a page, the registry and state locks while it commits a plugin delta | not set (the default), on purpose: its passes hold locks that request paths take (the roster lock, the journal writer's connection, the registry lock for a plugin delta), and a throttled holder of those locks is a priority inversion that stalls the requests waiting on them (the journal writer's rule below) | One record of requests (the highest sequence asked, the closed terminals, a catch-up flag), taken whole by each pass; a request records in O(1) and never waits; the maintenance tick's catch-up waits for its pass; shutdown waits 2 s |
| **Session restatement** `session-restate` (cmux-tui `mux/startup_restore/restate_parts.rs`; one thread for each daemon start, it ends after the last part) | The restatement of the session after a start: one scoped registry commit (`session.restate-part`) for each part of at most 8 workspaces, the workspace that the person sees first, then one commit for the terminals that have no view; its laps in the start record | Its turn at the start's adoption gate (after ready, the release of the start's adoptions, or their 2 s wait limit); the registry and state locks for one part, and the disk for that commit; a sleep between steps | not set (the default), on purpose: a part holds the registry and state locks that request paths take (the journal writer's rule) | A part states at most 8 workspaces; no part starts while a locker waits for the registry (5 ms each time, at most 4 times in a row for one part) or while the daemon shuts down, hands off its hosts or ends terminals; after each part the thread sleeps for the time that part held the locks; a part that is not committed keeps only its own workspace out, and the thread stops after 8 workspaces that an error kept out; it holds the mux for a step and for its wait at the gate, not while it sleeps, so a dropped mux ends it |
| **Effect / terminal work** (`mux/resource_effects.rs` intents through the journal writer; `mux-terminal-work` pool, 8 workers) | Registry commits; terminal jobs | Disk (writer side) | not set | 1024 queued jobs; a job that does not fit runs inline |
| **Browser event lanes** (cmux-tui `browser/event_lanes.rs`: process-wide pool `browser-events-<n>`, 2 threads; fed by each runtime's router `browser-runtime-events`) | Serving each daemon browser surface's CDP events in order (one lane per surface, at most one thread on it); replaced `browser-surface-<id>-events` (one thread per surface) | Short in-memory locks only: CDP sends are fire-and-forget (`*_detached`); attention, popup adoption and lifecycle registry work pause just their originating lane while its existing command worker runs the effect, preserving event order without occupying the pool | not set (PL-qos) | Per-surface queue `CDP_EVENT_QUEUE_CAPACITY` events / `CDP_EVENT_QUEUE_MAX_BYTES` (over: the route closes); at most one deferred registry effect per route; 32 events per lane turn, then the lane requeues; a panicking handler ends only its lane |
| **Per-stream lanes** | Not on feat-cmux-next yet (PL-conn, `pl-conn`) | | | Added here when it lands |
| **Holder** (`cmux-holder`, one `poll` loop; daemon side `holder-link`) | PTYs that outlive the daemon | `poll` | not set | 1 MiB ring per terminal, 1 MiB link queue, 512 KiB credit window; daemon attached: the holder stops reading the PTY (the shell blocks); no daemon: the ring keeps the newest bytes |
| **acpmux** (tokio multi-thread; `acpmux-socket-read` / `-write` bridges) | Agent sessions | Socket I/O on its runtime | not set | In 256 / out 4096 per connection, full outbox drops (`try_send`), oversized notices become `_acpmux/lagged`; hub broadcast 8192 with `lagged {dropped}`. Owner PL-acpmux (cmux-4f) |
| **acpmux event journal** (always on; R-DURABILITY S2/S2c): the `cmux-journal` writer thread, `acpmux-journal-checkpoint` (one thread), `acpmux-journal-folders` (one thread, S3a), one outbound gate task per connection (tokio) | Durable event-log records (group commit); the checkpoint (log syncs, retirement); the sync of `sessions/` after a new chat's folder, before its record counts as durable; holding a connection's lines until what they show is durable | The writer: disk syncs. The checkpointer: log syncs. The folder syncer: one `sessions/` sync per batch of new chats. A gate task: nothing (an async wait on the durable watch). Appends and reads take the appends' lock only around memory work and one buffered log write | The daemon keeps the default disk tier (a reply the person waits for never waits on a throttled sync); the checkpointer runs at utility (thread scope); the folder syncer keeps the daemon's tier (a new chat's reply waits for it) | The writer's queue (a refused append fails the request); a gate waits at most 10 s for the journal, then the store asks the daemon to stop for a restart (exit 74); a checkpoint every 30 s while there is work, past 64 MiB of journal, at shutdown. Owner R-DURABILITY |
| **Chromium** (in-process browser: UI thread = the app's main thread; Chromium's own IO and worker threads; renderer, GPU and utility helper processes; out-of-process host prototype `com.cmuxterm.chromium-host.read` / `.exit`) | Web pages | Chromium's IO thread blocks on its own sockets, never the UI thread | Chromium's | Child exits on `com.cmuxterm.app.next.cef-children`; host prototype: 256 KiB send buffer, 4096 frames, over: the connection ends |

### Open question: per-request dispatch on a daemon connection (owner PL-daemon, 2026-11-04)

A cmux-tui connection runs its requests in order on its one `mux-control-dispatch` thread, so one slow request
holds every later request of that connection (head-of-line). cmux-ad m11 item 2 found the case: a terminal close
waited for the agent roster's fold lock while a maintenance tick read the journal tail under it (5-8 s on #34628's
nightly registry), and five unrelated app requests behind it timed out together; #35075 raised the app's deadline
from 2 s to 30 s for it. No request waits for or runs a roster fold now (R-DURABILITY, `mux/agent_roster_worker.rs`), but
any request that waits in the daemon still holds its connection. Data for the decision: the `head-of-line` scenario of the
bench (#35329) sends a `list-workspaces` right after a `close-surface` on the same connection (pipelined: one reader matches
the replies by id), against the same request on a connection of its own, under agent load; `identify` is the control (the
reader answers a plain `identify` before the queue, so it shows no queue wait). cmux18-perf, ms p50/p95/p99/max:
`list-workspaces` behind the close 9.7/54/87/305, on its own connection 2.7/15/34/65; `identify` the same on both
(0.24/3.3/9-12) (fleet ce07a34858265193980f9cdf). Options: keep in-order dispatch and keep every request path off waiting
locks; or dispatch independent requests per request (ordering only within an object), as the terminal pool and
`wait-for` already do for their requests.

## QoS and task priority (PL-qos, 2026-10-24)
One priority model. Main thread: MainWorkClass (PL-main). Off main: WorkPriority, derived from it (CmuxNextWakeups).

| WorkPriority | from MainWorkClass | GCD QoS | Swift TaskPriority | Use |
|---|---|---|---|---|
| userBlocking | input, frame | userInitiated | high | a person waits now: the result of a key, click or open; omnibar DNS |
| userVisible | visible | default | medium | shows on screen soon: icon, thumbnail, a file a page shows |
| bestEffort | automation, background | utility | utility | saves, agent/CLI/MCP work off main, gh/git polls |
| idle (opt-in) | none | background | background | nothing ever waits: indexing, telemetry upload, prefetch, cache cleanup. Never the journal, quit work, or anything a UI path awaits later |

userInteractive: only the main thread and threads a frame waits for. Today: MainThreadWatchdog, QuitDeadline and
CrashDeadline threads, LineTransport reader (daemon lines), LocalPTY read queue, TerminalOutputLane queue,
MetalYUVRenderer, RemoteDecodePipeline (`cmux.remote-view.decode`, the actor's executor: the next frame on screen
waits for its decode). No BackgroundWork lane runs at it.

Blocking work never runs on the cooperative pool: a process wait uses AsyncProcess (no thread waits); file I/O uses lane
.files (serial per priority); a sync system call (getaddrinfo, Security, Launch Services, AX) uses lane .system (6 at
once, Chrome kDefaultMaxSystemTasks); long CPU work uses lane .cpu (P-cores minus 1). ShutdownBehavior: skipOnShutdown
(default), continueOnShutdown, blockShutdown (quit awaits BackgroundWork.shutdown()).

Donating waits (allowed for a short main-thread wait): os_unfair_lock, OSAllocatedUnfairLock, CmuxNextCompat.Mutex,
dispatch_sync onto a serial queue (GCD sync QoS override), awaiting a Task value (Swift escalation), BackgroundWork.run
(boost at the call; macOS 26+ also on a later escalation). Non-donating (never on a hot main-thread path):
DispatchSemaphore.wait, DispatchGroup.wait, NSCondition.wait, Rust std mpsc/Condvar waits. BackgroundWork has no
synchronous wait.

Guardrail `task-priority` (pre-push): a new Task.detached names priority:, DispatchQueue.global names qos:,
DispatchQueue(label:) names qos: or target:. Escape `// qos-allow: <why>`. A plain Task { } is not counted. Rule (c) (a
blocking call inside a Task) follows PL-blocking's BLOCKING_* list.

Daemon: the `mux-conn`, `mux-control-dispatch` and `mux-line-out` threads of a connection that carries the person's
keys (`send` / `send-key` of a client that can type into the terminal: attached, not only through read-only views) raise
themselves to user-interactive (server/input_qos.rs, STATUS 6593). Every other request thread (CLI, MCP, agents, read-only
viewers) stays at the default, as does every other cmux-tui thread. The journal writer stays at the default QoS while
request paths wait on its durable commit (PL-daemon is removing that wait; then writer = utility; the person's input
threads stay user-interactive and automation's request threads stay at the default, never above the person's).

Blocking rule for the two "donating waits" above (lead decision 2026-10-24): a short `Mutex` critical
section on the main thread is allowed (a contended wait over 2 ms is recorded), but a `dispatch_sync` from the
main thread (`blockingSync`) is still reported: the QoS override bounds the inversion, yet the main thread
still waits for everything queued before it on that queue.

## Registered threads and queues

A new thread or queue in `Packages/macOS/CmuxNext/Sources` needs its label here (the `thread-doc` guardrail
matches the label's literal text; `<x>` matches an interpolation). Its owner row above says what it may block on.

- Sounds: `com.cmuxterm.app.next.sound` (SoundLane, userInitiated, serial: one per player (the notification sound
  player, each chat's finish sound, the terminal runtime's bell); loads and plays its `NSSound`s, never on the main
  thread (https://github.com/manaflow-ai/cmux/issues/79960); each call is one short `NSSound` call, kept sounds
  bounded by the player's keys)
- Disk writes: `com.cmuxterm.app.next.coalescing-file-writer` (CoalescingFileWriter: one utility queue per writer, newest bytes per path, pending bytes bounded, flushed at quit)
- The app's own output lines: `com.cmuxterm.app.next.output-lines` (OutputLines, utility, serial: writes the lines
  the app hands it to standard error in the order they came, one `write(2)` per line; it blocks only on that
  descriptor (a file on a busy disk, a pipe whose reader lags or stopped), never the main thread, which only queues
  a line's bytes under a lock held for an append or the writer's O(1) batch swap; at most 1 MiB waits, a line that
  does not fit is dropped and counted in a `cmux: output dropped lines=<n> bytes=<b>` line; the app makes one at
  launch (`AppEnvironment.output`) and hands it to what writes lines; the quit awaits what is queued as its last
  step, `output`, for at most 250 ms, holding no thread)
- A wired iPhone's live screen: `com.cmuxterm.next.iphone-live` (IPhoneLiveStream, userInitiated, serial: one per
  shown phone pane; reads the Computer Use worker's loopback frame connection and fills pooled pixel buffers; it
  blocks only on that socket's reads, never the main thread, which gets only the newest frame (a frame that arrives
  while one waits replaces it); it ends when the pane hides or the worker closes the connection)
- Main and frame: `cmux-next main-thread watchdog`, `cmux-next quit deadline`, `cmux-next crash deadline`
- Quit record: `cmux-next quit record` (AgentPaneStateLoss.deadlineEnd, user-interactive, one per quit deadline that
  fires: writes the `agent-state-lost.json` record of the state files still saving; it blocks only on that write;
  the deadline's thread waits for it at most `AgentPaneStateLoss.recordLimit` (500 ms), then ends the process
  without it, so a stalled disk never holds the quit's end, cmux#85350)
- Hang reports: `com.cmuxterm.app.next.hang-resolve` (HangReportCollector's stack resolution, utility, serial:
  started by a user-data-or source the main thread signals at a sampled stall's end, no allocation on main; it
  blocks on nothing but dyld reads; at most 16 samples wait, more are dropped)
- Flight recorder (DEBUG and bench builds): `com.cmuxterm.app.next.perf-recorder` (PerfStore, utility, serial: takes
  the recorder's ring a second after its first record or at half full and appends jsonl to the launch's file under
  ~/Library/Logs/<bundle id>/perf; it blocks only on those file writes, never the main thread, which only queues a
  take once per batch; the ring is fixed (16,384 records), so a slow disk loses the oldest records, never memory;
  `debug.perf` waits on this queue off the main thread)
- Live-resize step log (only while a `log stream` client reads it): `com.cmuxterm.next.live-resize-log`
  (ResizeStepLines, utility, serial: writes the step log's debug lines in order; it blocks only on the logging
  daemon's writes, never the main thread, which only queues a line's fields under a lock held for an append or the
  writer's O(1) batch swap; at most 8,192 lines wait to be taken, more are dropped and counted in a `log_dropped` line)
- Daemon: `cmux-tui reader <path>`, `com.cmuxterm.next.daemon.write`, `com.cmuxterm.next.daemon.slow-log`, `com.cmuxterm.next.daemon.path.<machine>`,
  `com.cmuxterm.next.daemon.exit.<pid>`, `com.cmuxterm.next.retry-wake`, `com.cmuxterm.next.process-progress`
- Control: `com.cmuxterm.next.control.accept`, `com.cmuxterm.next.control.<id>`
- Cloud credentials: `cmux.cloud.link-credential`, `cmux.cloud.hands.stdin` (the hands engine's JSON lines into
  the bundled `cmux cloud hands` child's stdin, user-initiated, serial: its pipe writes block only it and keep
  their order; a few small lines per answer, level change or token ask, so no back-pressure; a write to an
  engine that exited fails with EPIPE (no SIGPIPE) and the engine is started again; HandsEngine)
- Cloud event socket: `com.cmuxterm.next.cloud.wire.path` (CloudMachineWire's `NWPathMonitor` updates, utility,
  serial: it blocks on nothing and hops each usable path change to the main actor; one per started wire)
- Terminal: `com.cmuxterm.next.terminal.output`, `com.cmuxterm.next.localpty.read`, `com.cmuxterm.next.localpty.write`
- Settings and files: `com.cmuxterm.next.settings.watcher`, `cmux.files.fsevents`, `cmux.files.tree-fsevents`,
  `com.cmuxterm.home.cache` (the `HomeCache` actor's executor, user-initiated: its file writes block this queue,
  never a pool thread, so the forced quit's last draft write runs with the pool full; CmuxHomeCore, shared with iOS),
  `cmux.chief.movedMarker` (the Chief home's `state/moved.json` vnode watch, utility, serial: event delivery only,
  it blocks on nothing; one re-arm per folder change; ChiefMovedMarkerAttachment)
- Phone accessibility tree: `dev.cmux.phone.accessibility` (SimulatorAccessibilityBridge, user-initiated, serial:
  runs every read of a simulator's accessibility tree, because macOS's accessibility translator is one
  process-wide object that is not thread safe and asks for each answer synchronously; it blocks on each answer
  from the simulator for at most 3 s and a read stops at 4,000 elements; reads queue behind each other, one per
  `phone ui` or hit test, never the main thread, which the translator also needs free while it reads),
  `dev.cmux.phone.accessibility.replies` (CoreSimulator's answers to those questions, serial: it blocks on
  nothing and signals the waiting read)
- Page tab titles: `cmux.page-tab-titles` (PageTabDocumentTitles, utility, serial: reads the first 16 KB of a
  Markdown file a restored tab names, to name it for its title; it blocks only on that read of a regular file on
  disk (never a pipe, a device or a cloud file not downloaded); one read per path at a time, the main thread only
  queues it and takes the heading back on the main actor)
- Any-content panes: `cmux.remote-layer.approvals` (RemoteLayerHelperApprovals, utility, serial: writes the list of
  helpers the person added to the app's Keychain item; it blocks only on that Keychain write, never the main thread,
  which only queues the list's bytes; a write per add, remove or Use This Build, so no back-pressure)
- Remote and mobile: `com.cmuxterm.next.remote-localhost`, `com.cmuxterm.next.remote-localhost.dns`, `com.cmuxterm.next.remote-localhost.peer-scan`, `com.cmuxterm.next.cloud-browser-proxy`,
  `com.cmuxterm.next.cloud-hub-loopback` (Open Desktop's SOCKS connections to the app's WireGuard hub),
  `cmux.cloud.machine-io.stdin` (one Worker machine exec or file call's request into the bundled cmux's stdin,
  one thread per call: its pipe write blocks only it; it ends when the child has read the request or closed its
  stdin, and a kill at the call's deadline or a cancel closes it, so it never outlives the child; CloudMachineIO),
  `com.cmuxterm.next.remote-fetch`, `cmux.remote-view.render`, `cmux.remote-view.rd-transport`,
  `cmux.remote-view.decode` (one remote view's decode pipeline actor, user-interactive, serial: it blocks only on
  a synchronous VideoToolbox decode of one access unit, a few ms; the transport's stream to it is bounded
  `bufferingNewest(8)`, so a slow decoder loses units and asks for a keyframe instead of queueing),
  `cmux.backdrop-shader.render` (the living wallpapers' Metal frames, user-initiated, serial: it blocks only on
  `CAMetalLayer.nextDrawable`, bounded by the layer's one-second timeout; one frame in flight per window, the
  next is skipped while it is busy, so no back-pressure; BackdropShaderRenderer),
  `cmux.daemon-bridge.stream` (one Cloud desktop session's `link dial --service desktop` bridge socket,
  user-initiated, serial: DispatchIO delivers the stream's bytes here and it blocks on nothing; the rd transport
  reads them in order, a few MB/s of H.264 at most, and the session's end closes it; DaemonBridgeStream),
  `com.cmuxterm.mac-screen.rd-stdin` (one Mac Screen session's JSON lines into its bundled `cmux rd`
  process, user-initiated, serial: its pipe writes block only it; a few lines per session, candidates and
  stop, so no back-pressure; MacScreenRdProcess), `com.cmuxterm.mac-screen.rd-socket` (the viewer's
  Unix socket to `cmux rd connect`, user-initiated: Network delivers the stream's bytes here, it blocks on
  nothing, the decode pipeline reads them; MacScreenUnixStream),
  `com.cmuxterm.mac-screen.stream-stdin` (one iPhone viewer session's JSON lines into its WebRTC host child
  in the Screen Sharing helper, user-initiated, serial: its pipe writes block only it; a few signals per
  session and an exclusion list per window change, so no back-pressure; MacScreenStreamProcess),
  `com.cmuxterm.mac-screen.stream-host-stdout` and `screen-stream-host-input` (that child's own lines to the
  app and its input reader thread, in the child process only, never the app: the queue's pipe writes block
  only it, the thread blocks on its stdin and ends at its end of file; MacScreenStreamChild),
  `cmux.remote-view.mock-host`, `cmux.next.mobile.unix-lane`, `com.cmuxterm.mobile.paired-devices` (the iPhone
  host's paired-phone list and its Keychain seal, utility, serial: its file and Keychain calls block this queue,
  never main; one item per save, read or withdrawal, each from a person's action or an account change, so no back-pressure;
  the quit awaits it holding no thread, with the agent panes' state files (`AppServices.stateFilesDrained`), after its deadline is armed; that deadline records the files still saving, `AgentPaneStateLoss`)
- Browser: `com.cmuxterm.next.browser-host.provider.write`, `cmux browser-host provider reader`,
  `com.cmuxterm.chromium-host.read`, `com.cmuxterm.chromium-host.exit`, `com.cmuxterm.app.next.cef-children`,
  `com.cmuxterm.import-history-sync`
- Dictation: `com.cmuxterm.dictation.recording` (one dictation session's recording file, utility, serial: its
  file writes block this queue, never the audio tap or main; one write per second of audio heard, each
  one second of 16 kHz PCM, so it keeps up by orders of magnitude; the finish's header patch and read of a
  recording within 4 MiB run here too), `com.cmuxterm.dictation.microphone-activity` (the composer's
  outside-dictation mark, CoreAudioMicrophoneSource, utility, serial: its CoreAudio property listeners fire here
  and its property reads, each a synchronous message to the audio server, block this queue, never main (the
  NIGHTLY 85b0999 30 s main-thread hang, 2026-11-10); it runs only while a composer watches; one read runs and
  at most one more waits, as reads asked for meanwhile join it, so no back-pressure)
- Design: `com.cmuxterm.next.desktop-picture` (the desktop wallpaper watch's reads, utility, serial: its
  `NSWorkspace.desktopImageURL(for:)` WindowServer round trip and file stat block this queue, never main
  (#26394); one read at a time, and events during it fold into one more read, so no back-pressure)
- Design: `com.cmuxterm.next.live-wallpaper.render` (every live wallpaper's frames, LiveWallpaperRenderer,
  user-initiated, serial: `nextDrawable`, which may wait for the compositor to hand a drawable back, the
  encode and the commit block this queue, never main; at most one frame per view in flight, a tick that
  finds its last frame still on the GPU draws nothing, so no back-pressure; held wallpapers queue nothing)
- Agents: `com.cmuxterm.app.next.agent-pane.tail-disk` (each chat's kept tail on disk, AgentPaneTailDisk, utility,
  serial: its file reads and writes block this queue, never main; saves of one chat coalesce to the newest, at most
  20 files of 1 MiB, and a read waits only behind the saves queued before it; the quit awaits its saves with the
  state files', holding no thread, under the quit deadline),
  `com.cmuxterm.app.next.agent-pane.prompt-journal`, `com.cmuxterm.app.next.agent-pane.unsent-prompts` (each
  chat's prompts no agent took yet, AgentPaneUnsentPrompts, utility, serial: its small per-chat file reads and atomic
  writes block this queue, never main; one write per sent, refused or taken prompt, so no back-pressure),
  `com.cmuxterm.app.next.agent-pane.inbound`,
  `cmux.next.agent-pane.acpmux-exit.<pid>`, `cmux.next.agent-pane.acpmux-log-progress`,
  `cmux.next.agent-pane.acpmux-launch-reap.<pid>`, `cmux.next.agent-pane.acpmux-status`, `cmux.acpmux.checked-line`,
  `cmux.next.agent-pane.acpmux-socket-wait` (one person-socket exchange's readiness wait, userInitiated, serial, one
  queue per wait: a dispatch source wakes it, nothing blocks it; it ends at readiness, the daemon's close or the
  caller's cancel),
  `cmux.agent-activity.socket`, `cmux.acpmux-client`, `cmux.acpmux-client.driver`,
  `cmux.acpmux-chat-rows` (a pane's chat rows host, AcpmuxChatRowsHost, utility, serial: the page's `chat.rows.*`
  calls and each batch the driver hands it; it builds the page's one call per batch and hops to main once for it; the
  page's `taken` is its back-pressure, one batch of at most 64 KiB out at a time, and it blocks only on the client
  handle's own queue), `com.cmuxterm.app.next.chief-settle`, `com.cmuxterm.app.next.tasks.socket`,
  `signed-helper-reap` (one per signed Screen Sharing helper launch, SignedHelperLaunch.reap: a blocking waitpid that
  ends when that helper exits; no back-pressure, one per launch), `cmux-remote-device` (one per open channel to cmux Remote's Screen
  Sharing worker: a blocking read(2) that ends at the channel's EOF; answers and hub pushes go to their waiters, pushes
  bounded at 256, docs/cmux-remote.md)
- Input: `com.cmuxterm.next.event-source-processes` (``EventSourceProcesses``: the executable path and start time of
  each process that posts key and mouse events, read once per process with `sysctl(KERN_PROC_PID)`/`proc_pidpath`, user-initiated,
  serial; it also runs that process's exit watch, which removes the entry. The key path only reads the table, never
  a system call; one item per new posting process, so no back-pressure)
- Diagnostics: `cmux-next.starvation-reports` (MainThreadWatchdog, serial utility queue for starvation-probe bookkeeping;
  the timer skips new probes until the outstanding answer has been recorded), `cmux-next.hang-episodes`, `cmux-next.hang-episodes.symbols`, `com.cmuxterm.app.next.run-marker`,
  `com.cmuxterm.app.next.crash-forwarder`, `com.cmuxterm.app.next.owner-panic-forwarder`,
  `com.cmuxterm.next.typing-probe`, `com.cmuxterm.app.next.blocking-drain`, `com.cmux.host-pressure`,
  `debug.window_record`, `debug.motion.trace` (a `debug.motion` `trace_stop`/`trace_read` with `path`: the report's JSON serialization and file
  write, utility, serial, one item per call, so no back-pressure), `debug.motion.record` (a `debug.motion` `record_*` movie in DEBUG and bench builds: its
  ScreenCaptureKit frames, the encoder appends and the scanline and frame-list file writes; user-initiated, serial;
  a frame the encoder is not ready for is counted and dropped, never queued, so no back-pressure), `debug.frame_strip.screen`
  (a `debug.new_tab` `frame_strip` with `above` in DEBUG and bench builds, when the process lacks the Screen Recording grant:
  its ScreenCaptureKit frames, each copied and downscaled into the strip; user-initiated, serial; ScreenCaptureKit's own
  queue depth of 8 drops frames the queue has not taken, so no back-pressure; ends with the strip), `com.cmuxterm.next.busy-watchdog` (the busy watchdog's kernel reads: each
  process's `proc_pid_rusage` and `proc_pidinfo`, the Chromium helper list, the main thread's `thread_info` and
  stack sample; utility, serial; at most one window open or close is pending, so no back-pressure; a read the
  kernel holds delays only the next window). A diagnostic never makes a system call on the main thread: the
  main thread stamps a time or sets an atomic, and the read runs on a queue like this one or a
  `BackgroundWork` system lane (`debug.wakeups`, `debug.new_tab`, `debug.cef`; the crash context's footprint
  is read on `com.cmuxterm.app.next.run-marker` when the run marker is written). v229 (2026-10-30): the busy watchdog's
  window end on main stalled it 1,261 ms in `proc_pidinfo`.
- Launch and misc: `cmux-next resource bundle warm-up`, `cmux-next launch warm-up`, `cmux.updates.network`,
  `cmux.home.fixture.video`, `com.cmux.onboarding.audio` (`OnboardingSoundEngine`, user-initiated, serial: brings up
  and tears down `AVAudioEngine` and adjusts mixer volume off the main thread while immersive onboarding is open;
  one engine lifecycle at a time, so no back-pressure)
- Unnamed today (base debt; name and list them when you touch them): the URLSession delegate
  `OperationQueue`s in AcpmuxPaneSocket.swift, AgentChatPullRequestReader.swift,
  URLSessionChromiumRuntimeDownloader.swift and HomePromisedFiles.swift, and WebKitSetupGate.swift's
  `Thread.detachNewThread`.

## Reviewed blocking allowances

`allowBlocking(<reason>)` lets the main thread block for one of these reasons only (Chrome's
`ScopedAllowBlocking` friend list). A new `BlockingAllowance` needs a row here in the same push. It is not for
hot paths: in Debug and bench builds (and Nightly) each outermost scope adds and removes one `CFRunLoopObserver` (it
holds the allowance back while a nested run of the main run loop runs other work).

| Reason | Why the wait cannot move off the main thread |
|---|---|
| `terminate` | `applicationWillTerminate(_:)` runs on the main thread and the process exits right after it: a bounded final flush there cannot delay a frame (Chrome allows blocking during shutdown the same way). |
| `firstLaunchClassicProbe` | Whether cmux 2.0's walk takes over the first window is decided in `main` before the first frame, and a person updating from classic never sees it: one listing of classic's Application Support folder for a `session-*.json` (`FirstLaunchOnboarding.classicSessionExists`). It runs only on a channel's launches before the walk ever ended (`onboarding.v2.finished` unset), so once per install. |
