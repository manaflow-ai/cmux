# cmux Classic beside cmux NEXT

Status: built, 2026-12-22. Request: people moving from Classic want the old app for a few more days.

NEXT took Classic's place: same bundle id (`com.cmuxterm.app`), same update feed. macOS runs one app per bundle id,
so the two cannot both be open. NEXT's id stays. Classic gets a new one.

## What ships

- `scripts/cmux-next/bundle-classic.sh` puts Classic's last release (v0.65.2.2, pinned by SHA-256, the same pin as
  `ClassicRelease.swift`) in `Contents/Library/cmux Classic.app` with a new identity, and signs it. No Classic source
  changes and nothing of it is built again.
- **Open cmux Classic**: the cmux menu, the palette, `cmux settings open-classic` (action `updates.openClassic`). A
  build that carries no Classic leaves the row out of the menu.
- The first open copies Classic's data. Later opens copy nothing.
- Classic runs from a copy in `~/Library/Application Support/cmux-next/classic-app/<id>/`, not from inside NEXT: an
  update of NEXT replaces its bundle and would take the files from a running Classic.

Rules in Rust (`cmux-app-ffi`, `src/updater/classic_app.rs`); Swift passes paths, writes preferences and launches.

## The id

| NEXT | Its Classic |
| --- | --- |
| `com.cmuxterm.app` | `com.cmuxterm.app.staging.classic` |
| `com.cmuxterm.app.debug.<tag>` | `com.cmuxterm.app.debug.<tag>.classic` |
| `com.cmuxterm.app.<channel>` | `com.cmuxterm.app.staging.classic-<channel>` |

Classic decides its behaviour from its id. One it does not know (`com.cmuxterm.app.classic`) gets **stable's** control
socket and updates itself from the public feed. Under `.staging.` and `.debug.` it has a socket of its own and asks no
feed. Its backend is production either way.

## What could collide

| Thing | Classic beside NEXT |
| --- | --- |
| Preferences | Own domain. Copied once, without NEXT's and Sparkle's keys. |
| Windows, scrollback, histories, agent journal | Files named by bundle id. Copied once to the new names. |
| Browser history, `config`, `config.ghostty` | Own folder. Copied once. |
| Control socket | `/tmp/cmux-staging-classic.sock`; NEXT's is `~/.local/state/cmux-next/cmux.sock`. |
| `cmux:`, `ssh:`, `http:` links, file types, Services | Removed from Classic. NEXT answers them. |
| Updates | No feed, no checks. |
| Login items | Classic registers none. |
| Global shortcut | Off in the copy: one shortcut cannot show both apps. |
| Agent chats that resume at launch | Off in the copy. NEXT brought the same chats over, and one resumed in both apps has two writers. Settings > Terminal turns it on. |
| iPhone pairing | Off in the copy; the Mac's pairing identity stays NEXT's. |
| `~/.config/cmux/cmux.json` | Classic's alone; NEXT reads `cmux-next.json`. |

## Not carried over

- Sign-in: the Keychain item belongs to the old id. Sign in once in Classic.
- Browser cookies: NEXT writes the same WebKit store under the shared id, so a copy of it could be torn. Sign in to
  sites again.
- The Cloud tunnel extension and passkeys need Apple profiles for the new id.
- Workspaces made in Classic from here on do not come over by themselves: the import reads the four old channels
  (`cmux-classic-import`). Adding this id there is the follow-up if people want it.

## Alternatives

| | Works | Cost |
| --- | --- | --- |
| `open -n` on an old copy | No. Same id: shared preferences, windows file and socket; the old copy updates itself to NEXT. | — |
| Separate download | Yes, with the same re-signed app. | A release artifact, a page, a second thing to find. NEXT's size does not change. |
| **Inside NEXT** (this) | Yes, offline, one menu item. | +78 MB per download (336 → about 414 MB), +233 MB on disk, for everyone. |

Keep it inside NEXT for the migration window only. Remove the `Bundle cmux Classic` step in `release.yml` when it ends:
the menu row goes with it, and a Classic already opened keeps its app and its data. If the size matters sooner, the same
signed app can become an on-demand pack (`bundle-size-DESIGN.md`).
