#!/usr/bin/env python3
"""look-keys-readback.py `cua`: CuaDriver's MCP-shaped answer has its fields under `structuredContent`; `cua` lifts
them to the top so callers that read `.get("windows")` (autocloud-toggle-look.py, customizer-toggle-readback.py) see
the windows. Run 46770743635 read none, so its chip check failed with an empty outline while its shot showed the chip."""
from __future__ import annotations

import importlib.util
import json
import os
import stat
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("lkr", HERE.parent / "look-keys-readback.py")
lkr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lkr)


def fake_driver(folder: Path, answer: object) -> str:
    path = folder / "cua-driver"
    path.write_text("#!/bin/sh\ncat <<'EOF'\n" + json.dumps(answer) + "\nEOF\n")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)
    return str(path)


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        windows = [{"window_id": 7, "bounds": {"width": 1100, "height": 720}}]
        lkr.cua_binary = lambda: fake_driver(folder, {"content": [], "structuredContent": {"windows": windows}})
        wrapped = lkr.cua("list_windows", {"pid": 1})
        assert wrapped.get("windows") == windows, wrapped
        assert wrapped.get("structuredContent", {}).get("windows") == windows, "the wrapper stays for callers that unwrap it"
        assert lkr.windows_of(1) == windows

        lkr.cua_binary = lambda: fake_driver(folder, {"windows": windows})
        assert lkr.cua("list_windows", {"pid": 1}).get("windows") == windows, "a flat answer reads as before"

        lkr.cua_binary = lambda: fake_driver(folder, [1, 2])
        assert lkr.cua("x", {}) == {"value": [1, 2]}
    print("PASS look-keys-cua-unwrap")
    return 0


if __name__ == "__main__":
    os.environ.pop("CFFIXED_USER_HOME", None)
    raise SystemExit(main())
