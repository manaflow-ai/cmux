---
name: cmux-iphone-use
description: "cmux iPhone Use, built into cmux. Read this skill before the first step of any request, in a cmux chat or a Claude Code or Codex started in a cmux terminal, to look at or do something on an iPhone or an iOS simulator that this Mac sees: open an app, tap through a flow, type into a field, read the screen, test an iOS build. These are the ip_* tools of the `cmux` MCP server, scripted inside cmux_exec as `ip.tap({...})` (or listed directly as ip_* when cmux lists every tool). There is nothing to install. Prefer it over xcrun simctl io, idb, Appium or any other phone driver for seeing and touching the screen."
---

# cmux iPhone Use

cmux iPhone Use is part of cmux. Every agent session cmux starts, and every
Claude Code or Codex typed into a cmux terminal, gets it inside the one `cmux`
MCP server it already has: its tools are `ip_*`. In code mode (the default)
you script them in `cmux_exec` as `await ip.tap({...})` (the same as
`cmux.ip_tap({...})`); `cmux.docs("ip")` lists them with their rules and
example scripts. When cmux lists every tool, call `ip_*` directly.

It drives iOS simulators on this Mac and real iPhones connected to it. Nothing
it does takes the person's focus: no window comes forward, no keystroke goes
through the Mac's keyboard.

## How to work

1. `ip_list_phones`: each phone's `id` (`sim:<udid>` for a simulator,
   `dev:<udid>` for a real phone), name, whether it is ready, and what it can
   do. `ip_status` says the same for one phone, with why a capability is
   missing. Pass the id as `phone` to every other call; without it cmux uses
   the phone this workspace shows, else the booted one. `ip_boot` starts a
   simulator.
2. `ip_get_ui_tree` (elements with ids, roles, labels, values and frames) or
   `ip_screenshot` (an image one pixel per point; `full: true` for every
   pixel).
3. Act on an element id from the tree (`element`), or on points from your
   latest screenshot (`x`, `y`, from the top-left): `ip_tap`,
   `ip_double_tap`, `ip_long_press`, `ip_swipe`, `ip_drag`, `ip_type_text`
   (into the focused field), `ip_press_key` (`return`, `delete`, arrows, with
   `modifiers`), `ip_press_button` (`home`, `lock`, volume, `siri`),
   `ip_open_url`, `ip_launch_app` (`bundle_id`).
4. Check the screen. Called directly, an acting call returns a screenshot
   taken a moment after it (`observe: false` skips it). `ip_wait` waits up
   to 10 s.

A real phone is driven over Bluetooth: the Mac is its keyboard and
pointer. Leave `driver` out; cmux uses the setting `iphoneUse.driver`
(`bluetooth` by default; `xctest` and `mirroring` are for development
only). When `ip_status` shows no driver ready, ask the person to open
**Set Up iPhone** (the phone tab's link, Settings > Computer Use >
iPhone Use, or `cmux phone setup`); the phone steps are theirs.

## Scripting it in one call

```js
const phone = (await ip.list_phones({})).devices[0].id;
await ip.launch_app({phone, bundle_id: "com.apple.Preferences"});
const tree = await ip.get_ui_tree({phone});
await ip.tap({phone, element: ip.find(tree, {role: "Button", label: /wi-fi/i}).id});
return await ip.screenshot({phone});
```

- In a script an acting call skips its screenshot unless you pass
  `observe: true`, and `get_ui_tree` returns the tree as JSON.
- `ip.find(tree, {role, label, value})` finds an element (a RegExp
  matches; `ip.findAll` lists, `ip.elements(tree)` flattens, `ip.center(el)`
  is its middle point).
- Only the screenshots your script returns reach you as images.
- A refused call throws; its error has the code (below).

When the steps are fixed, `ip_batch` runs up to 50 of them on one phone
(`{"action": "tap", "element": "e1"}`, `{"action": "wait", "ms": 300}`, ...)
and returns one screenshot at the end. The first failing step stops it; later
steps are `not_run`.

## Permission

The person's setting Settings > Computer Use > iPhone Use
(`iphoneUse.mode`) decides:

- **Approved phones** (default): simulators freely; a real phone asks the
  person the first time, and they can remember the answer.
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
