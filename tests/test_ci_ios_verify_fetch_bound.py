#!/usr/bin/env python3
"""ios_verify reads a step's artifact for as long as bytes arrive, says why when it cannot, and never drops the post.

cmux#62161: a read with no bound hung the post. cmux#66163 (2026-11-29): a fixed 240 s bound cut a 500+ MB read that
was moving, the screens went silently missing, and then `gh pr view` died of SIGPIPE (-13) and lost the result."""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]


def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4


def evidence(names: list[str]) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        for n in names:
            zf.writestr(n, b"x")
    return buf.getvalue()


class FetchReadTest(unittest.TestCase):
    _RUNNER = (
        "import json, sys\n"
        "from pathlib import Path\n"
        "sys.path.insert(0, sys.argv[1])\n"
        "import ios_verify\n"
        "ios_verify.FETCH_POLL_S = 0.05\n"
        "ios_verify.FETCH_RETRY_WAIT_S = 0.25\n"
        "tries = int(sys.argv[6])\n"
        "if tries > 0:\n"
        "    ios_verify.FETCH_TRIES = tries\n"
        "dest = Path(sys.argv[3])\n"
        "got, why = ios_verify.fetch_read(sys.argv[2], dest, timeout=int(sys.argv[4]), stall=int(sys.argv[5]))\n"
        "entries = sorted(p.name for p in dest.iterdir()) if dest.exists() else []\n"
        "print(json.dumps({'names': sorted(p.name for p in got), 'why': why, 'entries': entries}))\n"
    )

    @classmethod
    def _exec_case(cls, prepared):
        name, case_dir, bin_dir, step_id, dest, timeout, stall, tries, stamps = prepared
        env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "PYTHONDONTWRITEBYTECODE": "1"}
        proc = subprocess.run(
            [sys.executable, "-c", cls._RUNNER, str(ROOT / "scripts" / "ci"), step_id, str(dest),
             str(timeout), str(stall), str(tries)],
            env=env, capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL,
        )
        if proc.returncode != 0:
            raise RuntimeError(f"{name} failed (rc={proc.returncode}): {proc.stdout}\n{proc.stderr}")
        payload = json.loads(proc.stdout.splitlines()[-1])
        stamps_vals = [float(x) for x in stamps.read_text().split()] if stamps is not None and stamps.exists() else []
        return name, (payload["names"], payload["why"], payload["entries"], stamps_vals)

    @classmethod
    def setUpClass(cls) -> None:
        base_dir = Path(tempfile.mkdtemp(prefix="ios-verify-fetch-"))
        cls.addClassCleanup(shutil.rmtree, base_dir, True)
        # Pre-write every executable `cmux-ci` stub and fixture zip on the main thread before spawning workers.
        prepared = []

        def add_case(name: str, step_id: str, script_fn, *, zip_files: list[str] | None = None,
                     timeout: float = 60, stall: float = 1, tries: int = 0, track_stamps: bool = False):
            case_dir = base_dir / name
            bin_dir = case_dir / "bin"
            bin_dir.mkdir(parents=True)
            if zip_files is not None:
                (case_dir / "z.zip").write_bytes(evidence(zip_files))
            stamps = (case_dir / "stamps") if track_stamps else None
            exe = bin_dir / "cmux-ci"
            exe.write_text("#!/usr/bin/env bash\n" + script_fn(case_dir, stamps))
            exe.chmod(0o755)
            prepared.append((name, case_dir, bin_dir, step_id, case_dir / step_id, timeout, stall, tries, stamps))

        # Order longest cases first so all 7 overlap cleanly even on 2-CPU cgroup-throttled runners.
        add_case(
            "slow_moving", "s1",
            lambda d, _: ('d=$(dirname "$3"); for i in 1 2 3 4; do echo -n x >> "$d/.fleet-download-t"; sleep 0.35; done\n'
                          f'rm "$d/.fleet-download-t"; cp {d}/z.zip "$3"\n'),
            zip_files=["a-attachments/one.png", "ui-video-small.mp4", "build.log"],
            timeout=60, stall=1,
        )
        add_case(
            "retry_outage", "s7",
            lambda _d, s: f'date +%s.%N >> {s}; echo "controller unavailable (infra)" >&2; exit 69\n',
            timeout=60, stall=5, track_stamps=True,
        )
        add_case(
            "retry_stalls", "s6",
            lambda d, _: (f'n={d}/tries; echo x >> "$n"; [[ $(wc -l < "$n") -ge 2 ]] || '
                          '{ echo "controller unavailable (infra)" >&2; exit 69; }\n'
                          'echo -n abc > "$(dirname "$3")/.fleet-download-t"; sleep 30\n'),
            timeout=60, stall=1, tries=2,
        )
        add_case(
            "stalled", "s2",
            lambda _d, _: 'echo -n abc > "$(dirname "$3")/.fleet-download-t"; sleep 30\n',
            timeout=60, stall=1,
        )
        add_case(
            "ceiling", "s3",
            lambda _d, _: 'd=$(dirname "$3"); while :; do echo -n x >> "$d/.fleet-download-t"; sleep 0.1; done\n',
            timeout=1, stall=30,
        )
        add_case(
            "retry_succeeds", "s5",
            lambda d, _: (f'n={d}/tries; echo x >> "$n"; [[ $(wc -l < "$n") -ge 2 ]] || '
                          '{ echo "controller HTTP 503" >&2; exit 69; }\n'
                          f'cp {d}/z.zip "$3"\n'),
            zip_files=["one.png"],
            timeout=60, stall=5,
        )
        add_case(
            "failed_read", "s4",
            lambda _d, _: 'echo "cmux-ci: controller HTTP 503: the controller is starting; retry" >&2; exit 69\n',
            timeout=10, stall=5, tries=1,
        )

        cls._cases = {}
        workers = min(len(prepared), max(7, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for name, outcome in pool.map(cls._exec_case, prepared):
                cls._cases[name] = outcome

    def test_a_slow_read_that_keeps_moving_is_not_cut(self) -> None:
        # 2.4 s of steady bytes against a 1 s stall bound: the old fixed bound would have cut it.
        names, why, _entries, _stamps = self._cases["slow_moving"]
        self.assertIsNone(why)
        self.assertEqual(names, ["one.png", "ui-video-small.mp4"])

    def test_a_stalled_read_stops_and_says_why(self) -> None:
        names, why, entries, _stamps = self._cases["stalled"]
        self.assertEqual(names, [])
        self.assertIn("no byte for 1 s", why)
        self.assertEqual(entries, [])

    def test_the_ceiling_still_holds(self) -> None:
        names, why, _entries, _stamps = self._cases["ceiling"]
        self.assertEqual(names, [])
        self.assertIn("still reading after 1 s", why)

    def test_a_failed_read_says_its_error(self) -> None:
        names, why, _entries, _stamps = self._cases["failed_read"]
        self.assertEqual(names, [])
        self.assertIn("exited 69", why)
        self.assertIn("HTTP 503", why)

    def test_a_read_the_client_gave_up_on_is_tried_again(self) -> None:
        names, why, _entries, _stamps = self._cases["retry_succeeds"]
        self.assertIsNone(why)
        self.assertEqual(names, ["one.png"])

    def test_a_retry_that_stalls_keeps_the_first_error(self) -> None:
        names, why, _entries, _stamps = self._cases["retry_stalls"]
        self.assertEqual(names, [])
        self.assertIn("controller unavailable (infra)", why)
        self.assertIn("read again: no byte for 1 s", why)

    def test_a_retry_waits_out_a_short_outage(self) -> None:
        _names, why, _entries, t = self._cases["retry_outage"]
        self.assertEqual(len(t), 3)
        self.assertGreaterEqual(t[1] - t[0], 0.22)
        self.assertGreaterEqual(t[2] - t[1], 0.45)  # the wait grows with each try
        self.assertIn("controller unavailable", why)

    def test_the_defaults_are_progress_bounds(self) -> None:
        self.assertGreaterEqual(ios_verify.FETCH_TIMEOUT_S, 1800)
        self.assertLess(ios_verify.FETCH_STALL_S, ios_verify.FETCH_TIMEOUT_S)


class UnreadInSummaryTest(unittest.TestCase):
    def test_summary_names_the_unread_step_and_the_rerun(self) -> None:
        rec = {"head_sha": "a" * 40, "verdict": "pass", "selection": {"flows": []}, "timing": {}, "runs": [],
               "captures": [], "baseline": None,
               "unread": [{"what": "step s1 (sim 1/1: test)", "why": "no byte for 180 s at 12.0 MB",
                           "rerun": "python3 scripts/ci/ios_verify.py --pr 1 --from-step s1"}]}
        md = ios_verify.summary_md(rec)
        self.assertIn("Screens not read from step s1", md)
        self.assertIn("--from-step s1", md)


class SlimTest(unittest.TestCase):
    def test_test_steps_ask_for_slim_only_when_the_head_takes_it(self) -> None:
        sel = {"ios": True, "flows": [], "kit": [], "ui": ["AppReviewGateUITests"]}
        with mock.patch.object(ios_verify.select_flows, "sim_args", return_value=["test ui=AppReviewGateUITests"]):
            self.assertEqual(ios_verify.plan(sel, [], ["w"], "never", slim=True)[0]["args"],
                             ["test", "ui=AppReviewGateUITests", "video", "slim"])
            self.assertEqual(ios_verify.plan(sel, [], ["w"], "never")[0]["args"],
                             ["test", "ui=AppReviewGateUITests", "video"])

    def test_this_trees_sim_script_takes_slim(self) -> None:
        self.assertIn("slim) ui_slim=1", (ROOT / ios_verify.SIM_SCRIPT).read_text())

    def test_a_step_run_without_slim_still_counts_for_from_step(self) -> None:
        step = {"name": "sim 1/1", "mode": "test", "worker": None, "args": ["test", "ui=X", "video", "slim"]}
        job = {"ref": "h" * 40, "script": ios_verify.SIM_SCRIPT, "args": ["test", "ui=X", "video"], "state": "done",
               "exit_code": 0}
        with mock.patch.object(ios_verify, "run_bounded",
                               return_value=subprocess.CompletedProcess([], 0, json.dumps(job), "")):
            got = ios_verify.finished_step(step, "h" * 40, ["abc"])
        self.assertEqual(got["result"], "pass")


class GhRetryTest(unittest.TestCase):
    def test_a_gh_call_killed_by_sigpipe_is_tried_again(self) -> None:
        answers = [subprocess.CompletedProcess([], -13, "", ""), subprocess.CompletedProcess([], 0, "{}", "")]
        with mock.patch.object(ios_verify.subprocess, "run", side_effect=answers) as run, \
                mock.patch.object(ios_verify, "GH_BACKOFF_S", 0):
            self.assertEqual(ios_verify.sh("gh", "pr", "view"), "{}")
        self.assertEqual(run.call_count, 2)

    def test_a_real_gh_error_is_not_retried(self) -> None:
        answers = [subprocess.CompletedProcess([], 1, "", "no pull requests found")]
        with mock.patch.object(ios_verify.subprocess, "run", side_effect=answers) as run, \
                self.assertRaises(SystemExit):
            ios_verify.sh("gh", "pr", "view")
        self.assertEqual(run.call_count, 1)


class SpoolTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        sp = mock.patch.object(ios_verify, "SPOOL", self.tmp / "spool")
        sp.start()
        self.addCleanup(sp.stop)

    def test_a_failed_post_is_kept_and_posted_by_the_next_run(self) -> None:
        d = ios_verify.spool("o/r", 7, "c" * 40, {"verdict": "pass"}, "the body")
        posted = []

        def ok(repo, number, head, record, body, work):
            posted.append((repo, number, head, body))
            return True

        def broken(*a):
            raise SystemExit("ios verify: gh pr comment failed (-13): ")

        with mock.patch.object(ios_verify, "post_proof", broken):
            ios_verify.flush_spool()
        self.assertTrue((d / "post.json").is_file(), "a post that failed again stays kept")
        with mock.patch.object(ios_verify, "post_proof", ok):
            ios_verify.flush_spool()
        self.assertEqual(posted, [("o/r", 7, "c" * 40, "the body")])
        self.assertFalse(d.exists())


class PostTokenTest(unittest.TestCase):
    """The CI pool's tokens are read-only: every automatic post was refused (run 46250069353, addComment)."""

    def test_the_writes_go_out_on_the_post_token_and_reads_do_not(self) -> None:
        calls = []

        def run(cmd, **kw):
            calls.append((list(cmd[1:3]), (kw.get("env") or {}).get("GH_TOKEN")))
            out = json.dumps({"headRefOid": "h" * 40, "body": ""}) if list(cmd[1:3]) == ["pr", "view"] else ""
            return subprocess.CompletedProcess(cmd, 0, out, "")

        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.dict(os.environ, {"GH_TOKEN": "read", "CMUX_IOS_VERIFY_POST_TOKEN": "write"}), \
                mock.patch.object(ios_verify.subprocess, "run", side_effect=run):
            ios_verify.post_proof("o/r", 7, "h" * 40, {"verdict": "pass", "captures": []}, "body", Path(tmp))
        writes = [tok for verb, tok in calls if verb[1] in ("comment", "edit")]
        reads = [tok for verb, tok in calls if verb[1] == "view"]
        self.assertTrue(writes)
        self.assertEqual(set(writes), {"write"})
        self.assertNotIn("write", reads)

    def test_the_heads_scripts_never_see_the_post_token(self) -> None:
        self.assertIn("CMUX_IOS_VERIFY_POST_TOKEN", ios_verify.SCRUBBED)

    def test_the_workflow_hands_a_cmux_bot_write_token_to_the_post(self) -> None:
        wf = (ROOT / ".github/workflows/cmux-next-ios-verify-auto.yml").read_text()
        mint = wf.split("- name: Mint the cmux-bot post token", 1)[1].split("- name:", 1)[0]
        self.assertIn("CMUX_BOT_APP_ID", mint)
        self.assertIn("permission-issues: write", mint)
        self.assertIn("permission-pull-requests: write", mint)
        step = wf.split("- name: Run cmux ios verify and post the record", 1)[1].split("\n      - name:", 1)[0]
        self.assertIn("CMUX_IOS_VERIFY_POST_TOKEN: ${{ steps.post-token.outputs.token }}", step)


if __name__ == "__main__":
    unittest.main()
