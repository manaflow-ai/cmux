# Prompt: a Figma-style file browser pane

A pane that feels like a design-file browser: recent files, a selected file, and a back action.
Surface: `pane` (`cmux customize docs pane`).

<!-- prompt-check: shows "Marketing landing page" -->

```text
Make a cmux pane called "Design files" with the simple, spacious shape of Figma's file browser.
Use three made-up files, including "Marketing landing page". Show each file's name, owner and last
edited time in a list. Clicking a file opens a detail view with its name, owner, last edited time,
and a short description, plus a "Back to files" button. Keep the selected file in a signal and use
only the pane kit's VStack, Panel, Row, Text and Button primitives. Do not load network content or
copy Figma branding or assets.

Do it as a cmux extension in this folder:
1. Run `cmux customize docs pane` and read it whole. Start from its manifest and example.
2. Run `cmux ext dev --once --json` after each edit. If it exits 3, use
   `cmux ext dev --once --headless --json` instead. Fix every error until it exits 0 and its
   `scene` contains "Marketing landing page".
3. Run `cmux ext shot --record --json` once the scene is correct. Keep the recorded scene in
   `preview/scenes.json` so a cmux reviewer can inspect the pane without your window.
Then tell me the Command Palette title that opens it and the proof command's result.
```
