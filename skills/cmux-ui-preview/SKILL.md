---
name: cmux-ui-preview
description: "Use before your first edit to any UI (webviews, Settings, chat pane, a site, Swift views): render 1:1 interactive cards (single or paired) or before/after screenshots and videos straight in chat, plus live mode and a preview tab."
---

# Live UI preview in the chat

When you change UI, show it in the chat in a snap—either as a **1:1 live interactive card** (single
or side-by-side paired), or as **before/after screenshots or videos**, plus a live preview tab
cmux pictures before and after each turn. You do not need permission; it is the default for UI work.

## 0. Snap a 1:1 interactive preview, screenshot, or video straight into chat

For any webview surface that has a `*.gallery.ts(x)` entry, you can discover, bundle, pair, or
capture it in one command and render it directly in chat:

1. **Find the gallery entry for files you edited:**
   ```bash
   cd webviews && bun run gallery:card --for webviews/src/path/to/Component.tsx
   ```
   (`--list` lists every web gallery entry.)
2. **Show a 1:1 interactive card in chat** (zero HTML tokens in model context via `render({ path })`):
   ```bash
   cd webviews && bun run gallery:card <entry>[/<variant>] --out /tmp/preview.html
   # Side-by-side variants or Dark | Light: each side is built as its own independent card
   # (/tmp/pair.left.html and /tmp/pair.right.html), exactly what a single build of it makes:
   bun run gallery:card <entry> --pair-variants before-var,after-var --labels "Before,After" --out /tmp/pair.html
   bun run gallery:card <entry>[/<variant>] --pair-schemes --out /tmp/schemes.html
   ```
   Then render it right above your answer via `cmux_exec`:
   ```js
   // Single card:
   await cmux.render({ path: "/tmp/preview.html", title: "Component — 1:1 Interactive Preview" });
   // A --pair-* build's two sides (/tmp/pair.left.html, /tmp/pair.right.html), or two separate
   // built cards (for example Before from base commit vs After from your branch):
   await cmux.render({
     pair: [
       { path: "/tmp/before.html", label: "Before" },
       { path: "/tmp/after.html", label: "After" },
     ],
     title: "Component — Before vs After",
   });
   ```
3. **Or snap a PNG screenshot / H.264 MP4 video** (runs in a background tab via `cmux-browser-host`,
   zero focus stolen, no Playwright install needed):
   ```bash
   cd webviews && bun run gallery:card <entry>[/<variant>] --screenshot /tmp/after.png --video /tmp/after.mp4
   ```
   Attach single or paired media directly in your reply:
   - Side-by-side screenshots: `Before: ![Before](/tmp/before.png) After: ![After](/tmp/after.png)`
   - Side-by-side videos (with cmux's built-in synchronized **Compare** player):
     `Before: [Before](/tmp/before.mp4) After: [After](/tmp/after.mp4)`

## 1. Before your first UI edit: start an isolated copy and open the preview

Start live mode in an isolated copy of the person's app so their own running cmux and open chats
are never reloaded (details in the `cmux-live` and `cmux-hot-loop` skills):

| Surface | Start |
|---|---|
| cmux's own UI (`webviews/` and daemon Rust) | `cmux app try .` (default: runs an isolated copy of NIGHTLY beside the person's app with live web reload; target any extra `cmux live` commands at the copy's socket via `cmux --app-socket SOCKET ...`) |
| Rust daemon (`cmux-tui`, `acpmux`) | `cmux app try .` (or `cmux --app-socket SOCKET live start --rust --build-host HOST` on the copy); a merged commit: `scripts/cmux-next/hot-apply.py apply SHA` |
| Standalone web app (any Vite/React site) | Start the app's dev server and open it in a cmux browser tab below |
| Swift edits inside function bodies | nothing: a tagged DEV build (`reload.sh --tag T --launch`) is live from launch, every save shows in seconds with state kept; for another copy, `cmux --app-socket SOCKET live start --swift` (live code) |
| Swift view changes no hot-swap takes (new views, layout, a new type) | the tiny shell build below, not the app build |

Prefer, in order: isolated hot-swap (`cmux app try .`, tagged DEV build / `--app-socket SOCKET live start --swift`) > a tiny UI shell build > a full app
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

## 3. Look, screenshot, or drive a live tab

- **Quick visual check:** call `cmux.acpmux_look({})` inside `cmux_exec` (not `look`). It returns
  one JPEG (at most 512 px on its long edge) of this chat's agent-driven preview page, plus its
  URL, dimensions, and movement. It does not click or type.
- **Full-resolution guarded screenshot or walkthrough of a live tab:** use `cmux.browser_repl_eval`
  (never `cmux browser "$TAB" screenshot`, which is person-only and refuses agents with
  `"Only a person in cmux can run this action"`):
  - `screenshot(await tabs.get(tabId))` (omit `path` so the browser host writes to its allowed temp
    folder and returns `[Image WxH png: /abs/path.png]`)
  - `previewProof(port, { path: "/" })` (loads in a background tab, returns PNG path + console/page errors)
  - `verifyFlow(url, steps)` (clicks/types through steps and attaches per-step JPEGs as a walkthrough)
- **Drive interaction:** `cmux.browser_repl_eval` (`page.locator`, `click`, `fill`, `snapshot`),
  `cmux browser "$TAB" snapshot --interactive` / `click` / `fill` / `eval`, or cmux Computer Use
  (`cu_*` for desktop apps). See the `cmux-browser` and `cmux-computer-use` skills.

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

When you are done previewing, stop the isolated copy with `cmux app try . --stop` (and, if you
started extra live watchers on its socket, `cmux --app-socket SOCKET live stop` with `--rust` or
`--swift`), unless the person wants to keep looking.
