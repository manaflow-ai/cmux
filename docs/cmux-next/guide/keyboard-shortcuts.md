# Keyboard shortcuts

Default keyboard shortcuts in cmux-next.

These are the default shortcuts. The list is generated from the action catalog, so it matches the app. Your own bindings are in Settings > Keyboard Shortcuts.

For a file edit, use keybindings.json beside the target build's settings file: ~/.config/cmux-next/keybindings.json on macOS and ~/.config/cmux/keybindings.json on Linux by default. CMUX_NEXT_CONFIG_FILE also changes this directory.

Add an entry to the existing JSONC array, preserving unrelated entries. This example adds a chord for Focus Pane Left:

```json
[
  {
    "key": "ctrl+k h",
    "command": "focusLeft"
  }
]
```

Before assigning a key, run cmux keybinding resolve "ctrl+k h" to check its current use. After saving, run cmux keybinding list --command focusLeft and resolve the keys again. Use --window ID with resolve to inspect another window.

The full table is generated from the app's own catalog. In a cmux terminal, `cmux keybinding list` print it.

- [Command palette](command-palette.md)
