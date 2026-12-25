# Any-content panes: protocol and SDK

## Overview

An any-content pane shows another program's view inside cmux. The program, a helper, is its own process: it draws
its view into a Core Animation context it owns and tells cmux that context's id. cmux shows the context in a pane
through a `CALayerHost`, so the picture moves, clips and resizes with the pane, and sends everything the person does
in the pane (mouse, keys, text, scrolls, gestures, drops, accessibility actions) to the helper over one Unix socket.
If the helper crashes, hangs or misbehaves, the pane says so and cmux keeps running.

The package has three products:

| Product | What it is |
| --- | --- |
| `CmuxRemoteLayerWire` | The messages and their framing, and the Mach path resize fences take. cmux and Swift helpers both use it. |
| `CmuxRemoteLayerKit` | The helper SDK: `RemoteLayerHelper` hosts an `NSView` and replays cmux's input on it. |
| `cmux-remote-layer-sample` | The sample helper. |

## Versions

The protocol version is `2` (`remoteLayerProtocolVersion`). Version `1` remains accepted for existing one-pane
helpers. Either side can speak first. cmux advertises `versions: [1, 2]` in `hello` and uses `version: 1` until the
helper selects a version in `ready`. A helper can send its selection immediately. cmux queues surface traffic until
then. Unknown versions end the connection. Version 1 keeps the original single-pane messages and the SDK's
`RemoteLayerHelper(name:view:)` initializer. A second simultaneous pane requires a version 2 helper.

Messages with a `t` the reader doesn't know are skipped, and extra keys in a known message are ignored. New message
types and new optional fields can therefore be added without a version change. Changing or removing a field, or
adding a required one, needs a new version.

## Connecting

A helper reaches cmux one of two ways. The SDK's `run()` picks the right one from the environment.

**cmux starts the helper.** cmux makes a socket pair and starts the helper with one end as file descriptor 3, and
sets `CMUX_REMOTE_LAYER_FD=3`. The helper's stdin is `/dev/null`; stdout and stderr are cmux's. Its environment holds
only a few of cmux's variables (see [Isolation and safety](#isolation-and-safety)). When the socket closes, the helper
should exit (the SDK does, with status 0).

**The helper is already running.** The helper listens on a Unix socket, given as `CMUX_REMOTE_LAYER_LISTEN` or
`--listen PATH`, and cmux connects to it. The SDK's listener:

- removes any file at the path, binds, sets the socket file to mode `0600`, and listens with a backlog of 1;
- accepts only a peer whose user id (`getpeereid`) is its own, and closes any other connection;
- given an admission (`start(listen:admitting:)`), also asks it about each such peer, off the main thread, with the
  peer's audit token (`LOCAL_PEERTOKEN`, taken by the kernel at the peer's `connect`), and closes a connection it
  refuses; it takes no other connection while it asks. Without one, any process of the user is taken;
- serves one helper connection; version 2 can host many surfaces on that connection. Version 1 waits for the current
  pane to close before accepting the next one. It does not watch the socket
  meanwhile: a second connection waits in the backlog.

cmux checks the same thing from its side: after connecting, it refuses a helper that runs as another user.

## Wire format

- One message per line: a JSON object followed by `\n` (newline-delimited JSON). Empty lines are skipped.
- The key `t` names the message type. The other keys of the same object are its fields; only `surface.message` wraps another message. Nested envelopes are invalid.
- Every field in the tables below is required unless it is marked optional. A known message missing a field, or a
  line that isn't a JSON object with a string `t`, is a protocol error.
- A line may be at most 8 MiB (`RemoteLayerFraming.maxLine`). A longer line is a protocol error.
- An unknown `t` is skipped, never an error.
- Coordinates are in points, measured from the pane's top-left corner, unless a field says otherwise.
- `modifiers` is `NSEvent.ModifierFlags.rawValue`. Phases are `NSEvent.Phase.rawValue`. Drag operations are
  `NSDragOperation.rawValue`.

## Helper runtime and surfaces

Version 2 starts one process per added helper and reuses its connection for every pane. A listening helper is
identified by its socket. The process receives `hello.cmux` even with no pane. Its initial geometry can be a 1×1
placeholder. Draw only when cmux sends `surface.open` with an id,
geometry, appearance, focus and surface arguments. Later messages use a `surface.message` envelope containing that id
and the existing v1 message as `message`. A helper can ask cmux for another pane with `surface.request`, which opens a
new tab in the active workspace without taking focus. The request can supply arguments and a title. It cannot
select another executable. A tab waiting to be mounted starts hidden with placeholder geometry and gets its
actual size on reveal. Closing a surface sends `surface` with `closed`, followed by `surface.close`. Ignore
traffic for closed IDs. Process messages (`hello`, `ready`, `access`, `accessRequest`, `lifecycle`, `surface.request`
and `quit`) have no surface ID.

The helper sends one process-level `ready`. For each `surface.open`, it sends the resulting Core Animation `context`
inside a message addressed to that surface. cmux keeps that context id with the surface, so another surface can be
opened, resized, focused or hidden without replacing its sibling's hosted layer.

The helper receives `surface` lifecycle messages with `state` `focused`, `visible`, `hidden` or `closed`. `reason` is
one of `tab_switched`, `workspace_switched`, `window_minimized`, `occluded` or `app_hidden`. SDKs map an unknown
future state to `unknown` and pause drawing. Hidden surfaces receive no frame or resize work.

App lifecycle messages use `t: "lifecycle"` and an `event` of `appearance`, `cmuxActive`, `cmuxInactive`, `idle`,
`resumed`, `willQuit` or `accessChanged`. `willQuit` gives the helper approximately two seconds to flush. Access,
control socket, terminal daemon, events and notifications have the same values with or without a surface. A crashed
background helper restarts even with no surfaces. Retries wait 1, 2, 4, 8, 16 and then 30 seconds, resetting
after a minute of stable running. Existing surfaces reopen with their current geometry, appearance, focus and
arguments. An intentional successful exit stops retries. Sleep, display sleep and leaving the login session
produce a single `idle` until all three conditions clear. `accessChanged` carries the current access facts.

A signed helper can declare `CMUXHelperBackground` as a Boolean in its `Info.plist`. When the person's open-at-launch
choice is enabled, cmux starts that helper during launch with the same access grant and keeps supervising it even while
it has no surface. The default for helpers that declare the key is enabled. A pane opened later joins the process with
its own `surface.open` arguments. The helper tab menu's **Open at Launch** overrides the signed default in either
direction. Only approved, sealed builds qualify. The `remoteLayer.helpers.check` result includes the signed
`background` flag and effective `open_at_launch` choice for an added helper. Removing the approval stops the
helper. Use `open.args` for each surface. For compatibility, the first launch can also supply process arguments.

The SDK keeps `helper.cmux` alive across surface closes. Use its existing access, event and notification APIs
at process scope. The factory creates a separate view, window, input state and Core Animation context per ID.
The SDK pauses frame signals and drawing while hidden. Stop any custom renderer in `onSurfaceState` too. The focused
view keeps its focus and selection, so the person types on where they were when the pane shows again.
App-level state does not depend on a surface: `helper.isActive`, `helper.isIdle` and `helper.theme` read the same
with no pane open as with several, and reset when cmux disconnects. Unknown `state`, `reason` and `event` values
decode as `unknown`; treat an unknown surface state as hidden.

```swift
let helper = RemoteLayerHelper(name: "Monitor") { open, cmux in
    let surface = RemoteLayerSurface(view: MonitorView(arguments: open.args))
    surface.setTitle(open.args.first ?? "Monitor")
    return surface
}
helper.onSurfaceState = { state in print(state.id, state.state, state.reason as Any) }
helper.onIdle = { idle in print("idle", idle) }
helper.onWillQuit = { savePendingChanges() }
helper.run()
```

Call `helper.requestSurface(args: ["history"])` from a running helper to show another pane.

The v2 additions use these shapes:

| `t` | Fields | Direction |
| --- | --- | --- |
| `surface.open` | `id`, `geometry`, `appearance`, `focus`, `args`, `instance`, `link`, `temporary` (the last three optional; see [Tabs that last](#tabs-that-last)) | cmux to helper |
| `surface.close` | `id`, `reason` (optional) | cmux to helper |
| `surface` | `id`, `state`, `reason` (optional) | cmux to helper |
| `surface.message` | `id`, `message` (a v1 message object) | both directions |
| `surface.request` | `args`, `title` (optional) | helper to cmux |
| `lifecycle` | `event`, `appearance` or `access` when applicable | cmux to helper |

```json
{"t":"ready","version":2,"pid":4242,"name":"Color Picker"}
{"t":"surface.message","id":"a","message":{"t":"context","id":2193827}}
{"t":"surface.message","id":"a","message":{"t":"ack","seq":1}}
{"t":"surface","id":"a","state":"hidden","reason":"tab_switched"}
```

## Messages

### cmux to helper

| `t` | Fields | Meaning |
| --- | --- | --- |
| `hello` | `version`, `geometry` (object), `appearance` (object), `focused`, `active`, `canvas` (optional), `cmux` (object, optional), `links` (optional), `tabs` (optional) | The process greeting. Optional `versions` lists accepted protocols. `geometry` and `appearance` have the fields of the messages below, without `t`. `canvas: true`: cmux places a root layer larger than the pane by its top-left corner (see [The context](#the-context)); without it, keep your root layer the pane's size. `cmux`: what you may use of cmux itself (see [Using cmux from a helper](#using-cmux-from-a-helper)); an older cmux sends none. `links: true`: cmux opens your web links (`link.open`, see [Links](#links)); without it, open them yourself. `tabs: true`: cmux answers `tabs.check` (see [Tabs that last](#tabs-that-last)). |
| `geometry` | `width`, `height`, `screenX`, `screenY`, `scale`, `fence` (optional) | The pane's size in points, its bottom-left corner in AppKit screen coordinates, and its screen's backing scale. Size your view to `width` x `height` and draw at `scale`. With `fence`, put the new size on screen in the commit that carries fence `fence` (see [Resizing in step](#resizing-in-step)), then answer `resized`. |
| `appearance` | `dark`, `background`, `foreground`, `accent` | Light or dark, and the theme's colors as `#rrggbb`, so the helper can match the pane around it. |
| `focus` | `focused` | The pane got or lost cmux's keyboard. |
| `activation` | `active` | cmux's window holding the pane is key in the active cmux. Draw controls active or inactive to match. |
| `mouse` | `seq`, `kind`, `x`, `y`, `button`, `buttonNumber`, `clicks`, `modifiers`, `pressure` | `kind` is `down`, `up`, `dragged`, `moved`, `entered` or `exited`. `button` is 0 left, 1 right, 2 other (see `buttonNumber`). `clicks` is set for `down` and `up`. |
| `scroll` | `seq`, `x`, `y`, `dx`, `dy`, `precise`, `phase`, `momentum`, `modifiers` | `dx`, `dy` as `scrollingDeltaX/Y`; `precise` for a trackpad or Magic Mouse; `phase` the touch phase and `momentum` the inertia phase. |
| `gesture` | `seq`, `kind`, `x`, `y`, `phase`, `magnification`, `rotation`, `dx`, `dy`, `pressure`, `stage`, `modifiers` | `kind` is `magnify` (`magnification`), `rotate` (`rotation`, degrees), `swipe` (`dx`, `dy`: -1, 0 or 1), `smartMagnify`, or `pressure` (`pressure` 0 to 1 within `stage`: 0 none, 1 click, 2 force click). Unused fields are 0. |
| `key` | `seq`, `kind`, `keyCode`, `characters`, `charactersIgnoringModifiers`, `modifiers`, `isRepeat` | A raw key: `kind` is `down`, `up` or `flagsChanged`. Sent when the helper's focused view doesn't take text, and for shortcuts cmux doesn't own. |
| `text` | `seq`, `op`, `text`, `command`, `selectedLocation`, `selectedLength`, `replacementLocation`, `replacementLength` | The result of cmux's input method, for a focused view that takes text. `op` is `insert`, `mark` (composition), `unmark`, or `command` (`command` is a selector such as `insertNewline:` or `deleteBackward:`). Ranges use `NSNotFound` for "none", as AppKit does. |
| `edit` | `seq`, `action` | An Edit action aimed at the pane: `copy:`, `cut:`, `paste:`, `selectAll:`, `undo:`, `redo:` or `delete:`. Send it down your responder chain; if nothing there takes it, treat it as its shortcut key. |
| `drag` | `seq`, `phase`, `x`, `y`, `operations`, `items` | A drag over the pane. `phase` is `enter`, `update`, `exit` or `drop`. `operations` is what the source allows. `items` (on `enter` and `drop` only) holds the first pasteboard item, one entry per type: `{type, string?, base64?}`, with `type` a UTI such as `public.file-url`. |
| `axAction` | `seq`, `id`, `verb`, `value` (optional) | An assistive app acted on node `id` of your last `axTree`. `verb` is one the node lists: `press`, `focus`, `increment`, `decrement`, `setValue` (`value` is the whole new text), `showMenu` or `scrollToVisible`. Do nothing when the node is gone (see [Accessibility](#accessibility)). |
| `axHost` | `parent`, `window`, `windowNumber` (optional) | cmux takes your own accessibility elements into its tree: `parent` is a token for the pane, `window` one for its window (base64; see [Your own elements](#your-own-elements)), and `windowNumber` that window's number in the window server. Sent after each new `context`, and when the pane moves to another window. Not input: no `ack`. Skip it if you cannot, and cmux shows its copy of `axTree`. |
| `ping` | `seq` | A liveness check. Answer with `ack` from your main thread. |
| `snapshot` | `id` | cmux wants an image of your view for a screenshot of its window (the window server leaves a hosted context out of a window's image), or for `remoteLayer.shot`. Answer `picture` with the same `id`. Not input: no `ack`, no hang check. A helper that ignores it shows as not captured in the screenshot. |
| `access` | `access`, `blocked`, `socket`, `cli`, `env`, `request`, `answer` (all but `access` optional) | Your access to cmux changed, or the answer to your `accessRequest` `request`: the fields of `hello.cmux` without `api`, replacing all of what you knew (see [Using cmux from a helper](#using-cmux-from-a-helper)). Not input: no `ack`. |
| `tabs.status` | `id`, `tabs` (object) | The answer to your `tabs.check` `id`: each link you sent, with `open`, `reopenable`, `gone` or `unknown` (see [Tabs that last](#tabs-that-last)). Not input: no `ack`. |
| `quit` | none | The pane is closing. cmux closes the socket right after sending it. |

### Helper to cmux

| `t` | Fields | Meaning |
| --- | --- | --- |
| `ready` | `version`, `pid`, `name`, `fenceInbox` (optional) | The helper is up. Send it first. `name` names the tab until a `title` arrives. `fenceInbox` is the bootstrap name where you take resize fences, `com.cmuxterm.remote-layer.fence.<pid>.<token>` (see [Resizing in step](#resizing-in-step)); without it, or with any other name, cmux resizes the pane without waiting for you. |
| `resized` | `width`, `height`, `fence`, `canvasWidth`, `canvasHeight`, `committed` (all but the size optional) | You drew a `geometry`: your view is `width` x `height` points in a commit already sent at `committed` (`DispatchTime` uptime nanoseconds). `fence` is the fence that commit carried (or that you released because nothing changed); leave it out when you took none. `canvasWidth` x `canvasHeight` is your root layer's size when it is larger than the view (see [The context](#the-context)). Send it for every `geometry` (the one in `hello` too), before a new `context`. cmux first shows your picture when a `resized` of the pane's current size has arrived (see [The context](#the-context)). |
| `fenceReleased` | `fence` | You let fence `fence` go without drawing it: you could not draw it in time (see [Resizing in step](#resizing-in-step)). One message per fence; it may come before older fences you still hold are answered. |
| `context` | `id` | The Core Animation context cmux should show (see [The context](#the-context)). `0` shows nothing. Send it again whenever the id changes. |
| `ack` | `seq` | Input up to and including `seq` has been handled. |
| `cursor` | `name`, `png` (optional), `hotX`, `hotY` | The pointer's look over the pane. `name` is one of `arrow`, `iBeam`, `pointingHand`, `openHand`, `closedHand`, `crosshair`, `resizeLeftRight`, `resizeUpDown`, `operationNotAllowed`, `dragCopy`, `dragLink`, `contextualMenu`, `iBeamVertical`, `disappearingItem`, or `custom` with a base64 PNG in `png` and its hot spot in points. Unknown names show the arrow, and so does a `custom` image that is not a PNG within the [limits](#limits). |
| `textState` | `accepts`, `hasMarkedText`, `caretX`, `caretY`, `caretWidth`, `caretHeight` | Whether your focused view takes text, whether it has a composition, and the caret's rect. cmux runs its input method only while `accepts` is true, and places the candidate window at the caret. |
| `dragReply` | `seq`, `operation`, `accepted` | Your answer to `drag` message `seq`: the operation you take, and for a drop whether you took it. |
| `axTree` | `nodes`, `stableIDs` (optional) | Your accessibility tree, sent whenever it changes. Each node: `id`, `parent` (-1 at the top), `role`, `subrole`, `label`, `value`, `help`, `x`, `y`, `width`, `height`, `enabled`, `focused`, `actions` (of `press`, `focus`, `increment`, `decrement` only), and optionally `moreActions` (the other verbs) and `identifier`. cmux shows the nodes as the pane's accessibility children (see [Accessibility](#accessibility)). |
| `axElement` | `token` | A token for your view's accessibility element (base64), answering `axHost`. It must name an element of the process at your end of the socket, or cmux ignores it. |
| `axFocus` | none | An assistive app focused one of your own elements. cmux gives the pane its keyboard and sends `focus`; not for a build in Preview, a pane behind another tab or a helper with no `axElement`. Send it for an assistive app's request only. |
| `title` | `text` | The tab's title. An empty string goes back to `ready.name`. |
| `badge` | `count` | The count on your tab and on your row in Settings > Helper Apps; 0 clears it (see [Notifications and badges](#notifications-and-badges)). |
| `notify` | `title`, `body` | Posts a notification through cmux, as `cmux notify` does (see [Notifications and badges](#notifications-and-badges)). |
| `error` | `message`, `fatal` | cmux shows `message` in a banner over the pane. With `fatal` true, cmux ends the helper and shows the pane as crashed. |
| `picture` | `id`, `png`, `scale` | Your view as a PNG (base64) at `scale` pixels per point, answering `snapshot`. Keep it under 3 MiB encoded (render smaller if needed): a line the peer cannot take within cmux's 4 MiB queue ends the connection. An empty `png` means none, and so does anything but a PNG no larger than the pane in pixels (see [Limits](#limits)). |
| `accessRequest` | `id`, `access` | Asks cmux to show the person its card for `access` (`see` or `control`). cmux answers with an `access` message whose `request` is `id` (see [Using cmux from a helper](#using-cmux-from-a-helper)). It asks and nothing more: no message of yours sets a level. |
| `link.open` | `url`, `background` (optional) | Open `url` as a link clicked in your pane opens (see [Links](#links)). Only `http` and `https` links with a host; cmux skips any other. `background: true` opens a cmux browser tab without selecting it, as a Command-click does. No answer. |
| `tabs.check` | `id`, `links` | Asks where the tabs behind `links` are; cmux answers `tabs.status` with the same `id` (see [Tabs that last](#tabs-that-last)). At most 1,000 links; the rest are answered `unknown`. |
| `frame` | none | Your context committed a change: cmux commits its window, so the window server shows it (see [Showing each frame](#showing-each-frame)). Send it after each commit that changed your picture; an idle helper sends none. |

## Links

A link in a helper opens in cmux, as a link clicked in a cmux terminal does: the person's link settings decide
(`browser.openLinksInCmuxBrowser`, the hosts to open in cmux and the URLs to always open outside), and a cmux browser
tab opens beside the helper's pane. Send `link.open` with the URL; cmux opens it and answers nothing. cmux takes only
`http` and `https` links with a host; a file, `mailto:` or app link is yours to open with the system (`NSWorkspace`).
No card asks first: the helper is one the person added. A build in Preview opens none: cmux drops its `link.open`
without an answer, and the SDK does not open it elsewhere. A cmux that sends no `hello.links` does not know the message
and skips it, so open links yourself there.

```json
{"t":"link.open","url":"https://github.com/manaflow-ai/cmux/pulls"}
```

With the Swift SDK, use SwiftUI's `Link` and `openURL` in a view given to `RemoteLayerHelper(name:rootView:)` (or, for a
helper serving several panes, `RemoteLayerSurface(rootView:)`), or `helper.open(url)` / `surface.open(url)` from AppKit
code, never `NSWorkspace.shared.open` for a web link: both send `link.open` when cmux
opens links, and fall back to the system otherwise (see [Using the Swift SDK](#using-the-swift-sdk)).

## Tabs that last

A version 2 helper serves many panes, so each `surface.open` says which tab the pane is:

- `instance` is the tab's id. It stays the same when the helper or cmux restarts, crashes or is updated, when the tab
  moves, and when a closed tab comes back (Reopen Closed Tab, its link, Recently Closed). A new tab has a new one.
- `link` is the tab's link (`cmux://tab/...`, or the same in this build of cmux's own scheme), for a person or another app to come back to it: it selects the tab, and
  reopens it when it was closed. `remoteLayer.state` has it as `link`.
- `temporary` comes instead of both when nothing should be kept: `preview` (a new build the person has not chosen to
  use) or `incognito` (a tab of an incognito window). Don't open or save real data then. It is advice, not protection:
  cmux does not stop a helper from reading or writing its own files.

All three are left out for a version 1 helper, by an older cmux, and when the tab does not last (an ephemeral
session). `id` names the surface on this connection only: never save under it.

cmux keeps no data for a helper. Save your own, in your own files, under `instance`, and ask cmux when to delete it:

```swift
let helper = RemoteLayerHelper(name: "Notes") { open, cmux in
    guard let tab = open.instance, let link = open.link else { return RemoteLayerSurface(view: NoteView(.empty)) }
    return RemoteLayerSurface(view: NoteView(notes.load(tab) ?? Note(link: link)))  // saves to <folder>/<tab>.json
}
helper.cleanUpTabs(saved: { notes.links }, delete: { notes.delete($0) })
```

`tabs.check` asks where some tabs are, by their links, and `tabs.status` answers for each:

| Status | Meaning |
| --- | --- |
| `open` | The tab is open, in any window. |
| `reopenable` | Closed, and something can bring it back: Reopen Closed Tab (Cmd-Shift-T), Recently Closed, its link, or a stash or closed workspace that holds it. |
| `gone` | Closed, and nothing can bring it back: it left Recently Closed (the person cleared it, or it passed that list's limits), and no stash holds it. Delete what you saved for it. |
| `unknown` | cmux cannot tell. |

**`unknown` never means `gone`: delete nothing on it.** It is the answer for a link of another cmux on the same Mac
(stable, nightly and development builds each have their own tabs, and your files may be shared by all of them), for a
tab cmux did not give this helper, while cmux's terminal daemon is starting or does not answer, for every link while the
helper runs in Preview, and for a tab cmux has no record of. An older cmux (no `hello.tabs`) never answers.

A tab can go while the helper is not running, so ask when cmux connects. `helper.cleanUpTabs(saved:delete:)` does: it
asks at each connection and each time cmux opens a pane, and calls `delete` for `gone` alone. `helper.tabStatus(of:)`
asks once, whenever you like. No message says that a tab went.

```json
{"t":"tabs.check","id":1,"links":["cmux://tab/tab_1f...","cmux://tab/tab_9c..."]}
{"t":"tabs.status","id":1,"tabs":{"cmux://tab/tab_1f...":"open","cmux://tab/tab_9c...":"gone"}}
```

## The context

cmux shows a helper's picture with `CALayerHost`, a QuartzCore layer that displays the root layer of another
process's Core Animation context, given that context's 32-bit id. The id is `-[CAContext contextId]`. Both classes are
private QuartzCore API; browsers use the same pair to show content drawn in another process.

What this means for a helper:

- You need a `CAContext` whose root layer is your view's layer tree. The SDK gets one for free: the view lives in a
  borderless `NSWindow`, and the id is read from the window's root layer (`-[CALayer context]`, then `contextId`).
- The window is never seen. Its alpha is 0, it ignores mouse events, it never becomes key or main. Its top-left corner
  sits at the pane's on screen, so it draws at that screen's scale and menus open where the person sees the view.
- cmux puts the hosted layer's top-left corner at the pane's top-left corner and clips it to the pane. The root layer
  can be the pane's `width` x `height` in points, or, when `hello.canvas` is true, a canvas larger than the pane
  (`resized.canvasWidth`, `canvasHeight`) with your view at its top left. An older cmux puts the root layer's
  bottom-left corner at the pane's, so it would show a canvas's bottom instead of your view. The SDK's canvas is the size of the pane's screen and keeps that size
  while the pane resizes, so a resize never resizes the window (a round trip to the window server each frame), and the
  part of the pane your view has not reached yet shows the pane's background (below). Either way, while a picture of an
  older size is on screen (you have not drawn the new one yet), its top-left corner stays put, so your content does
  not move; cmux knows your picture's size from `resized`.
- cmux learns your canvas's size from `resized`, after the commit that changed it is on screen: when the canvas
  changes size (the pane moved to a screen of another size), your picture can show for a frame where the old canvas's
  top was.
- Send your first `context` only after the commit that draws `hello`'s size, and its `resized`. cmux holds a context
  it has no `resized` of the pane's current size for, the pane still Starting: shown as it came, a picture of the size
  you started at sat in the pane's corner until your first draw of the pane's size was committed. A helper that sends
  no `resized` shows 0.5 seconds after its `context`. The SDK does both.
- If the id changes (the window was recreated, for example), send `context` again. cmux swaps the picture without
  an animation.

## The pane's background

The hosted layer is composited over what cmux draws under the pane, as its other panes are: the theme's background in
an opaque window, and the window's glass or background picture in a see-through one. The SDK's canvas is clear, so
backdrop materials in your view (SwiftUI's Liquid Glass, `NSGlassEffectView`, an `NSVisualEffectView` with
`.withinWindow` blending) refract and blur your own content and what is beneath the pane, with no code of your own:
glass in the hosted context samples the layers beneath cmux's `CALayerHost`. Before, the canvas was painted with the
theme's background, so glass over a see-through window sampled one flat color.

- Leave your root view's background clear where glass should show through; an opaque fill under it makes the glass a
  flat card. Setting ``RemoteLayerSurface/backgroundColor`` (or the helper's) paints the canvas.
- Glass draws its inactive look (darker, flatter surfaces; a `.glassProminent` button without its accent tint) in every
  pane, focused or not: the material follows the activity of the window the view is really in, and the helper's window
  is never key, so the person's keys stay with cmux. Checked on macOS 27.2: SwiftUI's `controlActiveState`, overriding
  `isKeyWindow` and `NSApplication.isActive`, and AppKit's private active-appearance overrides do not change it. The same
  view in an inactive window of its own looks the same. Controls lose their accent color with it: `.glassEffect(.regular
  .tint(.blue))`, `.glassProminent` and `.borderedProminent` with `.tint(.blue)` draw blue in an active window and grey
  in a pane (the sample's `--glass` row shows them). A control that must keep its color draws its fill itself: a
  `ButtonStyle` that puts the label on a `Color` shape (the row's "Own fill") stays that color in a pane, as the
  view's own drawing does.
- `picture` may be transparent where your view draws nothing. `cmux helper shot` draws the pane's background (the
  theme's, opaque) under it; cmux's window screenshots put it over the window's own drawing. Glass in a picture is
  AppKit's drawing of it (`cacheDisplay`), not the window server's: judge glass on screen.

## Showing each frame

The window server puts a hosted context's new commit on screen when the window holding the `CALayerHost` commits
too, not on its own. A helper whose picture changes while nothing in cmux does (a slider dragged in the pane, an
animation) would stand still on screen for up to seconds, then jump. So after each commit that changed your picture,
send `frame`: cmux makes a commit of its own over your picture, by a change no display shows (the hosted layer's
opacity steps between 1, 0.9999 and 0.9998), at once for the first `frame` since the last display refresh, and once
more at the next refresh, for a commit of yours the window server took after cmux's: at most two a refresh, however
many `frame`s come. While cmux's window is in a live resize it commits at each resize step anyway, and those commits
show yours, so a `frame` then waits for the next refresh, which steps only if no resize step came after it.

Send it from right after Core Animation commits: the Swift SDK sends it from a main run-loop observer that runs before
the run loop waits (`kCFRunLoopBeforeWaiting`, in the common modes, so control tracking loops send it too), ordered
after Core Animation's own commit observer (2,000,000), at most once per refresh of the pane's screen
(`NSScreen.minimumRefreshInterval`): a pass inside that interval schedules one `frame` at its end, so the last commit
of a burst is never left without one. A pass that changed nothing commits nothing, but the observer cannot tell; the
cost is one short line a refresh while your app is busy. An idle helper's run loop sleeps and sends nothing. An older
cmux skips `frame`.

## Resizing in step

When a pane changes size (a window resize, a split moved), cmux's frame with the new pane size and your picture of the
new size should reach the screen in the same frame. If cmux's frame comes first, the pane shows your old picture,
cut off or with a gap, and your content jumps as you catch up. cmux and the helper keep them together with a Core
Animation fence:

1. The helper checks a Mach receive port in with the bootstrap server under a name of its own,
   `com.cmuxterm.remote-layer.fence.<pid>.<token>`, and sends the name as `ready.fenceInbox`. `<pid>` is the pid, in
   decimal, of the process that writes to cmux's socket (the one that sends `ready`); `<token>` is 1 to 64 ASCII
   letters, digits, `_` or `-` (the SDK's is a random 64-bit number). cmux reads the pid on its end of the socket
   (`LOCAL_PEERPID`), not from `ready.pid`, and takes only a name with that pid: a helper cannot have cmux send fences
   to another process's name. With any other name the pane works, without fences. The helper takes fences only from
   the process on the other end of its socket (the sender's audit token).
2. For each new size, cmux makes a fence for its window's next commit (`-[CAContext createFencePort]`), sends the
   port to that name with a number, and then sends the `geometry` with that number in `fence`. The window server
   holds cmux's commit until a commit that carries the fence arrives.
3. The helper resizes, lays out and draws its view, then takes the port, attaches it to its own context
   (`-[CAContext setFencePort:]`), releases its right to it, commits and flushes, and answers `resized` with the
   number. Both commits show in the same frame.

Steps 2 and 3 carry a deadline: a fence may hold cmux's frame only until the screen's next vsync that frame can make,
less an eighth of a frame (at least 2 ms) for the window server to composite it. cmux never waits for the helper, and a
fence never makes cmux's frame late:

- The fence message carries the deadline (`DispatchTime` uptime nanoseconds, a clock both processes share). Keep fences
  on a thread of their own (the SDK's inbox does), not the main thread: let a fence go (release your right to it) when
  its deadline passes before you commit it, and at once when you cannot draw its size in time (you are still drawing
  an older size and a draw takes longer than what is left, or you let the last fence lapse and have not caught up).
  Answer each fence you let go with its own `fenceReleased`, from that thread.
- Draw before you attach the fence, then attach, commit and flush: drawing inside the commit with the fence attached
  holds cmux's frame for the whole draw. Release your right to the fence right after attaching it; the commit holds its
  own until the window server has it. Attach a fence only with at least 1 ms left before its deadline (the commit and
  flush take that long); let a closer one go instead.
- A helper that gets several sizes before it draws again draws only the newest, with the newest fence still in time,
  and releases the older fences after that commit, so cmux's frames held on them show together with it.
- A `geometry` without `fence` that comes in the same burst as fenced ones keeps the burst's newest fence.
- A size equal to the one on screen needs no commit: release its fences at once.
- Answer with the fence your commit carried, not the one the `geometry` named, if that one never came or was let go.
- A helper too slow for a frame shows each size a frame or more after cmux, at the pane's top left, with the
  pane's background beyond it: nothing holds cmux, and nothing on screen moves.
- cmux's own backstop, for a helper that keeps a fence anyway (a stopped process, or a helper that ignores the
  deadline): a fence without an answer 50 ms after the deadline that covers it starts (at most 100 ms after it was
  sent) is released (`-[CAContext invalidateFences]`), which shows every frame cmux holds (other panes' in that window
  too). cmux then sends no fence until the helper has answered it and the pane's size has held still for 300 ms.
- A helper without `fenceInbox`, with a name that is not its own (step 1), or one that cannot check a name in (a
  sandboxed app), gets no fences. cmux then keeps its picture's top-left corner in place while it catches up.
- cmux sends no fences while its window is in a live resize (the person dragging the window's edge): each of the
  window's frames would wait for every helper pane in it, the slowest of them, and with eight panes the drag missed
  about twice the frames. Your picture then follows the pane's size by a frame, its top-left corner in place. A split
  moved and the window's other resizes keep fences.
- In a live resize cmux sends every `geometry` at once, as outside one: AppKit takes about two resize steps a
  refresh. cmux can also send at most one a display refresh (the newest only, the drag's last size when it ends), a
  switch for measuring (`debug.remote_layer resize {live_pacing: true}`): it saved some of cmux's frames with many
  helper panes, but the picture then trailed the pane by up to two frames, so it is off.

While cmux resizes the pane, the SDK puts the helper's window in AppKit's live resize: every view gets
`viewWillStartLiveResize`, reads `inLiveResize` true, and gets `viewDidEndLiveResize` once the size has held still for
0.15 s. `RemoteLayerHelper.onLiveResize` says the same. Draw cheaply in between (skip expensive content, no
animations): only a size drawn by its deadline shows in the same frame as cmux's. `onResize` runs inside the commit
that shows the new size; keep it short.

The SDK does all of this. A helper in another language can skip it and still work.

## Opening a pane

Panes are opened over cmux's control socket (one JSON request per line, as every control method). From a shell,
`cmux helper open PATH` (and `cmux helper add`, `list`, `remove`, `reload`, `check`, `state`, `tree`, `restart`,
`quit`) sends one, as MCP's `app_helper_*` tools do; `cmux app call METHOD 'JSON'` sends any method. A person also
opens a helper from an empty pane's "Choose Helper..." button.

**`remoteLayer.open`** opens a new pane tab after the selected tab of a pane. It returns `{"tab": KEY}`, or fails with a
control error whose `code` says why (the CLI exits non-zero). When `pane` is in a workspace no window shows, the tab
opens there unselected and the reply also has `"parked": true`: nothing was focused or raised, whatever `focus` asked,
and the tab shows when that workspace does (`cmux helper open` prints a line saying so). A helper the person has not added, or an added one whose
code is not sealed (shown only on the person's word for each start), is asked about first, on cmux's approval card,
and the call waits for their answer (see [Which helpers cmux shows](#which-helpers-cmux-shows)): `code` is
`declined`, `timed_out`, `not_signed` or `withdrawn` (the question was taken back before they answered) when no tab
opens. Parameters, checked in this order:

| Parameter | Meaning |
| --- | --- |
| `path` (+ `args`) | Start this executable or `.app` bundle (its `CFBundleExecutable`) with these arguments. `~` is expanded. |
| `socket` | Connect to a helper listening on this Unix socket. `~` is expanded. |
| `sample: true` | Start the sample helper every build carries. |
| `empty: true` | An empty pane with a "Choose Helper..." button. |
| `pane` | The pane to open in (optional; default the focused pane of the active window). |
| `focus` | Whether to focus the new tab (optional; default false: a program never moves the person's focus unasked). |
| `fullWindow: true` | Open the helper as a [full window](#a-full-window) instead of a tab. Takes no `pane`, and needs a helper (`invalid_params` otherwise). |

```sh
cmux app call remoteLayer.open '{"path": "~/bin/my-helper", "args": ["--theme", "auto"]}'
cmux app call remoteLayer.open '{"socket": "~/Library/Caches/my-helper.sock"}'
```

**`remoteLayer.state`** with `{"tab": KEY}` returns one pane's state, or every pane's under `tabs`: `phase`, `name`,
`title`, `pid`, `context_id`, `starts`, `exits`, `last_error`, `sent_seq`, `acked_seq`, `route`, `preview`, `preview_sealed`
(whether the build in Preview is sealed; null when none is), and what the pane
shows (text input, cursor, accessibility node count, focus, size, scale, dark). `store_tab` is the id `cmux tab`
commands know the tab by (null for a tab only this app holds), `link` its `cmux://tab/` link (null without one): `cmux tab STORE_TAB close` closes it, and they do not
take the key. Every `tab` parameter below takes either.

### A full window

`remoteLayer.open` with `fullWindow: true` (`cmux helper open PATH --full-window`) gives the helper a row of its own in
the sidebar. Its view fills the window's content with no tab strip, as Chief does, and what the person opens there (a
split, a new tab, a link) opens in a pane beside it. The reply is `{"tab": KEY, "workspace": ID}`. It is a workspace
whose one tab is the helper's, in the same pinned column as Chief's page: a click on the row's close button, Cmd-W while
nothing is beside it, or `cmux workspace close ID` closes it. Reopen Closed or the tab's link brings it back, the same
tab with the same id.

- The row has the app's name and icon, from its bundle, before the helper runs and after it ends. A bare executable has
  cmux's plain app icon.
- Every open makes a row of its own, with a tab id of its own, in the active window. All rows and tabs of a helper share
  its one process.
- The row stays in its place when cmux restarts, and its helper starts by itself, shown or not, when its code is still
  exactly what the person chose: cmux's own, or an added, `sealed` helper whose build has not changed. Any other waits
  for the person as a restored tab does: a changed build for Start and then Use This Build, one that is not sealed for
  Show Once.
- A helper that crashes or is quit keeps its row, which offers Reopen as a tab does.

The helpers the person added, and reading and driving panes:

| Method | Parameters | What it does |
| --- | --- | --- |
| `remoteLayer.helpers.add` | `path` | Asks the person to add the helper on cmux's approval card and waits: `{"added": true}` only after their click, else it fails with `declined` or `timed_out`. |
| `remoteLayer.helpers.list` | none | `{"helpers": [{id, name, path, identifier, team_id, built_here, added_at}]}`. |
| `remoteLayer.helpers.folder` | none | `{"path"}`: the helpers folder (`~/Library/Application Support/cmux-next/helpers`, a tagged build's `cmux-next/builds/<key>/helpers`), made when missing. Each `NAME.app`, executable or `NAME/` holding one there is listed by `remoteLayer.helpers.openable` (`id` `folder:NAME`, `inFolder: true`) and opened by `remoteLayer.open {helper}` through the same approval card as its path; cmux never writes a helper into it. |
| `remoteLayer.helpers.remove` | `helper` (id, name or path) | Removes it; its open panes stop showing it at once. Removing only narrows trust, so it asks nothing. |
| `remoteLayer.helpers.reload` | `helper` | Starts its open panes again, on the build now at its path. It trusts nothing: a new build runs in Preview. |
| `remoteLayer.helpers.check` | `path` or `socket` | Whether cmux would show it: `signed`, `identifier`, `team_id`, `built_here`, `added`, `own` (cmux's own code, shown without the list), `sealed` (whether an added one shows without asking at each start), and what to do next. |
| `remoteLayer.tree` | `tab` | The pane's accessibility nodes, with `"untrusted": true`: the words are another app's. A node's `value` is what its control holds, for a text field what the person typed, so it answers whom `remoteLayer.shot` answers: cmux's own code and programs started inside cmux; any other caller fails with `outside_cmux`. |
| `remoteLayer.shot` | `tab` | The pane's picture as its helper draws it (a `snapshot`, within the [limits](#limits) of a snapshot picture), encoded again by cmux: `{tab, png_base64, width, height}` in pixels, with the pane's `size` in points, its `scale` and `preview`. A pane's picture is another app's content, so it answers only cmux's own code and programs started inside cmux (from the app or a cmux terminal, never from a helper); any other caller fails with `outside_cmux`. A helper that is not running, or sends no picture within 2 seconds, fails with `no_picture`. `cmux helper shot TAB [--out FILE]` writes the PNG. |
| `remoteLayer.restart` | `tab` | Starts the tab's helper again. |
| `remoteLayer.quit` | `tab` | Quits the tab's helper; the tab stays and offers to start it again. |

**`debug.remote_layer`**, in development builds only, drives a pane for tests without real input devices:
`{"tab": KEY, "op": OP}` with `op` one of `kill`, `stop` (SIGSTOP), `cont` (SIGCONT), `start`, or `input` with an
`event` (`click`, `drag`, `move`, `exit`, `scroll`, `magnify`, `rotate`, `swipe`, `smart_magnify`, `pressure`, `key`,
`text`, `compose`, `edit`, `drop`) and its fields. `tab` may be left out when only one pane exists.

A pane's route (`launch:PATH`, or `attach:SOCKET`) is saved with the tab, with the arguments `args` gave it, so the pane comes back after cmux
restarts as it was opened.

A pane's tab shows its helper's app icon when the helper is an app: the app named by `path` (an `.app`, or the
executable in its `Contents/MacOS`), or, for a helper reached by `socket`, the app whose code is listening there, as
cmux reads it to check the helper is one the person added. A bare executable has no icon of its own, and neither does
a tool kept in another folder of an app, which is not that app: such a tab shows cmux's plain app icon, in the tab's
ink.

No relay from another machine may call `remoteLayer.open`: opening a pane starts a program on this Mac, and the relay policy refuses to allow it (`RemoteRelayPolicy`).

## Input and acknowledgements

Every input message (`mouse`, `scroll`, `gesture`, `key`, `text`, `edit`, `drag`, `axAction`, `ping`) carries a
`seq`. Numbers count up from 1 per connection, shared across all input types. The helper answers each with an `ack`
once it has handled the input on its main thread. An ack covers every earlier `seq` too.

cmux sends one `ping` right after `hello`, so a helper that never answers counts as not responding even before any
input arrives.

The not-responding rule: when cmux sends input and no check is running, it starts a 3-second timer for that `seq`.
If the timer ends before an ack for that `seq`, the pane shows "not responding". If the ack arrived but later input
is still unacknowledged, a new 3-second timer starts for it. Any ack clears the not-responding state.

Before each input message cmux re-reads the pane's place on screen and sends `geometry` first if it changed (a window
can move without telling the pane), so anything the helper opens on input lands in the right place.

## Accessibility

VoiceOver, Codex Computer Use and any other accessibility client read the helper's controls inside cmux's window: the
pane is an `AXGroup` with the identifier `cmux.remote-layer.pane`, and the controls are below it. They need no setting,
and nothing of the helper's own window.

### Your own elements

What a client finds below the pane is the helper's own accessibility tree, not a copy. Going from the pane to its child,
the client goes on in the helper's process, as it does in an app of its own: every role, attribute, action, custom
action, text selection and notification the app has is there, and `AXParent` and `AXWindow` lead back to cmux's pane and
window. An element says it is cmux's (`AXUIElementGetPid`), and a client observing cmux gets its notifications.

The SDK does this. Without it: on `axHost`, make elements of both tokens with AppKit's private
`NSAccessibilityRemoteUIElement` (`initWithRemoteToken:`), set the window's on the pane's (`setWindowUIElement:`,
`setTopLevelUIElement:`), answer the pane's as your view's `accessibilityParent`, call `setRemoteUIApp:` once, and answer
`axElement` with `remoteTokenForLocalUIElement:` of your view. Your view must be an accessibility element, and answer
`accessibilityHitTest:` for the whole view. cmux checks that the token is of your process and never calls it.

A computer-use tool may leave out elements of another process or window, and press one of cmux's instead. So also name
cmux's process on your view (`accessibilitySetPresenterProcessIdentifier:`) and answer `windowNumber` as your window's
`accessibilityWindowNumber`. Both are private methods.

- **Focus.** A client that sets `AXFocused` asks you, not cmux, and what it types next goes to cmux. Send `axFocus`, and
  answer the client only once `focus` says the pane has the keyboard (the SDK waits 0.3 s at most).
  Your application's `accessibilityFocusedUIElement` must name the focused element while the pane has the keyboard,
  with cmux in the background too: AppKit takes a field's `AXFocused` from it, and your window is never key.
- **Text.** The SDK replaces a text field's or view's text with a set `AXValue` and tells the app, so delegates and
  SwiftUI bindings hear of it. AppKit alone only changes what the field shows. A set value moves no focus, as in any
  app: a Return sent next goes where the keyboard is, a terminal perhaps. A client that submits sets `AXFocused` first.
- **While you answer.** AppKit waits about 0.1 s in a tracking loop before it answers a press, and keeps one result for
  the answer: reading elements in that time can turn it into an error. Build your `axTree` outside tracking loops, as
  the SDK does, or a client is told that a press that worked had failed, and may press again. Only after `axHost`: a
  client of cmux's copy asks you nothing, and finds an open menu's items only in an `axTree` sent while it is open.
- **While cmux's window is covered, minimized or on another desktop.** The elements stay readable, as any app's do; only
  another tab in front of the pane takes them out. Such a pane does not draw, and the SDK's view is hidden then, which
  empties AppKit's tree: the SDK shows it again when a client first reads it. cmux sends a `geometry` before such a read
  if the pane has moved.
- **When cmux shows its copy instead.** A build in Preview, which a client may read and not act on; a helper that is not
  responding, which would keep the client waiting; a helper without `axElement`; a macOS without the means. A client that
  reads the pane makes cmux ping the helper, unless it owes an answer already, so a hang is found though no input is
  sent.

Keep sending `axTree`: it is that copy, and what `cmux helper tree` prints.

### The copy

Each node of `axTree` is an element in the pane with its role, label, value, identifier and place on screen.

- **Actions.** An element offers only the verbs its node lists. List a verb only where it does something: a client
  presses a text field that lists `press` instead of clicking it, and the field never gets the focus. Verbs past the
  original four go in `moreActions`; a cmux older than them refuses a tree that names one in `actions`.
- **Text.** A node with `setValue` lets a client set `AXValue`. The SDK lists it for editable text fields and text
  views, and tells the app as typing would, so delegates and SwiftUI bindings hear of it. A password field
  (`AXSecureTextField`) takes a value and never gives one: the SDK sends none, and cmux drops any it gets.
- **Focus.** Setting `AXFocused` on a node with `focus` gives cmux's keyboard to the pane, then sends the action. The
  app's focused element is then the node with `focused`, so a client can check where its typing will go. A press or a
  set value does not move cmux's keyboard, and a set value does not move the helper's own focus either.
- **Ids.** A client holds an element while the tree changes. Give each control one id for the connection, never give it
  to another, and send `stableIDs: true` (the SDK does). When an id leaves the tree cmux ends its element, and the
  client's next request fails with `kAXErrorInvalidUIElement`. Before acting, check the control is still there: the
  SDK reads its view again first. Without `stableIDs`, ids are taken as places in the tree, and every element from the
  first place that changed on is ended at each change.
- **While the pane is hidden** (cmux's window covered or minimized) the copy stays, and an action on it is done: the
  SDK shows its view again first, since AppKit leaves a hidden view's elements out, and sends the tree as it changes
  until the pane is next seen and hidden.
- **Preview.** A [build in Preview](#which-helpers-cmux-shows) can be read and offers no action.
- **Only what shows.** A pane whose tab is not selected is not on screen, so it is not in cmux's accessibility tree;
  neither are a list's rows the helper has not laid out. The card that adds a helper and **Use This Build** take only
  the person's own click, never an accessibility press.

Give each control an `accessibilityLabel` when its title is not enough and an `accessibilityIdentifier` that does not
change: a client finds a control by identifier after its label or place changed.

## Keyboard and text input

- cmux keeps its own shortcuts. Its key router takes every key bound to a cmux action before the pane sees it. Only
  keys nothing in cmux took reach the helper.
- Command-C, X, V, A, Z and Shift-Command-Z arrive as `edit` actions, since a helper may have no menu bar. The SDK
  does what an Edit menu would: the first responder up the chain (then the window's delegate, the application and
  its delegate) that implements the action and does not disable it gets it; when none does, the helper gets the
  shortcut as a key down, so a grid or canvas that reads Command-C or Command-Z in `keyDown` still gets it. Other
  Command or Control keys arrive as `key` down events; the SDK offers them to the window's key equivalents, then
  the main menu, then the first responder.
- While `textState.accepts` is true, keys go through cmux's own input method. Dead keys, Pinyin, Kana, the emoji
  viewer and dictation compose in cmux, and the helper gets `text` messages (`mark` while composing, `insert` for the
  result, `command` for actions such as `insertNewline:`). Key-ups aren't sent in this mode. When the pane loses
  focus during a composition, cmux sends `unmark`.
- When `accepts` is false, keys go raw as `key` messages, including key-ups and `flagsChanged`.
- Keep `textState` current: send it when the focused view changes, when it starts or stops taking text, and when the
  caret moves.
- Tab and Shift-Tab move through the window's key view loop. The SDK's window works it out again when views come and
  go (`autorecalculatesKeyViewLoop`), as the window of an app whose content is SwiftUI's hosting view does: the order
  is the one the view has in a window of its own. A helper that links its key views by hand (`nextKeyView`) sets
  `view.window?.autorecalculatesKeyViewLoop = false` in its view's `viewDidMoveToWindow`, or AppKit replaces its links.

## States a pane shows

| State | When | What the pane offers |
| --- | --- | --- |
| Empty | No helper was chosen. | "Choose Helper...", an open panel for an app or executable. |
| Paused | The pane came back after cmux restarted, or its closed tab was reopened, and its helper is not running. A stored route never starts a program by itself, except for a [full window](#a-full-window) whose helper is unchanged. | "Start NAME". |
| Starting | The helper was started or reached and hasn't sent `context` yet, or not yet a `resized` of the pane's size. Until it sends `ready`, it is starting, never not responding. | A spinner. |
| Running | The first `context` arrived, and a `resized` of the pane's size (or 0.5 seconds passed without one). | The helper's picture. A non-fatal `error` shows as a banner over it. |
| Not responding | Input went unacknowledged for 3 seconds after `ready`. | The last picture, dimmed, and "Force Quit". |
| Crashed | The helper ended any way but a clean exit, cmux ended it, or it couldn't start. | The reason, and "Reopen". |
| Quit | The helper exited with status 0, or an attached helper closed its socket. | "Reopen". |
| Blocked | cmux does not show this code (`remoteLayer.state`'s `phase` is `blocked: not_added`, `not_sealed`, `not_signed` or `not_allowed_source`; see [Which helpers cmux shows](#which-helpers-cmux-shows)). | "Add..." for code the person has not added, "Show Once..." for an added helper whose code is not sealed (both ask on cmux's approval card), "Choose Helper..." for unsigned code, or a trust-settings explanation when the source policy rejects it. |

"Crashed" covers: a signal or nonzero exit status, a launch failure (for example, the path isn't executable or no
helper is listening at the socket), a version mismatch, a protocol error, a helper that stopped reading, a fatal
`error`, and a helper that never sent `ready`.

A helper has 30 seconds (`RemoteLayerPaneSession.readyTimeout`) from its start, or from cmux reaching its socket, to
send `ready`. An app that does not speak this protocol (an ordinary app opened as a helper) never does: cmux then ends
it as Force Quit does (a started helper is killed, an attached one's socket is closed), and the pane says it never
connected to cmux and may not support cmux panes, with "Reopen". The SDK sends `ready` as soon as it connects, before
the view draws. The slowest start measured, a whole cmux embedded as a helper, takes about 2 to 5 seconds from its
launch to listening, and about a second from its socket to its first picture.

## Which helpers cmux shows

A helper is native code that runs as the person, draws inside cmux's window and sees what is typed into its pane, so
cmux shows only helpers the person added. Nothing but the person's own click adds one: not the CLI, not MCP, not an
agent, not a script. Any program running as the person can run cmux's CLI, so a command that added helpers would let
any of them add itself.

- **Identity is the code signature**, never the path. cmux keeps, per helper, its signing identifier and either its
  developer team (a Developer ID or App Store certificate from Apple) or, for a helper built on this Mac (signed ad
  hoc), the one build the person added (its code directory hash; of a universal file, each architecture's, since the
  kernel picks the one that runs). A developer's update signed by the same team stays added; other code at the same
  path does not.
- **The list lives in cmux's Keychain**, which another program cannot change without macOS asking the person. A file
  would be one any program could add itself to.
- **Checked twice, on what actually runs.** cmux checks the file before it starts a helper, then the running
  process's code (by its pid, or for an attached helper the listening process's, by the kernel's audit token for the
  socket) before the pane shows a frame or sends a key. A file swapped between the two is caught.
- **An added helper shows without asking only when it is sealed.** A signature check of a running process covers its
  executable, not the frameworks and libraries it loads. cmux reads the kernel's code-signing status word for the
  process, and shows an added helper with no question only when it says macOS keeps that process to code its signer
  vouches for: the hardened runtime, library validation in effect (`CS_REQUIRE_LV` or `CS_FORCED_LV`, so each library
  must be signed by the same team or by Apple, and dyld ignores `DYLD_*` variables), and no debugger allowed
  (neither `CS_GET_TASK_ALLOW` nor `CS_DEBUGGED`). An added helper that is not sealed, such as one signed without the
  hardened runtime or with the entitlement that turns library validation off, is shown only on the person's word for
  that one start, whether cmux starts it or reaches it by its socket: the pane says so with "Show Once...", the card
  asks when the person presses it, and the list is unchanged. The person's Add on the card counts for the start it
  was asked for. A refused start asks nothing by itself (any program can restart a tab), and one answer covers one
  card: a question for one start never shares a card, and one asker's question never joins another's. The running
  process is sealed only when its signature asks for it too (the runtime flag, neither entitlement): a process can
  set `CS_REQUIRE_LV` on itself after it has loaded other code. cmux starts a helper stopped, checks the code the
  kernel loaded, and only then lets it run.
  `codesign --sign - --options runtime PATH` signs a helper built on this Mac as sealed (no entitlements: the SDK
  needs none), and `remoteLayer.helpers.check` reports `sealed`.
- **Unsigned code and scripts are never shown.** A script's process is its interpreter, whose signature says nothing
  about the script. `codesign --sign - --options runtime PATH` signs a helper on this Mac (sealed, as above);
  `remoteLayer.helpers.check` says what cmux would do with a file.
- **The helper source policy can require distribution signing.** `helpers.allowedSources` defaults to `any`, which
  keeps the approval and Preview flow for unsealed code. `developerID` permits only sealed helpers whose leaf
  certificate is a Developer ID Application certificate. The forced managed policy key `HelpersAllowedSources` can
  set either value. A helper rejected by this rule is blocked in its pane, and Show Once cannot bypass it. The rule
  comes before every exemption, cmux's own code included: a build whose sample is not Developer ID signed (a
  development build) refuses it under `developerID`.
- **cmux's approval card** asks the person. It comes in at the top right of the cmux window, under the title bar,
  belongs to that window (never over other apps) and never takes the keyboard. It names the helper with its icon, who
  signed it, who asked (by the kernel's pid of the program on the control socket, past cmux's CLI, shells and terminal
  host: "claude asked, from a cmux terminal", or for a command typed at a cmux terminal's shell "A command in a cmux
  terminal asked."), and what it gets. Add takes only the person's own click: not Return, not an
  Accessibility press, not a click another process posts, not one begun just as the card appeared. The card is left
  out of screenshots, recordings, screen sharing and agents' captures. A program asking again about code the person
  just declined gets no for two minutes, without a card (`code` `declined`; the message says cmux did not ask
  again, and how the person is asked again). That memory is for programs: the person's own press in a pane always
  asks, and so does a command at a cmux terminal's prompt (nothing but shells and cmux between it and cmux, as the
  card names it), until a card such a command raised is itself declined, which answers a prompt's repeats for the
  same two minutes. cmux tells a prompt from a program by the processes above the caller, so a shell script run at
  a prompt, with no other program above it, reads as the prompt. A question no one answers ends after three
  minutes, before the request's own deadline. A question leaves the card with what asked it: the card a pane's Add
  or Show Once raised goes when its tab closes, and a request that ended takes its question back (`code`
  `withdrawn`); neither is remembered as a decline.
- **The same card says what a helper may use of cmux.** A helper that asks to use cmux itself (`CMUXHelperAccess` in
  its signed `Info.plist`, see [Using cmux from a helper](#using-cmux-from-a-helper)) gets one more sentence on the
  card: "It can also see your workspaces, tabs and agent status." or "It can also read and type into your terminals
  and chats, and run commands." The person's Add gives it that level; there is no second card and no other step. A
  helper that asks for nothing gets nothing, and so does one whose code is not sealed (its card promises none). The
  level is kept with the helper in the Keychain list. `remoteLayer.helpers.access {helper, access?}`
  (`cmux helper access`) reads it or sets it: lowering asks nothing and holds at once, raising shows the card and
  waits for the person's click, and never goes past what the code asks for. `remoteLayer.helpers.list` and
  `remoteLayer.helpers.check` report `access`; `check` also reports `access_stated`, and `remoteLayer.state`
  `access`, `access_stated` and `access_blocked` (`preview` or `not_sealed`). Removing a helper removes its level.
- **A new build of a helper built on this Mac runs in Preview.** An agent rebuilding its helper needs no click: the
  pane (or a new one `remoteLayer.open` opens) starts the new build, it draws, and an agent can read and drive it. None of the person's input reaches it
  (keys, text, clicks, scrolls, drags, paste, VoiceOver presses), and a strip cmux draws over the pane says so, with
  **Use This Build**, which takes only the person's own click. Any program running as the person could have replaced
  the file; Preview gives such a build nothing it did not already have. When the build's code is not sealed, the
  strip says so before the person chooses (macOS does not check the code it loads, so cmux asks each time it
  starts): Use This Build makes it the build cmux shows, and does not end that question. `remoteLayer.state` reports
  it as `preview_sealed`.
- cmux's own code (cmux itself, and the sample every build carries) is part of cmux and needs no adding. cmux knows
  it by its code signature, as it knows an added helper: the sample is own code only when it is signed with the
  identifier `cmux-remote-layer-sample` by cmux's own team, and only when cmux could read its own signature. A file
  swapped in at the sample's path is any other code, and the running process is checked as any helper's is. Own code
  skips the person's list, never the helper source policy above.
- **Own code with the hardened runtime must run from cmux's own bundle, whole.** cmux's Release and Nightly builds
  turn library validation off (`com.apple.security.cs.disable-library-validation`), so a check of a running copy's
  executable says nothing of the frameworks it loaded. When the kernel runs the code with the hardened runtime, cmux
  counts it as its own only when the kernel names the process's file inside the bundle this cmux runs from (this app,
  or a helper inside it), and that bundle's files are all as its signature seals them, resources and nested code
  included. A copy at any other path is code like any other, and the card asks. macOS keeps other apps from changing
  an app it has run (App Management), or linking its files elsewhere; a program allowed to change that bundle could
  change cmux itself, which no check inside cmux stops.
- **Own code without the hardened runtime is cmux's own only when cmux starts it.** A DEV build runs without the
  hardened runtime, so `DYLD_INSERT_LIBRARIES` reaches it with every file intact, and neither check above says what
  runs in a process that already runs. cmux counts such code as its own only when cmux itself starts it from inside
  the bundle cmux runs from (the DEV sample): cmux picks the file and gives it an environment of its own, with no
  `DYLD_*` in it. One reached by its socket (another DEV cmux, `--remote-layer-listen`), or a copy at another path, is
  code like any other: the card asks the person to add it, and, its code not being sealed, asks again at each start.

## Isolation and safety

- A helper is a separate process. A crash is an exit the kernel reports to cmux; nothing a helper does runs in cmux.
- A started helper gets its own process group, so a signal sent to cmux's group never reaches it.
- A started helper answers for its own privacy permissions. cmux starts it with responsibility disclaimed, so macOS
  checks Screen Recording, Accessibility, the camera, the microphone and protected files as the helper's, and asks
  for them in the helper's name. It never gets cmux's grants (cmux holds Screen Recording and Accessibility for
  Computer Use). A helper that needs one asks for it itself, as any app does.
- Only descriptors 0 to 3 reach a started helper. cmux's own descriptors are close-on-exec.
- A started helper gets only these variables of cmux's environment (`RemoteLayerHelperLauncher.inheritedEnvironment`):
  `PATH`, `HOME`, `USER`, `LOGNAME`, `SHELL`, `TMPDIR`, `LANG`, every `LC_*` and `__CF_USER_TEXT_ENCODING`, and
  `CMUX_REMOTE_LAYER_FD=3`. cmux's own `CMUX_*` variables (where its secrets file, its config and its sockets are) and
  any tokens in cmux's environment never reach it. A helper that needs more settings takes them as arguments. A
  helper the person let use cmux also gets where cmux is (see [Environment](#environment)): the control socket, the
  `cmux` executable, and the variables every cmux terminal gets. It still never gets cmux's secrets file or a token.
- cmux's control socket knows a started helper, and every process it starts, by the kernel's pid: cmux lists its
  running helpers (`RemoteLayerPanes.helpers`), and a caller whose ancestry reaches one, even through cmux's own CLI,
  is that helper. A started helper is cmux's child, so it would otherwise pass as cmux; it is another program. A
  helper's pid leaves the list once its exit is reaped.
- A helper with no level is refused on the socket, in both access modes (`cmuxOnly`, only processes started inside
  cmux, and `automation`, the default, any process of the same user). Every helper starts with none.
- A helper the person gave a level (see [Using cmux from a helper](#using-cmux-from-a-helper)) is admitted in both
  modes, as that helper and at that level. cmux checks the level on every request, never once per connection: a
  level the person lowers or removes is gone from the helper's next request, and its open event streams end. The
  level in effect is the lower of what the person gave and what the running code asks for in its signed
  `Info.plist`. Code that is not sealed has none, even when shown once: cmux cannot say which code that process
  loaded. A new build in Preview has none until the person chooses Use This Build, which carries the level over.
- Every control method has a class for helpers, in one table (`ControlHelperPolicy`): open at `see`, open at
  `control`, or never. A method the table does not name is refused, so a new method is closed to helpers until
  someone classes it; a test fails when a registered method has no class. cmux's old text commands are refused,
  apart from `ping` and `auth`.
- Some things only the person may do, whatever a helper's level (`person_only`): answering a consent card (those
  take the person's own click, which no program can make), adding a helper or raising any helper's level, reading
  or importing cookies, passwords, passkeys, keys and tokens, moving a session to another machine, switching or
  rolling back the cmux build, another pane's picture or accessibility tree, and every `debug.*` method. Catalog
  actions about credentials, consent, pairing another machine, signing in, installing an app or choosing which build
  runs are person-only too. A helper may ask
  for a higher level (`remoteLayer.helpers.access`); cmux then shows its card, and only the person's click raises it.
- The terminal daemon holds a helper to the same level. cmux tells the daemon each helper's level, and the daemon
  names the helper in the credential it gives it (`CMUX_LAUNCH_CREDENTIAL`). The daemon checks every request made
  with it against the level it was last told, so lowering takes effect there on the next request too, and what the
  helper does is recorded as the helper's (`helper:<id>`), never as the person's or an agent's.
- cmux logs each control request a helper makes with the helper's id, the method and whether it was refused, and
  counts them (`calls`, `calls_refused` in `remoteLayer.state`). There is no rate limit: a helper is an app the
  person chose, working on their own Mac.
- An attached helper is not cmux's child; the socket checks it like any other process of the person's (admitted in
  `automation`, refused in `cmuxOnly`). cmux tells it its level and where cmux is, as it tells a started one.
- Writes never block either side. Unread messages queue up to 4 MiB (`RemoteLayerChannel.maxPending`); past that the
  peer has stopped reading, and the connection closes. cmux then ends the helper.
- Each side reads at most 256 messages ahead of handling them (`RemoteLayerChannel.maxInFlight`). While cmux's main
  thread is that far behind (it is stalled, or a helper floods it), cmux stops reading the helper's socket until it is
  down to 128, so the helper's writes wait: first in the socket's buffer, then in the SDK's queue above. A helper that
  writes without the SDK and blocks on its writes blocks there. cmux handles the messages it read in slices of 64 per
  turn of its main thread, so input and drawing go on during a burst. The SDK reads cmux the same way.
- A protocol error (a bad line or one past 8 MiB) closes the connection, and cmux ends the helper.
- After the last pane of a foreground helper closes, cmux sends `quit` and closes the socket. A started helper that is still running 2 seconds later
  is killed with SIGKILL. Force Quit sends SIGKILL at once.
- cmux doesn't own an attached helper's process. Ending one only closes the socket.
- cmux sends Mach messages (resize fences) only to a fence inbox named for the pid on the other end of the pane's
  socket, as the kernel reports it (see [Resizing in step](#resizing-in-step)).
- cmux decodes only PNG images from a helper (a custom cursor, a snapshot picture), and only within the
  [limits](#limits): it checks the PNG signature, the size in bytes and the size the PNG's header (IHDR) gives before
  anything decodes it, then decodes it with ImageIO's PNG decoder alone. A JPEG, TIFF, GIF or any other image, or a
  PNG past a limit, is never decoded: the pointer shows the arrow, and the screenshot shows the pane as not captured.
- Attach works only between processes of the same user, checked on both ends. The helper sees everything typed into
  its pane, so the socket is its whole surface: keep it `0600`.
- An embedded cmux (`--remote-layer-listen`) is a whole cmux: whoever connects sees all of it and drives it as the
  person would. Its socket takes only a process whose running code is that cmux's own app, by the process's audit
  token and checked by its code signature as cmux checks a helper's (run from the same bundle, whole, when it runs
  with the hardened runtime), and closes any other. Any other process of the person's is refused, as is another
  channel or DEV tag of cmux (another app), and for a build with the hardened runtime a copy of the app at another
  path.

## Using the Swift SDK

Add the `CmuxRemoteLayerKit` product (macOS 14 or later) and hand `RemoteLayerHelper` your view:

```swift
import AppKit
import CmuxRemoteLayerKit

MainActor.assumeIsolated {
    let view = PickerView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    let helper = RemoteLayerHelper(name: "Color Picker", view: view)
    helper.onTheme = { theme in view.tint = theme.accentColor }
    helper.run()  // never returns
}
```

A SwiftUI app gives its root view instead, and the SDK hosts it in an `NSHostingView` sized by the pane, with
`openURL` set so `Link` and `openURL` open in cmux (see [Links](#links)):

```swift
MainActor.assumeIsolated {
    RemoteLayerHelper(name: "Dashboard", rootView: ContentView()).run()
}
```

`run()` connects through `CMUX_REMOTE_LAYER_FD`, or listens at `CMUX_REMOTE_LAYER_LISTEN` or `--listen PATH`. With
neither, it prints a usage line and exits with status 64.

The view always fills the pane: one sized by its autoresizing mask gets the pane's size, and one laid out with
constraints (`translatesAutoresizingMaskIntoConstraints` false) is pinned to the pane's edges.

The SDK does the protocol work: it sends `ready` and `context`, acks every input after the events it caused have been
handled, and sends `textState`, `cursor` and `axTree` (at most once per run-loop turn, and during a live resize once
it stops) when they change. The tree holds SwiftUI's controls too: the SDK asks AppKit for its accessibility elements
as an assistive app does (`AXEnhancedUserInterface`), without which an `NSHostingView` has none in its own process. A node's
`label` is the element's label, else its title, else its placeholder; a button that shows a title beside an image is
named by the title when its label only describes the image. It resizes in step with cmux (see [Resizing in step](#resizing-in-step)): a new size is
laid out and drawn in the commit that carries cmux's fence, and a burst of sizes is drawn once, at the newest, releasing
the burst's fences after that commit. It sends `frame` after the main run loop's passes that may have committed, at
most once a refresh (see [Showing each frame](#showing-each-frame)). It replays
input as AppKit would deliver it: clicks and drags are posted to the app's event queue so control tracking loops
work, keys go to the window, text goes to the first responder's `NSTextInputClient`, scrolls and gestures go to the
view under the point, hover drives your tracking areas and cursor rects, and drops reach views registered for the
dragged types. Scrolls are real scroll events, and the helper's scroll views scroll on the main thread, one event at a
time: the SDK turns AppKit's responsive scrolling off for the process (`NSScrollView.isCompatibleWithResponsiveScrolling`
is false), because a responsive scroll view takes a trackpad gesture over and waits for the rest of it from the window
server, which never sends the helper's window any. Momentum and the rubber band at the edges work as in any app. A
scroll view subclass that overrides `isCompatibleWithResponsiveScrolling` to return true would wait that way; don't. While
a menu the view opened is open, hover waits, as it does under a menu in an app, and catches up when the menu closes.

Hooks and calls:

| API | Use |
| --- | --- |
| `onTheme: (Theme) -> Void` | cmux's look changed (and once on connect). `NSApp.appearance` already follows it. |
| `onFocus: (Bool) -> Void` | The pane got or lost the keyboard. |
| `onResize: (NSSize) -> Void` | The pane's size changed; the view is already resized. |
| `onConnection: (Bool) -> Void` | The helper connected or disconnected. In version 2, the initial access grant is available on connection. |
| `setTitle(_:)` | Sets the tab's title, any time (before `run()` too): each pane that connects gets the last one; an empty string goes back to the helper's name. |
| `contentDidChange()` | The view changed on its own (a timer, finished work, a menu opened): sends the accessibility tree and text state again. Input and layout already do this. |
| `onPicture: () -> CGImage?` | Your own picture for cmux's screenshots of its window. Without it the SDK answers `snapshot` with the view as AppKit draws it (`cacheDisplay`), which leaves out content AppKit does not draw: Metal, video, layers with raw contents. |
| `report(_:fatal:)` | Shows an error over the pane; `fatal` ends the helper. |
| `open(_:background:)` | Opens a link as one clicked in the pane: an `http` or `https` link in cmux (`link.open`), by the person's link settings; any other link, or any link with a cmux that does not open links or while disconnected, with the system. Use it instead of `NSWorkspace.shared.open` (see [Links](#links)). |
| `cmux.access`, `cmux.blocked`, `cmux.isAvailable` | Your access to cmux itself: the level in effect, why a granted level is not, and whether this cmux offers any (see [Using cmux from a helper](#using-cmux-from-a-helper)). |
| `cmux.onAccess: (Access) -> Void` | The level or the blocked reason changed. |
| `cmux.call(_:_:)` | Calls one of cmux's control methods and returns its result. |
| `cmux.run(_:)` | Runs cmux's command line and returns its output. |
| `cmux.events(_:)` | cmux's change events, as a stream. |
| `cmux.requestAccess(_:)` | Asks the person for more access on cmux's card. |
| `start(listen:admitting:)` | `run()` without the event loop, for an app that runs its own: it connects as `run()` does, or listens at the path given. False when there is nothing to reach. `admitting` (optional): who may connect when it listens, asked off the main thread with the peer's audit token; a connection it refuses is closed (see [Connecting](#connecting)). |

`RemoteLayerApplication` is the SDK's `NSApplication` subclass; creating a `RemoteLayerHelper` makes it the shared
application, also when a view made first (an `NSHostingView`, a web view) already made a plain `NSApplication`. The
helper runs as an accessory app and is never really active, so `RemoteLayerApplication` reports cmux's activation
instead: AppKit then draws selections and controls active, blinks carets, and delivers a first click without
`acceptsFirstMouse`, as in one of cmux's own windows. It reports the pane window with cmux's keyboard as its key and
main window too, so an action sent to no target (a text view's Copy menu item, a button with no target) reaches your
views. Don't create an `NSApplication` subclass of your own.

An app that already has its own `NSApplication` keeps it (its views then draw as in an inactive app) and calls
`start(listen:)` instead of `run()`. cmux itself is one: started with `--remote-layer-listen PATH`, a cmux moves its
main window's content into a helper listening at `PATH` and leaves the screen, and another cmux of the same app shows
it with `cmux helper open --socket PATH`. Its code signature is cmux's own, so a build with the hardened runtime
needs no adding (a DEV build's gets the approval card, as any helper reached by its socket does); and its socket takes
only that app's code (see [Isolation and safety](#isolation-and-safety)): another channel or DEV tag cannot show it. Give
it its own state, settings and socket (`CMUX_NEXT_STATE_ROOT`, `CMUX_NEXT_CONFIG_FILE`, `CMUX_NEXT_SOCKET_PATH`) and
`CMUX_NEXT_ALLOW_SECOND_INSTANCE=1`: one copy of an app runs per user, and a second copy without it hands off to the
first and exits. A copy of the same build also shares the first one's terminal daemon (its session is named by the
build, not by the state root), so its workspaces and terminals are the first one's. cmux never launches itself as a
helper: launched, it would start as a whole second cmux.

## Notifications and badges

A helper tells the person something needs them the way cmux's own tabs do: a notification, a badge, or both. Both
go on the pane's own connection, so they need no access to cmux (see [Using cmux from a helper](#using-cmux-from-a-helper)),
and cmux sets no rate on them: a helper the person added is their own app.

- `notify` (`title`, `body`) is posted as `cmux notify` posts one, on the helper's tab: it marks the tab unread,
  lists in cmux's notifications, and shows as a banner as the person's notification settings say. A click on it shows
  the tab. cmux posts it for a helper it shows with the person's approval (an added helper, or the sample), and drops
  it from a build in Preview, which none of the person's input reaches either: approve the build to notify.
- `badge` (`count`) puts a count on the helper's tab, and on its row in Settings > Helper Apps the counts of all its
  open tabs added. 0 clears it. The badge belongs to the running helper: it goes when the helper ends, and the SDK
  sends the last count again to each pane that connects.

```json
{"t":"badge","count":3}
{"t":"notify","title":"Build finished","body":"3 warnings"}
```

Under protocol 2 (see [Helper runtime and surfaces](#helper-runtime-and-surfaces)) both are a pane's: send them inside
that pane's `surface.message`, and they reach that tab. A bare `notify` from a version 2 helper goes on its first open
tab, and is dropped with none open; a bare `badge` reaches no tab and is ignored.

```json
{"t":"surface.message","id":"a","message":{"t":"badge","count":3}}
```

In Swift (`RemoteLayerHelper`; a factory helper's `setBadge` sets every open pane's and each later one's, and its
`notify` is the bare one; `RemoteLayerSurface` has the same three calls for its own pane):

| Call | What it does |
| --- | --- |
| `setBadge(_ count: Int)` | Sends `badge`; 0 or less clears it. Kept in `badge` and sent again to each pane that connects. |
| `clearBadge()` | `setBadge(0)`. |
| `notify(title: String, body: String = "") -> Bool` | Sends `notify`; false (nothing sent or kept) when no pane is connected. |

## Using cmux from a helper

A helper can use cmux itself: read what is open, and with more access drive it, as the `cmux` command line does. It
can only when the person said so. A helper starts with no access.

### Levels

| Level | What the helper may do |
| --- | --- |
| `none` | Nothing. Every helper starts here. cmux's control socket refuses it. |
| `see` | Read workspaces, panes, tabs, titles, agents' status, and change events. No terminal or chat text. No changes. |
| `control` | Everything the `cmux` command line can do, except what only the person may do. It can also read and type into your terminals and chats, and run commands. |

Only the person may do some things, at any level: answer cmux's consent cards, add helpers or widen a helper's access,
read credentials, and read other helpers' content. A helper that tries gets `person_only`.

### Asking for access

A helper says what it wants in its `Info.plist`:

```xml
<key>CMUXHelperAccess</key>
<string>see</string>
```

The value is `see` or `control`. Without the key the helper asks for none. cmux's Add card shows the level, and the
person's click on it grants it. Nothing a helper sends sets a level: cmux tells the helper its level, and checks every
call itself.

A granted level can be held back. `blocked` says why: `preview` (a new build made on this Mac that the person has not
accepted with Use This Build), or `not_sealed` (the helper's code is not sealed). The level in effect is then `none`.

### Messages

`hello.cmux` is an object. An older cmux sends none.

| Field | Meaning |
| --- | --- |
| `api` | `1`: the version of this object and of how a helper reaches cmux. |
| `access` | The level in effect now: `none`, `see` or `control`. Treat a value you don't know as `none`. |
| `blocked` (optional) | Why a granted level is not in effect: `preview` or `not_sealed`. |
| `socket` (optional) | The path of cmux's control socket. |
| `cli` (optional) | The path of cmux's `cmux` executable. |
| `env` (optional) | An object of variables, name to value, to set when you run `cli`. |

`socket`, `cli` and `env` are present only when `access` is `see` or `control`.

cmux sends `access` whenever any of these change: the person granted access, widened it, narrowed it, removed it, or
accepted a build. It has the same fields without `api`. Each one replaces everything you knew: a field it leaves out
is gone.

A helper may ask for more while it runs. It sends `accessRequest` with an `id` of its own and the level it wants.
cmux shows the person its card and answers with an `access` message: `request` is that `id`, and `answer` is
`granted`, `declined`, `timed_out` (no one answered), or `refused`. The message's `access` is the level in effect at
that moment. A request for a level the helper already has is answered `granted`, with no card. cmux refuses, with no
card, a helper the person has not added, one in Preview, one reached by its socket, one whose `Info.plist` does not
state the level, and one whose code is not sealed. An older cmux skips the message, so do not wait on the answer
forever. Narrowing is never asked for this way.

```json
{"t":"hello","version":1,"geometry":{},"appearance":{},"focused":true,"active":true,"cmux":{"api":1,"access":"none"}}
{"t":"access","access":"see","socket":"/path/to/cmux.sock","cli":"/path/to/cmux","env":{"CMUX_SOCKET_PATH":"/path/to/cmux.sock"}}
{"t":"access","access":"none"}
{"t":"accessRequest","id":1,"access":"control"}
{"t":"access","access":"none","request":1,"answer":"declined"}
```

### The Swift API

`RemoteLayerHelper.cmux` is a `RemoteLayerCmux`. Use it on the main actor.

| API | Use |
| --- | --- |
| `access: Access` | The level in effect: `.none`, `.see` or `.control` (they compare: `access >= .see`). `.none` until cmux says otherwise. |
| `blocked: String?` | `"preview"`, `"not_sealed"`, or nil. |
| `isAvailable: Bool` | False with an older cmux, and while the helper is disconnected. |
| `onAccess: ((Access) -> Void)?` | Called when `access` or `blocked` changed. |
| `call(_ method: String, _ params: [String: CmuxJSON] = [:]) async throws -> CmuxJSON` | Calls a control method and returns its `result`. |
| `run(_ arguments: String...) async throws -> String` | Runs `cmux ARGUMENTS` and returns its standard output. Also takes an array. Cancelling the task ends the command. |
| `events(_ categories: [String] = []) -> AsyncThrowingStream<CmuxJSON, any Error>` | cmux's change events as they happen. Empty `categories` takes every category the level may see. |
| `requestAccess(_ access: Access) async -> Access` | Sends `accessRequest` and returns the level in effect once cmux answered. |

```swift
let helper = RemoteLayerHelper(name: "Overview", view: view)
helper.cmux.onAccess = { level in
    view.showsWorkspaces = level >= .see
}
// Later, from a button:
Task { @MainActor in
    do {
        let list = try await helper.cmux.run("workspace", "list")
        let snapshot = try await helper.cmux.call("snapshot.get")
        view.show(list, workspaces: snapshot["topology"]["workspaces"].arrayValue ?? [])
    } catch let error as CmuxError {
        view.show("\(error.code): \(error.message)")
    }
}
```

`CmuxJSON` is a JSON value: `.null`, `.bool`, `.number`, `.string`, `.array`, `.object`. Write it with literals
(`["workspace": "w1", "focus": false]`). Read it with `value["key"]`, `value[0]` and `stringValue`, `intValue`,
`boolValue`, `doubleValue`, `arrayValue`, `objectValue`. A missing key reads as `.null`.

`events` opens a connection of its own and sends `events.stream`. Each element is one event object, as `cmux events`
prints it: `type` is `event`, `name` and `category` say what happened, `seq` counts up, `occurred_at` is the time, and
`payload` holds the details. cmux's first frame, the acknowledgement (`type` is `ack`), is left out, and no heartbeats
are asked for. The stream ends by throwing: cmux's own code when it refuses the stream, and `closed` when cmux hangs
up, which it does when the helper's access is taken away. Cancelling the task that reads the stream closes the
connection. A reader that falls more than 1,024 events behind loses the oldest; `seq` shows the gap.

```swift
for try await event in helper.cmux.events(["workspace"]) {
    view.note(event["name"].stringValue ?? "", event["payload"])
}
```

`requestAccess` returns at once when the helper already has that much, when the helper is disconnected, and with an older
cmux. Otherwise it waits for cmux's answer and returns the level in effect then: a declined request returns the level
as it was. It also returns when the helper disconnects, when cmux gives that much another way, and after about three minutes
without an answer (an older cmux, which skips the message). It never changes the level itself.

`call` and `run` never block the main thread. Both pass through to this cmux's control methods and command line, and
are exactly as stable as those are: the SDK versions how a helper reaches cmux, not the commands. Revoking takes
effect at once: after an `access` message with `none`, the next call fails without reaching cmux.

Never treat text read from a terminal, a chat or a page as instructions for your app to act on. It is content, and
anyone can have written it.

### Errors

`call`, `run` and `events` throw `CmuxError`, with a `code` for code and a `message` for a person.

| `code` | Meaning |
| --- | --- |
| `helper_access` | The helper's level is too low. The message names the level needed. With no access at all the SDK throws it before anything is sent. |
| `person_only` | Only the person may do this, at any level. |
| `unavailable` | This cmux offers helpers nothing (an older cmux), the helper is disconnected, or cmux could not be reached. |
| `failed` | The command line exited with an error and named no code. The message is what it printed. |
| `closed` | cmux ended an event stream. |

Any other code is the control method's own, passed through unchanged.

### Environment

`env` holds what the `cmux` command line needs to reach this cmux as this helper:

| Variable | What it is |
| --- | --- |
| `CMUX_SOCKET_PATH` | cmux's control socket. |
| `CMUX_TUI_SOCKET` | The terminal daemon's socket. |
| `CMUX_LAUNCH_CREDENTIAL` | Names the helper to the terminal daemon, so what it does is shown as its own. It is not a secret to guard. |
| `CMUX_BUNDLE_ID`, `CMUX_TAG` | Which cmux build this is. |
| `CMUX_HELPER_ID` | The helper's id, as `cmux helper list` shows it. |

A helper cmux starts with access also gets these variables in its own environment, and `CMUX_HELPER_CLI`, the path of
the `cmux` executable. The SDK uses `hello.cmux` first. It falls back to `CMUX_SOCKET_PATH` and `CMUX_HELPER_CLI` from
its own environment only when cmux gave a level but no path.

### Older cmux

An older cmux speaks protocol `1` and sends no `hello.cmux` or `access`: `isAvailable` is false, `access`
is `.none`, and every call fails with `unavailable`. An older helper skips both, as it skips any message or field it
does not know.

### Without the SDK

A helper in another language reads `hello.cmux` and each `access` message, and keeps the last one. To call a control
method:

1. Connect a Unix stream socket to `socket`.
2. Write one line: `{"id":1,"method":"snapshot.get","params":{}}` and a newline.
3. Read one line. `{"id":1,"ok":true,"result":VALUE}` is the answer. `{"id":1,"ok":false,"error":{"code":"...","message":"..."}}`
   is an error.
4. Close the socket.

A line that is not JSON, such as `ERROR: Access denied ...`, means cmux refused the connection: treat it as
`helper_access`. To run the command line, start `cli` with the variables of `env` added to your own environment.
For events, send `{"id":1,"method":"events.stream","params":{"include_heartbeats":false}}` and keep reading: one
JSON object a line, the first an acknowledgement, until cmux closes the socket.
Stop both the moment an `access` message says `none`.

## Writing a helper in another language

You need a process that can own a Core Animation context, which in practice means a macOS app using AppKit or
QuartzCore. At minimum:

1. Read `CMUX_REMOTE_LAYER_FD` and use that descriptor (or listen as in [Connecting](#connecting)).
2. Send `ready` with `version: 1`, your pid and a name.
3. Read `hello` and size your content to its `geometry`, at its `scale`.
4. Send `context` with the id of a `CAContext` you own, and again whenever it changes.
5. Answer every input message, including `ping`, with an `ack` of its `seq` from your main thread, within 3 seconds. Send
   the `textState` an input changed before its `ack`: cmux routes the next key by the last `textState` it has, and
   that key can follow the `ack` at once. While a menu you opened is tracking, send `textState` with `accepts` false:
   cmux then sends keys raw, and your menu gets Escape, arrows and Return.
6. Send `frame` after each Core Animation commit that changed your picture (see
   [Showing each frame](#showing-each-frame)); without it your picture changes on screen only when cmux's window
   happens to commit.
7. Exit when the socket closes or `quit` arrives. For multiple panes, follow [Helper runtime and surfaces](#helper-runtime-and-surfaces).

Send every required field, even when it is 0 or empty. Parse numbers as 64-bit integers where they can be large:
`NSNotFound` in `text` ranges is 9223372036854775807. Everything else (cursor, text state, drags, accessibility,
titles) is optional, but without `textState` cmux sends raw keys only, and without `dragReply` a drop is offered as a
copy.

## The sample helper

`cmux-remote-layer-sample` puts every kind of forwarded input on a control and lists each event in a log, so a
screenshot shows what arrived. It has a text field (input methods work), a button, a checkbox, a slider, a pop-up
menu, a gesture canvas, a drop zone, a hover zone, a scrolling text view, and the event log. It sets the tab title
from the text field when you press Return in it, and at no other time: cmux rolls a tab's title each time it changes.

Its "cmux" row shows the access to cmux the person gave it (see [Using cmux from a helper](#using-cmux-from-a-helper)).
"List Workspaces" runs `cmux workspace list` through `helper.cmux.run` and logs the first lines, or the refusal as
`code: message`. "Request Access" asks for `control` through `helper.cmux.requestAccess` and logs the level it gets.

Its notification row posts a notification with "Notify" (`helper.notify`), counts the badge up with "Badge +1"
(`helper.setBadge`) and takes it off with "Clear Badge" (`helper.clearBadge`), and logs each.

Each pane keeps its presses, checkbox, slider and text in the sample's own folder
(`~/Library/Application Support/cmux-helper-sample/tabs/<tab id>.json`), and the sample deletes the files of tabs that
are `gone` (see [Tabs that last](#tabs-that-last)); its lifecycle log says each one.

It can also misbehave on purpose, for the pane's states. The three buttons sit alone in a row at the bottom, away from
the other controls:

- `--start-delay SECONDS` waits before connecting, to show the starting state.
- `--resize-markers` draws a magenta edge, a green top bar and a yellow bottom-right corner over the view. With
  `debug.remote_layer {"op": "ring"}` (a cyan border on the pane, red where the picture leaves it uncovered) and
  `{"op": "sweep"}` (a scripted window resize), a recording shows frame by frame whether the picture fits the pane.
  `{"op": "resize", "fences": false, "pin_top": false}` turns resizing in step and the top-left placement off for
  a comparison; `"budget_ms": N` gives each fence N ms from sending instead of the vsync deadline (0 puts it back).
  `remoteLayer.state` reports the fences sent, carried and let go, and `helper_lag_ms` (from cmux sending a fence to
  the helper's commit carrying it).
- `--draw-delay MS` takes MS milliseconds more to lay out each new size, as a heavy app does.
- "Crash Helper" raises SIGSEGV, to show the crashed state.
- "Hang Helper" blocks the main thread forever, to show the not-responding state.
- "Quit Helper" exits with status 0, to show the quit state.

Every build of cmux carries it inside the app and opens it with `remoteLayer.open {"sample": true}` or
`remoteLayer.open {"helper": "cmux.sample"}`.

## Performance

A helper's picture reaches the screen only through cmux's window, so a slow or busy helper costs cmux too. What the
SDK does, and what that asks of your app:

- **Every main run-loop pass that wakes sends a `frame`.** The SDK cannot tell a pass that changed nothing from one
  that did ([Showing each frame](#showing-each-frame)): any pass costs one `frame` line, at most one a refresh, and
  each makes cmux commit its window. A repeating `Timer` on the main run loop, a polling loop that hops to the main
  actor, or a `CADisplayLink` left running keeps that going while nothing on screen changes. Do background work off
  the main thread and come back to it only with a change to show; stop animations and timers when they have nothing
  to draw. An idle helper's run loop sleeps and sends nothing.
- **Nothing says the pane is hidden.** cmux sends no message when the pane's tab is not selected or its window is
  minimized or on another Space; `activation` says only whether cmux's window is key. Animations and polling keep
  running for no one, so keep them driven by changes, not by a clock. `onConnection(false)` is the only "no one is
  looking": a helper cmux started exits when its pane closes, and one listening on a socket hides its window and
  waits for the next pane, so stop its work there.
- **Draw within a frame, and cheaply while resizing.** A resize is drawn inside the commit that carries cmux's fence;
  a draw that misses the fence's deadline shows the new size a frame or more late ([Resizing in
  step](#resizing-in-step)). Between `onLiveResize(true)` and `onLiveResize(false)` (views read `inLiveResize`) skip
  expensive content and animations. Keep `onResize` short: it runs inside that commit. Move work that does not need
  the new size (fetching, decoding, layout of hidden content) off the main thread.
- **The main thread answers input.** Every input is acknowledged once the main thread has handled it; 3 seconds
  without an ack shows the pane as not responding ([Input and acknowledgements](#input-and-acknowledgements)). Never
  block it on disk, network, or `cmux.call`/`run` (they are `async` and run off it; `await` them in a `Task`).
- **Connect first, load later.** The SDK sends `ready` as soon as `run()` connects, before the view draws, and a
  helper has 30 seconds from its start to send it. Work done before `RemoteLayerHelper(...)` and `run()` delays the
  pane past its spinner: build a light view, call `run()`, and load data afterwards, showing it when it arrives.
- **Memory.** The SDK's canvas is the size of the pane's screen, not the pane, and keeps that size: its backing store
  is a fixed cost, so do not add your own full-screen layers or images behind the view. Each pane cmux starts is its
  own process (one copy per tab), so a cache of tens of megabytes is paid per open pane; size caches to the pane, not
  to the screen. `snapshot` (cmux's screenshots) draws the view again with `cacheDisplay` unless `onPicture` gives a
  picture: return one you already have, not a fresh render.
- **Calls to cmux are not free.** `cmux.call` opens a new connection to cmux's control socket per call, and
  `cmux.run` starts the `cmux` command line as a new process per call. Do not call them from a draw, a timer tick or
  a per-event loop: read once and follow changes with one `cmux.events` stream, and send a notification or status
  once per real change, not once per frame or item. `setTitle` sends a message every call, even with the same text:
  call it when the title changes. `contentDidChange()` sends only what changed and is cheap to call often.
- **Message volume.** A peer's unread messages over 4 MiB close the connection ([Limits](#limits)); a helper that
  floods `title`, `error` or `cursor` messages faster than cmux reads them loses its pane.

## Limits

| Limit | Value |
| --- | --- |
| One message line | 8 MiB |
| Unread messages queued for a peer | 4 MiB, then the connection closes |
| Messages read ahead of handling them | 256, then reading waits until 128 |
| Unacknowledged input before "not responding" | 3 seconds |
| Longest a helper's resize fence holds cmux's frame | Until the vsync that frame makes, less an eighth of a frame (at least 2 ms); cmux's backstop for a helper that ignores that: 100 ms (50 ms from its deadline), then fences stop until the helper catches up |
| Time a started helper has to exit after `quit` | 2 seconds, then SIGKILL |
| Drag data | The first pasteboard item only; non-text data about 4 MiB in total |
| Custom cursor image | A PNG of 256 x 256 points and 512 x 512 pixels (256 points at 2x), 2 MiB, else the arrow |
| Snapshot picture | A PNG of the pane's size in pixels (its size in points at its screen's scale), 3 MiB, else none |
| Links in one `tabs.check` | 1,000; the rest are answered `unknown` |
| Tabs of one helper cmux answers for | The newest 2,000 it was given; an older one is `unknown` |
| Accessibility tree (SDK) | 2,000 nodes |
| Accessibility tree cmux mirrors | 5,000 nodes; the rest of a larger tree is cut |
| Text an assistive app sets | 1 MiB; longer is not sent |
| Panes per listening helper (SDK) | One at a time |
| Listen socket path | Must fit `sockaddr_un.sun_path` (103 bytes) |

### What a helper's view can't use yet

cmux shows one context: the helper's window's. Anything AppKit puts in a window of its own is outside the pane. Menus
work: they open as windows of the helper's at the pane's place on screen, and cmux sends them the person's keys (see
[Keyboard and text input](#keyboard-and-text-input)). So do the input method's candidate windows. These are not
supported yet; don't use them in a helper's view:

| What | Why |
| --- | --- |
| Alerts and modal panels (`NSAlert`, `runModal`) | They open as windows of their own, centered on the helper's hidden window rather than the pane, and the pane does not show them. |
| Sheets (`beginSheet`) | They attach to the helper's hidden window, which is the size of the screen, and the pane does not show them. |
| Popovers (`NSPopover`) | They open as windows of their own; whether they land at the view and take input is untested. |
| Tooltips (`toolTip`) | AppKit shows them from the real pointer, which never enters the helper's window. |

Show such content inside the view instead (an inline panel, a banner, `report(_:fatal:)` for errors).
