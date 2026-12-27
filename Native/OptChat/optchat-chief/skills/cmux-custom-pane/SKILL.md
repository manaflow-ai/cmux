---
name: cmux-custom-pane
description: Build the user a custom pane in cmux, a small web app of their own (a dashboard, board, tracker or panel) that reads and drives cmux through cmux.call, opened beside the chat with hot reload; also edit one or submit it to the cmux App Store for review. Use when the user asks for a pane, panel, widget, dashboard or web app inside cmux; a native macOS app (SwiftUI or AppKit) in a pane is cmux-native-pane instead.
cmux-managed: true
---

# Build a custom pane

A custom pane is a local app: a folder with a manifest and a `web/` page.
cmux shows the page in a sandboxed web view; the page's only way out is
`cmux.call(op, params)`, which the app supervisor decides under the app's
grant. Saving a file reloads the open pane, so build it in small steps and
let the user watch.

A native macOS app (a SwiftUI or AppKit view) shown in a pane is not a custom
pane: follow the cmux-native-pane skill for that.

## 1. Make the folder

Use the bundled `cmux-tui` companion for the supervisor read commands below.
The curated `cmux` CLI does not expose `raw`; both binaries ship together.
Keep using `cmux` for the App Store and pane actions.

```sh
LOCAL=$(cmux-tui --json raw command --request-json '{"cmd":"apps-list"}' | jq -r .local_dir)
NAME=standup-board   # lowercase letters, digits and dashes, starts with a letter
test -n "$LOCAL" && test "$LOCAL" != null || exit 1
mkdir -p "$LOCAL/$NAME/web"
```

The app's id is `local/$NAME`. Write `"$LOCAL/$NAME/cmux-app.v2.json"`:

```json
{
  "manifestVersion": 2,
  "id": "local/standup-board",
  "name": "Standup Board",
  "version": "0.1.0",
  "description": "One line on what it shows.",
  "engines": { "cmux": "^2.0" },
  "runtime": { "web": { "root": "web/" } },
  "implements": { "cmux.pane/1": { "web": "web/index.html", "title": "Standup Board" } },
  "scopes": { "workspace:read": "List your workspaces." },
  "optionalScopes": {},
  "files": ["web/"]
}
```

Then `web/index.html`, `web/app.js` and `web/style.css`.

## 2. The page's rules

- Scripts load from files only: `<script src="app.js">`. Inline `<script>`,
  `eval`, frames, forms that post and other origins are blocked.
- No network: no CDN, no `fetch` to the internet. Copy a library into `web/`
  if you need one. Styles may be inline.
- Read and act through `cmux.call(op, params)`. It resolves to the op's
  value itself (no `{value}` wrapper) or throws an `Error` with `error.code`:
  `scope.missing` (not granted), `operation.unsupported`, `gesture.required`
  (ops that move focus never run from a pane). Current cmux defines the
  `cmux` global in every pane; older builds only have the page bridge. Never
  declare your own top-level `cmux` (a `const` or `let` named `cmux` in `app.js` fails to load
  where the global exists). Call through this helper instead, which works on
  both:

  ```js
  // Uses the pane's cmux global, else the page bridge on older cmux builds.
  let paneCallId = 0;
  async function paneCall(op, params = {}) {
    if (globalThis.cmux?.call) return globalThis.cmux.call(op, params);
    const host = globalThis.webkit?.messageHandlers?.cmuxPage;
    if (!host) throw Object.assign(new Error("page.unhosted"), { code: "page.unhosted" });
    const reply = await host.postMessage({ t: "call", id: ++paneCallId, op: `${location.host}.${op}`, params });
    if (reply.t === "ok") return reply.value;
    throw Object.assign(new Error(`${reply.code}: ${reply.message ?? ""}`), { code: reply.code });
  }
  ```
- No event stream reaches a pane yet: read again on a timer (every few
  seconds) or on a button.
- Every scope the page uses goes in the manifest with a reason the user
  reads. Reads in `scopes`; anything that changes something in
  `optionalScopes`, and tell the user to allow it. Describe what the scope
  lets any code in the pane do, not only how this page uses it: a granted
  scope is not tied to a click, so `terminal:execute` reads "Send input and
  commands to your terminals while this app is enabled.", never "Send the
  line you type".

| Op | Scope | Answer |
| --- | --- | --- |
| `workspace.list` | `workspace:read` | the workspaces (`id`, `name`, `focused`, ...) |
| `terminal.list` `{workspace}` | `terminal:read` | the terminals (`id`, `title`, `cwd`, ...) |
| `terminal.screen.read` `{workspace, terminal}` | `terminal:read` | the visible screen |
| `terminal.input.write` `{workspace, terminal, text}` | `terminal:execute` | sends the text |
| `agent.list` | `agent:read` | the agents and their states |
| `agent_tree.list` | `agent_tree:read` | `{chiefs, nodes, compaction}` with structural IDs, parent links, states and compactor slots |
| `feed.list` | `feed:read` | the feed |
| `app.storage.get` / `app.storage.set` `{key, value}` | `storage:local` | the app's own data |

`console.log`, `console.error` and uncaught errors go to the app's log.
Read it to debug:

```sh
cmux-tui --json raw command --request-json '{"cmd":"apps-logs","app":"local/standup-board"}'
```

## 3. Install and open it

An agent cannot install an app. Open its listing and hand the user one line,
"Click Install for Standup Board; it asks to read your workspaces":

```sh
cmux app store --app local/standup-board
```

Once it shows as installed, open it beside the chat and keep building; each
save reloads it:

```sh
cmux app open --app local/standup-board
```

For a Chief or agent map, call `await paneCall("agent_tree.list", {})` and
declare `"agent_tree:read": "Read the Chief and agent tree structure."` in
`scopes` (or `optionalScopes`). The result is a snapshot of the Mac's
current agent lanes. Draw a root for each entry in `chiefs`, then connect
each entry in `nodes` to its `parent_id`. A null parent means the agent is
independent or its parent cannot be resolved. The node `kind` is `agent`,
`subagent`, `turn` or `compactor`. The IDs match the session IDs in
`agent_chat.list`. Only request that separate grant if you need chat details.
`compaction.slots` lists the visible compactor sessions with a zero-based
`slot` (null for older sessions). `compaction.active` counts these sessions,
including warm ones. It does not measure the configured pool capacity.
The tree omits titles, prompts, transcripts, working folders and raw tags.

A local app starts sandboxed with only its read scopes. When the page needs
an optional scope, the user allows it in the App Store, under Installed.

## 4. Submit it to the App Store

Only when the user asks to share it. They need a cmux Cloud sign-in and a
publisher name equal to their GitHub account or organization. Add
`"repository": "https://github.com/<publisher>/<repo>"` to the manifest, then
tell them: App Store, Installed, the app, Submit for Review. A reviewer
approves or rejects it; once approved, anyone can get it from the store's
Community section, and each new version goes through review again (raise
`version` first).
