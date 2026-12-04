#!/usr/bin/env python3
"""scripts/ios-live/ios-live keeps one owner name across separate shells.

Regression: with IOS_LIVE_OWNER unset and no session id the client named the owner after $PPID, which
is a new shell on every agent tool call, so the slot taken in one call was not yours in the next. Each
call here runs in its own bash (its own $PPID), with a fake `reach` that runs host.sh locally. The client and
host.sh run from a scratch repo whose commit is in the fake host's fleet mirror, as the host reads host.sh from git.
"""
from __future__ import annotations

import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "scripts" / "ios-live"
SESSION_VARS = ("IOS_LIVE_REPO_URL", "IOS_LIVE_OWNER", "CLAUDE_CODE_SESSION_ID", "CLAUDE_SESSION_ID", "CODEX_THREAD_ID",
                "CODEX_SESSION_ID", "IOS_LIVE_HOST", "IOS_LIVE_AT", "IOS_LIVE_MIN_FREE_GIB")


class IosLiveLeaseOwner(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-live-owner-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        self.host_home = self.tmp / "host-home"
        self.host_home.mkdir()
        reach = bin_dir / "reach"
        # reach HOST CMD: run CMD here, as if on the host, with the host's own HOME and fleet mirror.
        reach.write_text('#!/usr/bin/env bash\nshift\n'
                         'HOME="$FAKE_HOST_HOME" CMUX_CI_STEP_GLAEDA_MIRROR_DIR="$FAKE_MIRROR_DIR" exec bash -c "$*"\n')
        reach.chmod(0o755)
        # df -g as macOS prints it, FAKE_DF_FREE GiB free (default 400): the Data floor reads it, never this Mac's disk.
        (bin_dir / "df").write_text(
            '#!/usr/bin/env bash\n[[ "$1" == -g ]] || exit 1\nfree="${FAKE_DF_FREE:-400}"\n'
            'echo "Filesystem 1G-blocks Used Available Capacity Mounted on"\n'
            'echo "/dev/disk3s5 500 $((500 - free)) $free 90% /System/Volumes/Data"\n')
        (bin_dir / "df").chmod(0o755)
        # This checkout's ios-live and host.sh, committed in a scratch repo and in the host's fleet mirror.
        repo = self.tmp / "repo"
        shutil.copytree(SRC, repo / "scripts" / "ios-live")
        # The step a slot's test run runs: says it started, waits for FAKE_STEP_GO when set, exits FAKE_STEP_RC.
        (repo / "scripts" / "ci").mkdir(parents=True)
        (repo / "scripts" / "ci" / "cmux-next-ios-sim.sh").write_text(
            '#!/usr/bin/env bash\necho "fake step: $*"\n[[ -z "${FAKE_STEP_STARTED:-}" ]] || : >"$FAKE_STEP_STARTED"\n'
            'while [[ -n "${FAKE_STEP_GO:-}" && ! -e "$FAKE_STEP_GO" && -d "${FAKE_STEP_GO%/*}" ]]; do sleep 0.1; done\n'
            'exit "${FAKE_STEP_RC:-0}"\n')
        genv = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                    GIT_COMMITTER_EMAIL="t@t", GIT_CONFIG_NOSYSTEM="1")
        mirror = self.tmp / "fleet-git" / "cmux.git"
        for cmd in (["init", "-q", "-b", "feat-cmux-next", str(repo)], ["-C", str(repo), "add", "-A"],
                    ["-C", str(repo), "commit", "-q", "-m", "ios-live"]):
            subprocess.run(["git", *cmd], check=True, capture_output=True, env=genv)
        git_fixture_env.clone_repo(repo, mirror, "--mirror", env=genv)
        for cmd in (["-C", str(repo), "remote", "add", "origin", str(mirror)],
                    ["-C", str(repo), "fetch", "-q", "origin"]):
            subprocess.run(["git", *cmd], check=True, capture_output=True, env=genv)
        self.client = repo / "scripts" / "ios-live" / "ios-live"
        self.env = {k: v for k, v in os.environ.items() if k not in SESSION_VARS}
        self.env.update(PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}", FAKE_HOST_HOME=str(self.host_home),
                        FAKE_MIRROR_DIR=str(mirror.parent), IOS_LIVE_REPO_URL="file:///nonexistent",
                        XDG_CACHE_HOME=str(self.tmp / "cache"), IOS_LIVE_HOSTS="fakehost",
                        IOS_LIVE_SLOTS_PER_HOST="3",
                        # No launchd supervisor: on a Mac, slot-take would load one for the scratch host's HOME.
                        IOS_LIVE_SUPERVISE="0")
        self.checkouts = {}
        for name in ("a", "b"):
            d = self.tmp / f"checkout-{name}"
            d.mkdir()
            subprocess.run(["git", "init", "-q", str(d)], check=True)
            self.checkouts[name] = d

    def call(self, checkout: str, *args: str, **extra: str) -> subprocess.CompletedProcess:
        # A fresh bash per call, so $PPID differs on every one, as in an agent's separate tool calls.
        env = dict(self.env, **extra)
        return subprocess.run(["bash", "-c", '"$0" "$@"', str(self.client), *args], cwd=self.checkouts[checkout],
                              env=env, capture_output=True, text=True, timeout=60)

    def ok(self, checkout: str, *args: str, **extra: str) -> str:
        r = self.call(checkout, *args, **extra)
        self.assertEqual(r.returncode, 0, f"ios-live {' '.join(args)}: {r.stdout}\n{r.stderr}")
        return r.stdout.strip()

    def test_lease_survives_separate_shells_without_owner(self) -> None:
        first = self.ok("a", "whoami")
        self.assertEqual(self.ok("a", "whoami"), first)
        self.assertEqual(self.ok("a", "lease", "take").splitlines()[-1], "fakehost/1")
        # A second shell renews the same slot rather than taking another, and beats it as its holder.
        self.assertEqual(self.ok("a", "lease", "take").splitlines()[-1], "fakehost/1")
        self.ok("a", "lease", "beat")
        # Another checkout is another owner: it gets the next slot and cannot beat the first.
        self.assertNotEqual(self.ok("b", "whoami"), first)
        self.assertEqual(self.ok("b", "lease", "take").splitlines()[-1], "fakehost/2")
        held = self.ok("a", "slots")
        self.assertIn(f"fakehost/1\tnot up\t{first} until", held)
        self.assertNotEqual(self.call("b", "lease", "beat", IOS_LIVE_AT="fakehost/1").returncode, 0)

    def test_session_id_and_override(self) -> None:
        a = self.ok("a", "whoami", CLAUDE_CODE_SESSION_ID="sess-1")
        self.assertTrue(a.endswith("/sess-1/checkout-a"), a)
        b = self.ok("b", "whoami", CLAUDE_CODE_SESSION_ID="sess-1")
        self.assertNotEqual(a, b)  # helpers of one session in two checkouts stay apart
        self.assertEqual(self.ok("a", "whoami", CODEX_THREAD_ID="t-9").split("/")[1], "t-9")
        self.assertEqual(self.ok("a", "whoami", IOS_LIVE_OWNER="me/x"), "me/x")

    def test_slots_per_host_spec(self) -> None:
        # HOST=N gives that host its own count; host.sh keeps it in host.conf for the launchd supervisor.
        spec = dict(IOS_LIVE_SLOTS_PER_HOST="otherhost=5,fakehost=1")
        self.assertEqual(self.ok("a", "lease", "take", **spec).splitlines()[-1], "fakehost/1")
        r = self.call("b", "lease", "take", **spec)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("every slot is held", r.stderr)
        conf = (self.host_home / "ios-live" / "host.conf").read_text()
        self.assertEqual(conf.splitlines()[0], "slots=1")
        # *=N is the fallback for an unnamed host.
        self.assertEqual(self.ok("b", "lease", "take", IOS_LIVE_SLOTS_PER_HOST="*=2").splitlines()[-1], "fakehost/2")
        bad = self.call("a", "slots", IOS_LIVE_SLOTS_PER_HOST="fakehost=x")
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("bad IOS_LIVE_SLOTS_PER_HOST", bad.stderr)

    def test_data_floor_sends_a_take_to_the_next_host(self) -> None:
        # aws-m4pro-7, 2026-12-04: its slots filled its Data volume. Two hosts, each its own HOME and its own `df -g`:
        # under IOS_LIVE_MIN_FREE_GIB (default 40) a host takes no new slot, so the take goes on to the next host and
        # says why; the holder there still renews hers, and her `ios-live test` stops with the reason, exit 3.
        # Here the fake reach gives each host its own FAKE_DF_FREE, from FAKE_HOSTS/HOST.free.
        hosts = self.tmp / "hosts"
        hosts.mkdir()
        bin_dir = self.tmp / "bin"
        (bin_dir / "reach").write_text(
            '#!/usr/bin/env bash\nh="$1"; shift\nmkdir -p "$FAKE_HOSTS/$h"\n'
            'HOME="$FAKE_HOSTS/$h" FAKE_DF_FREE="$(cat "$FAKE_HOSTS/$h.free" 2>/dev/null || echo 400)" '
            'CMUX_CI_STEP_GLAEDA_MIRROR_DIR="$FAKE_MIRROR_DIR" exec bash -c "$*"\n')
        env = dict(FAKE_HOSTS=str(hosts), IOS_LIVE_HOSTS="full,roomy")
        self.assertEqual(self.ok("a", "lease", "take", **env).splitlines()[-1], "full/1")
        (hosts / "full.free").write_text("12\n")
        r = self.call("b", "lease", "take", **env)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip().splitlines()[-1], "roomy/1")
        self.assertIn("ios-live: full: Data 12 GiB free, under the 40 GiB floor; no new slot here", r.stderr)
        self.assertNotIn("every slot is held", r.stderr)
        # The holder on the full host renews her slot there, and her test run is refused with the reason.
        self.assertEqual(self.ok("a", "lease", "take", **env).splitlines()[-1], "full/1")
        r = self.call("a", "test", "--ref", "0" * 40, "test", **env)
        self.assertEqual(r.returncode, 3, f"{r.stdout}\n{r.stderr}")
        self.assertIn("ios-live: full: Data 12 GiB free, under the 40 GiB floor; no test run here", r.stderr)
        self.assertFalse((hosts / "full" / "ios-live" / "slots" / "1" / "tests").exists())
        # The client passes IOS_LIVE_MIN_FREE_GIB to the host, which keeps it in host.conf for its supervisor.
        r = self.call("b", "lease", "take", IOS_LIVE_OWNER="c/x", IOS_LIVE_MIN_FREE_GIB="10", **env)
        self.assertEqual(r.stdout.strip().splitlines()[-1], "full/2", r.stderr)
        self.assertIn("min_free_gib=10", (hosts / "full" / "ios-live" / "host.conf").read_text().split())
        # That caller's lower floor does not carry over: the holder's next test run, with no floor of its own, is still
        # held to the default 40 (one host command, so no take rewrites host.conf first)...
        r = self.call("a", "test", "--ref", "0" * 40, "test", **env)
        self.assertEqual(r.returncode, 3, f"another caller's floor in host.conf decided this run:\n{r.stdout}\n{r.stderr}")
        self.assertFalse((hosts / "full" / "ios-live" / "slots" / "1" / "tests").exists())
        # ...and so is the next new take.
        r = self.call("b", "lease", "take", IOS_LIVE_OWNER="d/x", **env)
        self.assertEqual(r.stdout.strip().splitlines()[-1], "roomy/2", r.stderr)
        self.assertIn("ios-live: full: Data 12 GiB free, under the 40 GiB floor; no new slot here", r.stderr)

    # A slot test run that ends with no result. aws-m4pro-1, 2026-12-04: its Data volume reached 0 bytes free, the run
    # died, and writing tests/ID/rc failed too ("No space left on device"), so `ios-live test` polled for 30-60 min. Each
    # of these hung the client before (or read a run that never tested as a test result); now the client stops with
    # "died without a result", exit 3 (no verdict: `cmux ios verify` sends the shard to the fleet).
    def start_test(self, **extra: str) -> tuple[subprocess.Popen, Path]:
        sha = subprocess.run(["git", "-C", str(self.tmp / "repo"), "rev-parse", "HEAD"], check=True,
                             capture_output=True, text=True).stdout.strip()
        self.assertEqual(self.ok("a", "lease", "take").splitlines()[-1], "fakehost/1")
        env = dict(self.env, IOS_LIVE_TEST_POLL="0.2", FAKE_STEP_STARTED=str(self.tmp / "started"),
                   FAKE_STEP_GO=str(self.tmp / "go"), **extra)
        client = subprocess.Popen(["bash", "-c", '"$0" "$@"', str(self.client), "test", "--ref", extra.pop("REF", sha),
                                   "test"], cwd=self.checkouts["a"], env=env, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True, start_new_session=True)
        self.addCleanup(lambda: (self.tmp / "go").touch())  # a step left waiting ends with the test
        self.addCleanup(self.stop_client, client)
        return client, self.host_home / "ios-live" / "slots" / "1" / "tests"

    def wait_started(self, client: subprocess.Popen) -> None:
        for _ in range(300):
            if (self.tmp / "started").exists():
                return
            self.assertIsNone(client.poll(), "the client ended before the step started")
            time.sleep(0.1)
        self.fail("the slot's test step never started")

    @staticmethod
    def stop_client(client: subprocess.Popen) -> None:
        try:
            os.killpg(client.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        client.communicate()

    def finish(self, client: subprocess.Popen) -> tuple[int, str, str]:
        try:
            out, err = client.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            self.stop_client(client)
            out, err = "", ""
            self.fail(f"`ios-live test` still polled 30 s after its run ended with no result:\n{out}\n{err}")
        return client.returncode, out, err

    def test_a_run_whose_process_is_gone_without_an_rc_ends_the_poll(self) -> None:
        client, tests = self.start_test()
        self.wait_started(client)
        # The run's own process (killed, a reboot): its pid is gone and it wrote no rc.
        # The run is the top one of its processes (its step's subshell shows the same command line).
        ps = subprocess.run(["ps", "-axww", "-o", "pid=,ppid=,command="], capture_output=True, text=True).stdout
        mine = {int(f[0]): int(f[1]) for f in (line.split(None, 2) for line in ps.splitlines())
                if len(f) == 3 and "_test-run" in f[2] and str(tests) in f[2]}
        runs = [pid for pid, ppid in mine.items() if ppid not in mine]
        self.assertEqual(len(runs), 1, mine)
        os.kill(runs[0], signal.SIGKILL)
        rc, out, err = self.finish(client)
        self.assertEqual(rc, 3, f"{out}\n{err}")
        self.assertIn("ios-live: the test run on fakehost/1 died without a result (", err)
        self.assertNotRegex(out, r"ios-live: test \S+ exit ")
        self.assertFalse(any((d / "rc").exists() for d in tests.iterdir()))

    @unittest.skipIf(hasattr(os, "geteuid") and os.geteuid() == 0, "root writes into a read-only folder")
    def test_a_run_that_cannot_write_its_rc_ends_the_poll(self) -> None:
        client, tests = self.start_test()
        self.wait_started(client)
        # The step ends, but its run cannot create rc there: the aws-m4pro-1 ENOSPC, as a folder that takes no new file.
        (run,) = list(tests.iterdir())
        run.chmod(0o555)
        self.addCleanup(run.chmod, 0o755)
        (self.tmp / "go").touch()
        rc, out, err = self.finish(client)
        self.assertEqual(rc, 3, f"{out}\n{err}")
        self.assertIn("ios-live: the test run on fakehost/1 died without a result (ios-live: could not write ", err)
        self.assertNotRegex(out, r"ios-live: test \S+ exit ")

    def test_a_run_that_dies_before_its_step_is_no_result(self) -> None:
        # Its checkout fails (here: a commit the host does not have), so no test ran: not the test's exit, as rc 70 was.
        client, tests = self.start_test(REF="0" * 40)
        rc, out, err = self.finish(client)
        self.assertEqual(rc, 3, f"{out}\n{err}")
        self.assertIn("died without a result (ios-live: no commit " + "0" * 40, err)
        self.assertNotRegex(out, r"ios-live: test \S+ exit ")
        self.assertFalse((self.tmp / "started").exists())
        (run,) = list(tests.iterdir())
        self.assertEqual((run / "rc").read_text().strip(), "died")

    def test_a_finished_run_still_reports_its_exit(self) -> None:
        client, tests = self.start_test(FAKE_STEP_RC="4")
        self.wait_started(client)
        (self.tmp / "go").touch()
        rc, out, err = self.finish(client)
        self.assertEqual(rc, 4, f"{out}\n{err}")
        self.assertRegex(out, r"ios-live: test \S+ exit 4; waited ")
        (run,) = list(tests.iterdir())
        self.assertEqual((run / "rc").read_text().strip(), "4")
        self.assertFalse((run / "rc.pending").exists())

    def test_preview_host_gets_warm_counts(self) -> None:
        # A preview host (here: IOS_LIVE_HOSTS names one) keeps every slot warm; the pool keeps its one.
        env = dict(IOS_LIVE_HOSTS="cmux10s-mac-mini", IOS_LIVE_SLOTS_PER_HOST="")
        self.assertEqual(self.ok("a", "lease", "take", **env).splitlines()[-1], "cmux10s-mac-mini/1")
        conf = (self.host_home / "ios-live" / "host.conf").read_text().split()
        self.assertEqual(conf, ["slots=6", "warm_slots=6", "warm_every=600", "min_free_gib=40"])
        self.ok("b", "lease", "take", IOS_LIVE_PREVIEW_HOSTS="0", **env)
        self.assertEqual((self.host_home / "ios-live" / "host.conf").read_text().split(), ["slots=3", "min_free_gib=40"])


if __name__ == "__main__":
    sys.exit(unittest.main())
