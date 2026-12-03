#!/usr/bin/env python3
"""Output like a streaming Claude Code TUI, for bench_tui_service.py S4: an ink-style status region (spinner, token
count, prompt box, mode line) redrawn in a synchronized update at argv[1] frames a second (default 20), with one
streamed line committed above it every fourth frame. Runs until killed."""
import random, sys, time
fps = float(sys.argv[1]) if len(sys.argv) > 1 else 20
words = "the daemon reads each record and the mux parses every frame then wakes its readers".split()
spin = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"
region = 0
i = 0
out = sys.stdout
while True:
    i += 1
    buf = ["\x1b[?2026h"]
    if region:
        buf.append(f"\x1b[{region}A\r\x1b[J")
    if i % 4 == 0:
        buf.append("\x1b[38;5;250m" + " ".join(random.choice(words) for _ in range(14)) + "\x1b[0m\r\n")
    lines = [f"\x1b[38;5;174m{spin[i % 10]}\x1b[0m Thinking… \x1b[2m({i // 20}s · ↓ {i * 7} tokens · esc to interrupt)\x1b[0m",
             "", "\x1b[2m╭" + "─" * 100 + "╮\x1b[0m", "\x1b[2m│\x1b[0m > " + " " * 96 + "\x1b[2m│\x1b[0m",
             "\x1b[2m╰" + "─" * 100 + "╯\x1b[0m", "  \x1b[2m⏵⏵ accept edits on (shift+tab to cycle)\x1b[0m"]
    buf.append("\r\n".join(lines))
    region = len(lines) - 1
    buf.append("\x1b[?2026l")
    out.write("".join(buf)); out.flush()
    time.sleep(1 / fps)
