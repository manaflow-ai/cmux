---
name: cmux-browser
description: "Automate cmux browser tabs without stealing focus: open sites, read or drive pages, screenshots, waits, cookies, storage, downloads (REPL and per-tab CLI)."
---

# Browser Automation with cmux

Use this skill to open a page in cmux, read it, and fill or click elements from
a script or agent. Target the requested tab explicitly, even if another tab
has focus.

## The tab the person opened or linked

Start here when the person gives you a tab (a `cmux://tab/tab_ID` link, or "the tab I opened"). Drive that tab by
id with the per-tab CLI; do not open a second tab for the same page, and do not hunt through the REPL (`tabs.use`)
or `browser_*` tools first, which may not list it.

```
cmux browser tab_ID snapshot                       # outline with refs (e1, e2 ...)
cmux browser tab_ID click 'text=Save'              # CSS, text=, role=button[name="Save"], or a ref
cmux browser tab_ID type 'role=combobox[name="Channel"]' 'general'   # per-key keydown/keypress/input/keyup
cmux browser tab_ID press Enter
cmux browser tab_ID screenshot --out /tmp/shot.png
```

- `click` presses, focuses and releases like a person; `type` sends key events (native when the tab has a window) into an input, textarea or editable area, and the field keeps focus
  between calls, so click then type then press works across separate commands.
- A ref (`e3`) stays on its element across snapshots and re-resolves by exact role and name if the element was replaced and only one matches.
- `screenshot` works on tabs of the agent's own browser profile, never the person's; password, card and stored-key fields are
  hidden in it. On the person's own tabs read with `snapshot`.

## Pick the surface

For anything beyond one click or fill, use the browser REPL: persistent
JavaScript with a Playwright `page`, locators, waits, screenshots, cookies,
storage, downloads, history and incognito tabs. Reach it in this order:

1. MCP tools `browser_repl_eval`, `browser_repl_open`, `browser_repl_list`,
   `browser_repl_reset`, `browser_repl_close`, `browser_repl_guide` from the
   `cmux` MCP server. If only `cmux_exec` is listed, call these tools inside
   its script, for example `return await cmux.browser_repl_guide({})`.
   cmux attaches that server to every agent session it starts unless
   `"mcp": {"enabled": false}` in `~/.config/cmux/cmux-next.json` turns it off.
2. The bundled CLI, from the app's `Contents/Resources/bin`:
   `cmux-browser-host eval --session NAME 'await page.goto("https://example.com"); snapshot()'`
   (also `list`, `close --session NAME`, `guide`). `cmux browser repl` is
   the planned name for the same thing.

Which host a call reaches: the browser host of the daemon your session
belongs to (`CMUX_TUI_SOCKET`; a Chief's agents name it through the Chief
home's `state/app-daemon.sock` link). Only that host reaches the app's own
tabs. A session opened with no engine (`auto`) is on the app's tabs whenever
the app is connected, so `tabs.list({ all: true })` lists the person's tabs,
splits and signed-in pages, and `tabs.use("tab_…")` drives one in place, with
the agent cursor. In an agent chat the `cmux` MCP server names your session
for you (`agent-<chat id>`); elsewhere pass a `session` name of your own (the
shared `default` session stays headless). Pass `engine: "headless"` only for
a separate browser the person never sees.

The per-tab commands below (`cmux browser <tab_…> snapshot|click|type|upload
...`) are for one quick action, not a fallback: when `tabs.list({ all: true })`
is empty while the person's tabs are open, the session is a headless one from
before (`browser_repl_close` it and call again) or the call reached a host no
app dials (`engine_unavailable: ... not connected`): report that with the
socket it names. Never switch the person's window, workspace or tab to reach a
cmux tab, and never use Computer Use on the cmux window for a web page.

Read [references/repl-guide.md](references/repl-guide.md) (the REPL's own
guide) before the first call. What it gives you that the per-tab commands
below do not:

- `browser_repl_list` lists sessions. In `browser_repl_eval`,
  `await tabs.list()` lists tabs in the workspace without waking them.
  Use `await tabs.list({ all: true })` to include other workspaces and windows.
  Listing leaves `page` unchanged. To target an existing tab, call
  `await tabs.use("tab_…")` with its id or the person's tab link in that
  session before using `page` or `snapshot()`. This changes the REPL's
  current page without moving focus.
- `tabs.open(url, { incognito: true })` opens a tab that keeps no cookie,
  history or state.
  `session.configure({ incognito: true })` makes every later tab of the
  session incognito.
- History: `tabs.history({ query, from, to, limit })` searches cmux browser
  history (read-only). Deleting and reopening history entries are the user's
  app actions (`cmux action list --noun history`); do not run them unless the
  user asked.
- Cookies: `page.context().clearCookies()` clears the tab's site and returns
  `{ restoreIds }`; `page.context().restoreCookies(result)` puts them back.
  The cleared cookies stay in an encrypted backup. You may restore from a
  backup; you never delete one (only the person can, from the app).
- Sign-ins from the person's own browser: `cmux browser import-cookies --from
  chrome:Work --domain github.com --reason "Open the PR review page signed in"`
  copies that browser profile's cookies into a cmux browser profile. You must
  pass `--reason` with what you will do with them; the person sees your chat
  (by name), your reason and your latest message in a consent panel and must
  click Allow before anything is read. Ask only for the sites you need. A Deny
  or no answer within 3 minutes fails the command; do not ask again unless the
  person tells you to. Never print cookie values. See
  [references/authentication.md](references/authentication.md).
- Passkeys: at a passkey, security-key or Touch ID step, run
  `cmux browser "$TAB" passkey --agent "<your name>" --reason "why"` with no
  selector. The app finds the page's "Sign in with a passkey" (or "Security
  key", "Touch ID") button itself, else the passkey autofill field, and
  leaves a page that already asked be. It answers `triggered` when the tab is
  in front of the person, else `pending`: they get a banner, and their click
  brings the tab forward and starts the step. Pass a selector or snapshot ref
  (`passkey e7`) only when it would pick the wrong control. Never run the
  ceremony yourself. See
  [references/authentication.md](references/authentication.md#passkeys).
- Remote tabs (a page that runs on another machine) use the same tab ids and
  the same REPL calls once that machine's browser host serves them
  (`plans/cmux-next/remote-tab.md`); never assume a remote tab shares this
  Mac's cookies.
- Input never takes the user's focus. The app shows your input with the cmux
  agent cursor; it does not move the user's pointer.

## Browser and native steps in one task

Keep web-page work in Browser Use. Use the page's locators, snapshots and
waits to confirm the expected effect on the same tab. If the result already
establishes the expected effect, move on without a second snapshot or screenshot.
A timeout or an uncertain result is a reason to inspect that tab, not to repeat
a possibly completed action.

JavaScript dialogs and file choosers belonging to a browser tab stay with
Browser Use (`page.dialog()` and `page.fileChooser()`; see
[the REPL guide](references/repl-guide.md#dialogs-and-file-choosers)). A prompt
owned by the person stays with the person. Never use desktop input to work
around a browser refusal, protected capture, or consent prompt.

For a task the person asked to perform in a separate native application, read
the `cmux-computer-use` skill and follow its admission and approval rules.
Identify the intended native window on the correct machine before acting;
a browser tab id is not a desktop window id. Keep the original browser tab id
for the return to Browser Use. Recheck the expected page state there before the
next action, especially after a native dialog or navigation. Never change the
person's focus or workspace to make a target accessible, and never use
`osascript` or another driver to bypass Computer Use restrictions.

## Read the CLI contract first

Check the binary that will actually run before giving an exact command:

```bash
cmux browser --help
cmux --help
```

There are two kinds of browser in cmux, with different ids:

| Id | Owner | Commands |
| --- | --- | --- |
| `tab_…` (or `page` for the browser nearest you) | the cmux app shows the page | `cmux browser tab_… navigate URL`, `snapshot`, `click`, `fill`, `eval`, … |
| `browser_…` | the cmux-tui daemon | `cmux browser browser_… navigate --url URL`, `key`, `text`, `show`, `close` |

In the app, use the `tab_…` form. Page commands accept a tab id or any unique
prefix of one. Work only in a browser in your own workspace, never one in Home
beside the Chief, the person's focused tab elsewhere, or another workspace,
even one in your sidebar group, unless the person names it. `page` means the
browser in your own workspace; with none there it fails. Your default is your
own tab in a split right of your chat: `cmux browser right navigate URL --agent
"<your name>"` opens it there (making the split when there is none), and later
`cmux browser right <verb>` drives it. To use another tab the person named,
list every tab with `cmux browser page tabs --all` and name it. `cmux --json
identify` reports your browser as `browser`.

## Open a browser tab

```bash
cmux --json tab create browser --url https://example.com
```

The result carries the new tab's `tab_…` id. With no place named, the tab opens
beside you: in the column right of your chat, which cmux makes when there is
none. Add `--workspace S` to show a page in another workspace: it opens right
of that workspace's agent chat, the same way. Add `--screen S --pane S` only
for a pane the person asked for, and never name a chat's own pane: a chat keeps
its pane to itself. `--name N` names the tab. The app also has UI actions that open a browser in the focused place:
`cmux tab new-browser`, `cmux browser split-right`, `cmux browser split-down`.
Check their arguments with `cmux action describe "tab new-browser"` before use.

## Find an existing browser tab without changing focus

`list` and `show` are read-only; they never select a workspace, pane or tab.

```bash
cmux --json tab list \
  | jq -r '.. | objects | select(.content_kind? == "browser") | [.id, .pane_id, .name] | @tsv'
```

Keep the `tab_…` id and target it explicitly. See
[references/surface-discovery.md](references/surface-discovery.md) for other
workspaces and matching by URL.

## Core workflow

```bash
TAB="$(cmux --json tab create browser --url https://example.com | jq -r '.. | .id? // empty | select(startswith("tab_"))' | head -n1)"
[ -n "$TAB" ] || { printf '%s\n' 'tab create did not return a tab id' >&2; exit 1; }
cmux browser "$TAB" state
cmux browser "$TAB" snapshot --interactive
cmux browser "$TAB" fill e1 "hello"
cmux browser "$TAB" click e2
cmux browser "$TAB" snapshot --interactive
```

`state` prints the tab's URL and title. Selectors are CSS selectors or snapshot
refs (`e3` or `@e3`). Re-snapshot after navigation, a modal opening or closing,
or any large DOM change, because refs go stale.

## Waiting

`navigate` returns as soon as the load starts. `wait` blocks until one
condition holds, then returns; do not poll with `eval`.

```bash
cmux browser "$TAB" wait "#results"
cmux browser "$TAB" wait --url-contains /dashboard --timeout-ms 15000
cmux browser "$TAB" wait --text "Saved"
cmux browser "$TAB" wait --load-state complete
```

The default timeout is 5000 ms (at most 120 s). On `timeout`, take a
`snapshot` and report what the page shows instead of retrying blindly. In the
REPL, use its Playwright waits (`page.waitForURL`, `locator.waitFor`).

## Screenshots

```bash
cmux browser "$TAB" screenshot --out page.png
cmux browser "$TAB" screenshot --selector "#chart" --out chart.png
cmux browser "$TAB" screenshot --full-page --out full.png
```

Without `--out` the PNG goes to a new file in the temporary directory and the
command prints its path; `--out -` writes the PNG to stdout.
A tab whose workspace is not on screen is captured too: its page is started
in the background, never focused. For an agent, `cmux window|pane|tab screenshot`
masks every browser pane in gray, its toolbar included, and refuses a browser tab no window shows
([cmux skill](../cmux/SKILL.md)): only the REPL's `page.screenshot()` hides
the secrets a page shows.

### Agent screenshots go through the REPL

From an agent, `cmux browser TAB|page|right screenshot` is refused with "Only
a person in cmux can run this action", and that includes the background tab
the agent opened itself (`browser right`). The refusal is a security rule, not
a focus rule (`unguardedCaptureRefusal`, fix(security) 45fe246e). The app's
control plane takes raw pixels. Only the browser host knows the vault, TOTP and
per-tab typed-secret values it must mask before pixels reach an agent, and a
tab an agent opened can still show a secret (the person signs in there, or
`secret` fills a field). The CLI capture answers only a person, or a loopback
page in a CI test build. Agents use the browser host's guarded capture on the
`cef` engine, which reaches the app's own tabs. It is a background read and
moves no focus:

```bash
BH="$(dirname "$(command -v cmux)")/cmux-browser-host"   # the app's Contents/Resources/bin
TAB=$(cmux browser right navigate "$URL" --agent "$NAME" | awk '$1=="tab"{print $2}')
"$BH" eval --engine cef --session "$NAME" \
  "await screenshot(await tabs.get('$TAB'), { path: 'page.png' })"
```

The PNG is written to the directory you ran the command in (the REPL's files
are limited to it and the system temp dir). `{ fullPage: true }`, a locator or
a ref work as in `screenshot()`. Without `--engine cef`, the REPL drives its
own headless tabs and `tabs.get` does not find the app's tab.

## Prove a local preview

When a web UI change runs on a Cloud machine, use the built-in proof helper so
the user receives the rendered page and the browser's errors in the same tool
result:

```js
await previewProof(5173, { path: "/" });
```

`previewProof(port, options)` opens `http://127.0.0.1:<port><path>` in the
machine/workspace browser in its own background tab, waits for the page load, collects `console.error`
messages and uncaught page errors, and takes a screenshot. Its result includes
the URL, both error lists, and a temporary PNG path. The transcript recognizes
that path as an image attachment and renders it with the error report. Pass
`screenshot: { fullPage: true }` when the whole page is needed; the default is
the viewport. The helper closes its tab on success or failure, preserving the
user's active tab and the REPL's current page. The screenshot is taken after
load. For errors that appear later, pass `settleMs: 1000` to wait that many
milliseconds after the screenshot before reading errors (default `0`).
Pass `timeout: 5000` to bound navigation in milliseconds
(default `30000`, `0` disables the navigation timeout). Both timing options
must be finite nonnegative numbers.

## Verify a flow before you say done

Before you tell the person a UI change works, click through the flow you
built and let the chat show the proof:

```js
await verifyFlow(5173, [
  { open: "/settings", note: "Open Settings" },
  { type: "#name", text: "Ada" },
  { click: "text=Save" },
  { expect: "Saved", note: "The save confirms" },
]);
```

Each step gets a screenshot and one line; the first failure skips the rest.
The chat draws the result as a pass/fail walkthrough under your final
message, so say what passed rather than pasting the screenshots. A failed
step means the change is not done: fix it and run the flow again. With no
dev server on the port it fails with "No dev server answers at …"; start the
server with `bg_start` first. Step shapes and limits:
[references/repl-guide.md](references/repl-guide.md).

## Passkeys: ask the person, do not stop and wait in chat

Request the passkey (the Passkeys bullet above) and wait for the person's
click, instead of asking in chat:

```bash
cmux browser right passkey --agent "<your name>" --reason "GitHub sudo" --wait
```

`--wait` returns once they clicked the banner (`status: triggered`, exit 0),
or the request lapsed (`expired`, 5 minutes; `--timeout-ms N`) or failed
(exit 1). Without `--wait`, read it later with `passkey-status REQUEST`. Then
`snapshot` to see where the page went.

## What the per-tab CLI does not cover

The per-tab commands have no saved state, console
capture, dialogs, downloads, recording or proxies. The REPL has all of them (see "Pick the surface"). Viewport and
device emulation is a tab verb (`cmux tab <tab_…> emulate`; see `cmux tab --help`).
Network routing, geolocation and offline emulation and `identify` have no agent
surface yet.

Some have UI actions that act on the browser nearest you (the focused one
when run outside cmux; they still need some browser to have focus) and return
no data:
`cmux browser screenshot-page`, `browser screenshot-section`,
`browser toggle-developer-tools`, `browser show-javascript-console`,
`browser delete-site-data`,
`browser toggle-design-mode` (Annotate Page), `browser toggle-focus-mode`.
List them with `cmux action list --noun browser`.
Page zoom of an app browser tab is `cmux tab <tab_…> zoom in|out|reset`, which
runs the app's zoom action on the tab's pane (the tab must be the one its pane
shows); the CLI never writes the browser tab record.

## Browser profiles

A browser profile has its own cookies, local storage, IndexedDB, cache and
permissions. Make a new, empty one for an agent's sign-ins, open tabs in it,
or move a tab into it. Each command is also an MCP tool: `browser_profile_list`,
`browser_profile_create`, `browser_profile_open` and `browser_tab_set_profile`.

```bash
cmux --json browser profile list                         # browser_profiles[]: id, name, color, icon, index
cmux --json browser profile create --name "Research"     # value.browser_profile.id
cmux --json browser profile open https://example.com --profile Research   # value.tab_id
cmux --json browser tab "$TAB" set-profile --profile Research
cmux --json tab "$TAB" show                              # extra.browser_profile_id
```

`open` takes an http or https URL. Without `--engine webkit|cef` the tab opens
in the person's default engine setting; `--pane <pane_…>` picks the pane (else
the focused one) and `--background true` keeps the pane's selected tab.

A profile is named by its id or its exact name. `set-profile` keeps the tab (same id and
position): the daemon moves the tab record and the app reloads the page at the
same URL in the target profile's store. The back/forward list and session
storage stay with the old profile, and the reload loses unsaved form input.
Agents may move any tab, also the person's. Do not move a tab into the
person's own profile unless they asked for it.

Agents cannot delete browser profiles, not even the ones they made. Only a
person deletes one (Settings, the palette or the menu, then the confirmation
sheet). The CLI and MCP have no delete command, and the daemon's
`delete-browser-profile` refuses every agent, script and CLI call.

## Troubleshooting

If `snapshot` or `eval` fails on a complex page, check where the page is first,
then read text by selector:

```bash
cmux browser "$TAB" state
cmux browser "$TAB" text body
```

`not_found` means the tab id or selector does not exist (list the tabs again).
`ambiguous` means a tab prefix matches more than one tab (use the full id).
`Tab … is not a browser tab of this app` means the id is a terminal tab or a
daemon browser; use `cmux browser browser_… …` for the latter. If the CLI and
this skill disagree, trust `cmux browser --help` and refresh the skill; do not
invent a target.

## Skill distribution and refresh

The repository copies are the source of truth: `.claude/skills/cmux-browser`
and `.agents/skills/cmux-browser` point at `skills/cmux-browser`. Do not edit a
mirror by hand. The supported Vercel installer (pinned here to the reviewed
`skills` 1.5.23 release) refreshes both global Claude Code and Codex discovery
roots and copies the complete skill (including references and templates):

```bash
# From this checkout while developing the skill:
npx --yes skills@1.5.23 add . --global --yes --skill cmux-browser --agent claude-code codex --copy

# From the published repository after the change is merged:
npx --yes skills@1.5.23 add manaflow-ai/cmux --global --yes --skill cmux-browser --agent claude-code codex --copy
```

Restart an agent session after a refresh if it cached the previous document.
The repository's `skills.sh` remains available for a Codex-only destination;
pass its `--dest` explicitly when that is the installation path:

```bash
./skills.sh --dest "$HOME/.codex/skills" --skill cmux-browser
```

Never commit home-directory skill copies, credentials or page contents from
authenticated tabs.

## Deep-dive references

| Reference | When to Use |
|-----------|-------------|
| [references/repl-guide.md](references/repl-guide.md) | The browser REPL: globals, snapshot, dialogs, cookies, incognito, history |
| [references/surface-discovery.md](references/surface-discovery.md) | Find and target an existing browser tab without focus changes |
| [references/commands.md](references/commands.md) | Every supported browser command, and what was removed |
| [references/snapshot-refs.md](references/snapshot-refs.md) | Ref lifecycle and stale-ref troubleshooting |
| [references/authentication.md](references/authentication.md) | Login and 2FA with the supported commands |
| [references/session-management.md](references/session-management.md) | Several tabs at once; saved state was removed |
| [references/video-recording.md](references/video-recording.md) | Recording was removed; what to capture instead |
| [references/proxy-support.md](references/proxy-support.md) | Proxy behavior |

## Ready-to-use templates

| Template | Description |
|----------|-------------|
| [templates/form-automation.sh](templates/form-automation.sh) | Navigate a given tab and snapshot for a form fill |
| [templates/authenticated-session.sh](templates/authenticated-session.sh) | Open a dashboard in a given tab and detect a login redirect |
| [templates/capture-workflow.sh](templates/capture-workflow.sh) | Save a snapshot and page state of a given tab |
