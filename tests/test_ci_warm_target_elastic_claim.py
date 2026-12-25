#!/usr/bin/env python3
"""An owned elastic runner's darwin leg finds the warm target a finished unit on its host left.

Owned elastic runners (cmux-ci owned_elastic_runners.py) run each job in its own systemd unit, named
<host>-el-<hex>, and every unit on a host shares HOME. scripts/ci/machine-channel-warm-target.sh pool-dir knew
neither: their job-done hook is not the pool slots', and a tree keyed by a per-job name is never found again, so
the owned aarch64-apple-darwin leg built cold, 40+ min for the build step (run 48157395094, 2026-12-08) where
Blacksmith's sticky disk hit and built in about 7. pool-dir now admits them and moves a gone unit's tree to the
new unit's own path; a live unit's tree, or a host where systemd cannot say, stays where it is.

lane = "manual". Run: python3 tests/test_ci_warm_target_elastic_claim.py (no build, about 1 s).
"""

from __future__ import annotations

import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/machine-channel-warm-target.sh"
TRIPLE = "aarch64-apple-darwin"


class ElasticRunnerClaim(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.home = self.tmp / "home"
        self.root = self.home / ".cache/cmux-next-ci/cmux-tui-fat-warm"
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        # systemctl show -p ActiveState --value UNIT: "active" for a unit named in ALIVE, else "inactive".
        fake = bin_dir / "systemctl"
        fake.write_text('#!/bin/bash\nu="${@: -1}"\nfor a in $ALIVE; do [[ "$u" == *"-$a.service" ]] && { echo active; exit 0; }; done\n'
                        '[[ -n "${SYSTEMCTL_FAILS:-}" ]] && exit 1\necho inactive\n')
        fake.chmod(0o755)
        self.env = {"PATH": f"{bin_dir}:{os.environ['PATH']}", "HOME": str(self.home),
                    "CMUX_RUNNER_HOME": str(self.home), "ACTIONS_RUNNER_HOOK_JOB_COMPLETED": "/opt/cmux-elastic/job-completed.sh"}

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def pool_dir(self, name: str, **env: str) -> str:
        out = subprocess.run(["bash", str(SCRIPT), "pool-dir", TRIPLE], env={**self.env, "RUNNER_NAME": name, **env},
                             capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL, timeout=300)
        return out.stdout.strip()

    def leave_tree(self, owner: str) -> pathlib.Path:
        obj = self.root / owner / TRIPLE / "target/release/obj.o"
        obj.parent.mkdir(parents=True)
        obj.write_text("built\n")
        return obj

    def test_an_elastic_unit_is_a_pool_runner_under_its_own_name(self) -> None:
        self.assertEqual(self.pool_dir("host-2-el-3193b694"), f"{self.root}/host-2-el-3193b694/{TRIPLE}")
        # HOME not the units' shared one: not an elastic runner (no tree outside the kept HOME).
        self.assertEqual(self.pool_dir("host-2-el-3193b694", CMUX_RUNNER_HOME="/elsewhere"), "")

    def test_the_next_unit_claims_the_tree_a_finished_unit_left(self) -> None:
        self.leave_tree("host-2-el-0a1b2c3d")
        disk = self.pool_dir("host-2-el-3193b694")
        self.assertEqual(disk, f"{self.root}/host-2-el-3193b694/{TRIPLE}")
        self.assertEqual((pathlib.Path(disk) / "target/release/obj.o").read_text(), "built\n")
        self.assertFalse((self.root / "host-2-el-0a1b2c3d").exists())

    def leave_recorded_cross_tree(
        self, owner: str, stamp: str, age: int, *, pruned: bool = False
    ) -> pathlib.Path:
        disk = self.root / owner / TRIPLE
        target = disk / "target"
        target.mkdir(parents=True)
        (target / ".machine-channel-warm-source").write_text("a" * 40 + "\n")
        (target / ".machine-channel-warm-toolchain").write_text(stamp)
        if not pruned:
            obj = target / TRIPLE / "release/deps/libfixture.rlib"
            obj.parent.mkdir(parents=True)
            obj.write_text(owner)
        os.utime(disk, (age, age))
        return disk

    def test_compatible_older_tree_beats_newer_unusable_tree(self) -> None:
        for pruned in (False, True):
            with self.subTest(pruned=pruned):
                older = self.leave_recorded_cross_tree("host-2-el-old", "fixture", 100)
                newer = self.leave_recorded_cross_tree(
                    "host-2-el-newer", "fixture" if pruned else "other", 200, pruned=pruned
                )
                disk = pathlib.Path(self.pool_dir(
                    "host-2-el-current", MACHINE_CHANNEL_WARM_TOOLCHAIN="fixture"
                ))
                self.assertEqual(
                    (disk / "target" / TRIPLE / "release/deps/libfixture.rlib").read_text(),
                    "host-2-el-old",
                )
                self.assertFalse(older.exists())
                self.assertTrue(newer.exists())
                shutil.rmtree(self.root)

    def test_compatible_live_tree_stays_with_its_owner(self) -> None:
        live = self.leave_recorded_cross_tree("host-2-el-live", "fixture", 200)
        self.leave_recorded_cross_tree("host-2-el-older", "fixture", 100)
        disk = pathlib.Path(self.pool_dir(
            "host-2-el-current", MACHINE_CHANNEL_WARM_TOOLCHAIN="fixture", ALIVE="host-2-el-live"
        ))
        self.assertTrue(live.exists())
        self.assertEqual(
            (disk / "target" / TRIPLE / "release/deps/libfixture.rlib").read_text(),
            "host-2-el-older",
        )

    def test_a_live_units_tree_is_never_taken(self) -> None:
        obj = self.leave_tree("host-2-el-0a1b2c3d")
        disk = self.pool_dir("host-2-el-3193b694", ALIVE="host-2-el-0a1b2c3d")
        self.assertFalse((pathlib.Path(disk) / "target").exists())
        self.assertTrue(obj.exists())

    def test_systemd_that_cannot_answer_keeps_the_tree(self) -> None:
        obj = self.leave_tree("host-2-el-0a1b2c3d")
        self.pool_dir("host-2-el-3193b694", SYSTEMCTL_FAILS="1")
        self.assertTrue(obj.exists())

    def test_two_gone_trees_go_to_two_units(self) -> None:
        self.leave_tree("host-2-el-0000000a")
        self.leave_tree("host-2-el-0000000b")
        a = pathlib.Path(self.pool_dir("host-2-el-1111111a"))
        b = pathlib.Path(self.pool_dir("host-2-el-1111111b", ALIVE="host-2-el-1111111a"))
        self.assertTrue((a / "target/release/obj.o").exists())
        self.assertTrue((b / "target/release/obj.o").exists())
        self.assertEqual(sorted(p.name for p in self.root.iterdir()), ["host-2-el-1111111a", "host-2-el-1111111b"])

    def test_probe_requires_cross_target_payload_as_well_as_stamps(self) -> None:
        name = "host-2-el-3193b694"
        disk = pathlib.Path(self.pool_dir(name))
        target = disk / "target"
        target.mkdir(parents=True)
        stamp = "fixture-toolchain"
        (target / ".machine-channel-warm-source").write_text("a" * 40 + "\n")
        (target / ".machine-channel-warm-toolchain").write_text(stamp)
        # Host-side artifacts can remain after record prunes target/<triple>.
        host = target / "release/deps/host.rlib"
        host.parent.mkdir(parents=True)
        host.write_bytes(b"host")
        cross = target / TRIPLE

        def probe(toolchain: str = stamp) -> str:
            out = subprocess.run(
                ["bash", str(SCRIPT), "probe", str(disk), TRIPLE],
                env={**self.env, "RUNNER_NAME": name, "RUNNER_TEMP": str(self.tmp),
                     "MACHINE_CHANNEL_WARM_TOOLCHAIN": toolchain},
                capture_output=True, text=True, check=True, timeout=30,
            )
            return out.stdout.strip()

        self.assertEqual(probe(), "miss", "stamps and host output alone are not a cross-target hit")
        cross.mkdir()
        self.assertEqual(probe(), "miss", "empty cross-target directory")
        dep = cross / "release/deps/libfixture.rlib"
        dep.parent.mkdir(parents=True)
        dep.write_bytes(b"partial cross-target output")
        self.assertEqual(probe(), "hit", "partial compiler state is reusable")
        self.assertEqual(probe("different-toolchain"), "miss")
        shutil.rmtree(cross)
        self.assertEqual(probe(), "miss", "pruning must re-enable the fallback")
        self.assertTrue(host.exists(), "probe is read-only")

    def test_gone_trees_past_the_spare_are_removed(self) -> None:
        """2026-12-13: a runner host held five 20 GiB trees from finished units, none claimed."""
        for owner in ("host-2-el-0000000a", "host-2-el-0000000b", "host-2-el-0000000c", "host-2-el-0000000d"):
            self.leave_tree(owner)
        live = self.leave_tree("host-2-el-0000000e")
        disk = pathlib.Path(self.pool_dir("host-2-el-1111111a", ALIVE="host-2-el-0000000e"))
        self.assertTrue((disk / "target/release/obj.o").exists(), "the newest gone tree is still claimed")
        self.assertTrue(live.exists(), "a live unit's tree stays")
        left = sorted(p.name for p in self.root.iterdir())
        self.assertEqual(len(left), 3, left)  # mine, the live unit's, one spare
        self.assertIn("host-2-el-1111111a", left)
        self.assertIn("host-2-el-0000000e", left)
        self.assertFalse(any(n.startswith(".trim.") for n in left))

    def test_systemd_that_cannot_answer_trims_nothing(self) -> None:
        objs = [self.leave_tree(f"host-2-el-0000000{c}") for c in "abc"]
        self.pool_dir("host-2-el-1111111a", SYSTEMCTL_FAILS="1")
        self.assertTrue(all(o.exists() for o in objs))

    def test_a_pool_slot_never_takes_an_elastic_units_tree(self) -> None:
        obj = self.leave_tree("host-2-el-0a1b2c3d")
        self.pool_dir("cmux-runner-pool-e1c-0137-3", CMUX_RUNNER_HOME="")
        self.assertTrue(obj.exists())


if __name__ == "__main__":
    unittest.main()
