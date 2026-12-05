#!/usr/bin/env python3
"""ios-fast-verdict-seed.yml saves the warm DerivedData pr-pipeline.yml's `ios fast verdict` restores on a hosted Mac:
the same key script, the same path at the same workspace, the same FFI. cmux#61812 (2026-11-27): with the FFI cached,
the hosted verdict still built the kit (144 s) and the app (215 s) cold. Owned Macs keep their slot and never read it;
pull requests only restore; the seed saves only on the feat-cmux-next push."""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
SEED = WORKFLOWS / "ios-fast-verdict-seed.yml"
KEY_RUN = 'python3 -I scripts/ci/ios_fast_dd_key.py --workspace "$GITHUB_WORKSPACE"'

spec = importlib.util.spec_from_file_location("ios_fast_dd_key", ROOT / "scripts/ci/ios_fast_dd_key.py")
key_mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(key_mod)


def load(path: Path) -> dict:
    with path.open() as f:
        return yaml.safe_load(f)


def by_name(steps: list[dict], name: str) -> dict:
    return next(s for s in steps if s.get("name") == name)


class IosFastVerdictSeed(unittest.TestCase):
    def setUp(self):
        self.seed = load(SEED)
        self.seed_steps = self.seed["jobs"]["seed"]["steps"]
        self.fast = load(WORKFLOWS / "pr-pipeline.yml")["jobs"]["ios-fast"]["steps"]

    def test_runs_on_the_base_push_and_saves_only_there(self):
        on = self.seed.get("on") or self.seed.get(True)
        self.assertEqual(set(on), {"workflow_call", "workflow_dispatch"})
        publisher = load(WORKFLOWS / "ios-link-ffi-cache-seed.yml")
        self.assertEqual((publisher.get("on") or publisher.get(True))["push"]["branches"], ["feat-cmux-next"])
        caller = publisher["jobs"]["derived-data"]
        self.assertEqual(caller["uses"], f"./.github/workflows/{SEED.name}")
        self.assertEqual(caller["needs"], ["key", "r2"])
        self.assertIn("!cancelled()", caller["if"])
        self.assertIn("github.event_name == 'push'", caller["if"])
        self.assertIn("refs/heads/feat-cmux-next", caller["if"])
        job = self.seed["jobs"]["seed"]
        self.assertFalse(job["concurrency"]["cancel-in-progress"])
        # The pool the verdict overflows to: #68244 retired the blacksmith-6vcpu-macos-26 label, and the seed reads the
        # macos_26 pool from vars.RUNNER_POOLS (#64547) like every hosted macOS 26 job.
        self.assertIn("fromJSON(vars.RUNNER_POOLS).macos_26", job["runs-on"])
        save = by_name(self.seed_steps, "Save the seed")
        self.assertIn("refs/heads/feat-cmux-next", save["if"])
        self.assertEqual(save["with"]["backend"], "r2")

    def test_the_called_seed_gets_the_r2_writer_and_seeds_at_most_daily(self):
        # Run 47578551892: the call passed no credentials, so the seed built for 8 min, saved nothing, the newest
        # seed stayed days old and every push to feat-cmux-next seeded again.
        caller = load(WORKFLOWS / "ios-link-ffi-cache-seed.yml")["jobs"]["derived-data"]
        on = self.seed.get("on") or self.seed.get(True)
        for name in ("CI_CACHE_R2_ACCESS_KEY_ID", "CI_CACHE_R2_SECRET_ACCESS_KEY", "CI_CACHE_R2_ACCOUNT_ID"):
            self.assertEqual(caller["secrets"][name],
                             f"${{{{ github.ref == 'refs/heads/feat-cmux-next' && secrets.{name} || '' }}}}")
            self.assertIs(on["workflow_call"]["secrets"][name]["required"], False)
        first = self.seed_steps[0]
        self.assertEqual(first["name"], "Require the R2 write credentials")
        self.assertIn("exit 1", first["run"])
        self.assertGreaterEqual(int(self.seed["env"]["SEED_INTERVAL_MINUTES"]), 20 * 60)

    def test_the_seed_restores_the_ffi_as_the_verdict_does(self):
        # A Blacksmith Mac's actions/cache misses the GitHub-store FFI entry, so a seed that required it failed every
        # run (21 of 21 on 2026-11-28, run 46139239654) and every hosted verdict built cold. The seed falls back to R2
        # like the verdict, and fails only when both miss.
        fleet = by_name(self.seed_steps, "Restore the fleet-built CmuxMobileLinkFFI.xcframework")
        self.assertTrue(fleet.get("continue-on-error"))
        self.assertNotIn("fail-on-cache-miss", fleet["with"])
        r2 = by_name(self.seed_steps, "Restore the fleet-built CmuxMobileLinkFFI.xcframework from R2")
        self.assertEqual(r2["with"]["backend"], "r2")
        self.assertEqual(r2["with"]["key"], fleet["with"]["key"])
        reader_r2 = by_name(self.fast, "Restore the fleet-built CmuxMobileLinkFFI.xcframework from R2")
        self.assertEqual(r2["uses"], reader_r2["uses"])
        self.assertEqual(r2["with"]["path"], reader_r2["with"]["path"])
        need = by_name(self.seed_steps, "Require the verdict's CmuxMobileLinkFFI.xcframework")
        self.assertIn("exit 1", need["run"])
        names = [s.get("name") for s in self.seed_steps]
        self.assertLess(names.index(need["name"]), names.index("Build the kit and the app as the verdict does"))

    def test_seed_and_reader_share_the_key_the_path_and_the_build(self):
        seed_key = by_name(self.seed_steps, "Key")["run"]
        self.assertIn(KEY_RUN, seed_key)
        self.assertIn('DD_ROOT=$RUNNER_TEMP/ios-fast-dd', seed_key)
        reader_key = by_name(self.fast, "iOS fast DerivedData seed key (hosted Mac)")
        self.assertIn(KEY_RUN, reader_key["run"])
        restore = by_name(self.fast, "Restore the seeded iOS fast DerivedData")
        self.assertEqual(restore["uses"], "./.github/actions/cache-restore")
        self.assertEqual(restore["with"]["path"], "${{ runner.temp }}/ios-fast-dd")
        self.assertEqual(restore["with"]["restore-keys"], "${{ steps.dd-key.outputs.prefix }}")
        build = by_name(self.seed_steps, "Build the kit and the app as the verdict does")
        self.assertIn("bash scripts/ci/ios_fast_verdict.sh", build["run"])
        self.assertEqual(build["env"]["PLAN"], '{"tests":[],"build":true,"app":true}')
        # The seed's framework time is the one the reader gives a same-key framework.
        for run in (by_name(self.seed_steps, "Mark the restored CmuxMobileLinkFFI.xcframework as this job's copy")["run"],
                    by_name(self.fast, "Replay the seed's input times")["run"]):
            self.assertIn("touch -h -t 202601010000", run)

    def test_the_due_job_checks_the_exact_ffi_before_a_mac_is_held(self):
        due = self.seed["jobs"]["due"]
        check = by_name(due["steps"], "Check for this commit's CmuxMobileLinkFFI.xcframework in R2")
        self.assertIn("steps.due.outputs.due == 'true'", check["if"])
        self.assertIn("steps.ffi.outputs.ready == 'true'", due["outputs"]["due"])
        self.assertEqual(self.seed["jobs"]["seed"]["if"], "${{ needs.due.outputs.due == 'true' }}")
        self.assertIn("scripts/ci/ios_link_ffi_key.py", due["steps"][0]["with"]["sparse-checkout"])
        self.assertEqual(check["env"]["FFI_WAIT_MINUTES"],
                         "${{ github.event_name == 'workflow_dispatch' && (vars.IOS_FAST_SEED_FFI_WAIT_MINUTES || '25') || '0' }}")
        key_step = by_name(self.seed_steps, "Key")
        self.assertIn('fleet_key=cmux-next-ios-link-ffi-xcf-fleet-v1-${inputs}', key_step["run"])
        r2 = by_name(self.seed_steps, "Restore the fleet-built CmuxMobileLinkFFI.xcframework from R2")
        self.assertEqual(r2["env"]["CI_CACHE_R2_NAMESPACE"], "any")

    def test_push_ffi_check_can_hit_either_archive_and_never_sleeps(self):
        steps = self.seed["jobs"]["due"]["steps"]
        check = by_name(steps, "Check for this commit's CmuxMobileLinkFFI.xcframework in R2")["run"]
        stubs = """\
python3() { [[ "$1" == scripts/ci/ios_link_ffi_key.py && -n "$INPUTS" ]] && echo "$INPUTS"; }
curl() { [[ "${!#}" == "https://cache.example/v1/any/objects/cmux-next-ios-link-ffi-xcf-fleet-v1-${INPUTS}.${HIT}" ]]; }
sleep() { exit 81; }
"""
        for inputs, hit, expected in (("fixture", "tar.zst", "ready=true\n"), ("fixture", "tar.gz", "ready=true\n"),
                                      ("fixture", "miss", ""), ("", "tar.zst", "")):
            with self.subTest(inputs=inputs, hit=hit), tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp) / "output"
                out.touch()
                env = {**os.environ, "INPUTS": inputs, "HIT": hit, "GITHUB_OUTPUT": str(out),
                       "FFI_WAIT_MINUTES": "0", "CI_CACHE_R2_PUBLIC_URL": "https://cache.example"}
                subprocess.run(["bash", "-c", stubs + check], env=env, check=True, capture_output=True)
                self.assertEqual(out.read_text(), expected)

    def test_the_reader_is_hosted_only_and_ordered(self):
        names = [s.get("name") for s in self.fast]
        reader_key = by_name(self.fast, "iOS fast DerivedData seed key (hosted Mac)")
        self.assertEqual(reader_key["if"], "${{ steps.xcf-key.outputs.hosted == 'true' }}")  # blacksmith or hosted
        order = ["Restore the fleet-built CmuxMobileLinkFFI.xcframework",
                 "iOS fast DerivedData seed key (hosted Mac)",
                 "Restore the seeded iOS fast DerivedData",
                 "Replay the seed's input times",
                 "Mark the restored CmuxMobileLinkFFI.xcframework as this job's copy",
                 "Build the changed iOS target and run its tests"]
        self.assertEqual([names.index(n) for n in order], sorted(names.index(n) for n in order))
        for name in order[1:4]:
            self.assertTrue(by_name(self.fast, name).get("continue-on-error"), name)  # a miss builds cold
        self.assertFalse(any("cache-save" in str(s.get("uses", "")) for s in self.fast))
        self.assertIn('CMUX_IOS_FAST_DD_ROOT=$root" >> "$GITHUB_ENV"', by_name(self.fast, "Replay the seed's input times")["run"])

    def test_a_head_whose_ffi_is_not_the_seeds_rebuilds_the_ffi_module(self):
        # cmux#61425, run 46273819340 (twice): the seed's CmuxMobileLinkFFIFFI .pcm, built from the seed's header,
        # stopped the build ("has been modified since the module file ... was built"). The mismatch branch drops it
        # and the framework copy, and keeps every other module of the seed.
        import subprocess
        import tempfile
        run = by_name(self.fast, "Replay the seed's input times")["run"]
        branch = run.split("\nelse\n", 1)[1].split("\nfi\n", 1)[0]  # the key-mismatch branch
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mods = root / "kit/Build/Intermediates.noindex/SwiftExplicitPrecompiledModules"
            mods.mkdir(parents=True)
            (mods / "CmuxMobileLinkFFIFFI-1SHPL8P6E48WDJ674QOAJZ87.pcm").write_text("stale")
            (mods / "SwiftShims-ABC.pcm").write_text("warm")
            fw = root / "app/Build/Products/Debug-iphonesimulator/CmuxMobileLinkFFIFFI.framework/Headers"
            fw.mkdir(parents=True)
            (fw / "CmuxMobileLinkFFIFFI.h").write_text("old")
            subprocess.run(["bash", "-euo", "pipefail", "-c", branch], env={"root": str(root), "PATH": "/usr/bin:/bin"},
                           check=True, capture_output=True)
            self.assertFalse((mods / "CmuxMobileLinkFFIFFI-1SHPL8P6E48WDJ674QOAJZ87.pcm").exists())
            self.assertFalse(fw.parent.exists())
            self.assertTrue((mods / "SwiftShims-ABC.pcm").exists())

    def test_the_verdict_keeps_an_owned_slot_first(self):
        text = (ROOT / "scripts/ci/ios_fast_verdict.sh").read_text()
        slot = text.index('if [[ -n "${CMUX_DERIVED_DATA_SLOT:-}" ]]; then')
        self.assertLess(slot, text.index('elif [[ -n "$dd_root" ]]; then'))
        self.assertIn('-derivedDataPath "$app_dd"', text)

    def test_key_fields_and_due(self):
        prefix = key_mod.prefix("a" * 12, "b" * 12, "/Users/runner/_work/cmux/cmux")
        key = prefix + "202611271200"
        self.assertEqual(key_mod.fields(key)["inputs"], "b" * 12)
        self.assertIsNone(key_mod.fields("cmux-next-fast-v3-swift-x"))
        now = datetime(2026, 11, 27, 15, 0, tzinfo=timezone.utc)
        self.assertFalse(key_mod.due(key, now, 240, "b" * 12))
        self.assertTrue(key_mod.due(key, now, 120, "b" * 12))  # older than the interval
        self.assertTrue(key_mod.due(key, now, 240, "c" * 12))  # another package graph
        self.assertTrue(key_mod.due("", now, 240))  # no seed yet


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
