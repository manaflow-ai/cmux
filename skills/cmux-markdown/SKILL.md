---
name: cmux-markdown
description: Open markdown files in cmux's rendered Markdown page. Use when you need to display plans, documentation, or notes alongside the terminal with rich rendering (headings, code blocks, tables, lists).
---

# Markdown Viewer with cmux

Open the file with `cmux open`. The app shows a Markdown file in its Markdown
page, in a tab in the caller's pane:

```bash
cmux open plan.md
```

A relative path resolves against the CLI's working directory. Several paths
open in order. `cmux open` sends the app's `file.open` action, the same path the
palette and the File menu take.

For source editing instead of rich Markdown, use `cmux open --as-text plan.md`
(`--source` is an alias). To show a document without taking the person's focus,
use `cmux open --no-focus plan.md`. To place it in a named workspace, use
`cmux open --workspace WS_ID --no-focus plan.md`.

## Live file changes in NEXT

Keep the existing Markdown tab open while editing the file. The page watches
its file and reloads changed text when there are no unsaved editor changes.
If an external edit conflicts with unsaved text, it shows a conflict banner
and stops autosaving until the person chooses what to keep. Reload discards
the local edits in favor of the disk version; Keep Mine writes the editor's
version back. Do not choose either conflict action on the person's behalf
without their instruction. Cmd-R re-reads the file in place after saving
pending edits, and can refuse when there is a conflict or a save/read failure.

See [live reload behavior](references/live-reload.md) for the NEXT and Classic
contracts and how to interpret a deleted or unavailable file.

## Removed

- `cmux markdown open <path>` and its `--workspace`, `--surface`, `--window` flags. Do not run `cmux markdown`.
- The Classic Markdown panel is a different implementation; use the NEXT behavior above in NEXT.
