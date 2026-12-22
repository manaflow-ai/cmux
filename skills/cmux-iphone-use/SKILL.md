---
name: cmux-iphone-use
description: "cmux iPhone Use, built into cmux, for a REAL iPhone connected to this Mac (not a simulator). Read this skill before the first step of any request, in a cmux chat or a Claude Code or Codex started in a cmux terminal, to look at or do something on the person's iPhone: open an app, tap through a flow, type into a field, read the screen, check a build on the phone. These are the ip_* tools of the `cmux` MCP server, scripted inside cmux_exec as `ip.tap({...})` (or listed directly as ip_* when cmux lists every tool). There is nothing to install. For an iOS simulator use cmux Computer Use (cu_* tools) instead. Prefer it over devicectl, idb, Appium or any other phone driver for seeing and touching the screen."
---

# cmux iPhone Use

cmux iPhone Use is part of cmux. Every agent session cmux starts, and every
Claude Code or Codex typed into a cmux terminal, gets it inside the one `cmux`
MCP server it already has: its tools are `ip_*`. In code mode (the default)
you script them in `cmux_exec` as `await ip.tap({...})` (the same as
`cmux.ip_tap({...})`); `cmux.docs("ip")` lists them with their rules and
example scripts. When cmux lists every tool, call `ip_*` directly.

It drives **real iPhones connected to this Mac**, never a simulator. Simulators
are driven with Computer Use (the `cu_*` tools, the cmux-computer-use skill). Nothing it does takes the person's focus: no window comes
forward, no keystroke goes through the Mac's keyboard.

## Two connections: Cable and Bluetooth

cmux reaches an iPhone one of two ways. The person picks in Settings >
iPhone Use > Connection (`iphoneUse.connection`): **Automatic** (default)
uses Cable once every Cable step is done and Bluetooth until then; **Cable**
or **Bluetooth** always uses that one.

| | Cable | Bluetooth |
|---|---|---|
| What it is | Live screen and real touches, buttons and keys over the USB cable, through Xcode | This Mac acts as a Bluetooth keyboard and pointer; the screen still comes over the cable |
| Needs on the Mac | Xcode installed and opened once | Bluetooth on, cmux allowed to use it |
| Needs on the iPhone | Plugged in and trusted, Developer Mode on, its developer tools ready (Xcode prepares them the first time) | Plugged in and trusted, paired, Developer Mode on, AssistiveTouch on |
| Taps | Real touches, no AssistiveTouch | Need AssistiveTouch (typing does not) |

Which one a phone uses, and why, is in `ip_status`'s `connection`:
`active` (`cable` or `bluetooth`), `preference` (the setting), `reason`
(`chosen`, `cable_ready`, `cable_step`, `cable_checking`,
`cable_not_available`), `step` (the Cable step left: `xcode`, `trust`,
`developerMode`, `developerTools`), `cable_ready`, `cable_steps`, and
`message`, one sentence such as "Bluetooth, because Developer Mode is off on
the iPhone." Tell the person that step if they want Cable; they see the same
checklist in Settings > iPhone Use. Never change the setting yourself.

Either way there is no accessibility tree today: work from screenshots and
tap by points.

The screen comes over the cable with either connection. With the iPhone
plugged in, the phone pane shows it live (about 40 frames a second) and
`ip_screenshot` is the newest frame, back in tens of milliseconds; the first
one after a pause takes 1 to 3 s (up to 5) while the capture starts. Without
it (the cable out, or the capture unavailable) each screenshot is a still that
takes 1 to 2 s.

The live screen needs Camera allowed for the cmux helper. Your first iPhone
Use action on a real iPhone has macOS ask the person for Camera when it was
never answered, and waits for their answer; tell them a Camera prompt is
coming and that it carries the phone's live screen. If they choose Don't
Allow, the pane and screenshots fall back to stills: tell them to open
Settings > iPhone Use and press Open Camera Settings in Cable's Live screen
row. You cannot run that button (`phone.allowCamera` refuses agents and the
CLI); never open the Camera pane or answer a macOS prompt yourself.

## How to work

1. `ip_list_phones`: each connected iPhone's `id` (`dev:<udid>`), name,
   whether it is ready, and what it can do. `ip_status` says the same for one
   iPhone, with its connection (Cable or Bluetooth, and why), whether its
   Bluetooth driver is ready and what iPhone Use allows. Pass the id as `phone`
   to every other call; without it cmux uses the only iPhone connected (with
   several, the call asks which). Simulators are never listed.
2. Before the first action, open the phone pane beside you:
   `app_pane_new_phone` with `device` set to the id (in a script,
   `cmux.app_pane_new_phone({device})`). It opens to the right of your pane
   and takes no focus, so the person watches each step there: a banner says
   an agent is using the phone, with a Stop button, each tap draws a ripple
   where it landed, and the screen is live (with the cable plugged in; else it
   refreshes after every action). Open it
   once per task; with the pane already showing the phone, skip it.
3. `ip_screenshot` (an image one pixel per point; `full: true` for every
   pixel). `ip_get_ui_tree` only when the phone lists `ui` in what it can do;
   today neither connection does.
4. Act on points from your latest screenshot (`x`, `y`, from the top-left):
   `ip_tap`, `ip_double_tap`, `ip_long_press`, `ip_swipe`, `ip_drag`,
   `ip_type_text` (into the focused field: tap the field first),
   `ip_press_key` (`return`, `delete`, arrows, with `modifiers`),
   `ip_press_button` (`home`, `lock`, volume, `siri`), `ip_open_url`,
   `ip_launch_app` (`bundle_id`). Over Bluetooth taps need AssistiveTouch on
   the phone (typing and keys do not); over Cable they are real touches.
   Text types as key presses with the standard hardware keyboard layout of
   the phone's language (U.S., British, German, French, Spanish or Italian;
   U.S. for other languages), chosen by cmux: letters, digits, ASCII
   punctuation, curly quotes, dashes, an ellipsis and accented Latin letters
   (é, ñ, ü) all type. Emoji, other scripts and the few signs that layout
   has no safe key for are refused by name, with the layout cmux assumed:
   resend the text without them. If the typed characters still come out
   wrong (z and y swapped, symbols moved), the person set a different
   hardware layout: ask them to pick the standard one for their language in
   Settings > General > Keyboard > Hardware Keyboard.
   Over Cable, long text or text no key types is pasted instead: cmux puts it
   on the phone's clipboard and presses Command-V. iOS may then ask "<App>
   would like to paste from dtpasteboardd" (Allow Paste, Don't Allow Paste):
   look at the screen after a paste and tap Allow Paste; the text is still on
   the clipboard then, so Allow pastes it. The phone's clipboard keeps the
   pasted text afterwards (cmux does not put the old clipboard back), so tell
   the person if what was on it mattered. The person can stop the question
   for that app in Settings > Apps > <App> > Paste from Other Apps > Allow.
5. Check the screen. Called directly, an acting call returns a screenshot
   taken a moment after it (`observe: false` skips it). `ip_wait` waits up
   to 10 s.

No iPhone connected: the call is refused with `ip.no_iphone`. Ask the person
to connect and unlock their iPhone; do not switch to a simulator unless they
ask for one. A simulator's id or name passed as `phone` is refused with
`ip.simulator`.

cmux picks the connection; leave `driver` out. When `ip_status` shows the
Bluetooth driver not ready, it names the one step left (plug in and tap
Trust, allow cmux to use Bluetooth, pair, Developer Mode). AssistiveTouch is
not checked: on Bluetooth, if taps do nothing while typing works, ask the
person to turn on Settings > Accessibility > Touch > AssistiveTouch. On
Cable, `connection.step` names the Cable step left instead.
Tell the person that step; they see the same step in Settings > iPhone Use.
The phone steps are theirs.

## Scripting it in one call

```js
const phone = (await ip.list_phones({})).devices[0].id;
await ip.launch_app({phone, bundle_id: "com.apple.mobilenotes"});
await ip.wait({phone, ms: 800});
return await ip.screenshot({phone});
// next call, with points read from that screenshot:
// await ip.tap({phone, x: 215, y: 300});
// await ip.type_text({phone, text: "Hello"});
// return await ip.screenshot({phone});
```

- In a script an acting call skips its screenshot unless you pass
  `observe: true`.
- On a phone that lists `ui`, `get_ui_tree` returns the tree as JSON and
  `ip.find(tree, {role, label, value})` finds an element (a RegExp matches;
  `ip.findAll` lists, `ip.elements(tree)` flattens, `ip.center(el)` is its
  middle point).
- Only the screenshots your script returns reach you as images.
- A refused call throws; its error has the code (below).

When the steps are fixed, `ip_batch` runs up to 50 of them on one iPhone
(`{"action": "tap", "x": 215, "y": 300}`, `{"action": "wait", "ms": 300}`, ...)
and returns one screenshot at the end. The first failing step stops it; later
steps are `not_run`.

## Permission

The person's setting Settings > iPhone Use (`iphoneUse.mode`)
decides:

- **Approved phones** (default): an iPhone asks the person the first time,
  and they can remember the answer.
- **Ask every time**: every phone asks once per agent session.
- **Full access**: no questions. **Off**: no phone at all.

Listing phones and reading their status always works. A call waiting for the
person's answer can take minutes; do not retry it. `iphone_use_off`,
`phone_never_allowed` and `approval_denied` are final: tell the person what
was refused and which setting would allow it. Never change the setting
yourself.

## Rules

- Never type a password, a passcode or a one-time code.
- Stop before sending a message, calling, paying, buying, deleting data, or
  changing an account, a security or privacy setting, unless the person asked
  for exactly that step. Say what is left for them.
- Errors come as a short reason and the next step (`ip.unknown_phone`: use an
  id from `ip_list_phones`; `ip.unsupported`: `ip_status` says why;
  `ip.app_too_old`: cmux needs an update). Follow the next step instead of
  retrying the same call.
