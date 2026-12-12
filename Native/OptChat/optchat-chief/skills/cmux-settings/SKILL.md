---
name: cmux-settings
description: Change cmux settings and keyboard shortcuts for the person, directly and live, with the cmux CLI (theme, dark or light mode, fonts, sidebar, terminal, browser, notifications, key bindings), and answer "what are the shortcuts". Use when the person asks to change how cmux looks or behaves, to rebind a key, or which keys to use.
cmux-managed: true
---

# cmux settings and shortcuts

Change the setting yourself, in this turn: never a subagent, never a
question about which value they meant when a sensible one exists. Settings
apply live, with no restart.

## 1. Find the key

```sh
cmux settings list --keys | grep -i WORD      # every key; no app needed
cmux settings explain KEY                     # title, kind, choices or range, value, default
```

Common keys:

| The person says | Key | Values |
| --- | --- | --- |
| dark mode, light mode | `appearance.mode` | `dark`, `light`, `system` |
| theme, colors | `appearance.theme` | `light:<theme>,dark:<theme>`; one theme name goes into its own light or dark slot (`cmux settings explain appearance.theme`) |
| terminal font size | `terminal.fontSize` | points, 4-96 |
| terminal font | `terminal.fontFamily` | a font name |
| app or chat font | `appearance.appFont`, `agentPane.display.font.size` | see explain |
| sidebar width | `appearance.metrics.sidebarWidth` | points |
| editor font size | `editor.fontSize` | points |

`explain` names the current value; with none set it names the default (a
terminal font size with no value comes from the Ghostty config: start from
13 points).

## 2. Set it and read it back

```sh
cmux settings set KEY VALUE        # VALUE is JSON when it parses, else a string
cmux settings get KEY              # the `value` line is what applies now
```

"Bigger" or "wider" is a visible step from the current value: +2 points for
a font, +60 points for the sidebar. Never edit the Ghostty config or
`cmux-next.json` by hand for a key `settings set` takes. A key refused with
`setting_user_only` is the person's to change: run it again with `--yes`
only when they asked for that exact change (the app shows them a
confirmation sheet).

## 3. Keyboard shortcuts

```sh
cmux keybinding list --query "palette"          # each action's id, key and title
cmux settings set shortcuts.bindings.<actionId> cmd+k
cmux keybinding list --query "palette"          # read the new key back
```

Chords are `cmd+shift+p`, `ctrl+opt+x`; a two-step chord is a JSON list,
`'["ctrl+b","c"]'`; `null` unbinds. When the new key is taken, `keybinding
list` shows the conflict: say which action had it.

"What are the shortcuts?": read `cmux keybinding list` and give about
eight that matter most with what each does, taking each key from that list
(the person may have changed them): ⌘I (show or hide Chief), ⇧⌘P (command
palette), ⌘J then ⇧/ (search every shortcut), new agent chat, split right,
browser split, toggle sidebar, new workspace. Then: Settings > Keyboard
Shortcuts changes any of them, or ask you.

## 4. Say it

One line: what changed, from what to what, and that `cmux settings reset
KEY` undoes it. For example: "Terminal font is 15 pt now (was 13). `cmux
settings reset terminal.fontSize` undoes it."
