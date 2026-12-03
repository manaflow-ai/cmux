# Power mode

Sparks fly from the cursor while you type in a terminal, and every 50 keys of an unbroken streak
nudge the window.

- It listens to `terminal.input` (`onTerminalInput`): a terminal id and a key count at most 20
  times a second, never the keys.
- cmux plays the effects (`cmux.effect.sparks`, `cmux.effect.shake`) on its own render path: the
  extension draws nothing. cmux rate-limits them, and plays none with Reduce Motion on.
- Scopes: `terminal_typing:read`, `effect:write`.

Try it: `cmux ext dev examples/extensions/power-mode`. A folder you load this way starts with its
read scopes only, so it hears your typing but cannot play effects yet: open Power mode in the App
Store and turn on `effect:write`. Then type in a terminal.
