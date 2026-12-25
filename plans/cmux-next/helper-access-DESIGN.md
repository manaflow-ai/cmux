# Helper apps that use cmux

A helper app is another program whose view cmux shows in a pane (any-content panes,
`Packages/Shared/CmuxRemoteLayerKit/PROTOCOL.md`). This plan lets a helper the person approved use cmux itself: read
what is open, and drive it, as the `cmux` command line does.

## What the person sees

Nothing new to learn. The steps are the ones any-content panes already have: the Add card, Preview for a rebuilt
local helper, Use This Build.

- A helper that asks to use cmux gets one more sentence on the Add card. The card is two short paragraphs: who made
  it and who asked, then what it gets.
  - Shows only: "It will show in a pane and see what you type there."
  - Asks to see: adds "It can also see your workspaces, tabs and agent status."
  - Asks to control: adds "It can also read and type into your terminals and chats, and run commands."
- The buttons stay Add and Not Now. One click on Add gives the helper what the card said.
- `cmux helper access NAME` shows a helper's level. `cmux helper access NAME none` takes it away at once.
  `cmux helper access NAME control` shows a card and waits for the person's click.

## Levels

| Level | What the helper may do |
| --- | --- |
| none | Nothing of cmux. Every helper starts here. |
| see | Read workspaces, panes, tabs, titles and agents' status. No terminal or chat text, no changes. |
| control | What the `cmux` command line can do, apart from what only the person may do. |

A helper says which level it wants with `CMUXHelperAccess` (`see` or `control`) in its signed `Info.plist`. The
level in effect is the lower of what the person gave and what the running code asks for.

A level is not in effect, whatever the person gave, when:

- the helper's code is not sealed (macOS does not check the code it loads, so cmux cannot say what runs);
- the helper is a new local build still in Preview. Use This Build carries the level over.

## What stays the person's

Whatever a helper's level, only the person can:

- answer any consent card (these take a real click that no program can make);
- add a helper, or raise any helper's level;
- read or import cookies, passwords, passkeys, keys and tokens, or have a secret delivered;
- move a session to another machine, or pair one;
- switch or roll back the cmux build;
- read another pane's picture or accessibility tree;
- call any `debug.*` method.

A helper or an agent may ask for more access. cmux then shows its card, and only the person's click gives it.

## How it is enforced

Two places check every request, so neither depends on the other.

**The app's control socket.** cmux knows a started helper, and everything it starts, by the kernel's process id. On
every request line it looks up that helper's level, so a level that was lowered is gone from the next request, and
the helper's open event streams end. Each control method has a class in one table (`ControlHelperPolicy`): open at
see, open at control, or never. A method the table does not name is refused. A test reads the source for every
registered method and fails when one has no class, so a new method is closed to helpers until someone decides.

**The terminal daemon.** cmux tells the daemon each helper's level and gets back a credential that names the helper.
The daemon keeps the level in its own table and checks each request made with that credential against it, so
lowering takes effect there on the next request too. What a helper does is recorded as that helper's, not as the
person's or an agent's.

A helper with a level is admitted in both socket modes, including the one that takes only programs started inside
cmux. A helper without one is refused in both.

## How a helper reaches cmux

cmux tells the helper its level in the first message it sends (`hello.cmux`) and again whenever the level changes
(`access`). With a level, those messages carry the control socket's path, the path of the `cmux` executable and the
variables to run it with. A helper cmux starts also gets them in its environment. cmux's secrets file and tokens
never reach a helper.

The Swift SDK wraps this as `helper.cmux`:

```swift
helper.cmux.onAccess = { level in view.showsWorkspaces = level >= .see }
let list = try await helper.cmux.run("workspace", "list")
let snapshot = try await helper.cmux.call("snapshot.get")
```

A refused call throws an error with a code: `helper_access` (the level is too low) or `person_only`.

## Where things are kept

- A helper's level is kept with the helper in the list of added helpers, in cmux's Keychain. Another program cannot
  change it without macOS asking the person.
- Removing a helper removes its level.
- Each request a helper makes is logged with the helper's id, the method and whether it was refused, and counted
  (`calls`, `calls_refused` in `cmux helper state`).

## Decisions

- **No rate limit.** A helper is an app the person chose, working on their own Mac. Requests are logged per helper.
- **One click.** The Add card is the only question. There is no second dialog for access.
- **Credentials stay out, even at control.** A helper that needs a secret asks the person for it itself.
- **Not sealed means none.** The card for such a helper promises nothing of cmux, and Add gives nothing.
- **Attached helpers** (reached by their own socket, not started by cmux) are not cmux's children. The socket
  checks them like any other program the person runs. cmux still tells them their level.

## Not in this plan

- A sandbox for helpers.
- Notarization checks.
- A folder cmux manages for installed helpers (`~/Library/Application Support/cmux-next/helpers/NAME/`, and for a
  tagged build `~/Library/Application Support/cmux-next/builds/<key>/helpers/NAME/`). cmux never writes helpers
  into its own app bundle. This comes after the access work.
