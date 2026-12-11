#!/usr/bin/env python3
"""scripts/ci/check_mcp_config_urls.py refuses tunnel URLs in published MCP configs."""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "check_mcp_config_urls.py"


def run(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True)


def mcp_json(url: str) -> str:
    return json.dumps({"mcpServers": {"cmux-cloud": {"type": "streamable-http", "url": url}}}, indent=2)


class CheckMcpConfigUrlsTests(unittest.TestCase):
    def write(self, directory: Path, relative: str, text: str) -> Path:
        path = directory / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    def test_the_tunnel_the_cmux_cloud_plugin_shipped_with_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = self.write(Path(tmp), "chatgpt-plugin/cmux-cloud/mcp.json",
                              mcp_json("https://sought-memorabilia-drawings-bean.trycloudflare.com/api/mcp"))
            result = run("--root", tmp, str(path))
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn("chatgpt-plugin/cmux-cloud/mcp.json:5:", result.stdout)
            self.assertIn("trycloudflare.com/api/mcp", result.stdout)

    def test_every_tunnel_host_is_refused_in_every_config_shape(self) -> None:
        cases = {
            ".mcp.json": mcp_json("https://abc123.ngrok-free.app/mcp"),
            "plugins/x/.codex-plugin/plugin.json": json.dumps({"mcp": "https://x.ngrok.io/mcp"}),
            "marketplace.json": json.dumps({"url": "https://quiet-fox.loca.lt/api/mcp"}),
            ".codex/config.toml": '[mcp_servers.cloud]\nurl = "https://abc.trycloudflare.com/api/mcp"\n',
        }
        with tempfile.TemporaryDirectory() as tmp:
            for relative, text in cases.items():
                with self.subTest(relative):
                    path = self.write(Path(tmp), relative, text)
                    self.assertEqual(run("--root", tmp, str(path)).returncode, 1)

    def test_stable_urls_and_non_config_files_pass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            good = self.write(Path(tmp), "chatgpt-plugin/cmux-cloud/mcp.json", mcp_json("https://cmux.com/api/mcp"))
            # A dev script or test that talks about tunnels is not a published config.
            script = self.write(Path(tmp), "web/scripts/mcp-dev-tunnel.py",
                                'print("https://NAME.trycloudflare.com")\n')
            toml = self.write(Path(tmp), "Cargo.toml", '[package]\nhomepage = "https://x.trycloudflare.com"\n')
            self.assertEqual(run("--root", tmp, str(good), str(script), str(toml)).returncode, 0)

    def test_the_repository_ships_no_tunnel_url(self) -> None:
        result = run("--root", str(ROOT))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
