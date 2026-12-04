title: Extensions can follow a terminal's screen and cursor
category: new
docs: https://github.com/manaflow-ai/cmux/blob/feat-cmux-next/cmux-tui/crates/cmux-extension-sdk/README.md
clip: https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/whats-new/2026-12-03-extensions-follow-a-terminal-screen/b9face7245a2.webp | b9face7245a2ae27a2d7a1a1c01d9d03d819b6065cc4c1fe1b05159d4cc2746e

An extension can watch a terminal as it changes: it gets the screen first, then each change with the exact cursor position. It only reads, never resizes the terminal, and needs the terminal permission.
