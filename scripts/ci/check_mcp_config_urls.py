#!/usr/bin/env python3
"""Refuse a temporary tunnel URL in a published plugin or MCP config.

A plugin or MCP config that ships (a ChatGPT/Codex plugin's mcp.json, a
project .mcp.json, a marketplace entry, an [mcp_servers] table) is installed
on other machines and kept there. A quick tunnel (trycloudflare.com, ngrok,
localtunnel) dies when its laptop process stops, and every install then fails
to start with an OAuth discovery error. The cmux-cloud plugin went out that way
on 2026-10-07. Point published configs at a stable origin such as
https://cmux.com/api/mcp; a dev tunnel belongs in a local, uncommitted config.

    scripts/ci/check_mcp_config_urls.py [--root DIR] [FILE ...]

With no FILE it checks every tracked config under --root (default: the repo).
Exit 1 lists each offending file, line and URL.
"""
from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

CONFIG_NAMES = {"mcp.json", ".mcp.json", "plugin.json", "marketplace.json", "mcp_config.json"}
CONFIG_DIRS = {".codex-plugin", ".claude-plugin"}
TOML_MCP_TABLE = re.compile(r"^\s*\[\s*mcp_servers[.\]]", re.M)

# Hosts that hand out short-lived public URLs to a local process.
TUNNEL_HOST = re.compile(
    r"""(?ix)
    \b(?:https?|wss?)://
    (?:[a-z0-9-]+\.)*
    (?:trycloudflare\.com
      |ngrok(?:-free)?\.(?:app|dev|io)
      |ngrok\.pizza
      |loca\.lt
      |localtunnel\.me
      |serveo\.net
      |localhost\.run
      |lhr\.life
      |pinggy\.(?:io|link)
      |tunnelmole\.net
      |devtunnels\.ms
    )\b[^\s"'<>]*
    """
)


def is_config(path: Path, text: str | None = None) -> bool:
    if path.name in CONFIG_NAMES or any(part in CONFIG_DIRS for part in path.parts):
        return True
    if path.suffix == ".toml":
        if text is None:
            try:
                text = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                return False
        return bool(TOML_MCP_TABLE.search(text))
    return False


def tracked_files(root: Path) -> list[Path]:
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], check=True, capture_output=True).stdout
    return [root / name for name in out.decode("utf-8", errors="replace").split("\0") if name]


def findings(path: Path) -> list[tuple[int, str]]:
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    if not is_config(path, text):
        return []
    return [
        (text.count("\n", 0, match.start()) + 1, match.group(0))
        for match in TUNNEL_HOST.finditer(text)
    ]


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("files", nargs="*", type=Path)
    args = parser.parse_args(argv)
    files = args.files or tracked_files(args.root)
    bad = [(path, line, url) for path in files for line, url in findings(path)]
    for path, line, url in bad:
        try:
            shown = path.relative_to(args.root)
        except ValueError:
            shown = path
        print(f"{shown}:{line}: temporary tunnel URL in a published plugin or MCP config: {url}")
    if bad:
        print("Point it at a stable origin (for cmux Cloud: https://cmux.com/api/mcp).", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
