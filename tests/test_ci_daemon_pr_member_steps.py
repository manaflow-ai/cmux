#!/usr/bin/env python3
"""The big members' cmux_next_ daemon tests on the pull request (ci/steps.toml cmux-next-acpmux, cmux-next-tui-core,
cmux-next-tui).

The post-merge `cmux_next_ daemon tests` gate (step cmux-next-daemon-tests) has `**` inputs, so a pull request does not
run it. These steps run its tests of one big member each, routed by that member's own files (one-directory globs:
`--pr-scope` routes a step only by those) and the fixture files its cmux_next_ tests read from outside it. This test
keeps that whole:

1. each step is a linux, `alone` step with named inputs only, and runs scripts/ci/cmux-next-member-tests.sh on its member;
2. every tracked file of the member, and of every fixture directory or file its cmux_next_ tests name outside it
   (include_str!/include_bytes! paths and CARGO_MANIFEST_DIR-relative paths), is matched by one of the step's inputs;
3. the member's targets (cmux-next-daemon-test-packages.sh MEMBER_DIR) are `-p MEMBER` and a part of the gate's;
4. cmux-next-idle-wakeups, the gate's idle daemon tests, is RFD 0023 tier B (no land_gate, 2026-11-28): a landing head
   does not run it, the post-merge gate does; a push or full tier head whose change reaches the daemon's idle paths
   (cmux#47027's cmux-tui-core-only change among them) does, on a target of the gate's.

Run: python3 -I tests/test_ci_daemon_pr_member_steps.py
"""

from __future__ import annotations

import io
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path, PurePosixPath
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402

# step -> (package, member directory under cmux-tui/)
STEPS = {
    "cmux-next-acpmux": ("acpmux", "crates/acpmux"),
    "cmux-next-tui-core": ("cmux-tui-core", "crates/cmux-tui-core"),
    "cmux-next-tui": ("cmux-tui", "crates/cmux-tui"),
}
RUNNER = "scripts/ci/cmux-next-member-tests.sh"
PACKAGES = "scripts/ci/cmux-next-daemon-test-packages.sh"
WORKSPACE_INPUTS = ("cmux-tui/Cargo.toml", "cmux-tui/Cargo.lock", "cmux-tui/rust-toolchain.toml")
SCRIPT_INPUTS = (RUNNER, PACKAGES, "scripts/ci/cmux-tui-test-target.sh", "scripts/ci/cargo-giant-lock.sh",
                 "tests/test_ci_daemon_pr_member_steps.py")
INCLUDE = re.compile(r'include_(?:str|bytes)!\(\s*"([^"]+)"\s*\)')
# concat!(env!("CARGO_MANIFEST_DIR"), "/p") or acpmux's crate::manifest_path("/p") (cmux#78789).
MANIFEST_REL = re.compile(r'(?:env!\("CARGO_MANIFEST_DIR"\)\s*,\s*|\bmanifest_path\(\s*)"/([^"]+)"')


def tracked(*paths: str) -> list[str]:
    out = subprocess.run(["git", "ls-files", "-z", "--", *paths], cwd=ROOT, check=True,
                         capture_output=True, text=True).stdout
    return [p for p in out.split("\0") if p]


def repo_rel(path: Path) -> str:
    return PurePosixPath(os.path.relpath(os.path.normpath(path), ROOT)).as_posix()


def fixtures(member_dir: str) -> set[str]:
    """Repository paths outside the member that its cmux_next_ test files read."""
    out: set[str] = set()
    for f in tracked(f"{member_dir}/*.rs"):
        text = (ROOT / f).read_text(encoding="utf-8", errors="replace")
        if "cmux_next_" not in text:
            continue
        refs = [ROOT / PurePosixPath(f).parent / r for r in INCLUDE.findall(text)]
        refs += [ROOT / member_dir / r for r in MANIFEST_REL.findall(text)]
        for ref in refs:
            rel = repo_rel(ref)
            if not rel.startswith(member_dir + "/") and not rel.startswith(".."):
                out.add(rel)
    return out


def targets(member_dir: str = "") -> list[str]:
    cmd = [str(ROOT / PACKAGES)] + ([member_dir] if member_dir else [])
    return subprocess.run(cmd, cwd=ROOT, check=True, capture_output=True, text=True).stdout.split()


def pairs(args: list[str]) -> set[str]:
    out, i = set(), 0
    while i < len(args):
        if args[i] in ("-p", "--test"):
            out.add(f"{args[i]} {args[i + 1]}")
            i += 2
        else:
            out.add(args[i])
            i += 1
    return out


class DaemonPrMemberSteps(unittest.TestCase):
    def test_a_new_subdirectory_is_named_with_the_line_to_add(self) -> None:
        # A new directory under a member's src/ is the usual miss (mux/journal_maintenance, 2026-12-07): inputs are
        # one-directory globs, so each directory needs its own line. The failure must print that line.
        step = self.steps["cmux-next-tui-core"]
        fake = "cmux-tui/crates/cmux-tui-core/src/mux/zz_fake_new_dir/sink.rs"
        self.assertEqual(ci_steps.input_lines_to_add(step.inputs, [fake]),
                         ['  "cmux-tui/crates/cmux-tui-core/src/mux/zz_fake_new_dir/*",'])
        self.assertEqual(ci_steps.input_lines_to_add(step.inputs, tracked("cmux-tui/crates/cmux-tui-core")), [])

    @classmethod
    def setUpClass(cls) -> None:
        cls.steps = ci_steps.load().steps
        cls.gate = pairs(targets())

    def test_each_step_routes_on_the_pull_request_alone(self) -> None:
        for name, (_, member) in STEPS.items():
            step = self.steps[name]
            with self.subTest(step=name):
                self.assertEqual(step.job, "linux")
                self.assertTrue(step.alone, "a 10+ minute cargo build would raise the shared wave bound")
                self.assertTrue(step.pr_scope)
                self.assertEqual([g for g in step.inputs if not ci_steps.named_input(g)], [],
                                 "a `**` input would leave the step to the post-merge batch")
                self.assertIn(f"{RUNNER} {member}", step.run)
                self.assertEqual(set(step.needs), {"rust", "zig"})

    def test_the_runner_compiles_the_giants_one_at_a_time(self) -> None:
        # acpmux's rustc beside cmux-tui-core's (or cmux-tui's lib on acpmux's metadata) went past the linux runner's
        # memory at CARGO_BUILD_JOBS=2 and was SIGKILLed (runs 46170006062, 46174703227).
        text = (ROOT / RUNNER).read_text(encoding="utf-8")
        self.assertIn('RUSTC_WRAPPER="$repo/scripts/ci/cargo-giant-lock.sh"', text)
        self.assertIn('CARGO_GROUPS_INNER_WRAPPER="${RUSTC_WRAPPER:-}"', text)
        self.assertIn("acpmux cmux_tui_core cmux_tui", text)

    def test_every_file_of_the_member_and_its_fixtures_routes_it(self) -> None:
        for name, (_, member) in STEPS.items():
            step = self.steps[name]
            named = [ci_steps.glob_pattern(g) for g in step.inputs]
            member_dir = f"cmux-tui/{member}"
            found = fixtures(member_dir)
            files = [*tracked(member_dir, *sorted(found)), *WORKSPACE_INPUTS, *SCRIPT_INPUTS]
            with self.subTest(step=name):
                self.assertTrue(tracked(member_dir))
                missed = [f for f in files if not any(p.match(f) for p in named)]
                # One failure per file, its path in the failure's name: new_red_only.sh compares those names with the
                # base's, so a red base excuses only the files it misses itself (ARedBaseHidesNoNewMiss).
                for f in missed:
                    with self.subTest(file=f):
                        self.fail(f"add this line to [step.{name}] inputs in ci/steps.toml (sorted among its "
                                  "siblings):\n" + "\n".join(ci_steps.input_lines_to_add(step.inputs, [f])))

    def test_the_fixture_scan_finds_the_known_reads(self) -> None:
        self.assertIn("cmux-tui/persisted-formats/agent-host-record", fixtures("cmux-tui/crates/acpmux"))
        self.assertIn("cmux-tui/spec/sdk-schema.json", fixtures("cmux-tui/crates/cmux-tui-core"))

    def test_each_member_runs_its_part_of_the_gate(self) -> None:
        for name, (package, member) in STEPS.items():
            with self.subTest(step=name):
                mine = pairs(targets(member))
                # cmux-tui is bin-only since #60340: cmux-tui-lib builds its src/ as the lib, so its unit tests ride there.
                lib_owner = {"-p cmux-tui-lib"} if package == "cmux-tui" else set()
                self.assertEqual({a for a in mine if a.startswith("-p ")}, {f"-p {package}"} | lib_owner)
                self.assertTrue(any(a == "--lib" or a.startswith("--test ") for a in mine))
                self.assertLessEqual(mine, self.gate)


class ARedBaseHidesNoNewMiss(unittest.TestCase):
    """Step daemon-member-routes runs the routing test through new_red_only.sh, which compares the failure lines of the
    change with the base's. A file no input matches must be a line of its own: named by its step alone, a second one
    passed while the base was red on the first."""

    STEP = "cmux-next-tui-core"
    MEMBER = "cmux-tui/crates/cmux-tui-core"

    def red_output(self, *files: str) -> str:
        """What the routing test prints when FILES are in the member's folder too."""
        here, real, out = sys.modules[__name__], tracked, io.StringIO()
        more = lambda *paths: real(*paths) + (list(files) if paths[0] == self.MEMBER else [])  # noqa: E731
        case = DaemonPrMemberSteps("test_every_file_of_the_member_and_its_fixtures_routes_it")
        with mock.patch.object(here, "tracked", more), mock.patch.object(here, "fixtures", lambda _: set()), \
                mock.patch.object(here, "STEPS", {self.STEP: STEPS[self.STEP]}):
            result = unittest.TextTestRunner(stream=out).run(unittest.TestSuite([case]))
        self.assertEqual(result.errors, [])
        self.assertEqual(result.wasSuccessful(), not files, out.getvalue())
        return out.getvalue()

    def verdict(self, base: str, change: str) -> tuple[int, str]:
        env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t",
               "GIT_AUTHOR_EMAIL": "t@x", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@x"}
        # The base legs set NEW_RED_ONLY_BASE_TIER, which makes every red the tip's own: the fixture is a pull request.
        for name in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "CI_STEP_DEADLINE", "NEW_RED_ONLY_EXIT_ONLY",
                     "NEW_RED_ONLY_BASE_TIER"):
            env.pop(name, None)
        with tempfile.TemporaryDirectory(prefix="member-routes.") as d:
            subprocess.run(["git", "init", "-q"], cwd=d, check=True, env=env)
            for text in (base, change):
                Path(d, "out").write_text(text, encoding="utf-8")
                subprocess.run(["git", "add", "-A"], cwd=d, check=True, env=env)
                subprocess.run(["git", "commit", "-q", "--allow-empty", "-m", "c"], cwd=d, check=True, env=env)
            run = subprocess.run(["bash", str(ROOT / "scripts/ci/new_red_only.sh"), "routes", "--", "bash", "-c",
                                  "cat out; exit 1"], cwd=d, env={**env, "RUNNER_TEMP": d}, capture_output=True,
                                 text=True, stdin=subprocess.DEVNULL, timeout=120)
        return run.returncode, run.stdout + run.stderr

    def test_a_second_missing_file_is_red_on_a_red_base(self) -> None:
        first, second = f"{self.MEMBER}/src/zz_first_miss/a.rs", f"{self.MEMBER}/src/zz_second_miss/b.rs"
        base = self.red_output(first)
        rc, out = self.verdict(base, base)
        self.assertEqual(rc, 0, f"the base's own miss is not this change's red\n{out}")
        rc, out = self.verdict(base, self.red_output(first, second))
        self.assertNotEqual(rc, 0, f"a second missing file passed on a red base\n{out}")
        added = out.split("this change adds failures the base lacks:")[-1]
        self.assertIn(second, added)
        self.assertNotIn(first, added)

    def test_a_base_leg_judges_the_fixture_as_a_pull_request_does(self) -> None:
        base = self.red_output(f"{self.MEMBER}/src/zz_first_miss/a.rs")
        with mock.patch.dict(os.environ, {"NEW_RED_ONLY_BASE_TIER": "1"}):
            rc, out = self.verdict(base, base)
        self.assertEqual(rc, 0, f"the base leg's own flag reached the fixture\n{out}")


IDLE_STEP = "cmux-next-idle-wakeups"
IDLE_FILE = "cmux-tui/crates/cmux-tui/tests/idle_wakeups.rs"
# cmux#47027's files: a cmux-tui-core-only change that broke the idle tests and merged with none of them run.
CULPRIT_47027 = [
    "cmux-tui/crates/cmux-tui-core/src/mux/presentation.rs",
    "cmux-tui/crates/cmux-tui-core/src/mux/presentation/git_heads.rs",
    "cmux-tui/crates/cmux-tui-core/src/server/cmd_workspaces.rs",
]


class IdleWakeupsStep(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load()
        cls.step = cls.table.steps[IDLE_STEP]

    def test_it_is_a_blocking_full_tier_step_off_the_landing_head(self) -> None:
        # RFD 0023 tier B: the post-merge gate (cmux-next-daemon-tests) runs these tests once per merge. Leo,
        # 2026-11-28: "de facto, im asking for 99% fewer minutes of ci time, period."
        step = self.step
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "full")
        self.assertFalse(step.land_gate)
        self.assertTrue(step.blocks and step.alone)
        self.assertEqual(set(step.needs), {"rust", "zig"})
        self.assertIn(f"{RUNNER} crates/cmux-tui it idle_wakeups::cmux_next_", step.run)

    def test_a_landing_head_does_not_run_it(self) -> None:
        gates = lambda paths: ci_steps.nightly_gate_steps(self.table, paths, ["linux"])  # noqa: E731
        self.assertNotIn(IDLE_STEP, gates(CULPRIT_47027))
        self.assertNotIn(IDLE_STEP, gates([IDLE_FILE]))
        self.assertNotIn(IDLE_STEP, gates(["cmux-tui/Cargo.lock"]))
        self.assertNotIn(IDLE_STEP, gates(["docs/x.md"]))
        self.assertNotIn(IDLE_STEP, gates(["cmux-tui/crates/cmux-tui-core/README.md"]))
        self.assertNotIn(IDLE_STEP, gates(["cmux-tui/crates/acpmux/src/lib.rs"]))

    def test_it_runs_the_gates_own_idle_tests(self) -> None:
        self.assertIn("--test it", pairs(targets("crates/cmux-tui")))
        text = (ROOT / IDLE_FILE).read_text(encoding="utf-8")
        self.assertRegex(text, r"fn cmux_next_daemon_idle_has_no_periodic_wakeups\(")
        for script_input in (*WORKSPACE_INPUTS, *SCRIPT_INPUTS):
            self.assertIn(script_input, self.step.inputs)


class OncePerBaseCommit(unittest.TestCase):
    """The daemon gate runs these tests on feat-cmux-next; the base legs ran them again, and in 48 legs on 2026-12-25
    one of 99 runs reached a test, the gate's own 366. They stay for full-ci and the post-merge batch."""

    REPEATS = {*STEPS, IDLE_STEP, "cmux-next-daemon-tests"}

    def test_only_the_full_tier_runs_them(self) -> None:
        table = ci_steps.load()
        for tier, want in (("pr", set()), ("push", set()), ("full", self.REPEATS)):
            with self.subTest(tier=tier):
                self.assertEqual(self.REPEATS & set(ci_steps.route(table, None, tier=tier)["linux"]), want)

    def test_the_base_legs_ask_for_the_push_tier_and_the_batch_for_the_full_one(self) -> None:
        def text(name):
            return (ROOT / ".github/workflows" / name).read_text(encoding="utf-8")
        runs = re.findall(r"ci/run run --job \"\$TABLE_JOB\"(.*)", text("cmux-next-base-linux.yml"))
        self.assertEqual([r.startswith(" --tier push ") for r in runs], [True, True])
        batch = text("cmux-next-pr-pipeline-linux-batch.yml")
        self.assertRegex(batch, r"(?m)^ +TIER: full\b")
        self.assertIn('ci/run run --job linux --tier "$TIER"', batch)

    def test_the_gate_runs_on_the_base(self) -> None:
        gate = (ROOT / ".github/workflows/cmux-tui-artifacts.yml").read_text(encoding="utf-8")
        self.assertIn("name: cmux_next_ daemon tests\n", gate)
        self.assertIn("run: ../scripts/ci/cmux-next-daemon-tests.sh\n", gate)


class MemberTestsOomRerun(unittest.TestCase):
    """cmux-next-member-tests.sh reruns an OOM-killed build once at one job (tests/test_ci_member_tests_oom_rerun.sh)."""

    def test_an_oom_killed_rustc_reruns_once_at_one_job(self) -> None:
        run = subprocess.run(["bash", str(ROOT / "tests/test_ci_member_tests_oom_rerun.sh")], cwd=ROOT,
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)


if __name__ == "__main__":
    unittest.main()
