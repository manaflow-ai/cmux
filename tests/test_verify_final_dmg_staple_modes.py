#!/usr/bin/env python3
"""verify-final-dmg.sh and verify-dmg-artifact.sh, as nightly-next-one's "Verify final DMG artifact" step runs them,
over a fake DMG: the staple each CMUX_STAPLE_APP_IN_DMG mode demands of the app inside.

The one-Mac NIGHTLY runner's fast notarize path ships a DMG whose app has no stapled ticket (one notary round) and
sets CMUX_STAPLE_APP_IN_DMG=false for this step; its other paths ship a stapled app under the step's "true". Four
runs on 2026-12-10 failed here with "cmux NIGHTLY.app does not have a ticket stapled to it" when the two sides
disagreed. This pins what the step demands in each mode, so a change to the step or these scripts that moves it
fails here. cmuxterm-hq build-fleet/nightly-one-mac/test_staple_contract.py runs the runner's side against this
tree. Nothing is signed or submitted: xcrun stapler, hdiutil and spctl are stand-ins over a tar "DMG" (a
`.dmg-ticket` member when stapled; an app is stapled with Contents/.ticket). About 1 s, Linux or macOS.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci/_vendor"))
import yaml  # noqa: E402

_NIGHTLY_STEPS_CACHE: list[dict] | None = None


def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4

STEP = "Verify final DMG artifact"
# The verify step starts the verify beside the matrix upload; this later step joins it and reports its verdict.
JOIN_STEP = "Finish verifying the final DMG"
APP = "cmux NIGHTLY.app"
PREFIX = "cmux-nightly-next-macos"

XCRUN = r'''#!/usr/bin/env bash
[ "${1:-}" = stapler ] && [ "${2:-}" = validate ] || { echo "fake xcrun: $* is not stubbed" >&2; exit 64; }
t="$3"; echo "Processing: $t"
if [ -d "$t" ]; then ok=$([ -f "$t/Contents/.ticket" ] && echo 1 || echo 0)
else ok=$(tar -tf "$t" 2>/dev/null | grep -qx './.dmg-ticket' && echo 1 || echo 0); fi
[ "$ok" = 1 ] && { echo "The validate action worked!"; exit 0; }
echo "$(basename "$t") does not have a ticket stapled to it."; exit 65
'''
HDIUTIL = r'''#!/usr/bin/env bash
case "${1:-}" in
  attach) dmg="$2"; mnt=""; shift 2
          while [ "$#" -gt 0 ]; do [ "$1" = -mountpoint ] && { mnt="$2"; shift; }; shift; done
          mkdir -p "$mnt"; tar -xf "$dmg" -C "$mnt"; rm -f "$mnt/.dmg-ticket" ;;
  detach|info) exit 0 ;;
  *) echo "fake hdiutil: $* is not stubbed" >&2; exit 64 ;;
esac
'''
SPCTL = r'''#!/usr/bin/env bash
last="${@: -1}"
[ "${FAKE_NOT_NOTARIZED:-0}" = 1 ] && { echo "$last: rejected"; exit 3; }
echo "$last: accepted"; echo "source=Notarized Developer ID"
'''
SHASUM = '#!/usr/bin/env bash\n[ "${1:-}" = -a ] && shift 2\nexec sha256sum "$@"\n'


def put(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(0o755)


def step(name: str = STEP) -> dict:
    global _NIGHTLY_STEPS_CACHE
    if _NIGHTLY_STEPS_CACHE is None:
        loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
        wf = yaml.load((ROOT / ".github/workflows/nightly.yml").read_text(), Loader=loader)
        _NIGHTLY_STEPS_CACHE = wf["jobs"]["nightly-next-one"]["steps"]
    for s in _NIGHTLY_STEPS_CACHE:
        if isinstance(s, dict) and s.get("name") == name:
            return s
    raise AssertionError(f"nightly-next-one has no step {name!r}")


def _prepare_case(base: Path, *, app_stapled: bool, staple_mode: str | None, copy_mode: str = "", **env_over):
    s = step()
    join_s = step(JOIN_STEP)
    ws, bin_ = base / "ws", base / "bin"
    for rel in ("scripts/ci/nightly-steps/one-job.sh", "scripts/ci/nightly-steps/verify-final-dmg.sh",
                "scripts/ci/nightly-steps/final-dmg-mount.sh", "scripts/ci/verify-dmg-artifact.sh",
                "scripts/ci/background_build.py"):  # the verify runs under it
        if (ROOT / rel).is_file():
            put(ws / rel, (ROOT / rel).read_text())
    for lib in (ROOT / "scripts/ci/lib").glob("*.sh"):
        put(ws / "scripts/ci/lib" / lib.name, lib.read_text())
    for tool in ("verify-app-bundle-channel-metadata.sh", "verify-app-bundle-licenses.sh"):
        put(ws / "scripts" / tool, "#!/bin/sh\nexit 0\n")
    put(bin_ / "xcrun", XCRUN)
    put(bin_ / "hdiutil", HDIUTIL)
    put(bin_ / "spctl", SPCTL)
    if not shutil.which("shasum"):
        put(bin_ / "shasum", SHASUM)
    stage = base / "stage"
    (stage / APP / "Contents/MacOS").mkdir(parents=True)
    (stage / APP / "Contents/MacOS/cmux").write_text("fake\n")
    if app_stapled:
        (stage / APP / "Contents/.ticket").write_text("")
    (stage / ".dmg-ticket").write_text("")
    subprocess.run(["tar", "-cf", str(ws / f"{PREFIX}-arm64.dmg"), "-C", str(stage), "."],
                   check=True, timeout=60, stdin=subprocess.DEVNULL)
    if copy_mode:
        alias = ws / f"{PREFIX}-arm64-123.dmg"
        shutil.copyfile(ws / f"{PREFIX}-arm64.dmg", alias)
        if copy_mode == "corrupt":
            alias.write_bytes(b"changed")
    d = str(base)
    env = {"PATH": f"{bin_}:/usr/bin:/bin", "HOME": d, "LC_ALL": "C", "RUNNER_TEMP": d,
           "GITHUB_ENV": f"{d}/env", "CHANNEL_DMG_PREFIX": PREFIX, "NIGHTLY_VARIANT": "arm64",
           "SIGN_CHANNEL": "next", "PUBLISH_TOOLING": str(ws / "scripts"), "PYTHONDONTWRITEBYTECODE": "1"}
    env.update({k: str(v) for k, v in (s.get("env") or {}).items()})
    if staple_mode is not None:
        env["CMUX_STAPLE_APP_IN_DMG"] = staple_mode
    env.update({k: str(v) for k, v in env_over.items()})
    return ws, env, s["run"], join_s["run"]


def _exec_prepared(prepared) -> tuple[int, str]:
    ws, env, verify_run, join_run = prepared
    p = subprocess.run(["bash", "-e", "-c", verify_run], cwd=ws, env=env, capture_output=True, text=True,
                       timeout=60, stdin=subprocess.DEVNULL)
    if p.returncode != 0:
        return p.returncode, p.stdout + p.stderr
    j = subprocess.run(["bash", "-e", "-c", join_run], cwd=ws, env=env, capture_output=True, text=True,
                       timeout=120, stdin=subprocess.DEVNULL)
    return j.returncode, p.stdout + p.stderr + j.stdout + j.stderr


def run(*, app_stapled: bool, staple_mode: str | None, copy_mode: str = "", **env_over) -> tuple[int, str]:
    with tempfile.TemporaryDirectory() as d:
        prepared = _prepare_case(Path(d), app_stapled=app_stapled, staple_mode=staple_mode,
                                 copy_mode=copy_mode, **env_over)
        return _exec_prepared(prepared)


class VerifyFinalDmgStapleModes(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        base_dir = Path(tempfile.mkdtemp(prefix="verify-final-dmg-"))
        cls.addClassCleanup(shutil.rmtree, base_dir, True)
        specs = (
            ("same", dict(app_stapled=True, staple_mode=None, copy_mode="same")),
            ("corrupt", dict(app_stapled=True, staple_mode=None, copy_mode="corrupt")),
            ("default_pass", dict(app_stapled=True, staple_mode=None)),
            ("default_fail", dict(app_stapled=False, staple_mode=None)),
            ("one_round_pass", dict(app_stapled=False, staple_mode="false")),
            ("one_round_fail", dict(app_stapled=False, staple_mode="false", FAKE_NOT_NOTARIZED=1)),
        )
        # Pre-write every executable stub and fake DMG on the main thread before entering ThreadPoolExecutor.
        prepared = []
        for name, kwargs in specs:
            case_dir = base_dir / name
            case_dir.mkdir()
            prepared.append((name, _prepare_case(case_dir, **kwargs)))
        workers = min(4, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            cls._results = dict(pool.map(lambda item: (item[0], _exec_prepared(item[1])), prepared))

    def test_the_step_sets_the_mode(self):
        self.assertIn("CMUX_STAPLE_APP_IN_DMG", step().get("env") or {})

    def test_receipts_cover_both_dmg_names(self):
        rc, out = self._results["same"]
        self.assertEqual(rc, 0, out[-3000:])
        self.assertIn(f"  {PREFIX}-arm64.dmg", out)
        self.assertIn(f"  {PREFIX}-arm64-123.dmg", out)

    def test_refuses_a_different_immutable_copy(self):
        rc, out = self._results["corrupt"]
        self.assertNotEqual(rc, 0, out[-3000:])
        self.assertIn(f"{PREFIX}-arm64-123.dmg differs", out)

    def test_default_mode_passes_a_stapled_app(self):
        rc, out = self._results["default_pass"]
        self.assertEqual(rc, 0, out[-3000:])

    def test_default_mode_refuses_an_unstapled_app_as_run_48650182604_did(self):
        rc, out = self._results["default_fail"]
        self.assertNotEqual(rc, 0, out[-3000:])
        self.assertIn(f"{APP} does not have a ticket stapled to it.", out)

    def test_one_round_mode_passes_an_unstapled_app_gatekeeper_calls_notarized(self):
        rc, out = self._results["one_round_pass"]
        self.assertEqual(rc, 0, out[-3000:])

    def test_one_round_mode_refuses_an_app_gatekeeper_rejects(self):
        rc, out = self._results["one_round_fail"]
        self.assertNotEqual(rc, 0, out[-3000:])


if __name__ == "__main__":
    unittest.main()
