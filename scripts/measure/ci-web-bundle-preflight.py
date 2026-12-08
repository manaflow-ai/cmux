#!/usr/bin/env python3
"""Check that the cmux-next web bundle job honors push-head-preflight."""

from pathlib import Path
import re
import sys


def main() -> int:
    workflow = Path(__file__).parents[2] / ".github" / "workflows" / "cmux-next.yml"
    text = workflow.read_text(encoding="utf-8")
    start = text.index("\n  web-bundles:\n") + 1
    end = text.index("\n  same-tree-cmux-tui:\n", start)
    block = text[start:end]
    needs = re.search(r"^    needs: (.+)$", block, re.MULTILINE)
    timeout = re.search(r"^    timeout-minutes: ([0-9]+)$", block, re.MULTILINE)
    if not needs or not timeout:
        print("web-bundles job shape is missing needs or timeout-minutes", file=sys.stderr)
        return 1
    gate = "needs.push-head-preflight.outputs.current == 'true'" in block
    stale_minutes = int(timeout.group(1)) if "push-head-preflight" not in needs.group(1) or not gate else 0
    print(f"web-bundles needs={needs.group(1)} current_gate={gate} stale_push_timeout_minutes={stale_minutes}")
    return 0 if stale_minutes == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
