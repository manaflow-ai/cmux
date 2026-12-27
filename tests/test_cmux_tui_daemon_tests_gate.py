#!/usr/bin/env python3
"""The cmux_next_ daemon tests run on the shared Linux runner.

Leo, 2026-10-26: "I THOUGHT THESE COULD JUST GO ON LINUX".

cmux-tui-artifacts.yml's cmux-next-daemon-tests job gates the feat-cmux-next
channel: its pass writes tree/<key>/daemon-tests.json (publish-tree-tested),
which point-feat-channel requires. Until 2026-10-28 nightly-next promotion
required it too; now the tree-commit marker follows the publish (Leo,
2026-10-23: "we want no smoke tests"). It ran on the
owned Macs (the promote pool the Release compile also needs, then the side
lane) and queued there for 20+ minutes while nightly-next waited. None of
the cmux_next_ tests is gated to macOS, and cmux-tui.yml's Linux job runs the
whole workspace, so the gate takes Linux and its pass writes the marker.

Leo, 2026-10-27: "ok do NOT label stuff as os=linux...". The job name, its
steps and the marker name no runner OS. Markers written before that carry an
"os" field; its readers (cmux-tui-point-channel.sh, tree-commit-marker.sh
daemon-tested) check only that a marker exists, so both kinds count.

The tests that genuinely need macOS (acpmux's Keychain and Seatbelt tests,
the idle wakeup counter) run in their own workflow,
cmux-next-daemon-macos-shadow.yml: it gates nothing, and a Mac queue there
never keeps an artifacts run in progress.
"""

from __future__ import annotations

import functools
import multiprocessing
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402

from test_ci_tui_routes_avoid_nightly_label import (  # noqa: E402
    contexts,
    route,
)

WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-artifacts.yml"
JOB_NAME = "cmux_next_ daemon tests"
SHADOW = "cmux-next-daemon-macos-shadow"
MAC_ONLY_TESTS = ("no_keychain", "remote_sandbox", "remote_sandbox_canary", "idle_wakeups")


@functools.lru_cache(maxsize=1)
def jobs() -> dict:
    return yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=getattr(yaml, "CBaseLoader", yaml.BaseLoader))["jobs"]


def sole_runs_on(job: dict) -> str:
    """The one runs-on a job without a matrix writes, as written (workflow_jobs.runs_on_cells)."""
    cells = workflow_jobs.runs_on_cells(job)
    assert cells is not None and len(cells) == 1, cells
    return cells[0]


def step(job: dict, name: str) -> dict:
    return next(s for s in job["steps"] if s.get("name") == name)


def flat(text: str) -> str:
    return " ".join(text.split())


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class DaemonTestsGateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is DaemonTestsGateTests:
            _ensure_fork_pool()

    @_fork_case("DaemonTestsGateTests")
    def test_the_gate_runs_on_the_shared_linux_label_and_the_nightly_path_on_a_whole_vm(self) -> None:
        # The nightly refs take the nightly's one-job JIT VM on every attempt: the acpmux lib test
        # compile outgrew a 14 GiB cmux-linux slot at CARGO_BUILD_JOBS=1 (job 141082665250, 2026-11-28),
        # and run 46107444639 failed this gate on one cmux-linux box (cargo EACCES).
        runs_on = sole_runs_on(jobs()["cmux-next-daemon-tests"])
        for context in contexts():
            nightly = context["github.event_name"] == "workflow_dispatch" or context["github.ref"] in (
                "refs/heads/nightly-next", "refs/heads/feat-cmux-next")
            if context["github.repository_owner"] != "manaflow-ai":
                expected = "ubuntu-24.04"
            elif nightly:
                expected = "cmux-need-secret-nightly"
            else:
                expected = "cmux-linux"
            self.assertEqual(route(runs_on, context), expected, context)

    @_fork_case("DaemonTestsGateTests")
    def test_the_job_keeps_its_id_and_setup(self) -> None:
        daemon = jobs()["cmux-next-daemon-tests"]
        # cmux_tui_publisher_testing.py finds the job by its name's prefix.
        self.assertEqual(daemon["name"], JOB_NAME)
        self.assertNotIn("runner_os", daemon["outputs"])
        for s in daemon["steps"]:
            self.assertNotIn("linux", s.get("name", "").lower(), s.get("name"))
        deps = step(daemon, "Install the build dependencies")
        self.assertIn("runner.os == 'Linux'", deps["if"])
        self.assertIn("libclang-dev", deps["run"])
        cache = step(daemon, "Cache cargo build")["with"]
        self.assertIn("'cmux-tui-linux'", cache["shared-key"])
        self.assertEqual(cache["cache-all-crates"], "true")
        self.assertIn("scripts/ci/cmux-next-daemon-tests.sh", step(daemon, "cargo test cmux_next_")["run"])
        script = (ROOT / "scripts/ci/cmux-next-daemon-tests.sh").read_text(encoding="utf-8")
        self.assertIn("--locked cmux_next_", script)
        # A 14 GiB cmux-linux slot SIGKILLed the test compile at -j8 (job 140997699588): the jobs follow its memory,
        # and an OOM-killed attempt retries at half.
        self.assertIn("scripts/ci/cargo-mem-jobs.sh", script)
        self.assertLess(script.index("cargo-mem-jobs.sh"), script.index("for attempt in 1 2 3"))
        self.assertIn("signal: 9, SIGKILL", script)
        self.assertNotIn("continue-on-error", daemon)

    @_fork_case("DaemonTestsGateTests")
    def test_a_pass_writes_the_marker_without_naming_an_os(self) -> None:
        tested = jobs()["publish-tree-tested"]
        condition = flat(tested["if"])
        self.assertNotIn("runner_os", condition)
        self.assertIn("needs.cmux-next-daemon-tests.result == 'success'", condition)
        self.assertIn("needs.cmux-next-daemon-tests.outputs.key == needs.tree-preflight.outputs.key", condition)
        self.assertNotIn(SHADOW, tested["needs"])
        env = step(tested, "Write the daemon-tests marker")["env"]
        self.assertNotIn("TESTED_OS", env)
        script = (ROOT / "scripts/ci/cmux-tui-mark-daemon-tested.sh").read_text(encoding="utf-8")
        self.assertNotIn("TESTED_OS", script)
        self.assertNotIn('"os"]', script)

    @_fork_case("DaemonTestsGateTests")
    def test_a_run_waiting_on_the_marker_path_skips_the_tests_once_the_tree_is_marked(self) -> None:
        # A marker-path run pending in its key's concurrency group ran the
        # tests again after the run ahead of it wrote the marker.
        daemon = jobs()["cmux-next-daemon-tests"]
        ids = [s.get("id") for s in daemon["steps"]]
        self.assertLess(ids.index("current"), ids.index("marked"))
        self.assertLess(ids.index("marked"), ids.index("key"))
        marked = daemon["steps"][ids.index("marked")]
        condition = flat(marked["if"])
        self.assertIn("--location", marked["run"])
        self.assertIn('[[ "$code" == 200 ]]', marked["run"])
        for part in ("steps.current.outputs.stale != 'true'", "github.event_name == 'push'",
                     "github.ref != 'refs/heads/main'",
                     "(needs.tree-preflight.outputs.tree_ready == 'true' || needs.tree-owner-wait.outputs.unmarked == 'true')"):
            self.assertIn(part, condition)
        # The key output stays set, so publish-tree-tested and the request still run.
        self.assertNotIn("steps.marked", str(daemon["steps"][ids.index("key")].get("if")))
        for later in daemon["steps"][ids.index("key") + 1:]:
            # The mirror-checkout cleanup runs always(): it only drops a borrowed .git.
            if later.get("name") == "Drop the mirror-borrowing git store":
                continue
            self.assertIn("steps.marked.outputs.marked != 'true'", str(later.get("if")), later.get("name"))

        key, legacy = "a" * 40, "b" * 40
        # The fake curl answers each key's marker with the given status (404
        # when absent) the way `-w '%{http_code}'` prints it; a redirect that
        # was not followed to a 200 must not count as a marker.
        for codes, want in (({key: 200, legacy: 200}, True), ({key: 200}, False), ({legacy: 200}, False),
                            ({}, False), ({key: 302, legacy: 302}, False), ({key: 200, legacy: 301}, False),
                            ({key: 500, legacy: 200}, False)):
            with tempfile.TemporaryDirectory() as tmp:
                curl = Path(tmp) / "curl"
                curl.write_text("#!/usr/bin/env bash\n"
                                "for arg; do url=$arg; done\n"
                                + "".join(f'[[ "$url" == */tree/{k}/daemon-tests.json\\?* ]] && {{ printf {c}; exit 0; }}\n'
                                          for k, c in sorted(codes.items()))
                                + "printf 404\n", encoding="utf-8")
                curl.chmod(0o755)
                output = Path(tmp) / "output"
                output.touch()
                env = dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}", KEY=key, LEGACY_KEY=legacy,
                           RUN_ID="1", GITHUB_RUN_ATTEMPT="1", GITHUB_OUTPUT=str(output))
                subprocess.run(["bash", "-c", marked["run"]], env=env, check=True, capture_output=True)
                self.assertEqual("marked=true" in output.read_text(encoding="utf-8"), want, codes)

    @_fork_case("DaemonTestsGateTests")
    def test_every_feat_run_points_at_a_tested_tree_the_channel_skipped(self) -> None:
        # Leo, 2026-11-23: "we own/should own the in-between". The point no longer waits on one run's own tree.
        point = jobs()["point-feat-channel"]
        keep = step(point, "Point the channel at any tested tree it skipped (channel keeper)")
        self.assertEqual(flat(keep["if"]), "${{ !cancelled() }}")
        self.assertIn("cmux_tui_channel_keeper.py drive --point-only", keep["run"])
        for name in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "R2_ENDPOINT", "GH_TOKEN"):
            self.assertIn(name, keep["env"])
        checkout = next(s for s in point["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))
        self.assertGreaterEqual(int(checkout["with"]["fetch-depth"]), 300)


    @_fork_case("DaemonTestsGateTests")
    def test_the_job_frees_its_own_build_need_before_the_caches_land(self) -> None:
        # Six cold runs on 2026-11-26 lost their pool runner "No space left on device" in cargo test: the
        # pool's start hook cleans only under one job's need (17 GiB) and this build writes a ~20 GiB target.
        daemon = jobs()["cmux-next-daemon-tests"]
        names = [s.get("name") for s in daemon["steps"]]
        free = step(daemon, "Free this job's build need on a pool runner")
        self.assertLess(names.index(free["name"]), names.index("Cache cargo build"))
        self.assertLess(names.index(free["name"]), names.index("Make room for the cargo build (disk floor)"))
        self.assertEqual(free["continue-on-error"], "true")
        self.assertIn("steps.marked.outputs.marked != 'true'", free["if"])
        with tempfile.TemporaryDirectory() as tmp:
            seen = Path(tmp) / "seen"
            hook = Path(tmp) / "cmux-disk-floor.sh"
            hook.write_text(f'#!/usr/bin/env bash\necho "$1 $CMUX_DISK_JOB_BYTES" > {seen}\nexit 3\n', encoding="utf-8")
            hook.chmod(0o755)
            run = free["run"].replace("/opt/cmux-disk-floor.sh", str(hook))
            env = dict(os.environ, GITHUB_WORKSPACE=tmp)
            subprocess.run(["bash", "-e", "-c", run], env=env, check=True, capture_output=True)
            phase, need = seen.read_text(encoding="utf-8").split()
            self.assertEqual(phase, "started")
            self.assertGreater(int(need), 17 << 30)
            # Off the pool (no hook) the step does nothing and passes.
            subprocess.run(["bash", "-e", "-c", free["run"].replace("/opt/cmux-disk-floor.sh", str(Path(tmp) / "absent"))],
                           env=env, check=True, capture_output=True)



TARGET_SCRIPT = ROOT / "scripts" / "ci" / "cmux-tui-test-target.sh"
# A fake df: the target's disk shows FREE_KIB_WITH_TARGET while cmux-tui/target exists, FREE_KIB_WITHOUT after.
FAKE_DF = """#!/usr/bin/env bash
path="${@: -1}"
if [[ -d "$FAKE_REPO/cmux-tui/target" ]]; then kib="$FREE_KIB_WITH_TARGET"; else kib="$FREE_KIB_WITHOUT"; fi
[[ "$path" == "$FAKE_REPO"* ]] || kib="$FREE_KIB_TMP"
echo "Filesystem 1024-blocks Used Available Capacity Mounted"
echo "fake 999999999 1 $kib 1% /"
"""
GIB = 1024 * 1024


class DaemonTestsDiskFloorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is DaemonTestsDiskFloorTests:
            _ensure_fork_pool()

    """Run 45737327859 (2026-11-26): a reused pool workspace ran out of disk 14 min into the build."""

    def floor(self, with_target: int, without: int, tmp: int) -> tuple[subprocess.CompletedProcess, bool]:
        with tempfile.TemporaryDirectory() as tmpdir:
            repo = Path(tmpdir) / "repo"
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "scripts" / "ci" / "cmux-tui-test-target.sh").write_text(TARGET_SCRIPT.read_text(encoding="utf-8"))
            (repo / "cmux-tui" / "target" / "debug" / "incremental").mkdir(parents=True)
            (repo / "cmux-tui" / "rust-toolchain.toml").write_text("[toolchain]\n")
            bin_dir = Path(tmpdir) / "bin"
            bin_dir.mkdir()
            (bin_dir / "df").write_text(FAKE_DF)
            (bin_dir / "df").chmod(0o755)
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", FAKE_REPO=str(repo),
                       FREE_KIB_WITH_TARGET=str(with_target * GIB), FREE_KIB_WITHOUT=str(without * GIB),
                       FREE_KIB_TMP=str(tmp * GIB), TMPDIR=str(Path(tmpdir) / "elsewhere"),
                       GITHUB_ACTIONS="true", GITHUB_REPOSITORY="manaflow-ai/cmux")
            env.pop("CARGO_TARGET_DIR", None)
            result = subprocess.run(["bash", str(repo / "scripts" / "ci" / "cmux-tui-test-target.sh"), "floor"],
                                    env=env, capture_output=True, text=True, timeout=60)
            return result, (repo / "cmux-tui" / "target").is_dir()

    @_fork_case("DaemonTestsDiskFloorTests")
    def test_enough_disk_keeps_the_warm_target(self) -> None:
        result, kept = self.floor(with_target=80, without=80, tmp=80)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(kept)

    @_fork_case("DaemonTestsDiskFloorTests")
    def test_a_full_disk_drops_the_leftover_target_and_builds(self) -> None:
        result, kept = self.floor(with_target=3, without=60, tmp=80)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(kept, result.stdout)

    @_fork_case("DaemonTestsDiskFloorTests")
    def test_a_disk_still_full_after_cleaning_fails_fast(self) -> None:
        result, _ = self.floor(with_target=3, without=5, tmp=80)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("under the floor", result.stderr)

    @_fork_case("DaemonTestsDiskFloorTests")
    def test_the_job_runs_the_floor_before_any_cache_restore(self) -> None:
        names = [s.get("name") for s in jobs()["cmux-next-daemon-tests"]["steps"]]
        floor = names.index("Make room for the cargo build (disk floor)")
        self.assertLess(floor, names.index("Cache cargo build"))
        self.assertLess(floor, names.index("Restore the cargo build from the CI cache bucket"))
        self.assertIn("cmux-tui-test-target.sh floor", step(jobs()["cmux-next-daemon-tests"], names[floor])["run"])

    @_fork_case("DaemonTestsDiskFloorTests")
    def test_failed_restore_cannot_feed_or_publish_a_target(self) -> None:
        daemon = jobs()["cmux-next-daemon-tests"]
        restore = step(daemon, "Restore the cargo build from the CI cache bucket")
        self.assertEqual(restore.get("id"), "r2-restore")
        self.assertNotIn("continue-on-error", restore)
        # The implicit success() guard must stop consumption after a failed restore.
        for name in ("Whether the bucket's target landed", "Cache cargo build", "cargo test cmux_next_"):
            condition = step(daemon, name)["if"]
            for status in ("always()", "failure()", "cancelled()", "success()"):
                self.assertNotIn(status, condition, name)
        # A red test may still save a completed compile; a failed/skipped restore may not.
        condition = step(daemon, "Save the cargo build to the CI cache bucket")["if"]
        self.assertIn("steps.r2-restore.outcome == 'success'", condition)
        self.assertIn("!cancelled()", condition)
        self.assertNotIn("success()", condition)

    @_fork_case("DaemonTestsDiskFloorTests")
    def test_rust_cache_is_only_the_fallback_for_a_bucket_miss(self) -> None:
        # It ran first on every run, failed its own unpack and was set aside by the bucket's hit: 1.5 min a run.
        daemon = jobs()["cmux-next-daemon-tests"]
        names = [s.get("name") for s in daemon["steps"]]
        r2 = names.index("Restore the cargo build from the CI cache bucket")
        probe = next(i for i, s in enumerate(daemon["steps"]) if s.get("id") == "r2-target")
        cache = names.index("Cache cargo build")
        self.assertLess(r2, probe)
        self.assertLess(probe, cache)
        # The stable overlay builds the daemon gate with --profile fast-test. Any fingerprint in that profile
        # counts, including third-party-only output; an unrelated debug build cannot satisfy this job.
        self.assertIn("steps.r2-target.outputs.hit != 'true'", daemon["steps"][cache]["if"])
        for profiles, expected in (((), False), (("debug",), False), (("fast-test",), True),
                                   (("debug", "fast-test"), True)):
            with self.subTest(profiles=profiles), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                for profile in profiles:
                    (root / "cmux-tui" / "target" / profile / ".fingerprint" / "serde-fixture").mkdir(parents=True)
                output = root / "out"
                subprocess.run(["bash", "-e", "-c", daemon["steps"][probe]["run"]], cwd=root,
                               env=dict(os.environ, GITHUB_OUTPUT=str(output)), check=True, capture_output=True)
                self.assertEqual(output.read_text(encoding="utf-8").strip(), f"hit={str(expected).lower()}")



# A fake r2-cache.sh: FAKE_R2=hit unpacks a workspace build into the target, FAKE_R2=miss unpacks nothing.
FAKE_R2 = """#!/usr/bin/env bash
[[ "$1" == restore ]] || exit 0
[[ "$FAKE_R2" == hit ]] || exit 0
mkdir -p "$2/debug/.fingerprint/acpmux-r2" "$2/debug/.fingerprint/hyper-r2"
"""


class TestTargetRestoreTakesTheFullTarget(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is TestTargetRestoreTakesTheFullTarget:
            _ensure_fork_pool()

    """A rust-cache restore holds third-party output only; it must not hide the bucket's full target (job 140315082442)."""

    def restore(self, existing: list[str], r2: str) -> tuple[subprocess.CompletedProcess, list[str], list[str]]:
        with tempfile.TemporaryDirectory() as tmpdir:
            repo = Path(tmpdir) / "repo"
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "scripts" / "ci" / "cmux-tui-test-target.sh").write_text(TARGET_SCRIPT.read_text(encoding="utf-8"))
            (repo / "scripts" / "ci" / "r2-cache.sh").write_text(FAKE_R2)
            (repo / "scripts" / "ci" / "timeout.sh").write_text('shift; exec "$@"\n')
            (repo / "cmux-tui" / "rust-toolchain.toml").parent.mkdir(parents=True)
            (repo / "cmux-tui" / "rust-toolchain.toml").write_text("[toolchain]\n")
            for name in existing:
                (repo / "cmux-tui" / "target" / "debug" / ".fingerprint" / name).mkdir(parents=True)
            bin_dir = Path(tmpdir) / "bin"
            bin_dir.mkdir()
            (bin_dir / "df").write_text(FAKE_DF)
            (bin_dir / "df").chmod(0o755)
            (Path(tmpdir) / "elsewhere").mkdir()
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", FAKE_REPO=str(repo), FAKE_R2=r2,
                       FREE_KIB_WITH_TARGET=str(80 * GIB), FREE_KIB_WITHOUT=str(80 * GIB), FREE_KIB_TMP=str(80 * GIB),
                       TMPDIR=str(Path(tmpdir) / "elsewhere"), GITHUB_ACTIONS="true", GITHUB_REPOSITORY="manaflow-ai/cmux")
            env.pop("CARGO_TARGET_DIR", None)
            result = subprocess.run(["bash", str(repo / "scripts" / "ci" / "cmux-tui-test-target.sh"), "restore"],
                                    env=env, capture_output=True, text=True, timeout=60)
            fingerprints = repo / "cmux-tui" / "target" / "debug" / ".fingerprint"
            left = sorted(p.name for p in fingerprints.iterdir()) if fingerprints.is_dir() else []
            siblings = sorted(p.name for p in (repo / "cmux-tui").iterdir())
            return result, left, siblings

    @_fork_case("TestTargetRestoreTakesTheFullTarget")
    def test_a_third_party_only_target_gives_way_to_a_hit(self) -> None:
        result, left, siblings = self.restore(["hyper-rc"], "hit")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(left, ["acpmux-r2", "hyper-r2"], result.stdout)
        self.assertEqual(siblings, ["rust-toolchain.toml", "target"], "the set-aside target is removed")

    @_fork_case("TestTargetRestoreTakesTheFullTarget")
    def test_a_miss_puts_the_third_party_output_back(self) -> None:
        result, left, siblings = self.restore(["hyper-rc"], "miss")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(left, ["hyper-rc"], result.stdout)
        self.assertEqual(siblings, ["rust-toolchain.toml", "target"])

    @_fork_case("TestTargetRestoreTakesTheFullTarget")
    def test_a_workspace_build_is_kept(self) -> None:
        result, left, _ = self.restore(["acpmux-kept", "hyper-kept"], "hit")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(left, ["acpmux-kept", "hyper-kept"], result.stdout)
        self.assertIn("already holds a workspace build", result.stdout)

    @_fork_case("TestTargetRestoreTakesTheFullTarget")
    def test_an_empty_workspace_takes_the_hit(self) -> None:
        result, left, _ = self.restore([], "hit")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(left, ["acpmux-r2", "hyper-r2"], result.stdout)


class TestTargetSave(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if cls is TestTargetSave:
            _ensure_fork_pool()

    @_fork_case("TestTargetSave")
    def test_a_timed_out_acpmux_prewarm_still_saves_the_daemon_target(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            repo = Path(tmpdir)
            ci = repo / "scripts" / "ci"
            ci.mkdir(parents=True)
            (ci / TARGET_SCRIPT.name).write_text(TARGET_SCRIPT.read_text(encoding="utf-8"))
            (ci / "zig-tarballs.sha256").touch()
            (ci / "timeout.sh").write_text(
                'if [[ "$1" == --kill-after=10 && "$2" == 540 && "$3" == cargo ]]; then exit 124; fi\n'
                '[[ "$1" == 900 ]] || exit 2\n'
                'shift; exec "$@"\n'
            )
            (ci / "r2-cache.sh").write_text(
                '[[ "$1" == save && -f "$2/debug/.fingerprint/cmux-tui-test" ]] || exit 1\n'
                'echo "uploaded daemon target"\n'
            )
            (repo / "scripts" / "blacksmith-testbox-source-mtimes.py").write_text("pass\n")
            fingerprints = repo / "cmux-tui" / "target" / "debug" / ".fingerprint"
            fingerprints.mkdir(parents=True)
            (fingerprints / "cmux-tui-test").touch()
            (repo / "cmux-tui" / "rust-toolchain.toml").write_text("[toolchain]\n")
            bin_dir = repo / "bin"
            bin_dir.mkdir()
            for name, command in (("curl", "exit 22"), ("cargo", "exit 99")):
                stub = bin_dir / name
                stub.write_text(f"#!/usr/bin/env bash\n{command}\n")
                stub.chmod(0o755)
            env = dict(
                os.environ,
                PATH=f"{bin_dir}:{os.environ['PATH']}",
                CARGO_TARGET_DIR="",
                GITHUB_ACTIONS="true",
                GITHUB_REPOSITORY="manaflow-ai/cmux",
                GITHUB_EVENT_NAME="push",
                GITHUB_REF="refs/heads/feat-cmux-next",
                CMUX_TUI_TEST_TARGET_MARK=str(repo / "mark"),
            )
            (repo / "mark").write_text("    Finished `test` profile [unoptimized + debuginfo] target(s) in 9m 01s\n")
            result = subprocess.run(
                ["bash", str(ci / TARGET_SCRIPT.name), "save"],
                env=env, capture_output=True, text=True, timeout=30,
            )

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("cargo build -p acpmux ended with status 124", result.stdout)
        self.assertIn("uploaded daemon target", result.stdout)


_FORK_CLASSES.update({
    "DaemonTestsGateTests": DaemonTestsGateTests,
    "DaemonTestsDiskFloorTests": DaemonTestsDiskFloorTests,
    "TestTargetRestoreTakesTheFullTarget": TestTargetRestoreTakesTheFullTarget,
    "TestTargetSave": TestTargetSave,
})


class SharedBuildMark(unittest.TestCase):
    """cmux-next-base-linux.yml saves this step's build for later runs, and cmux-tui-test-target.sh saves only a whole
    one: it reads the step's cargo log. A build cut mid-compile was saved on 2026-12-25 and every leg built on it."""

    def step(self, cargo: str) -> str:
        import tomllib
        run = tomllib.loads((ROOT / "ci" / "steps.toml").read_text())["step"]["cmux-next-daemon-tests"]["run"]
        with tempfile.TemporaryDirectory() as folder:
            repo = Path(folder)
            (repo / "cmux-tui").mkdir()
            (repo / "cmux-tui" / "rust-toolchain.toml").write_text('channel = "1"\n')
            stubs = {"scripts/ci/cmux-next-daemon-test-packages.sh": "echo -p acpmux --lib", "scripts/ci/cargo-mem-jobs.sh": "echo 1",
                     "scripts/ci/cmux-tui-test-target.sh": "true", "bin/rustup": "true", "bin/cargo": cargo}
            for name, body in stubs.items():
                (repo / name).parent.mkdir(parents=True, exist_ok=True)
                (repo / name).write_text(f"#!/bin/bash\n{body}\n")
                (repo / name).chmod(0o755)
            mark = repo / "mark"
            env = {**os.environ, "PATH": f"{repo / 'bin'}:{os.environ['PATH']}", "CMUX_TUI_TEST_TARGET_MARK": str(mark)}
            subprocess.run(["bash", "-c", run], cwd=repo, env=env, capture_output=True, timeout=60)
            return mark.read_text()

    def test_the_mark_is_the_builds_own_log(self) -> None:
        finished = "    Finished `test` profile [unoptimized] target(s) in 1s"
        self.assertIn(finished, self.step(f"echo '{finished}'; echo 'test result: ok. 3 passed'"))
        cut = self.step("echo '   Compiling acpmux v0.1.0'; kill -KILL $PPID; sleep 1")
        self.assertIn("Compiling acpmux", cut)
        self.assertNotIn("Finished", cut)


if __name__ == "__main__":
    unittest.main()
