# Prompt: a Linear-style issue pane

A pane that feels like an issue tracker: a compact list, a selected issue, and a back action.
Surface: `pane` (`cmux customize docs pane`).

<!-- prompt-check: shows "CMUX-42" -->

```text
Make a cmux pane called "Issues" with the calm, compact shape of Linear's issue list. Use three
made-up issues, including "CMUX-42" titled "Make panes easy to customize". Show each issue's key,
title, status and assignee in a list. Clicking an issue opens its detail (key, title, description,
status, assignee) with a "Back to issues" button. Keep selection in a signal and use only the pane
kit's VStack, Panel, Row, Text and Button primitives.

Do it as a cmux extension in this folder:
1. Run `cmux customize docs pane` and read it whole. Start from its manifest and example.
2. Run `cmux ext dev --once --json` after each edit. If it exits 3, use
   `cmux ext dev --once --headless --json` instead. Fix every error until it exits 0 and its
   `scene` contains "CMUX-42".
3. Run `cmux ext shot --record --json` once the scene is correct. Keep the recorded scene in
   `preview/scenes.json` so a cmux reviewer can inspect the pane without your window.
Then tell me the Command Palette title that opens it and the proof command's result.
```
