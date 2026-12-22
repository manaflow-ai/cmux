# Helper app instances: identity, links and storage

Requested 2026-12-21 (user): "we need a way of enabling the same helper app to be used across several
instances ... give each instance a link so that it's recoverable and give helper apps persistent storage
through cmux itself (cmux provides an api or precise storage / sandboxing to the app instance in accordance
with a link)".

Builds on protocol 2 (one process, one surface per pane), durable tab links (durable-links-DESIGN.md) and
`app.storage.*` (cmux-tui-core `apps/storage.rs`). The wire is PROTOCOL.md, "Instances and storage".

## 1. What was missing

- A pane's surface id is a new UUID each time a helper starts, so a helper could not tell which of its tabs
  came back. It was never told its tab's id or link.
- A helper could save nothing through cmux.
- `remoteLayer.state` found a tab's durable id through the pane that shows it, so `store_tab` was null
  whenever the tab's workspace was not on screen. A key built on that lookup would come and go.

## 2. Identity

The durable tab id (`tab_<32 hex>`) is the instance id; its link is `cmux://tab/<id>`, in the
running build's own scheme (a tagged build's opens that build). No second id exists.

| Event | Instance |
| --- | --- |
| Helper restart, crash, reload | same |
| cmux relaunch (the tab returns Paused, Start is the person's) | same |
| Tab moved to another pane or workspace of this Mac | same |
| Closed, then reopened by link or Reopen Closed Tab | same |
| Helper opened again, `surface.request` | new |

cmux does not duplicate a helper tab (`tab.duplicateToNewSplit` refuses every page tab). If it ever does, the copy is
a new tab, so a new instance with nothing saved.

- The page tab store owns the mapping from an open page to its store tab. It now tells the page's provider
  when it learns the id, instead of the provider asking which pane shows the tab.
- cmux sends `surface.open` once the id is known, with `instance`, `link` and the stored state, so the
  helper builds its view once, with its data. The wait is the daemon's reply to the tab's creation, at most 5
  seconds. A helper that does not say `ready.storage` is not held for it. A version 1 helper gets no
  `surface.open`; it gets the same in a `storage` message.
- A tab with no durable id on this Mac has no instance: one the daemon could not create, or one in another
  machine's workspace (cmux does not start this Mac's program from another machine's tab after a relaunch,
  so its data could never be reached again). Its storage is temporary and says so.

## 3. Storage

Two scopes: **instance** (one tab) and **shared** (every tab of the helper). Each has JSON values by key and
a folder for anything larger (SQLite, files).

- Owner: the terminal daemon, which already owns tabs, closed history and extension storage. The app only
  relays, over the helper's own socket. One file, `helper-storage.sqlite`, beside `apps-storage.sqlite`;
  folders are `helper-data/<helper key>/<shared or tab id>`, mode 0700.
- The file has a format version (`PRAGMA user_version`, 1). A cmux older than the file refuses it with
  `storage_newer` and changes nothing: its helpers keep their values in memory and say so. A file SQLite cannot
  read is renamed (`helper-storage.sqlite.damaged-<time>`), never deleted, and a new one begins; the folders stay.
- Semantics are `app.storage`'s: keys of 1 to 256 bytes, values up to 64 KiB of JSON, null deletes. The
  shared values hold 1 MiB and an instance 256 KiB, less than an extension's 4 MiB: they travel in one message
  as the helper starts, and cmux ends a helper that leaves 4 MiB unread. Folders have no quota (a helper can write anywhere anyway).
- Reads are local: the helper holds a copy of its values, so `storage["count"]` is synchronous and needs no
  round trip. A write applies there at once, goes out at the end of the run-loop turn, one message in flight
  per scope, and is one SQLite transaction. A refused write goes back to the stored value and reports why.
- A change to shared storage reaches the helper's other processes (a preview beside the approved build, a
  helper reached by socket) as `storage.changed`. Within one process the SDK shares one object.
- A daemon that restarts (an update) is asked again for about 15 seconds, so a change made meanwhile is kept.
- Shared storage that opens late (the daemon was away when the helper started) reaches the helper when it does:
  what cmux holds wins, and values it has none for are saved.
- `willQuit` flushes, and `quit` too when only the helper ends. cmux keeps reading a stopping helper's storage writes for the 2 seconds it
  has to exit, then closes the socket.

### Why not `UserDefaults` or `args`

A helper can use `UserDefaults` today, but it has no key for "this tab", nothing removes a closed tab's
data, and a rename of the bundle id loses it. Updating `args` was the other option: they are what the tab
was opened with, are shown to the person, and are the wrong place for state that changes.

## 4. Who owns the data (the rebuild problem)

The key is the added helper, as the person's approval names it, read from the code the kernel runs, never
from anything the helper says.

- Signed by a developer: team and bundle id. Every build is the same helper.
- Built on this Mac (ad hoc): each build has a new code hash, so the signature alone cannot say "the same
  app". The approval already answers this: an entry is a bundle id and the place it was added from, and a
  new build there runs in **Preview** until the person clicks Use This Build. Storage follows the approval:
  - the data belongs to the entry, so a rebuild finds it;
  - a build in Preview gets empty, temporary storage (`reason: "preview"`), because until the click it can
    be anyone's code at that path;
  - on Use This Build cmux starts that build again with the real data. Nothing is lost by it: none of the
    person's input reaches a build in Preview.
- A different app at the same path (another bundle id) is a different key. The same bundle id elsewhere is
  another helper until the person adds it, and gets its own data.
- When the person accepts the same helper under a new signature (ad hoc today, Developer ID tomorrow), the
  entry keeps its key (`storage` in the approval entry). Never from one developer team to another or to code no
  team signed: an app put in a signed helper's place under its identifier starts empty.

## 5. Lifetime

- Instance data lives while its tab is open or can be reopened. It goes when the closed record goes
  (Delete Permanently, Clear Recently Closed, retention), after the same `closed.delete`.
- A tab of an incognito workspace gets no storage (`reason: "incognito"`): nothing of it stays on disk. What the
  helper shares between its tabs is still kept.
- A deleted folder is moved to `helper-data/.trash` at once and emptied on a thread, so a large one or a helper
  still writing in it holds nothing up.
- Safety net: on the first use after a daemon start, an instance whose tab is neither open, closed nor
  stashed is marked; it is deleted only when it is still unreachable 30 days later. A bug, a crash or an
  older daemon therefore cannot delete state at once.
- Shared data and all instances go when the person removes the helper in Settings and chooses to delete its
  data there. The data goes first; when that fails the helper stays listed, to be asked again. `cmux helper remove` and a plain Remove keep it, and adding the helper again finds it. No
  command deletes a person's data.
- Updates, crashes and downgrades delete nothing. An older cmux ignores the file.

## 6. Isolation, honestly

A helper runs as the person, with full access, and all its panes share one process. So:

- Per-instance storage is **scoping, not a security boundary**. Panes of one helper can read each other.
- Through the API, cmux never gives a helper another helper's data: messages carry no helper name; the key
  comes from the connection, and a surface only names panes of that connection. The daemon takes the
  storage operations only from the verified cmux app, and refuses them to helpers at every access level.
- A hostile helper can read the files directly, as any program of the person can.

**App Sandbox, later.** An opt-in sandboxed helper with only its container would make the boundary real.
Worth offering for helpers from other people, not for the person's own. It needs: storage over the socket
only (done), folder access by a security-scoped bookmark or a container path instead of a plain path, fences
without the bootstrap name (already optional), and a card that says "sandboxed". Not built now.

## 7. Compatibility

Additive; protocol stays 2. `ready.storage`, `surface.open.{instance, link, storage}` and the messages
`storage`, `storage.set`, `storage.result`, `storage.changed` are new and optional.

| | New cmux | Older cmux |
| --- | --- | --- |
| New SDK | everything | `instance` and `link` nil; storage works in memory, `isPersistent` false |
| Older SDK | as before, no wait, no storage | as before |

A daemon without the operations, or one that cannot be reached, is the older-cmux column with
`reason: "unavailable"`. A scope that opened without its data never writes over it: it stays temporary until
the pane starts again.

## 8. The Swift API

`surface.instance`, `surface.link`, `surface.storage`, `helper.storage` (shared), `@CmuxStorage("key")` and
`@CmuxStorage("key", scope: .shared)` for SwiftUI, and `RemoteLayerSurface(rootView:)`, which connects them. A factory that reads saved values itself passes its
`open` on (`RemoteLayerSurface(view:open:)`): the SDK keeps no global "tab being opened". A
storage is a dictionary of JSON with `Codable` access, `observe`, `onError`, `directory` and `isPersistent`.
`@CmuxStorage` follows `@SceneStorage`: same shape, any `Codable` value, per tab.

## 9. Left for later

- A re-signed helper that is removed and then added again under the new signature starts empty: its key lived in
  the removed entry. The same when an older cmux saves the list meanwhile. Its data stays on disk.
- Moving an ad hoc helper to a new path keeps its data only if it is moved back; an explicit "this is the
  same app" step in the Add card would solve it.
- A list of removed helpers that still have data, with Delete.
- Pane, workspace and screen links (persistent-ids D1).
