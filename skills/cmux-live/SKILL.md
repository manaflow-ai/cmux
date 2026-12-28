---
name: cmux-live
description: "Try a cmux webviews/ or daemon change live, no build or relaunch: `cmux app try .` runs a copy of the nightly beside the person's app (`cmux live start --rust` for the daemon). Use for hot reload or before asking for a dev build."
---

# cmux live

## Try it live before you ask for a dev build

Most cmux changes can be tried with no app build and no relaunch. Try them in a copy of the
person's app (`cmux app try .`), not in the app they are using: pointing their app at a dev
server, or back, reloads every page and agent chat they have open. Before you request a dev build, or tell the person they
need one, take the first row that covers the change:

| The change | Try it with |
|---|---|
| Your edits under `webviews/` (and the daemon's Rust beside them) | `cmux app try .` from the checkout: a fresh copy of the installed nightly runs beside it, with this checkout's web UI (a dev server, so saves show live) and daemon Rust put in; `cmux app try . --stop` when done |
| Your edits to the daemon's Rust (`cmux-tui/`, acpmux) | `cmux live start --rust --build-host HOST` |
| Someone's pull request | `scripts/cmux-next/try-pr.sh N`: its web UI is served and a daemon PR's daemon is swapped in, in a side copy of the app (`--here` for the person's own app); it requests a dev build only when the PR needs one, and says why |
| A merged commit, before the nightly | `scripts/cmux-next/hot-apply.py apply SHA` (its web and daemon parts) |
| Swift edits inside function bodies | a tagged DEV build is live from launch (`./scripts/reload.sh --tag T --launch`, then save); any other build: `cmux live start --swift` (docs/cmux-next/live-code.md) |
| Swift and web edits together, in a tagged DEV build | `./scripts/reload.sh --tag T --launch`: the app launches on this checkout's webviews dev server (on by default, `scripts/cmux-next/dev-live-web.sh`), so later saves under `webviews/` show in it in about a second; reload again only for Swift. It never points the person's own app anywhere |

Only a change none of these takes (a new stored property or type in existing Swift, a resource, a
manifest, Rust the app links through FFI) needs the dev build. `scripts/cmux-next/live_apply.py
BASE HEAD` sorts a change the same way try-pr does. Of the last 1,000 NEXT pull requests that touch
the app, about 42% went into a nightly this way with no build; of the newest 300 merged (2026-11-15), 70% of the Mac-app ones.

`cmux app try .` is the default: the person's own app is not touched. `cmux live start` runs a
cmux checkout's webviews dev server (Vite) and points the running cmux itself at it; use it only
in a copy (`cmux --app-socket SOCKET live start`, the socket `cmux app try` prints) or when the
person asks for their own app, because each start or stop reloads every page they have open. From then on, a saved edit under `webviews/` shows in every open page and agent
chat, in WebKit and Chromium tabs alike, with no app build and no relaunch. Chats keep their
state; React components hot reload in place.

```bash
cmux live start                      # the checkout around the current folder
cmux live start --worktree ~/src/wt  # another checkout (a worktree for one change)
cmux live status                     # what cmux loads its web UI from, and why
cmux live stop                       # back to the web UI cmux shipped with
```

A person does the same from the app: Cmd-Shift-P > **Edit cmux Live…** (it asks for the
checkout), **Stop Editing cmux Live**, or the same buttons at the end of Settings > General.

## How to work with it

1. Make or pick a worktree for the change and run `cmux app try .` in it. Work in the copy it
   prints; leave the person's app alone. In a copy, one dev server runs at a time; starting
   another checkout replaces the first.
2. Edit files under `webviews/`. Do not build the app or relaunch cmux to see the change; tell the
   person to look at the page or chat that changed.
3. Serve a tree close to the running app's commit (`cmux version` shows it): a much newer tree may
   call page bridge ops the app does not have yet.
4. When you are done, `cmux app try . --stop`, unless the person wants to keep looking.

## The daemon's Rust

`cmux live start --rust` does the same for the terminal and agent daemons: each saved `.rs`,
`Cargo.toml` or `Cargo.lock` under `cmux-tui/` builds the daemons it reaches and swaps the running
daemon for the build, keeping every terminal (same shell process, same screen) and agent session.

```bash
cmux live start --rust --build-host HOST   # build over ssh on HOST; never build on the person's Mac
cmux live status                           # the last swap: which save, each step's seconds
cmux live stop --rust                      # stop watching and restore an app-owned daemon
```

Plain `cmux live stop` stops only the web dev server. `cmux live stop --rust` stops the Rust
watcher and restores the app's own terminal daemon; standalone daemons and acpmux retain their last
swapped builds. A build can still be settling after stop returns: `cmux live status --rust` shows
whether the watcher remains active. If restoring the app's daemon fails, retry `cmux live stop --rust`.

The build host must build for the daemon's platform (a Mac build box for the app's daemon on a
Mac). A one-line edit in cmux-tui-core takes tens of seconds, nearly all of it compiling
(cmux-tui-core and cmux-tui are large crates); the swap itself is under a second. A build error
leaves the running daemon as it was; `cmux live status` shows the error.

## Chromium's renderer code

`cmux live start --chromium --build-host HOST --src SRC` does the same for renderer-side code in the
CEF fork: each file saved under `.cmux-dev/chromium/<chromium path>` builds `libcef` on HOST's warm
tree, swaps Chromium Embedded Framework inside the app, ends the app's renderers and reloads its
Chromium tabs. The app and every session stay up. Browser-process code still needs a relaunch, and
each swap waits about a minute for the framework to relink. `cmux live stop --chromium` puts the
tree back.

Swift outside function bodies still needs a build; edits inside them take a live code build (above).

## When it does not change

- `cmux live status` starts with what the app loads its web UI from and why (the cmux Live
  setting, `web-dev.json`, whether its server answers with its token, when it stopped on its own),
  then the details. The switch is Settings > General > cmux Live, `updates.liveWebReload` (on by default); the person turns it
  back on there, or answers the question of `cmux settings set updates.liveWebReload true --confirm`; an agent cannot.
- The dev server's log is in the status output's state folder (`dev-server.log`).
- cmux loads only a dev server that proves it holds the token `start` wrote; one started some
  other way is ignored. Start it with `cmux live start`, not `bun run dev` by hand.
- A page that goes blank or shows another page: the server's checkout predates the 404 for files
  it lacks, or lacks that page. Pull, `cmux live start` again, and serve a tree near the app's commit.
- `cmux live` and Live Web Reload are one feature: the command starts it, the setting lets the app
  load it. Swift, Rust and Chromium are `--swift`, `--rust` and `--chromium` of the same command.

The full guide, including remote slots and following a pull request's head, is
`docs/cmux-next/hot-reload.md`.
