#!/usr/bin/env python3
"""acpmux-tree-cache.sh serves the app compile's acpmux by HEAD's own cmux-tui tree key.

The cmux app scheme compile and the NEXT DEV Release compile compiled acpmux with Cargo (about 20 min on a
Mac) whenever their tree was not published, though an earlier commit of the same tree had built the same
binary. Each case runs the real script in a scratch repo with stand-ins for pin-cmux-tui.sh (prints the
tree key), r2-cache.sh (a local directory as the bucket) and lipo.
"""
from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/acpmux-tree-cache.sh"
COMPILE_STEP_DIR = Path("scripts/ci/cmux-next-steps")
COMPILE_STEP = COMPILE_STEP_DIR / "cmux-scheme-compile-build-in-tree-acpmux-for-the-app-bundle.sh"
BUILD_STEP = COMPILE_STEP_DIR / "build-in-tree-acpmux-for-the-app-bundle.sh"
OWN_KEY = "a" * 40
FALLBACK_KEY = "b" * 40

# Like the real helper, key --rev HEAD identifies the checkout, while acpmux-path and fetch-acpmux use the tree override.
FAKE_PIN = f"""#!/usr/bin/env bash
set -eu
key="${{CMUX_TUI_TREE_KEY:-${{OWN_KEY_OVERRIDE:-{OWN_KEY}}}}}"
case "$1" in
  key) echo "${{OWN_KEY_OVERRIDE:-{OWN_KEY}}}" ;;
  acpmux-path) echo "$RUNNER_TEMP/$key/acpmux" ;;
  fetch-acpmux)
    echo "$key" >> "$TRACE"
    [[ -z "${{CMUX_TUI_TREE_KEY+x}}${{CMUX_TUI_TREE_PUBLISHER_SHA+x}}" ]]
    [[ "$CMUX_TUI_TREE_WAIT_SECONDS" == 0 && "$CMUX_TUI_TREE_DISPATCH" == 0 ]]
    [[ "$PUBLISHED" == "$key" ]] || exit 1
    mkdir -p "$RUNNER_TEMP/$key"
    printf 'verified companion' > "$RUNNER_TEMP/$key/acpmux"
    chmod 755 "$RUNNER_TEMP/$key/acpmux"
    ;;
  *) exit 2 ;;
esac
"""

FAKE_BUILD = """#!/usr/bin/env bash
set -eu
[[ "$1" == --output ]]
[[ "$CMUX_TUI_TREE_KEY" == "$ANCESTOR" ]]
mkdir -p "$(dirname "$2")"
own_binary="$(env -u CMUX_TUI_TREE_KEY scripts/cmux-next/pin-cmux-tui.sh acpmux-path)"
if [[ -x "$own_binary" ]]; then
  cp "$own_binary" "$2"
else
  printf 'cargo build' > "$2"
  chmod 755 "$2"
fi
"""

FAKE_TIMEOUT = """#!/usr/bin/env bash
set -eu
[[ "$1" == --kill-after=5 && "$2" == 20 ]]
if [[ "${FORCE_TIMEOUT:-}" == 1 ]]; then
  echo timeout >> "$TRACE"
  exit 124
fi
shift 2
exec "$@"
"""

# restore <dir> <key>: copy $BUCKET/<key>/ into <dir>; save <dir> <key>: copy <dir> to $BUCKET/<key>/.
FAKE_R2 = """#!/usr/bin/env bash
set -euo pipefail
mode="$1" dir="$2" key="$3"
if [[ "$mode" == save ]]; then
  [[ -n "${AWS_ACCESS_KEY_ID:-}" ]] || { echo "r2-cache: not saved"; exit 0; }
  rm -rf "$BUCKET/$key"; mkdir -p "$BUCKET"; cp -R "$dir" "$BUCKET/$key"
else
  [[ -d "$BUCKET/$key" ]] || { echo "r2-cache: no entry for $key"; exit 0; }
  mkdir -p "$dir"; cp -R "$BUCKET/$key/." "$dir/"
fi
"""

FAKE_LIPO = """#!/usr/bin/env bash
[[ "$1" == -archs ]] && { echo arm64; exit 0; }
exit 1
"""


class AcpmuxTreeCache(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="acpmux-tree-cache-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.repo = self.tmp / "repo"
        for rel, body in (("scripts/cmux-next/pin-cmux-tui.sh", FAKE_PIN), ("scripts/ci/r2-cache.sh", FAKE_R2)):
            path = self.repo / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(body)
            path.chmod(0o755)
        shutil.copy2(SCRIPT, self.repo / "scripts/ci/acpmux-tree-cache.sh")
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "lipo").write_text(FAKE_LIPO)
        (bin_dir / "lipo").chmod(0o755)
        for args in (["init", "-q"], ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "c"]):
            subprocess.run(["git", *args], cwd=self.repo, check=True)
        self.bucket = self.tmp / "bucket"
        self.env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "HOME": str(self.tmp),
            "BUCKET": str(self.bucket),
            "RUNNER_TEMP": str(self.tmp),
            "CMUX_NEXT_ACPMUX_ARCHS": "arm64",
            # Off unless a case names one: the bucket is what the other cases read.
            "CMUX_ACPMUX_TREE_HOST_CACHE": "",
        }

    def run_cache(self, mode: str, output: Path, **env: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(self.repo / "scripts/ci/acpmux-tree-cache.sh"), mode, str(output)],
            cwd=self.repo, env={**self.env, **env}, text=True, capture_output=True, check=False, stdin=subprocess.DEVNULL
        )

    def built(self, body: bytes = b"\xcf\xfa\xed\xfe acpmux") -> Path:
        path = self.tmp / "built/acpmux"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(body)
        path.chmod(0o755)
        return path

    def test_round_trip_restores_the_same_bytes_for_the_same_tree(self) -> None:
        built = self.built()
        self.assertEqual(self.run_cache("save", built, AWS_ACCESS_KEY_ID="k").returncode, 0)
        out = self.tmp / "out/acpmux"
        result = self.run_cache("restore", out)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(out.read_bytes(), built.read_bytes())
        self.assertTrue(os.access(out, os.X_OK))
        ref = (out.parent / "acpmux.ref").read_text()
        self.assertIn(f"source=tree-cache {OWN_KEY}", ref)
        self.assertIn(f"sha256={hashlib.sha256(built.read_bytes()).hexdigest()}", ref)

    def test_another_tree_misses(self) -> None:
        self.run_cache("save", self.built(), AWS_ACCESS_KEY_ID="k")
        result = self.run_cache("restore", self.tmp / "out/acpmux", OWN_KEY_OVERRIDE="c" * 40)
        self.assertEqual(result.returncode, 1)
        self.assertFalse((self.tmp / "out/acpmux").exists())

    def test_the_fallback_tree_key_is_never_the_entry(self) -> None:
        # A job on a fallback tree saves and restores under HEAD's own key, not CMUX_TUI_TREE_KEY's.
        self.run_cache("save", self.built(), AWS_ACCESS_KEY_ID="k", CMUX_TUI_TREE_KEY=FALLBACK_KEY)
        names = [p.name for p in self.bucket.iterdir()]
        self.assertEqual(names, [f"acpmux-v1-{OWN_KEY}-arm64"])
        result = self.run_cache("restore", self.tmp / "out/acpmux", CMUX_TUI_TREE_KEY=FALLBACK_KEY)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_a_tampered_entry_misses(self) -> None:
        self.run_cache("save", self.built(), AWS_ACCESS_KEY_ID="k")
        (self.bucket / f"acpmux-v1-{OWN_KEY}-arm64/acpmux").write_bytes(b"other")
        self.assertEqual(self.run_cache("restore", self.tmp / "out/acpmux").returncode, 1)

    def test_a_profile_override_is_its_own_entry(self) -> None:
        self.run_cache("save", self.built(), AWS_ACCESS_KEY_ID="k")
        result = self.run_cache("restore", self.tmp / "out/acpmux", CARGO_PROFILE_RELEASE_LTO="false")
        self.assertEqual(result.returncode, 1)

    def test_save_without_credentials_uploads_nothing_and_succeeds(self) -> None:
        self.assertEqual(self.run_cache("save", self.built()).returncode, 0)
        self.assertFalse(self.bucket.exists())

    def test_a_save_without_credentials_still_fills_the_host_copy_a_restore_reads(self) -> None:
        # Job 147851671144: no acpmux build holds the bucket's save credentials, so only the host copy can fill.
        host = self.tmp / "host-cache"
        built = self.built()
        self.assertEqual(self.run_cache("save", built, CMUX_ACPMUX_TREE_HOST_CACHE=str(host)).returncode, 0)
        self.assertFalse(self.bucket.exists())
        out = self.tmp / "out/acpmux"
        result = self.run_cache("restore", out, CMUX_ACPMUX_TREE_HOST_CACHE=str(host))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(out.read_bytes(), built.read_bytes())
        self.assertIn("found acpmux-v1-", result.stderr)

    def test_the_host_copy_keeps_its_newest_entries(self) -> None:
        host = self.tmp / "host-cache"
        for index in range(8):
            key = f"{index:x}" * 40
            self.run_cache("save", self.built(), CMUX_ACPMUX_TREE_HOST_CACHE=str(host), OWN_KEY_OVERRIDE=key[:40])
            os.utime(host / f"acpmux-v1-{key[:40]}-arm64", (1_000_000 + index, 1_000_000 + index))
        self.assertEqual(len([p for p in host.iterdir() if p.name.startswith("acpmux-v1-")]), 6)

    def run_fleet_compile(self, **env: str) -> tuple[str, list[str]]:
        (self.repo / COMPILE_STEP_DIR).mkdir(parents=True)
        for script in (COMPILE_STEP, BUILD_STEP):
            shutil.copy2(ROOT / script, self.repo / script)
        for relative, body in (("scripts/cmux-next/build-acpmux.sh", FAKE_BUILD), ("scripts/ci/timeout.sh", FAKE_TIMEOUT)):
            script = self.repo / relative
            script.write_text(body)
            script.chmod(0o755)
        ancestor = self.tmp / FALLBACK_KEY / "acpmux"
        ancestor.parent.mkdir()
        ancestor.write_text("ancestor binary")
        ancestor.chmod(0o755)
        output_env = self.tmp / "github-env"
        trace = self.tmp / "trace"
        result = subprocess.run(
            ["bash", str(COMPILE_STEP)], cwd=self.repo, text=True, capture_output=True, check=False,
            env={
                **self.env,
                "CMUX_NEXT_RUNNER": "build-fleet-step",
                "CMUX_TUI_TREE_KEY": FALLBACK_KEY,
                "CMUX_TUI_TREE_PUBLISHER_SHA": "c" * 40,
                "GITHUB_ENV": str(output_env),
                "ANCESTOR": FALLBACK_KEY,
                "TRACE": str(trace),
                "PUBLISHED": OWN_KEY,
                **env,
            }, stdin=subprocess.DEVNULL
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        output = Path(output_env.read_text().removeprefix("CMUX_NEXT_ACPMUX_BIN=").strip())
        return output.read_text(), trace.read_text().splitlines() if trace.exists() else []

    def test_fleet_compile_fetches_heads_published_companion_after_an_r2_miss(self) -> None:
        self.assertEqual(self.run_fleet_compile(), ("verified companion", [OWN_KEY]))

    def test_fleet_compile_builds_from_source_if_the_exact_companion_is_missing(self) -> None:
        self.assertEqual(self.run_fleet_compile(PUBLISHED=FALLBACK_KEY), ("cargo build", [OWN_KEY]))

    def test_fleet_compile_builds_from_source_if_the_fetch_times_out(self) -> None:
        self.assertEqual(self.run_fleet_compile(FORCE_TIMEOUT="1"), ("cargo build", ["timeout"]))

    def test_fleet_compile_restores_the_entry_its_own_save_wrote(self) -> None:
        # The step saves at 16 codegen units; its restore asks for that same entry, so a warm tree skips Cargo.
        built = self.built(b"tree cache entry")
        saved = self.run_cache("save", built, AWS_ACCESS_KEY_ID="k", CARGO_PROFILE_RELEASE_CODEGEN_UNITS="16")
        self.assertEqual(saved.returncode, 0, saved.stderr)
        self.assertEqual(self.run_fleet_compile(), ("tree cache entry", []))

    def test_fleet_compile_skips_the_published_profile_if_overridden(self) -> None:
        self.assertEqual(self.run_fleet_compile(CARGO_PROFILE_RELEASE_LTO="false"), ("cargo build", []))


if __name__ == "__main__":
    unittest.main()
