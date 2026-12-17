# SPDX-License-Identifier: MIT
"""Seeded visual targets for an owned desktop fixture, with machine-readable hit receipts.

Run on a disposable test desktop:
    python3 fixtures/visual_targets.py --seed 17 --state /tmp/cu-targets.json

The canvas uses half-open rectangles in canvas-local points. The state records
the canvas's global origin, extent, layout generation, target bounds, and every
left-button release (including misses). Resizing regenerates the seeded layout;
moving the window updates the origin without changing its layout generation.
No Computer Use server, model or native input injection is needed to test the
layout and hit oracle.
"""

from __future__ import annotations

import argparse
import json
import random
from pathlib import Path


def layout(seed: int, width: int, height: int) -> dict[str, tuple[int, int, int, int]]:
    """Twelve disjoint targets, with randomized positions, sizes and identifiers."""
    if width < 320 or height < 240:
        raise ValueError("visual target canvas must be at least 320x240")
    rng = random.Random(seed)
    ids = [f"T{i:02d}" for i in range(1, 13)]
    rng.shuffle(ids)
    sizes = [12, 20, 32, 48] * 3
    rng.shuffle(sizes)
    out = {}
    for i, (name, size) in enumerate(zip(ids, sizes)):
        col, row = i % 4, i // 4
        left, right = col * width // 4, (col + 1) * width // 4
        top, bottom = row * height // 3, (row + 1) * height // 3
        x = rng.randint(left + 8, right - size - 8)
        y = rng.randint(top + 22, bottom - size - 8)
        out[name] = (x, y, size, size)
    return out


def hit(targets: dict[str, tuple[int, int, int, int]], x: float, y: float) -> str | None:
    for name, (left, top, width, height) in targets.items():
        if left <= x < left + width and top <= y < top + height:
            return name
    return None


def receipt(targets, generation: int, x: float, y: float) -> dict:
    return {"generation": generation, "x": x, "y": y, "target": hit(targets, x, y)}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seed", type=int, required=True)
    parser.add_argument("--state", type=Path, required=True)
    parser.add_argument("--geometry", default="480x360+40+40")
    args = parser.parse_args(argv)

    # Keep the oracle importable on machines without Tk or a display.
    import tkinter as tk

    root = tk.Tk(className="CuEvalVisualTargets")
    root.title("CU Eval Visual Targets")
    root.minsize(320, 240)
    root.geometry(args.geometry)
    canvas = tk.Canvas(root, background="#ffffff", highlightthickness=0, borderwidth=0)
    canvas.pack(fill="both", expand=True)
    state = {"seed": args.seed, "generation": 0, "targets": {}, "layouts": {}, "releases": []}
    extent = (0, 0)

    def save():
        if not state["targets"]:
            return
        state["canvas"] = {
            "x": canvas.winfo_rootx(), "y": canvas.winfo_rooty(),
            "w": extent[0], "h": extent[1],
        }
        tmp = args.state.with_name(args.state.name + ".tmp")
        tmp.write_text(json.dumps(state, indent=2, sort_keys=True), encoding="utf-8")
        tmp.replace(args.state)

    def draw(event):
        nonlocal extent
        new_extent = (event.width, event.height)
        if new_extent == extent or event.width < 320 or event.height < 240:
            return
        extent = new_extent
        targets = layout(args.seed, *extent)
        canvas.delete("all")
        for name, (x, y, w, h) in targets.items():
            canvas.create_rectangle(x, y, x + w, y + h, fill="#2454b3", outline="")
            canvas.create_text(x + w / 2, y - 10, text=name, fill="#111111")
        state["targets"] = targets
        state["generation"] += 1
        # Keep the historical extent so every receipt is independently replayable.
        state["layouts"][str(state["generation"])] = {"w": extent[0], "h": extent[1]}
        save()

    def release(event):
        if not state["targets"]:
            return
        row = receipt(state["targets"], state["generation"], canvas.canvasx(event.x), canvas.canvasy(event.y))
        row["canvas_origin"] = [canvas.winfo_rootx(), canvas.winfo_rooty()]
        state["releases"].append(row)
        save()

    def moved(event):
        if event.widget is root:
            root.after_idle(save)

    canvas.bind("<Configure>", draw)
    canvas.bind("<ButtonRelease-1>", release)
    root.bind("<Configure>", moved, add="+")
    root.mainloop()


if __name__ == "__main__":
    main()
