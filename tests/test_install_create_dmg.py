#!/usr/bin/env python3
"""Unit tests for scripts/ci/nightly-steps/install-create-dmg.sh local cache & loopback proxy fallback."""
from __future__ import annotations

import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-steps/install-create-dmg.sh"


def write_exec(path: Path, body: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class InstallCreateDmgTest(unittest.TestCase):
    def _make_stubs(self, tmp: Path) -> tuple[Path, Path, Path]:
        stubs = tmp / "bin"
        log = tmp / "npm.log"
        # Fake node reporting ABI 127
        write_exec(stubs / "node", '#!/bin/sh\n[ "$1" = "-p" ] && { echo 127; exit 0; }\nexit 0\n')
        # Fake npm: fails with ECONNREFUSED if HTTPS_PROXY points to 127.0.0.1, else creates cli.js
        write_exec(
            stubs / "npm",
            """#!/bin/sh
set -eu
printf 'proxy=%s reg=%s args=%s\\n' "${HTTPS_PROXY:-}" "${npm_config_registry:-}" "$*" >> "${NPM_LOG}"
case "${HTTPS_PROXY:-}${npm_config_proxy:-}" in
  *127.0.0.1*)
    echo "FetchError: connect ECONNREFUSED 127.0.0.1:18438" >&2
    exit 1
    ;;
esac
mkdir -p "${npm_config_prefix}/lib/node_modules/create-dmg"
echo "console.log('ok')" > "${npm_config_prefix}/lib/node_modules/create-dmg/cli.js"
""",
        )
        gh_path = tmp / "github_path"
        gh_path.write_text("", encoding="utf-8")
        return stubs, log, gh_path

    def test_loopback_proxy_failure_falls_back_to_direct_and_populates_cache(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            stubs, log, gh_path = self._make_stubs(tmp)
            cache = tmp / "cache"
            rtemp1 = tmp / "rt1"
            rtemp1.mkdir()
            env = {
                **os.environ,
                "PATH": f"{stubs}:{os.environ['PATH']}",
                "NPM_LOG": str(log),
                "RUNNER_TEMP": str(rtemp1),
                "GITHUB_PATH": str(gh_path),
                "CREATE_DMG_VERSION": "8.0.0",
                "CMUX_CREATE_DMG_CACHE_DIR": str(cache),
                "HTTPS_PROXY": "http://127.0.0.1:18438",
                "HTTP_PROXY": "http://127.0.0.1:18438",
            }
            res = subprocess.run(["bash", str(SCRIPT)], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30, check=True)
            self.assertIn("retrying directly against registry.npmjs.org", res.stdout + res.stderr)
            calls = log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(calls), 2)
            self.assertIn("proxy=http://127.0.0.1:18438", calls[0])
            self.assertIn("proxy= reg=https://registry.npmjs.org", calls[1])
            self.assertTrue((rtemp1 / "npm-global/lib/node_modules/create-dmg/cli.js").is_file())
            self.assertTrue((cache / "8.0.0-abi-127/.complete").is_file())

            # Second run restores purely from cache without invoking npm at all
            log.write_text("", encoding="utf-8")
            rtemp2 = tmp / "rt2"
            rtemp2.mkdir()
            env2 = {**env, "RUNNER_TEMP": str(rtemp2)}
            res2 = subprocess.run(["bash", str(SCRIPT)], env=env2, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30, check=True)
            self.assertIn("restored from local cache", res2.stdout)
            self.assertEqual(log.read_text(encoding="utf-8"), "")
            self.assertTrue((rtemp2 / "npm-global/lib/node_modules/create-dmg/cli.js").is_file())


if __name__ == "__main__":
    unittest.main()
