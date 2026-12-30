#!/usr/bin/env python3
"""Verify fleet shared cache env resolution (CI_SHARED_CACHE_DIR / CMUX_CI_CACHE_DIR)
across cmux-next and nightly helper scripts under ephemeral $HOME."""
from __future__ import annotations

import hashlib
import importlib.util
import os
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]


def _load(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class FleetSharedCachesTest(unittest.TestCase):
    def _eval_shell_cache_var(self, script_rel: str, start_pat: str, var_name: str, env: dict[str, str]) -> str:
        lines = (ROOT / script_rel).read_text(encoding="utf-8").splitlines()
        block = []
        in_block = False
        for line in lines:
            if not in_block and start_pat in line:
                in_block = True
            if in_block:
                block.append(line)
                if line.strip() == "fi":
                    break
        self.assertTrue(block, f"missing cache resolution block in {script_rel}")
        code = "set -euo pipefail\n" + "\n".join(block) + f"\nprintf '%s\\n' \"${var_name}\"\n"
        r = subprocess.run(["bash", "-c", code], env=env, text=True, capture_output=True, check=True)
        return r.stdout.strip()

    def test_shell_cache_resolution_prefers_explicit_then_ci_shared_then_cmux_ci_then_home(self) -> None:
        base_env = {"PATH": os.environ["PATH"], "HOME": "/tmp/ephem-home"}
        cases = (
            ("scripts/cmux-next/fetch-ublock.sh", "CMUX_UBLOCK_CACHE", "cache_root", "CMUX_UBLOCK_CACHE",
             "/tmp/ephem-home/Library/Caches/cmux-next/ublock", "/fleet/cmux-ci/cmux-next/ublock", "/fleet/shared/cmux-next/ublock"),
            ("scripts/cmux-next/generate-third-party-notices.sh", "CMUX_NOTICES_CACHE", "CACHE", "CMUX_NOTICES_CACHE",
             "/tmp/ephem-home/.cache/cmux-notices", "/fleet/cmux-ci/cmux-notices", "/fleet/shared/cmux-notices"),
            ("scripts/cmux-next/nightly-app-ffi-tip-pin.sh", "CMUX_APP_FFI_STORE", "built_index", "CMUX_APP_FFI_BUILT_INDEX",
             "/tmp/ephem-home/Library/Caches/cmux-app-ffi-built", "/fleet/cmux-ci/cmux-app-ffi-built", "/fleet/shared/cmux-app-ffi-built"),
        )
        for rel, start_pat, var_name, exp_env, want_home, want_cmux, want_shared in cases:
            with self.subTest(script=rel):
                self.assertEqual(self._eval_shell_cache_var(rel, start_pat, var_name, base_env), want_home)
                self.assertEqual(
                    self._eval_shell_cache_var(rel, start_pat, var_name, {**base_env, "CMUX_CI_CACHE_DIR": "/fleet/cmux-ci/"}),
                    want_cmux,
                )
                self.assertEqual(
                    self._eval_shell_cache_var(rel, start_pat, var_name,
                                               {**base_env, "CMUX_CI_CACHE_DIR": "/fleet/cmux-ci", "CI_SHARED_CACHE_DIR": "/fleet/shared/"}),
                    want_shared,
                )
                self.assertEqual(
                    self._eval_shell_cache_var(rel, start_pat, var_name,
                                               {**base_env, "CI_SHARED_CACHE_DIR": "/fleet/shared", exp_env: "/explicit/dir"}),
                    "/explicit/dir",
                )

    def test_swap_binary_and_chat_open_seed_support_both_fleet_cache_env_vars(self) -> None:
        tool = ROOT / "scripts/cmux-next/swap-binary.sh"
        script = rf"""
            set -euo pipefail
            eval "$(awk '/^default_swap_binary_root\(\) \{{/ {{p=1}} p {{print}} p && /^\}}/ {{exit}}' '{tool}')"
            default_swap_binary_root ""
        """
        r = subprocess.run(
            ["bash", "-c", script],
            env={"PATH": os.environ["PATH"], "HOME": "/tmp/h", "CMUX_CI_CACHE_DIR": "/fleet/cmux-ci/"},
            text=True, capture_output=True, check=True,
        )
        self.assertEqual(r.stdout.strip(), "/fleet/cmux-ci/cmux-next/swap-binary")

        sc = _load("chat_open_seed_cache_w13", "scripts/cmux-next/chat_open_seed_cache.py")
        with mock.patch.dict(os.environ, {"CI_SHARED_CACHE_DIR": "/fleet/shared"}, clear=True):
            self.assertEqual(sc.default_root(), "/fleet/shared/cmux-bench/chat-open")

    def test_crx_fetch_uses_shared_cache_and_writes_atomically(self) -> None:
        crx = _load("ext_e2e_crx_w13", "scripts/cmux-next/ext_e2e/crx.py")
        payload = b"Cr24fake-crx-bytes"

        class FakeResp:
            status = 200

            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            def read(self):
                return payload

        with tempfile.TemporaryDirectory() as td:
            shared = Path(td) / "shared"
            with mock.patch.dict(os.environ, {"CMUX_CI_CACHE_DIR": str(shared)}, clear=False), \
                    mock.patch.object(crx.urllib.request, "urlopen", return_value=FakeResp()) as m_open:
                p1 = crx.fetch("abcdefghijklmnop")
                p2 = crx.fetch("abcdefghijklmnop")
                self.assertEqual(m_open.call_count, 1)
                self.assertEqual(p1, p2)
                self.assertTrue(p1.startswith(str(shared / "cmux-ext-e2e" / "crx")))
                self.assertEqual(Path(p1).read_bytes(), payload)

    def test_update_harness_binary_delta_seeds_and_reuses_shared_sparkle_cache(self) -> None:
        uh = _load("update_harness_run_w13", "scripts/cmux-next/update-harness/run.py")
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            shared = tmp / "shared"
            work1 = tmp / "work1"
            work2 = tmp / "work2"
            work1.mkdir()
            work2.mkdir()

            # Build a tiny real .tar.xz with ./bin/BinaryDelta and match its sha256.
            src_bin = tmp / "BinaryDelta"
            src_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_tar = tmp / "sparkle-fixture.tar.xz"
            with tarfile.open(fake_tar, "w:xz") as tf:
                tf.add(src_bin, arcname="./bin/BinaryDelta")
            tar_bytes = fake_tar.read_bytes()
            tar_sha = hashlib.sha256(tar_bytes).hexdigest()

            curl_calls = []
            real_run = uh.run

            def fake_run(argv, **kwargs):
                if argv and argv[0] == "curl":
                    curl_calls.append(list(argv))
                    out_path = Path(argv[argv.index("-o") + 1])
                    out_path.write_bytes(tar_bytes)
                    return None
                return real_run(argv, **kwargs)

            with mock.patch.dict(os.environ, {"CI_SHARED_CACHE_DIR": str(shared)}, clear=False), \
                    mock.patch.object(uh, "SPARKLE_TARBALL_SHA256", tar_sha), \
                    mock.patch.object(uh, "run", side_effect=fake_run):
                b1 = uh.binary_delta_tool(None, str(work1))
                self.assertTrue(Path(b1).is_file())
                self.assertEqual(len(curl_calls), 1)
                cached = shared / "sparkle" / f"Sparkle-{uh.SPARKLE_VERSION}-{tar_sha[:16]}.tar.xz"
                self.assertTrue(cached.is_file())

                # Second call reuses the seeded cache with zero curl calls.
                b2 = uh.binary_delta_tool(None, str(work2))
                self.assertTrue(Path(b2).is_file())
                self.assertEqual(len(curl_calls), 1)


if __name__ == "__main__":
    unittest.main()
