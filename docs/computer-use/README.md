# cmux Computer Use

cmux Computer Use lets an agent in cmux see and use desktop apps on the person's
machines: list apps and windows, read accessibility trees, take screenshots, and
click, type, scroll and drag. It is cmux's own implementation, written from
scratch, on macOS, Linux and Windows. It replaces the `cmux-cua` helper (a fork of
trycua/cua), the helper v2 and the upstream cua-driver load; none of them ship
any more.

How we measure it: [evals.md](evals.md).

## Get started and check readiness

In cmux NEXT, open Settings > Computer Use to check the mode and follow the
setup guidance. On macOS, grant the permissions to the helper named in the
setup window using System Settings. A grant for the main cmux app does not
establish that its helper has the same grant. If setup remains stuck after
a grant, check the helper's status before repeating the setup.

From a terminal in cmux NEXT:

```sh
cmux computer-use doctor
```

The doctor is read-only and never opens a permission prompt. It checks the
worker, permissions, mode and display availability, and prints a fix for each
failed check. On macOS, the setup report can help distinguish an unavailable
helper from a missing grant:

```sh
cmux setup computer-use --dry-run --json
```

Read the report's `state` and `user_action` as well as the process exit
status. `needs_user` can exit successfully because the report was produced;
it means setup still has a next step. The helper's `phase: ready` means it
answered the status request, not that both grants are present. Check
`accessibility` and `screen_recording` in the returned status. Follow the
person-facing setup guidance, then run the doctor again.

For scripts, `cmux computer-use doctor --json` returns `ok` and a
`checks` array, with `name`, `ok`, `detail` and `fix` for each check.
Exit 0 means every doctor check passed. This is a preflight, not a test of
an action in a particular app or permission to use that app.

A macOS grant and the separate act-as-me consent in cmux are different
decisions. Finishing setup does not answer an act-as-me request. The person
must make that decision themselves. Agents should report a permission or
consent blocker to the person and stop retrying until it is resolved.

When reporting a stuck setup, include the cmux build, macOS version (if
applicable), the setup state and the failed doctor check names. Remove
personal paths, machine names and other private details from any report.

## Pieces

```
agent (Claude Code, Codex, ...)
  | MCP stdio: tools/list, tools/call
acpmux bridge  -- serves the tool catalog itself; asks the daemon for the endpoint
  | cmux-computer-use-v1 over a local socket (same uid, then the per-launch secret)
Computer Use worker  (one per machine, child of the cmux Remote host)
  engine: call_id dedup -> policy -> takeover pause -> cursor -> desktop -> frames
  desktop: macOS (AX + window-scoped events) | Windows (UIA + window messages) | Linux (X11, Wayland, headless)
```

| Piece | Where | What it does |
| --- | --- | --- |
| Engine | `cmux-tui/crates/cmux-computer-use` (`engine.rs`, `tools.rs`, `policy.rs`, `session.rs`, `frame.rs`, `cursor.rs`, `keys.rs`) | One tool catalog, one policy decision function, sessions and saved approvals, frame redaction, downscale, change detection and PNG encoding. Platform-agnostic. |
| Desktops | `cmux-computer-use/src/desktop.rs` (the `Desktop` trait) and `src/platform/{macos,windows,linux}` | The platform seam. Every input is window-scoped and background-first; a route that cannot prove its target refuses. |
| C ABI | `cmux-tui/crates/cmux-computer-use-ffi` (`include/cmux_computer_use.h`) | The engine and the agent socket server for the Swift worker on macOS (`cmux_cu_*`). |
| Worker | macOS: `cmux-remote worker computer-use` in the signed cmux Remote.app. Linux and Windows: the `cmux-tui` binary's hidden `computer-use-worker` mode, supervised by the daemon. | Hosts the engine. One long-lived process per machine, so the OS grants (macOS Accessibility and Screen Recording) belong to one identity. |
| Agent socket | `cmux_computer_use::server` (Rust on every platform) | Speaks `cmux_computer_use::wire` (`cmux-computer-use-v1`). Admission: same uid (`getpeereid` or the pipe owner), then the per-launch secret. |
| Bridge | acpmux | Attaches the MCP server `cmux-computer-use` (and the `cu_*` tools in the folded `cmux` server) to every agent session cmux starts. Finds the worker by asking the cmux-tui daemon (`computer-use-endpoint`); it never reads endpoint files. Reconnects and retries a call with the same `call_id`. |
| Settings | `computerUse.*` in cmux.json, Settings → Computer Use, the palette, `cmux settings`, MCP `settings_*` | Mode, deny list, own machines, pause on takeover, foreground input, cursor. Agents are refused every `computerUse.*` key. |
| Remote | the receiving machine's daemon | A call with `machine` goes to that machine's worker. The receiving daemon sets the origin (`remote`, machine name, same account) from its authenticated peer, never from the request. |

### Control channel

The host talks to its worker over stdin and stdout, one JSON object per line:
`configure` (policy config, socket path, secret, state dir, machine name) is
answered by `ready`; later `config` and `approvals` (`forget`, `always`, `never`,
`revoke_sessions`) update it. On Linux and Windows the worker sends `ask` to the
host, which routes it to an attached cmux client and answers `allow_once`,
`allow_session`, `always`, `deny`, `never` or `unavailable`.

Every worker also sends `activity` lines (`cmux-computer-use/src/activity.rs`,
and cmux Remote's Swift worker the same): which agent session acted (its label
and the app it acted on, with the app's pid, and the time), at most every half
second per session, and one with `ended` when the session's cursor hides. The
host keeps the latest per session: cmux Remote as
`workers["computer-use"].activity` in a DEV build, the cmux-tui daemon's own
host (`computer_use_host/activity.rs`) in Release, NIGHTLY, Linux and Windows.
Either way the daemon sends each change to the app as `computer-use-activity`
(cmux-tui/spec/events.md), and the app shows a dot on its menu bar icon while
an agent acted within the last 2 seconds, and the sessions in the menu's
Computer Use row. While any session acts, the daemon also watches that
worker's live preview (`preview/watch`).

### Stop, Resume, Show Cursor and Show Window

The cmux menu bar's Computer Use row lists each agent session with Stop (or
Resume), Show Cursor and Show Window. They reach the worker as the daemon's
`remote-host-call computer_use.session` and the host's `session`,
`cursor/spotlight` and `window/raise` control lines: cmux Remote's worker in a
DEV build, the daemon's own worker everywhere else (each answered by
`{"type":"session","id","result"|"error"}`).

- Stop: the engine marks the session stopped (`crate::stop`). Its running call
  ends at its next checkpoint (between two typed characters, two movements of a
  drag, batch steps or settle captures, and in a wait), with no key or button
  left down, and every later call returns the tool error
  `stopped_by_person` with this text, which the agent sees as is: "The person
  stopped this agent's Computer Use from the cmux menu bar. Do not retry or work
  around it; tell the person what you were doing and ask whether to continue."
  The cursor shows a red Stopped chip, then hides. The agent's terminal or chat
  keeps running; other agents are unaffected. The stop lives in memory (a
  restarted worker forgets it).
- Stop for every agent (Stop Computer Use, turning Computer Use off,
  `revoke_sessions`): every running call ends at the same checkpoints, listed
  agent or not, and all grants end. No agent stays stopped by it: a later call
  needs a new approval. On Linux and Windows a text or a drag already being
  sent is finished first.
- Resume (the verified app only): the session's calls run again.
- Show Cursor: rings the agent's cursor where it is, or where it last was
  (the Rust worker shows its kite there for 4 s).
- Show Window: the worker raises the window the agent last captured within its
  app (`AXRaise`), and the app brings that app to the front, since the person
  asked.

An agent can tag its cursor with an optional `cursor_tag` argument on any
acting tool (60 characters at most); the tag stays for the session's later
calls. Without one, the tag is the agent's cmux workspace name. When the tag
shows is `computerUse.cursorTag` (`hover`, `always`, `never`).

## Live preview

While an agent acts, the window it drives shows live in its own chat (or
terminal pane): `cmux-computer-use/src/preview.rs` keeps one card per session,
the daemon watches the worker (`preview/watch`) and sends each card on as
`computer-use-preview`. The frames come from the platform: cmux Remote's
worker streams the cards' windows with ScreenCaptureKit; the Rust worker
(Release, NIGHTLY, Linux) captures them a few times a second through the
engine's own window capture (`preview_poll.rs`). Each frame passes the policy
check: no frame while the app is denied, protected or Never, while Computer
Use is off, or while the screen is locked. A still window sends no frame, a
done card's window is only checked for its close, and nothing is captured
while no agent acts. `computerUse.livePreview` turns it off.

## Batch

`batch` (`engine_batch.rs`) runs up to `BATCH_MAX` (20) steps on one window in
one call. It is a fixed list: no loops and no conditions beyond each step's
guard; a scripting sandbox was considered and decided against.

- Every step is checked before any runs (its action, `require`, `target`, its
  wait). A malformed step means nothing runs. The waits and `wait_for`
  timeouts together are at most `BATCH_TIME_MAX` (120 s), and no step starts
  after it (`batch_time_limit`).
- An acting step runs through `dispatch` like its own call: policy, the
  guards, the desktop's caret and web gates and priming scope, and the focus
  guard (the batch is guarded once, as a whole). It captures the window at once,
  with no wait. Only a step whose outcome is required (`require: "confirmed"`
  or `"not_no_effect"`) or that asks for `settle: "adaptive"` settles on its
  own (adaptive, its own AX watch): `confirmed` and `no_effect` need a real
  settle to read back and compare. It gets its own outcome from its own read-back,
  pixels (against the previous step's capture), elements (against the
  previous step's tree) and what changed outside the window. Its outcome is
  decided before the next step runs, so a later step can never confirm it.
- `require`: `confirmed` stops the batch unless the step's outcome is
  confirmed; `not_no_effect` stops it on `no_effect`; `no_error` (default)
  only on an error. A step that stops the batch is `done` with
  `require_met: false`; every step after it is `not_run`; `stopped_at` gives
  the step, code (`requirement_not_met`, `wait_timeout`, an error's own code,
  `stopped_by_person`, `batch_time_limit`) and reason.
- `wait_for` waits for an element (an id, or a `target`) to appear or
  disappear, or for its value to equal or contain a text. A menu-bar item
  identified by its id is read again from the menu bar; a cached item missing
  from the current observation cannot establish either presence or absence.
  It reads the
  window again whenever the app's AXObserver watch reports a signal (after
  the burst ends), every 500 ms as a backstop (not every change sends a
  signal), or every 150 ms when the app cannot be watched, within its timeout.
  The person's Stop ends it at its next read. A value cut short (macOS:
  2000 characters plus a display ellipsis) cannot establish exact equality.
  A substring condition may use the observed prefix, excluding the display
  ellipsis. The current representation conservatively treats a real ellipsis
  at that exact boundary as ambiguous, too. The timeout explains the limit.
- `target: {role, label, text}` is resolved when its step runs, from a fresh
  read of the window (read wider when the default read is cut short). Exactly
  one match is recorded as shown and acted on through the same use-time
  fingerprint check as an id (`stale_element` when it changed in between);
  several matches are `ambiguous_element`, none `target_not_found`.
  A `wait_for` on a target also needs a complete tree to establish a unique
  match before continuing. If a wider read is still truncated, the wait
  continues until its timeout or a complete observation establishes the match.
  On a platform that exposes the app's menu bar, a target with role
  `menu_item` searches it too. A unique command can be selected in the same
  batch as other actions, without a separate look. If two commands share a
  label, inspect the menu tree and use the intended item's element id.
  Check the effect in the step result or with a subsequent `wait_for`; a
  delivered menu press alone does not prove a document was saved.
- The batch's own state at the end compares with the agent's last look and
  screenshot from before the batch; the steps' captures never become what the
  agent is said to have seen, and pixel coordinates in later steps still map
  through the agent's own screenshot.

## Recording a display

`record` records a display to an MP4 (H.264) file, so a script that needs a
video of the screen uses the product and not a second screen recorder.

- One call: `{"seconds": N}` records N seconds and returns when the file is
  whole. Two calls: `{"action": "start", "max_seconds": N}` (default 300)
  returns at once with a `recording_id`, and `{"action": "stop"}` ends it and
  returns the file. The recording runs in the worker, so nothing is held open
  between start and stop: the stop can come from another process or
  connection of the same session. `seconds` and `max_seconds` are hard caps
  (at most 1800): a recording whose caller crashed ends by itself and its
  file is still finished.
- The result has `path` (in the worker's own `recordings` folder in its state
  dir, mode 0700; the tool never takes a path to write to), `duration_ms`,
  `frames`, `keyframes`, `bytes`, `width`, `height`, `fps`, `encoder`,
  `display`, and `ended`: `stopped`, `max_seconds`, `locked`,
  `stopped_by_person`, `computer_use_off`, `display_changed`,
  `capture_failed`, `encode_failed` or `write_failed`. A recording that ended
  early still returns the file up to that point. The worker keeps the newest
  8 recordings.
- `{"action": "read", "recording_id", "offset"}` returns the file in pieces
  (base64, 256 KiB each) for a caller that cannot read the worker's disk
  (another machine). Only the session that started a recording stops or
  reads it.
- One recording runs per machine at a time; a second start is
  `already_recording`. `fps` is 1 to 30 (default 10); the long edge is scaled
  down to `max_edge` (default 1920, 320 to 3840).
- Policy: a recording is a display screenshot many times over. Starting one
  passes the same decision (the mode, the whole-screen question in the asking
  modes, the other-machine rules), a locked screen refuses it (`mac_locked`)
  and ends a running one, and every frame is captured by the display
  screenshot's own path under the settings as they are at that frame: denied
  apps are left out of the capture on macOS and painted out elsewhere, so an
  app denied halfway through is gone from the next frame. Stop (the person's
  or the tool's) and turning Computer Use off end it. `stop` works on a locked
  screen: it captures nothing.
- The frames are the engine's screenshots, encoded by the platform's encoder
  (`Desktop::frame_encoder`): VideoToolbox on macOS, in the Screen Sharing
  helper that already holds the Screen Recording grant
  (`cmux-rd-host/src/mac/cu_record.rs`). The MP4 is written by the engine
  (`record/mp4.rs`, no dependency), one sample per frame with its real time.
  Linux and Windows have no encoder yet and answer `unsupported`; the fake
  desktop has a synthetic one for tests. The agent cursor and the system
  pointer are not in the picture, as in a screenshot.
- CLI: `cmux computer-use record --out FILE --seconds N [--display ID]
  [--machine M]`, or `record start` and later `record stop --out FILE`. The
  CLI copies the worker's file to `FILE` (through `read` for `--machine`).

## Policy

One decision function (`policy::decide`) runs for every route: a local agent, the
CLI and a remote machine. The target app is resolved from the desktop, never from
the agent's words.

| Mode (`computerUse.mode`) | Effect |
| --- | --- |
| `off` | Every call is refused. |
| `lookOnly` | Discovery and observation only; actions are refused. |
| `askEveryTime` | The person is asked before an agent acts in an app. |
| `approvedApps` | Approved apps run at once; others ask once. |
| `fullAccess` (default) | Every app that is not denied. |

- `computerUse.deniedApps` (exact id, `prefix*`, `name:App Name`) holds password
  managers and keychains and System Settings by default; the person can remove
  any entry or add one (a terminal, say). Agents may act in cmux itself and in
  terminals by default (Leo, 2026-11-22: "why not. it should be able to"); a
  list an earlier build stored with the terminals and cmux on it loses those
  entries and keeps the person's own. Settings > Computer Use, its Saved
  Approvals and `cmux settings set computerUse.* --confirm` change only with
  the person's own click or key (posted input is refused), and the approval
  prompts are cmux Remote's (protected) or person-only buttons. No agent screenshot shows a denied window: on
  macOS the capture itself leaves out every window of every denied app, at
  every window level, and the compositor draws what is behind them (an allowed
  window in front keeps its pixels); elsewhere, and for an app that started
  during the capture, the denied window is painted out whole.
- Protected targets are never usable and not on the list: OS sign-in and
  authentication prompts (SecurityAgent, loginwindow, UAC consent, the polkit
  agents) and cmux Remote itself.
- `computerUse.allowOwnMachines` (default on): the person's other machines, on the
  same account, use this one without prompts when it is in Full access. Another
  account's machine is always refused.
- Cloud VMs are unrestricted: on a Linux machine with the root-owned Cloud image
  stamp `/etc/cmux/image-stamp`, every key the person's settings leave out takes
  `PolicyConfig::cloud_vm()` (Full access, no deny list, foreground input). A
  machine owner can also pin a policy in the root/SYSTEM-owned
  `/etc/cmux/computer-use.json` or `%ProgramData%\cmux\computer-use.json`, which
  wins over cmux.json.
- `computerUse.pauseOnTakeover` (default on): an acting call waits while the
  person uses the mouse or keyboard, and fails with `person_in_control` if they
  keep on.
- `computerUse.allowForeground` (default off; on for cloud VMs): whether
  `delivery: "foreground"` may raise a window and use system-wide input. On
  macOS pointer gestures still go to the raised app's process, so the person's
  pointer never moves; only keys use the system-wide queue.

- `computerUse.alerts` (default off, also on cloud VMs): see System alerts below.

### System alerts

An unattended Mac collects system dialogs nobody is there to answer: a crash
notice, an iCloud sign-in reminder, "Keychain Not Found", a privacy ask. Their
owners are protected targets, so no tool could see or answer them. With
`computerUse.alerts` on (the person's setting; no Computer Use tool changes a
`computerUse.*` key, see Trust) two tools can, and only this far:

- `list_alerts` (observe) reads the on-screen dialogs of the system's agents
  (SecurityAgent, CoreServicesUIAgent, UserNotificationCenter, coreautha,
  universalAccessAuthWarn, tccd, akd, AuthKitUIService, and loginwindow's
  panels below its lock-screen shields). For each: `alert_id`, `owner`,
  `bundle_id`, `pid`, `layer`, `title`, `text`, `buttons`, a `class` and
  `put_off`, the buttons `dismiss_alert` would press. Text and button titles
  come from accessibility; no picture is taken, and a password field is only
  noted (`secure_field`), never read; no button of an alert with one is
  ever pressed.
- `dismiss_alert` (act) presses one button of one listed alert with an
  accessibility press: no pointer, no focus change. The button must be in the
  alert's `put_off`. The alert is read again first and the press is refused if
  it changed.

Classes are the build fleet's (`icloud-sign-in`, `apple-password`,
`crash-report`, `damaged`, `cant-be-opened`, `not-responding`,
`protected-folder`, `screen-picker`, `vpn-configuration`, `local-network`,
`screen-recording`, `automation`, `accessibility`, `privacy-access`,
`gatekeeper`, `keychain-not-found`, `keychain`, `password`, `out-of-memory`,
`other`, `unreadable`). The table of who may be put off with what is
`alerts::put_off_titles`:

| Class | Put off with |
| --- | --- |
| `icloud-sign-in` | Later |
| `apple-password` (not shown by SecurityAgent or coreautha, no password field) | Not Now, Cancel, Later |
| `crash-report` | Ignore, OK |
| `cant-be-opened`, `damaged` | OK, Cancel |
| `not-responding` | OK |
| `gatekeeper` | Cancel, OK (Cancel only on "downloaded from the Internet", whose other button opens the app) |
| `out-of-memory` | Cancel, Close |
| `keychain-not-found` | Cancel |
| privacy asks (`protected-folder`, `local-network`, `screen-recording`, `automation`, `accessibility`, `privacy-access`) | Don't Allow, Deny |
| `keychain`, `password`, `screen-picker`, `vpn-configuration`, anything of Tailscale's, `other`, `unreadable` | nothing: a person answers |

What it cannot do, whatever the arguments: press a button that allows, grants,
opens Settings or an app, reports, relaunches, force quits, resets a keychain
("Reset To Defaults") or submits a password. Such a title is refused before the
alert's class is even looked at (`alerts::never`), a title outside the eight
put-off titles is refused, and a test holds every row of the table inside
those eight. Refusals are typed and name the alert, so an alert nobody has a
rule for becomes an issue instead of a guess: `alerts_off` (the setting is off;
names it), `alert_not_found`, `alert_unknown` (no put-off rule for this alert),
`alert_button_refused`.

The protected list is unchanged by the setting: `click`, `type_text`,
`get_ui_tree`, `screenshot` and every other tool still refuse those processes.
Linux and Windows list no alerts.

Grants, saved approvals and every acting call (recorded before it acts and again
with its result) live in the worker's state dir, so a worker restart keeps them
and a retried call never acts twice.

## Displays and the doctor

`list_displays` (a Discover call: no grant, no prompt, answered while the screen
is locked) lists each display with `id`, `frame` (points), `scale` (pixels per
point), `main`, and `builtin`/`virtual` where the OS says. The `id` is the
string `screenshot`'s `display` argument takes: the decimal CGDirectDisplayID on
macOS (`CGGetActiveDisplayList`; `builtin` from `CGDisplayIsBuiltin`, `virtual`
never set, macOS has no public call for it), the RandR monitor name on X11 (or
`root`, the whole screen, when RandR lists none; `virtual` on a headless X
server), the output name on wlroots (`virtual` for headless outputs), and `0`
on the in-memory test desktop. Windows and the portal desktop answer
`unsupported` for now. From a shell: `cmux computer-use displays` and
`cmux computer-use screenshot --display ID --out FILE`.

`cmux computer-use doctor [--machine M] [--json]` reads, in order, the daemon's
worker endpoint (skipped with `--machine`), the engine's `status` and
`list_displays`, and prints one line per check (daemon, worker, helper, each
grant, lock screen, mode, displays) with a fix line for each failure. It exits 0
only when capture and input would work. It never shows an OS prompt (grants are
the preflight reads `status` already does) and needs no app window. `helper`
names the worker's executable (`status.worker.executable`); on macOS a
`cmux-screen-sharing` outside the one fixed helper folder
(`~/Library/Application Support/cmux-next/helper/<bundle id>/`, every build's
staged copy) fails, and so does an older daemon's copy under the per-build
`cmux-next/screen-sharing/` layout. For a local worker the doctor also checks
the folder's `.verified` marker against the copy's own content digest. The fix
is to turn Computer Use off and on (the worker starts again from the staged
copy); restarting the app alone does not, because the daemon and its worker
outlive it.

## Hot upgrade

`cmux computer-use upgrade [--from nightly|PR|SHA|branch] [--dry-run]` replaces only the
Computer Use engine, the signed helper whose `__computer-use-worker` mode is the worker. The app,
its daemon and every session keep running. With no `--from` it takes the signed nightly-live
channel's build.

1. The build's signed `mac-live.json` names its helper zip, sha256, size, bundle id and
   designated requirement. The zip is fetched, checked and unpacked as `cmux app try` does
   (`cli/app/try_cmd/helper.rs`). The bundle must pass `codesign --verify --strict --deep`
   against the installed helper's own designated requirement, and that requirement must be the
   build's, byte for byte. An ad hoc (cdhash) helper is never replaced.
2. The installed `Contents/Library/<app> Helper.app` (`<app> Screen Sharing.app` in builds from
   before the rename) is copied into the try store for undo. The checked bundle is then
   exchanged with it in one `renamex_np(RENAME_SWAP)`.
3. The worker's fixed-path copy (`~/Library/Application Support/cmux-next/helper/<bundle id>/`)
   is staged again from the new bundle, the same way the daemon stages it. If that fails, the
   app's helper goes back.
4. At its next call the running worker sees its executable replaced
   (`cmux_computer_use::replaced`). It finishes the calls already running and exits, and the
   supervisor starts the new one at once. The command makes that call itself and reports the
   worker's pid before and after.

`cmux computer-use upgrade --undo` puts the previous helper back once, the same way. It changes
nothing if the helper changed since then, for example after an app update.

Grants: TCC keys a Screen Recording or Accessibility grant to the helper's bundle id. The
`csreq` it stores is the designated requirement (identifier, Apple anchor, Developer ID, team),
not a cdhash. replayd's screen-capture approval is keyed to the executable path. A same-team,
same-identifier helper at the same path therefore keeps its grants, and the restarted worker
reads them fresh. A DEV build's ad hoc helper has a cdhash requirement that no other build can
meet, so the upgrade refuses it.

A signed app is never changed. Swapping the nested helper breaks the app's outer seal:
`codesign --verify --deep --strict` fails with "a sealed resource is missing or invalid", every
exec of its `bin/cmux` then waits on Gatekeeper, and GUI CI steps broke. So an app
with a seal (`Contents/_CodeSignature/CodeResources`, every Release and NIGHTLY) is refused before
anything is fetched, and the message names the whole-app signed updater of RFD 0224 ("One update
system for every place cmux runs"): `cmux nightly install latest`, or Check for Updates. The hot
swap above runs only on an unsealed app. `--undo` still puts back the helper an earlier upgrade
replaced, which restores the original sealed bytes.

## Trust

The policy keeps agents from using apps the person did not mean them to use
through the Computer Use tools. It is not a sandbox against code that already
runs as the person: an agent with a shell can edit the person's cmux.json or the
worker's saved approvals, the same way it could edit any of the person's files.
Changes that widen access through Computer Use itself (Always allow, forgetting a
Never, a looser mode) need the cmux app or the person's own settings; that is
hardening, not a boundary. To hold an agent to less, run it as another user, in
a VM, or on a machine whose owner file pins the policy.

## Background: the person's focus never moves

No Computer Use call in background delivery may change the frontmost app, the
key window, the window order, the person's pointer or where their keys go.

Prevention, in the desktop (macOS):

- Input is window-scoped: AX actions first, then events posted to the target
  process (`CGEventPostToPid`) with the window's number; no activation, no raise.
- Menus of background apps (`computerUse.menus`, `open` by default, as Codex
  Computer Use does; `refuse` keeps every menu closed). A pop-up that lists its
  items while closed is set by pressing the item's accessibility element, so
  no menu shows. Otherwise `set_value` with an item title opens the menu
  (`AXPress`), presses the item (exact title, any case, or a unique prefix) and
  waits for the menu to close, in one call: the result's `menu.open_ms` is
  about 0.4 s in a System Settings pane. A title that is not there closes the
  menu again (`AXCancel`, then Escape while it still shows) and lists the
  items. A click or `press` on a pop-up, menu button or combo box, a right click
  or control-click, or `show_menu` opens the menu and leaves it open with its
  items in `menu.items`; the window's tree shows it (only that window's), the
  next call presses an item, and `press_key Escape` closes it. A menu's
  window may belong to another process (a System Settings pane's extension):
  the engine follows the new menu window, not the target's pid.
- Menus behave like Codex Computer Use's. An open menu takes key focus: the
  window server routes the keyboard to it without activating its app
  (measured: a key typed into the frontmost TextEdit while a background
  System Settings pop-up was open never arrived), so an open menu holds the
  person's keyboard while it shows, and the result says so (`menu.keyboard`
  `menu`). A menu in the person's own app holds their keyboard inside that
  app.
  - Such a menu is left open only when it hides nothing (no item the deny
    list or the protected apps cover), has no submenu at all, and the app
    names its items are checked against are ready: the person's own arrows,
    Return and typing reach every level, and AX gives no sign of a submenu
    an app fills when it opens. Otherwise, whether or not anything is
    denied (a protected app's item could sit under a submenu), it is closed
    again and its titles listed (`menu.state` `listed`, submenu parents
    marked). While the app-name index is still loading (the protected apps
    always apply, whatever the deny list), a menu holding the keyboard is
    closed, no menu item is picked, an open menu's items stay hidden, and the
    call says so (retry). The menu bar and key shortcuts are not held back
    meanwhile: a name is answered from the blocked apps' own names (their
    localized display, bundle and file names, read once per set of exact
    ids, and, when the deny list has `prefix*` entries, the names of apps
    with a window that one covers, matched in any case and refreshed every
    few seconds) and else LaunchServices, until the index is ready (an app
    known only by a prefix entry and with no window relies on LaunchServices
    file names until then); a refusal says the names are loading only when a
    name really could not be resolved. A menu item
    whose title cannot be read is hidden and refused (a key shortcut on one
    is posted when nothing is denied, as Codex does).
  - A click on a point of an open menu that reaches no readable menu item
    (a separator, the menu's padding) is refused with a plain reason, so
    the item under it is never guessed.
  - Picks run in one call: `click` with `menu_item` (a right click or
    control-click, a pop-up or menu button), with a path for a submenu's
    item ("Open With > TextEdit", "Sort By > Name"), or `set_value` on a
    pop-up. A pick holds the keyboard while it picks (about 0.5 to 1.5 s),
    as Codex's does.
  - Display screenshots show a menu the agent opened as it is on screen,
    hidden items' titles included (only the windows of blocked apps are
    redacted; a window screenshot leaves menus out). Codex Computer Use
    shows them too; the items stay refused.
  - Known limit: a menu that ignores both `AXCancel` and Escape stays open
    and keeps the person's keys until it closes; the call says so
    (MENU_DID_NOT_CLOSE, `keyboard: menu`). With the handoff off, the
    person's window shows inactive meanwhile; with it on, after a missed
    release, their window can look active while their keys go to the menu.
    Either way the menu stays recorded, so the agent's keys, typing and
    drags into that app are refused, and the next call tries to close it
    again.
- Keyboard handoff (experimental, off): with `CMUX_CU_KEY_HANDOFF=1` in the
  Computer Use worker's environment, on macOS 12 through 26 only, a call
  that opens a menu of an app other than the person's places an event tap on
  the person's app, drops its "lost key focus" notice and, once the menu
  shows, releases the theft with SkyLight's private
  `SLPSStealKeyFocusReturningID` / `SLPSReleaseKeyFocusWithID`
  (`platform/macos/key_focus.rs`, cua-driver's technique), so the person's
  typing stays in their app (`menu.keyboard` `person`). Off, no tap, thread
  or SkyLight call runs. With it on:
  - when the keyboard was not given back, the menu is listed and closed as
    above, with the reason in the result's note (`keyboard handoff: ...`);
  - a release takes the keyboard back only from the call's own theft, once
    (the release thread when the call's menu shows over the target, else
    the call's end when the call never saw its menu), and is skipped, as a
    miss, when another app took the keyboard from the menu's owner since or
    the tap on it could not be placed; each call is numbered, so a release
    of an earlier or ended call gives nothing back.
- Menu bar menus (`AXMenuBarItem`, menu extras) never open in the background:
  the menu bar is the frontmost app's.
  Their accessibility items can still be listed (`get_ui_tree` with
  `menus: true`) and selected through the normal element action path.
  Availability and confirmation depend on the app and platform; an ambiguous
  or refused command must leave the target unchanged.
- The deny list holds inside menus through one rule, the same as the menu
  bar's: an item that reaches a denied or protected app (Open With, Services,
  Recent Items, or any item whose title or submenu path names such an app in
  whole words, resolved against the installed apps) is hidden from every tree
  and refused on press, the same as that app's windows.
- Focusing an element in the app the person is using (`type_text` that needs
  keys, `perform_action focus`) is refused: it would move their caret.
- `launch_app` opens with `activates` and `promptsUserIfNeeded` off, and returns
  an app that already runs without an open request (a reopen event makes apps
  show and often activate a window).
  Its input is an app id, not a document path or URL. The result may have no
  windows while the app starts; a returned window alone is not evidence
  that a particular document opened.
- The approval panel and the agent cursor are non-activating panels that never
  become key.

Cure, in the engine (`engine_focus.rs`), for what apps do on their own (an app
that calls `NSApp.activate` on launch or on a posted mouse-down, or orders a
window over the person's): every acting call snapshots focus before acting
(`Desktop::focus_snapshot`) and checks it after acting (for `launch_app`, every
100 ms for 1 s) and after the settle wait. A change the person did not make is
put back (`Desktop::restore_focus`: the person's app's `AXFrontmost`, its key
window's `AXMain` and `AXRaise`) and reported as `focus` in the result and the
audit log: `{"kept": true}`, `{"kept": true, "restored_from": "<id>"}`,
`{"kept": false, "moved_by": "person", ...}` or `{"kept": false, "not_restored": ...}`.
The takeover tap's count of the person's own inputs decides who moved it; any
input of theirs during the call leaves focus alone. Without the tap, only a
change to the target app or to cmux Remote is put back. Foreground delivery is
not guarded: it raises the window because it was asked to. It still never
moves the person's pointer on macOS: after the raise, clicks, drags, scrolls and
hovers are posted to the now-front app's process, addressed to its window, never
at the HID tap.

## Platforms and display servers

| Platform | Display server | Tree | Input | Capture | Notes |
| --- | --- | --- | --- | --- | --- |
| macOS 14+ | Quartz | Accessibility (AX) | AX actions, then events posted to the target process | ScreenCaptureKit, per window (covered windows too) | Needs Accessibility and Screen Recording for cmux Remote. |
| Windows 10/11 | Win32 | UI Automation | UIA patterns, then window messages to the target window | per window, per-monitor DPI aware | Elevated (UAC) windows are out of reach of a non-elevated worker and are refused. |
| Linux | X11 | AT-SPI | AT-SPI actions, then XTEST scoped to the window | Composite, per window | The reference Linux path. |
| Linux | Xvfb / headless X | AT-SPI | as X11 | as X11 | Cloud VMs and CI. |
| Linux | Wayland | AT-SPI | portals (RemoteDesktop) or wlroots protocols where the compositor allows | ScreenCast portal or wlroots screencopy | What works depends on the compositor; `status` reports it. A target that cannot be proven is refused. |

## Licensing

- `cmux-computer-use` and `cmux-computer-use-ffi` are MIT (Copyright (c) 2026
  Manaflow, Inc.). On macOS and Linux the engine starts its child processes
  through the workspace's `cmux-process` crate (`GPL-3.0-or-later`; every child
  has an owner, cmuxterm-hq#9096), so a build of the engine on those platforms
  is a GPL-3.0-or-later combination; shipping it alone under MIT alone would
  mean replacing that one dependency. The Swift worker files in the app keep
  the repo's `GPL-3.0-or-later` header.
- No cua or cua-driver code was copied. trycua/cua (MIT) was read as a reference
  only.
- cua-driver-rs v0.38.0 (trycua/cua tag `cua-driver-rs-v0.38.0`, commit
  `85e2b1318bd77ccf3cfa88ccdf875a4bb7eaed19`, MIT) is pinned only as the eval
  baseline ([evals.md](evals.md)); it is downloaded by the eval harness and never
  shipped. The cua-driver-bench task pack is FSL-1.1 and is never copied; our
  eval tasks are our own.
- `Packages/Shared/CmuxAgentCursor` was taken from manaflow-ai/cmux-cua under MIT
  and keeps that notice (THIRD_PARTY_LICENSES.md, "Agent cursor").

## Lessons from cua-driver

What we kept:

- Window-scoped background input: every action names its window, never
  activates the app and never moves the person's pointer.
- Refuse rather than guess: a target that cannot be resolved is refused before
  any input is sent.
- Structured evidence: results say what happened, from the target window, with
  stable refusal codes an agent can act on.

What we changed:

- The tools are listed without the worker. acpmux serves the catalog itself, so
  `tools/list` works while the worker starts or restarts; a call waits for it.
- `call_id` dedup across restarts. A bridge that retries after a reconnect never
  runs an acting call twice.
- Grants persist in the worker's state dir instead of dying with the process.
- One policy chokepoint for local agents, the CLI and remote machines, with the
  origin set by the receiving daemon.
- Denied windows are redacted out of display screenshots, not only refused as
  targets.
- No per-spawn driver selection: one engine per machine, no `computerUse.driver`
  switch, nothing an agent can pick.

## Older pages

[docs/computer-use.md](../computer-use.md) described the retired `cmux-cua`
helper and now points here.
