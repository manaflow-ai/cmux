---
name: cmux-settings
description: "View and edit cmux NEXT settings (cmux-next.json), including appearance, terminal, browser, diff, files, sidebar, notifications and Computer Use behavior. Use when the user wants to change cmux preferences, set a value by JSON path, open the settings file in an editor, or look up which keys cmux recognizes. Triggers on '/cmux-settings', 'change cmux setting', 'customize viewer', 'set <something> in cmux', 'cmux config', 'cmux.json', or 'rebind a cmux shortcut'."
---

# cmux-settings

cmux-next reads user settings from its own JSONC file:

- macOS: `~/.config/cmux-next/cmux-next.json`.
- Linux and other platforms: `~/.config/cmux/cmux-next.json`.
- `CMUX_NEXT_CONFIG_FILE` overrides the path, including for tagged builds.

On macOS, an existing NEXT file at the old path moves to the new directory
when the default path is first resolved, without overwriting an existing new
file. Importing Classic's `~/.config/cmux/cmux.json` is a separate, consent-based
app operation. Classic settings are never a fallback for NEXT. Prefer the
running build's settings commands over guessing the path. Changes apply on save,
with no restart.

The schema is `schemas/settings/settings-schema.json`: its `rows` list every
path, kind, accepted values, default and whether an agent may set it
(`agent_settable`). Classic keys such as `app.appearance`, `sidebarAppearance.*`,
`markdown.*`, `fileEditor.*` and `diffViewer.*` are not cmux-next keys; several
were renamed (`diffViewer.defaultLayout` is `diff.layout`). `settings set`
validates values for schema keys and refuses retired keys with `removed`. It
writes any other path without schema validation. Custom actions use this raw
path; a successful unknown-key write does not establish that the app uses it.
For shortcut edits, use the dedicated binding workflow below. Every write
prints the `file` it wrote.

## Read and change a setting

With the app running, use its settings verbs. They read and write the file the
app uses:

```bash
cmux settings get diff.layout
cmux settings set diff.layout split          # VALUE is parsed as JSON, else stored as a string
cmux settings reset diff.layout              # remove the key, so the default applies (unset is the same)
cmux settings reload-configuration
```

A key with `agent_settable: false` (privacy- or security-sensitive, such as
`browser.hostsToOpenInEmbeddedBrowser`) is refused with `setting_user_only`.
Add `--confirm` only when the user asked for the change: the app then shows the
person a confirmation sheet and the CLI waits for their answer. A declined sheet
also returns `setting_user_only`.

## Workflow

1. Look up the key when the user named a setting in plain English. Search the
   schema's row keys, titles and keywords:
   ```bash
   jq -r '.rows[] | [.key, .title.text, (.keywords | join(","))] | @tsv' \
     schemas/settings/settings-schema.json | rg -i 'dock|badge'
   ```
   Outside a checkout, `cmux settings get` with no path prints the current
   values; `cmux settings list [--section S]` lists every key with its value,
   and `cmux settings list --keys` needs no app.
2. Set it with `cmux settings set <key> <value>`. JSON literals must be valid
   JSON (`true`, `16`, `'"split"'`, `'["localhost"]'`).
3. Read it back with `cmux settings get <key>`, then run `cmux settings validate`:
   it checks the file's schema values (and whether the file parses) without
   the app, and exits non-zero with one line per refused value
   (`<message>; expected <accepted>`). It does not check what only the app
   reads: unknown action ids, unsupported chords and removed keys. Those show
   in the app's toast and on the key's Settings row.
4. Tell the user it applied live, and that `cmux settings reset <key>` reverts it.

## When the app ignores a value

A value the running build refuses (a wrong type, a choice it does not know, a
form a newer build added, such as an `appearance.background` it cannot read)
is never applied: the key keeps its default. The app says so instead of
dropping it silently: a toast on the active window names the key, the value
and why (`cmux-next.json: appearance.background = "folder:~/Pictures" was
ignored: expected ...`), with Show in Settings, where the key's row carries the
same warning. A file that does not parse names the parse error, offers Open
File, and the last settings that loaded stay in effect. The toast comes once
per bad value; fixing the value closes it. If you see one after your change,
your value was refused: run `cmux settings validate` for a schema value (an
action id, a chord or a removed key appears only in the toast and in
Settings), then set an accepted value with `cmux settings set` or
`cmux settings reset <key>`. Values a managed profile (MDM, team policy) sets
are not announced; Settings shows them at their rows.

For a viewer-specific question, read [the viewer matrix](../cmux-customization/references/viewer-types.md)
first; do not invent keys the schema does not list.

## Quick reference

- Appearance: `appearance.theme`, `appearance.appTheme`, `appearance.accent`, `appearance.backgroundOpacity`, `appearance.backgroundBlur`.
- Terminal: `terminal.fontFamily`, `terminal.fontSize` (default from Ghostty config).
- Sidebar: `sidebar.density`, `sidebar.groupBy`, `sidebar.minimalMode` (`off | bottom | top | both`).
- Notifications: `notifications.dockBadge`, `notifications.desktop`, `notifications.attention.*`.
- Browser: `browser.defaultEngine`, `browser.hostsToOpenInEmbeddedBrowser` (user-only), `browser.links.*`, `browser.hibernation`.
- Diff and files: `diff.layout` (`split | unified`), `diff.wordWrap`, `files.textEditor` (user-only).
- Computer Use: `computerUse.mode` (`fullAccess` by default; `off`, `lookOnly`, `askEveryTime`, `approvedApps`), `computerUse.deniedApps`, `computerUse.allowOwnMachines`, `computerUse.pauseOnTakeover`, `computerUse.showCursor`, `computerUse.allowForeground`, `computerUse.livePreview`, `computerUse.menus` (`open` by default; `refuse`); all user-only. `computerUse.enabled` and `computerUse.driver` are retired.
- Shortcuts: prefer Settings > Keyboard Shortcuts or `keybindings.json` beside the settings file. Use [cmux-keyboard-shortcuts](../cmux-keyboard-shortcuts/SKILL.md) for NEXT binding syntax, live resolution and reverts. The Classic action-id reference is for Classic.

## The bundled helper is classic-only

`skills/cmux-settings/scripts/cmux-settings` and
[references/all-keys.md](references/all-keys.md) target classic cmux: the helper
defaults to `~/.config/cmux/cmux.json`, its key list comes from
`web/data/cmux.schema.json`, and its `set`, `unset`, `undo`, `--preview` and
`validate` need a CLI whose `config validate` checks classic `cmux.json`, named
by `CMUX_CLI_BIN`; the Rust `cmux config validate` checks `cmux-next.json`
against the cmux-next schema instead. Use it only for classic cmux, and pass
`--file` with the actual NEXT path above if you read the cmux-next file with it.

## Rules

- Change settings with `cmux settings set` (it validates the value for the running build) and check with `cmux settings validate` (schema values only). Never write a schema key into cmux-next.json by hand: the app ignores a value it refuses. Hand-edit only what `settings set` cannot (custom `actions`), copy the file to a timestamped `.bak` first, run `cmux settings validate` after, and check that the app shows no "was ignored" toast: `validate` does not check action ids, chords or removed keys.
- Never tell the user to restart cmux. The app reloads on save.
- Never pass `--confirm` on your own initiative; it asks the person to approve a user-only change.
- Look up NEXT shortcut action IDs in the running app's binding table or NEXT action catalog before binding.
- Colors are `#RRGGBB`; opacities are `0..1`.
