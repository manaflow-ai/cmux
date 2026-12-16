#!/usr/bin/env python3
"""Materialize docs/android-parity/report.html with captured evidence.

Input JSON has this shape
{
  "meta": {"branch": "...", "build": "...", "captured": "..."},
  "evidence": {
    "home.default": {
      "status": "pass",
      "notes": "...",
      "ios": {"image": "evidence/ios-home.png", "video": "evidence/ios-home.mp4"},
      "android": {"image": "evidence/android-home.png", "video": "evidence/android-home.mp4"}
    }
  }
}

Local image/video paths are embedded as data URLs so the resulting HTML can be
reviewed offline and moved as one artifact. Existing data URLs are preserved.
"""
from __future__ import annotations

import argparse
import base64
import json
import mimetypes
from pathlib import Path

MARKER = "const evidence = window.PARITY_EVIDENCE || {};"
META_MARKER = "const meta = window.PARITY_META || {};"


def data_url(value: object, root: Path) -> object:
    if not isinstance(value, str) or value.startswith("data:") or value.startswith(("http://", "https://")):
        return value
    path = Path(value)
    if not path.is_absolute():
        path = root / path
    if not path.is_file():
        raise FileNotFoundError(path)
    mime = mimetypes.guess_type(path.name)[0] or "application/octet-stream"
    return f"data:{mime};base64," + base64.b64encode(path.read_bytes()).decode("ascii")


def embed(node: object, root: Path) -> object:
    if isinstance(node, dict):
        return {key: embed(value, root) if key in {"image", "video"} else embed(value, root) for key, value in node.items()}
    if isinstance(node, list):
        return [embed(value, root) for value in node]
    return node


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--input", required=True, type=Path, help="Evidence JSON")
    parser.add_argument("--template", type=Path, default=Path("docs/android-parity/report.html"))
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()

    payload = json.loads(args.input.read_text())
    evidence = embed(payload.get("evidence", {}), args.input.parent)
    meta = payload.get("meta", {})
    html = args.template.read_text()
    html = html.replace(MARKER, "const evidence = " + json.dumps(evidence, separators=(",", ":")) + ";", 1)
    html = html.replace(META_MARKER, "const meta = " + json.dumps(meta, separators=(",", ":")) + ";", 1)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(html)
    print(f"wrote {args.output} ({args.output.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
