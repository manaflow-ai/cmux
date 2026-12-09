---
name: cmux-ui-preview
description: "Use before your first edit to any UI (webviews, Settings, chat pane, a site, Swift views): live mode plus a preview tab, which cmux pictures before and after each turn."
---

# Live UI preview in the chat

When you change UI, the person sees it in the chat without asking: the page you preview, live,
and a before and after picture of it on each turn's edited-files card. You do not need permission
to do any of this; it is the default for UI work. You only do these four things.

## 1. Before your first UI edit: start live mode and open the preview

Start the live mode for the surface (details in the `cmux-live` skill):

| Surface | Start |
|---|---|
| Web (`webviews/`, any Vite or React app) | `cmux live start --worktree <checkout>` (saved edits show at once) |
| Rust (cmux-tui, acpmux) | `cmux live start --rust --build-host HOST`; a merged commit: `scripts/cmux-next/hot-apply.py apply SHA` |
| Swift edits inside function bodies | nothing: a tagged DEV build (`reload.sh --tag T --launch`) is live from launch, every save shows in seconds with state kept; `cmux live start --swift` for an app built otherwise (live code) |
| A copy of the person's NIGHTLY with your web or daemon change | `cmux app try .` |
| Swift view changes no hot-swap takes (new views, layout, a new type) | the tiny shell build below, not the app build |

Prefer, in order: hot-swap (`cmux live start --swift`, web hot reload) > a tiny UI shell build > a full app
build. The tiny build compiles one host of `Prototypes/UiLayerHost` (never the app) and shoots its scene in
light and dark on a fleet Mac:

```bash
cmux-ci run --class light --display --script scripts/ci/ui-shell-shoot.sh --ref SHA \
  --arg=--scene --arg=tabs --arg=--appearance --arg=light,dark \
  --artifact Prototypes/UiLayerHost/.build/ui-shell-shoot.tar
```

It writes `SCENE[-VARIANT]-light.png`, `-dark.png` and `receipt.json` (`build_s`, `shoot_s`). Scenes and their
variants: `python3 scripts/cmux-next/check-ui-shell-scenes.py --json` here, or `--list` to the script. A
scene a change needs that no host draws: add a `UiShellScene` in that host and to the tables in
`scripts/cmux-next/ui-preview-worker.py` (`check-ui-shell-scenes.py` fails a mismatch).

Then open the page in a cmux browser tab from your chat (the `cmux-browser` skill):

```bash
cmux --json tab create browser --url http://127.0.0.1:<port>/<path>
```

A tab you open or drive this way is agent-driven. Only agent-driven tabs are ever captured; a
tab only the person used is never touched.

## 2. Just work

Edit, save, build as usual; the live mode swaps each save into the open page. When a turn starts,
acpmux captures the selected agent-driven http(s) tab of the chat's workspace, and when the turn
settles it captures that tab again (turn shots, `cmux-tui/crates/acpmux/src/hub/turn_shots.rs`).
If the two differ, the pair shows on the turn's edited-files card. Keep the preview tab selected in
the chat's workspace so the pair is of the page you changed. Do not paste screenshots into your
replies to show progress; the card already shows it.

## 3. Look or drive only when you need to

- Start with the `look` MCP tool when you only need a cheap check of the latest frame. It returns
  one JPEG (at most 512 px on its long edge) from the selected agent-driven tab when one is showing,
  plus one line naming the tab, its URL when available, its dimensions and dHash movement. If no page
  is showing, the safe fallback is a whole-window frame labelled `window`; open an agent-driven page
  before using browser selectors or interaction. It does not click or type.
- Use `cmux browser "$TAB" screenshot --out shot.png` (`--selector "#el"`, `--full-page`) when you
  need to judge layout or a regression in detail. Read the file to see it.
- Use `cmux browser "$TAB" snapshot --interactive`, then `click`, `fill` and the rest on the same
  tab, or cmux Computer Use (`cu_*`), when the flow needs interaction. For an agent-driven page, the
  `look` result and these tools use the same tab; a `window` result has no page to drive, so open one
  first (the `cmux-browser` and `cmux-computer-use` skills).

## 4. At turn end: say how to try it

End your answer with the exact command to try it (the chat does not draw a wrap-up's recap):
`cmux app try <PR>` (a copy of the person's NIGHTLY with the change swapped in) or, for a web-only
change, `cmux customize use pr:N` (undo: `cmux customize library off pr-N`; the `cmux-hot-loop`
skill lists the branch, commit and working-copy forms). When you want their answer, ask with
`wrap_up` (its actions are plain strings):

```json
{
  "recap": "Sidebar rows 4 px tighter.",
  "ask": "Keep the tighter sidebar?",
  "actions": ["Keep it", "Not now"]
}
```

When you are done previewing, `cmux live stop` (`--rust`, `--swift` for those), unless the person
wants to keep looking.
