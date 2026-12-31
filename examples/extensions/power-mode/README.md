# Power mode

Sparks fly from the cursor while you type in a terminal, the streak's count (`x42`) rides beside
the cursor once it passes 10 keys, and every 50 keys of an unbroken streak nudge the window.

- It listens to `terminal.input` (`onTerminalInput`): a terminal id and a key count at most 20
  times a second, never the keys.
- cmux plays the effects (`cmux.effect.sparks`, its `text` for the count, `cmux.effect.shake`) on
  its own render path: the extension draws nothing. cmux rate-limits them, and plays none with Reduce Motion on.
- Scopes: `terminal_typing:read`, `effect:write`.

Try it: `cmux ext dev examples/extensions/power-mode`, click Install on the card (it lists both
scopes, and Install grants them), then type in a terminal. Without a checkout:
`cmux ext add https://github.com/manaflow-ai/cmux/tree/extension-examples/examples/extensions/power-mode`.
