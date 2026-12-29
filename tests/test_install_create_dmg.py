#!/usr/bin/env python3
"""Unit tests for scripts/ci/nightly-steps/install-create-dmg.sh local cache & loopback proxy fallback."""
from __future__ import annotations

import os
import sys
from pathlib import Path
import socket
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


def closed_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class InstallCreateDmgTest(unittest.TestCase):
    def _make_stubs(self, tmp: Path) -> tuple[Path, Path, Path]:
        stubs = tmp / "bin"
        log = tmp / "npm.log"
        # Fake node reporting ABI 127
        write_exec(stubs / "node", '#!/bin/sh\n[ "$1" = "-p" ] && { echo 127; exit 0; }\nexit 0\n')
        # Fake npm. Its effective proxy is npm's own order: npm_config_https_proxy, npm_config_proxy, HTTPS_PROXY,
        # then the ~/.npmrc value (NPMRC_PROXY). It refuses through a loopback proxy unless npm_config_noproxy
        # covers the registry, the way a dead ssh forward refuses (ECONNREFUSED 127.0.0.1:18438).
        write_exec(
            stubs / "npm",
            """#!/bin/sh
set -eu
eff=""
for v in "${npm_config_https_proxy:-}" "${npm_config_proxy:-}" "${HTTPS_PROXY:-}" "${NPMRC_PROXY:-}"; do
  [ -n "$v" ] && { eff="$v"; break; }
done
[ "$eff" = null ] && eff=""
if [ "${1:-}" = config ] && [ "${2:-}" = get ]; then
  case "${3:-}" in proxy|https-proxy) echo "${eff:-null}"; exit 0 ;; esac
fi
printf 'proxy=%s noproxy=%s reg=%s args=%s\\n' "$eff" "${npm_config_noproxy:-}" "${npm_config_registry:-}" "$*" >> "${NPM_LOG}"
case "$eff" in
  *127.0.0.1*)
    case "${npm_config_noproxy:-}" in
      *registry.npmjs.org*) ;;
      *) echo "FetchError: connect ECONNREFUSED $eff" >&2; exit 1 ;;
    esac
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
            # A forward that accepts connections but cannot fetch: the script tries it once, then goes direct.
            listener = socket.socket()
            self.addCleanup(listener.close)
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            proxy = f"http://127.0.0.1:{listener.getsockname()[1]}"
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
                "HTTPS_PROXY": proxy,
                "HTTP_PROXY": proxy,
            }
            res = subprocess.run(["bash", str(SCRIPT)], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30, check=True)
            self.assertIn("retrying directly against registry.npmjs.org", res.stdout + res.stderr)
            calls = log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(calls), 2)
            self.assertIn(f"proxy={proxy} noproxy= ", calls[0])
            self.assertIn("noproxy=registry.npmjs.org reg=https://registry.npmjs.org", calls[1])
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

    def test_dead_loopback_proxy_from_npmrc_is_bypassed_without_trying_it(self) -> None:
        # a CI Mac, 2026-12-15: ~/.npmrc pinned proxy=http://127.0.0.1:18438, an ssh forward whose tunnel had
        # been down for hours, and no proxy variable was set, so nothing in the environment named the dead port.
        # pack-nightly-dmg-kit failed 6 of 8 nightly runs with ECONNREFUSED 127.0.0.1:18438.
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            stubs, log, gh_path = self._make_stubs(tmp)
            rtemp = tmp / "rt"
            rtemp.mkdir()
            dead = f"http://127.0.0.1:{closed_port()}"
            env = {k: v for k, v in os.environ.items() if "proxy" not in k.lower()}
            env.update({
                "PATH": f"{stubs}:{os.environ['PATH']}",
                "NPM_LOG": str(log),
                "RUNNER_TEMP": str(rtemp),
                "GITHUB_PATH": str(gh_path),
                "CREATE_DMG_VERSION": "8.0.0",
                "CMUX_CREATE_DMG_CACHE_DIR": str(tmp / "cache"),
                "NPMRC_PROXY": dead,
            })
            res = subprocess.run(["bash", str(SCRIPT)], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn(f"{dead} is not listening", res.stdout + res.stderr)
            calls = log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(calls), 1, calls)
            self.assertIn("noproxy=registry.npmjs.org", calls[0])
            self.assertTrue((rtemp / "npm-global/lib/node_modules/create-dmg/cli.js").is_file())


    def test_verified_resident_slot_restores_without_npm_and_rejects_tampering(self) -> None:
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        import resident_release_helpers as resident  # noqa: E402

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            stubs, log, gh_path = self._make_stubs(tmp)
            resident_store = tmp / "resident"
            seed_lib = tmp / "seed-lib"
            cli = seed_lib / "node_modules/create-dmg/cli.js"
            cli.parent.mkdir(parents=True)
            cli.write_text("console.log('resident-ok')\n", encoding="utf-8")
            resident.stage_create_dmg(resident_store, "8.0.0", "127", seed_lib)

            rtemp = tmp / "rt-hit"
            rtemp.mkdir()
            env = {k: v for k, v in os.environ.items() if "proxy" not in k.lower()}
            env.update({
                "PATH": f"{stubs}:{os.environ['PATH']}",
                "NPM_LOG": str(log),
                "RUNNER_TEMP": str(rtemp),
                "GITHUB_PATH": str(gh_path),
                "CREATE_DMG_VERSION": "8.0.0",
                "CMUX_CREATE_DMG_CACHE_DIR": str(tmp / "cache"),
                "CMUX_RESIDENT_RELEASE_HELPERS_DIR": str(resident_store),
                "CMUX_TOOLCHAIN_IMAGE_ROOT": str(tmp / "no-img"),
                "CMUX_TOOLCHAIN_STORE": str(tmp / "no-store"),
            })
            res = subprocess.run(["bash", str(SCRIPT)], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("restored from verified resident toolchain slot", res.stdout)
            self.assertFalse(log.exists())
            self.assertEqual((rtemp / "npm-global/lib/node_modules/create-dmg/cli.js").read_text(encoding="utf-8"),
                             "console.log('resident-ok')\n")

            # Tamper resident cli.js -> rejected and falls back cleanly to npm.
            (resident_store / "create-dmg/8.0.0-abi-127/lib/node_modules/create-dmg/cli.js").write_text("tampered\n", encoding="utf-8")
            rtemp2 = tmp / "rt-tampered"
            rtemp2.mkdir()
            env2 = {**env, "RUNNER_TEMP": str(rtemp2)}
            res2 = subprocess.run(["bash", str(SCRIPT)], env=env2, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
            self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
            self.assertNotIn("restored from verified resident toolchain slot", res2.stdout)
            self.assertEqual(len(log.read_text(encoding="utf-8").splitlines()), 1)



def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_INSTALL_CREATE_DMG_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in errs:
        _sys.stderr.write("=" * 70 + f"\nERROR: {label}\n" + "-" * 70 + f"\n{tb}")
    for label, tb in fails:
        _sys.stderr.write("=" * 70 + f"\nFAIL: {label}\n" + "-" * 70 + f"\n{tb}")
    _sys.stderr.write("-" * 70 + f"\nRan {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        parts = []
        if fails:
            parts.append(f"failures={len(fails)}")
        if errs:
            parts.append(f"errors={len(errs)}")
        if skips:
            parts.append(f"skipped={len(skips)}")
        joined = ", ".join(parts)
        _sys.stderr.write(f"FAILED ({joined})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
