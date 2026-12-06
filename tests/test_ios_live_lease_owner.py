#!/usr/bin/env python3
"""scripts/ios-live/ios-live keeps one owner name across separate shells.

Regression: with IOS_LIVE_OWNER unset and no session id the client named the owner after $PPID, which
is a new shell on every agent tool call, so the slot taken in one call was not yours in the next. Each
call here runs in its own bash (its own $PPID), with a fake `reach` that runs host.sh locally. The client and
host.sh run from a scratch repo whose commit is in the fake host's fleet mirror, as the host reads host.sh from git.
"""
from __future__ import annotations

import json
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
IOS_27_2 = {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2", "buildversion": "24B8117", "platform": "iOS",
            "isAvailable": True}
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
        # `xcrun simctl list -j runtimes` as simctl prints it: FAKE_RUNTIMES_FILE's text when that file exists, else one
        # available iOS runtime. host.sh reads it for the no-runtime refusal, never this Mac's simulators.
        (bin_dir / "xcrun").write_text(
            '#!/usr/bin/env bash\n[[ "$*" == "simctl list -j runtimes" ]] || exit 1\n'
            'if [[ -n "${FAKE_RUNTIMES_FILE:-}" && -f "$FAKE_RUNTIMES_FILE" ]]; then cat "$FAKE_RUNTIMES_FILE"; exit 0; fi\n'
            f"echo '{json.dumps({'runtimes': [IOS_27_2]})}'\n")
        (bin_dir / "xcrun").chmod(0o755)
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
                        IOS_LIVE_SUPERVISE="0",
                        # A test run starts here, whatever Security session runs these tests (a root one starts it in
                        # the GUI domain: the test below).
                        IOS_LIVE_TEST_SESSION="here")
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
        # The client passes IOS_LIVE_MIN_FREE_GIB to the host, which keeps it in host.conf for its supervisor. (A cold
        # slot there also needs IOS_LIVE_COLD_SLOT_GIB over that floor, the disk cap: 0 here, so the floor alone decides.)
        r = self.call("b", "lease", "take", IOS_LIVE_OWNER="c/x", IOS_LIVE_MIN_FREE_GIB="10", IOS_LIVE_COLD_SLOT_GIB="0", **env)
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

    def test_no_ios_runtime_sends_a_take_to_the_next_host(self) -> None:
        # cmux10s-mac-mini and cmux11s-mac-mini, 2026-12-06: CoreSimulator's store had lost every runtime, and `lease
        # take` kept handing their slots out first, so each `ios-live test` there ended at once with "no available iOS
        # simulator runtime on this host" (exit 3, no verdict). A host whose simctl lists no available iOS runtime now
        # takes no new slot and starts no test run, as under the Data floor; the holder there still renews hers.
        hosts = self.tmp / "hosts"
        hosts.mkdir()
        bin_dir = self.tmp / "bin"
        (bin_dir / "reach").write_text(
            '#!/usr/bin/env bash\nh="$1"; shift\nmkdir -p "$FAKE_HOSTS/$h"\n'
            'HOME="$FAKE_HOSTS/$h" FAKE_RUNTIMES_FILE="$FAKE_HOSTS/$h.runtimes" '
            'CMUX_CI_STEP_GLAEDA_MIRROR_DIR="$FAKE_MIRROR_DIR" exec bash -c "$*"\n')
        env = dict(FAKE_HOSTS=str(hosts), IOS_LIVE_HOSTS="bare,stocked")
        self.assertEqual(self.ok("a", "lease", "take", **env).splitlines()[-1], "bare/1")
        # Only a watchOS runtime, and an iOS one simctl marks unavailable: no iPhone boots there.
        (hosts / "bare.runtimes").write_text(json.dumps({"runtimes": [
            dict(IOS_27_2, isAvailable=False),
            {"identifier": "com.apple.CoreSimulator.SimRuntime.watchOS-26-0", "platform": "watchOS", "isAvailable": True},
        ]}))
        # A host that had a runtime is believed for 10 min (logs/runtime.ok), so a take costs no simctl call there...
        ok = hosts / "bare" / "ios-live" / "logs" / "runtime.ok"
        self.assertTrue(ok.exists())
        self.assertEqual(self.ok("b", "lease", "take", IOS_LIVE_OWNER="c/x", **env).splitlines()[-1], "bare/2")
        # ...and asked again after that.
        old = time.time() - 11 * 60
        os.utime(ok, (old, old))
        r = self.call("b", "lease", "take", **env)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip().splitlines()[-1], "stocked/1")
        said = ("ios-live: bare: no available iOS simulator runtime on this host (xcrun simctl list runtimes is empty: "
                "add the fleet's pinned runtime); ")
        self.assertIn(said + "no new slot here", r.stderr)
        self.assertNotIn("every slot is held", r.stderr)
        # The holder there renews her slot, and her test run is refused with the reason, exit 3, before any run starts.
        self.assertEqual(self.ok("a", "lease", "take", **env).splitlines()[-1], "bare/1")
        r = self.call("a", "test", "--ref", "0" * 40, "test", **env)
        self.assertEqual(r.returncode, 3, f"{r.stdout}\n{r.stderr}")
        self.assertIn(said + "no test run here", r.stderr)
        self.assertFalse((hosts / "bare" / "ios-live" / "slots" / "1" / "tests").exists())
        # A simctl that says nothing readable is not "no runtime": the take is not turned away.
        (hosts / "bare.runtimes").write_text("CoreSimulator is out of date\n")
        self.assertEqual(self.ok("b", "lease", "take", IOS_LIVE_OWNER="d/x", **env).splitlines()[-1], "bare/3")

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

    def test_a_root_security_session_starts_the_run_in_the_gui_domain(self) -> None:
        # cmux28/2, run 20261205T231944Z-13980: reach landed in a Tailscale SSH login, the root Security session, so
        # the run's Mac app read the system domain's default keychain (System.keychain) and every Keychain write got
        # errSecWrPerm (-61): "paired phones not saved: keychainRefused". Such a run now starts as a one-shot launchd
        # job in the user's GUI domain, with the caller's environment, and is booted out once it has ended.
        log = self.tmp / "launchctl.log"
        fake = self.tmp / "launchd-bin"
        fake.mkdir()
        (fake / "launchctl").write_text(
            "#!/usr/bin/env python3\n"
            "import os, plistlib, subprocess, sys\n"
            "a = sys.argv[1:]\n"
            "with open(os.environ['FAKE_LAUNCHCTL_LOG'], 'a') as f:\n"
            "    f.write(' '.join(a[:2] + ([plistlib.load(open(a[2], 'rb'))['Label']] if a[0] == 'bootstrap' else []))"
            " + '\\n')\n"
            "if a[0] == 'bootstrap':\n"
            "    job = plistlib.load(open(a[2], 'rb'))\n"
            "    assert oct(os.stat(a[2]).st_mode & 0o777) == '0o600'\n"
            "    subprocess.Popen(job['ProgramArguments'], env=job['EnvironmentVariables'], cwd=job['WorkingDirectory'],\n"
            "                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,\n"
            "                     start_new_session=True)\n")
        (fake / "launchctl").chmod(0o755)
        client, tests = self.start_test(IOS_LIVE_TEST_SESSION="gui", FAKE_STEP_RC="4", FAKE_LAUNCHCTL_LOG=str(log),
                                        PATH=f"{fake}{os.pathsep}{self.env['PATH']}")
        self.wait_started(client)
        (self.tmp / "go").touch()
        rc, out, err = self.finish(client)
        self.assertEqual(rc, 4, f"{out}\n{err}")
        self.assertRegex(out, r"ios-live: test \S+ exit 4; waited ")
        (run,) = list(tests.iterdir())
        self.assertEqual((run / "rc").read_text().strip(), "4")
        self.assertIn("the run starts in gui/", (run / "run.log").read_text())
        label = f"com.cmux.ios-live.test.{run.name}"
        calls = log.read_text().splitlines()
        self.assertIn(f"bootstrap gui/{os.getuid()} {label}", calls)
        self.assertIn(f"bootout gui/{os.getuid()}/{label}", calls)
        # The plist held the caller's environment: gone once launchd has it; the label goes with the bootout.
        self.assertFalse((run / "launchd.plist").exists())
        self.assertFalse((run / "launchd-label").exists())

    def host_status(self, run: Path, **extra: str) -> subprocess.CompletedProcess:
        """host.sh test-status for slot 1's run RUN, as the client's reach call runs it on the host."""
        env = dict(self.env, HOME=str(self.host_home), IOS_LIVE_SLOT="1", IOS_LIVE_GONE_LOOK_S="0.1", **extra)
        return subprocess.run(["bash", str(self.tmp / "repo" / "scripts" / "ios-live" / "host.sh"), "test-status",
                               run.name], env=env, capture_output=True, text=True, timeout=60)

    def test_a_failing_ps_never_ends_a_live_run(self) -> None:
        # Review of cmux#74521: one `ps` that fails (a fork refused on a host at load 400) said "died" for a run still
        # running, and `ios-live test` dropped a good run as a host fault. Now a run is gone only when three looks
        # find its pid gone or another process's.
        client, tests = self.start_test()
        self.wait_started(client)
        (run,) = list(tests.iterdir())
        fake = self.tmp / "ps-fails"
        fake.mkdir()
        (fake / "ps").write_text("#!/bin/sh\necho 'ps: fork: Resource temporarily unavailable' >&2\nexit 1\n")
        (fake / "ps").chmod(0o755)
        r = self.host_status(run, PATH=f"{fake}{os.pathsep}{self.env['PATH']}")
        self.assertRegex(r.stdout.strip(), r"^running \d+", r.stderr)
        # A ps that answers once: still running.
        self.assertRegex(self.host_status(run).stdout.strip(), r"^running \d+")
        # The pid now names another process (the system reused it): gone, after the looks.
        pid_file = run / "pid"
        real = pid_file.read_text()
        other = subprocess.Popen(["sleep", "30"])
        self.addCleanup(other.kill)
        pid_file.write_text(f"{other.pid}\n")
        self.assertRegex(self.host_status(run).stdout.strip(), r"^died ")
        pid_file.write_text(real)
        (self.tmp / "go").touch()
        rc, out, err = self.finish(client)
        self.assertNotEqual(rc, 3, f"{out}\n{err}")  # the step's verdict (1 here: the fake step leaves no proof)
        self.assertRegex(out, r"ios-live: test \S+ exit \d+; waited ")

    def test_preview_host_gets_warm_counts(self) -> None:
        # A preview host (here: IOS_LIVE_HOSTS names one) keeps two slots warm, one start per 30 min: every slot every
        # 10 min was six cold builds at once on aws-m4pro-1 (2026-12-04). The pool keeps its one; the env still overrides.
        env = dict(IOS_LIVE_HOSTS="cmux10s-mac-mini", IOS_LIVE_SLOTS_PER_HOST="")
        conf = lambda: (self.host_home / "ios-live" / "host.conf").read_text().split()  # noqa: E731
        self.assertEqual(self.ok("a", "lease", "take", **env).splitlines()[-1], "cmux10s-mac-mini/1")
        self.assertEqual(conf(), ["slots=6", "warm_slots=2", "warm_every=1800", "min_free_gib=40"])
        # The env may lower them, never raise them past 2 slots or under 1800 s: the supervisor (version 6 on) keeps to
        # those whatever host.conf says, so the client sends what will happen.
        self.ok("a", "lease", "take", IOS_LIVE_WARM_SLOTS="4", IOS_LIVE_WARM_EVERY="900", **env)
        self.assertEqual(conf(), ["slots=6", "warm_slots=2", "warm_every=1800", "min_free_gib=40"])
        self.ok("a", "lease", "take", IOS_LIVE_WARM_SLOTS="1", IOS_LIVE_WARM_EVERY="3600", **env)
        self.assertEqual(conf(), ["slots=6", "warm_slots=1", "warm_every=3600", "min_free_gib=40"])
        bad = self.call("a", "lease", "take", IOS_LIVE_WARM_SLOTS="x", **env)
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("bad IOS_LIVE_WARM_SLOTS x", bad.stderr)
        self.ok("a", "lease", "take", **dict(env, IOS_LIVE_SLOTS_PER_HOST="1"))  # one slot: one warm
        self.assertEqual(conf(), ["slots=1", "warm_slots=1", "warm_every=1800", "min_free_gib=40"])
        self.ok("b", "lease", "take", IOS_LIVE_PREVIEW_HOSTS="0", **env)
        self.assertEqual(conf(), ["slots=3", "min_free_gib=40"])

    def test_test_runs_on_iphone_17_pro_and_says_so_first(self) -> None:
        # cmux10s-mac-mini, 2026-12-04: its newest runtime (iOS 27.2 for iPhone19,4) lists only the two-display iPhone
        # Duo, and a run with no device= took it. host.sh now names iPhone 17 Pro, which takes the newest runtime that
        # has one, and `ios-live test` prints the device as its first line.
        listing = {"runtimes": [
            {"identifier": "rt.iOS-27-2-iPhone19-4", "name": "iOS 27.2", "version": "27.2", "buildversion": "24B91016s",
             "platform": "iOS", "isAvailable": True,
             "supportedDeviceTypes": [{"name": "iPhone Duo", "identifier": "dt.iPhone-Duo"}]},
            {"identifier": "rt.iOS-27-2", "name": "iOS 27.2", "version": "27.2", "buildversion": "24B8117",
             "platform": "iOS", "isAvailable": True,
             "supportedDeviceTypes": [{"name": "iPhone 17 Pro", "identifier": "dt.iPhone-17-Pro"},
                                      {"name": "iPhone 17", "identifier": "dt.iPhone-17"}]}], "devicetypes": []}
        listing_file = self.tmp / "simctl.json"
        listing_file.write_text(json.dumps(listing))
        xcrun = self.tmp / "bin" / "xcrun"
        xcrun.write_text('#!/usr/bin/env bash\n[[ "$1 $2 $3" == "simctl list -j" ]] || exit 1\ncat "$FAKE_SIMCTL"\n')
        xcrun.chmod(0o755)
        runtime_py = ROOT / "scripts" / "ci" / "ios_sim_runtime.py"
        # The bug, on this listing: no device named is the Duo.
        picked = subprocess.run([sys.executable, "-I", str(runtime_py), "--with-name"], input=listing_file.read_text(),
                                capture_output=True, text=True, check=True).stdout.split(None, 2)[2].strip()
        self.assertEqual(picked, "iPhone Duo")
        env = dict(FAKE_SIMCTL=str(listing_file), IOS_LIVE_TEST_POLL="0.2")
        self.assertEqual(self.ok("a", "lease", "take", **env).splitlines()[-1], "fakehost/1")
        # host.sh resolves the device with the slot checkout's ios_sim_runtime.py.
        ci = self.host_home / "ios-live" / "slots" / "1" / "src" / "scripts" / "ci"
        ci.mkdir(parents=True)
        shutil.copy(runtime_py, ci / "ios_sim_runtime.py")
        sha = subprocess.run(["git", "-C", str(self.client.parents[2]), "rev-parse", "HEAD"], capture_output=True,
                             text=True, check=True).stdout.strip()
        tests = self.host_home / "ios-live" / "slots" / "1" / "tests"

        def run(*args: str) -> tuple[list[str], str]:
            r = self.call("a", "test", "--ref", sha, *args, **env)
            lines = r.stdout.splitlines()
            run_id = lines[1].split()[2]
            return lines, (tests / run_id / "args").read_text()

        lines, args = run("test")
        self.assertEqual(lines[0], "ios-live: device iPhone 17 Pro, iOS 27.2 (24B8117) (the default; device=NAME for another)")
        self.assertEqual(args.split(), ["test", "device=iPhone\\,17\\,Pro"])
        lines, args = run("test", "device=iPhone,Duo")
        self.assertEqual(lines[0], "ios-live: device iPhone Duo, iOS 27.2 (24B91016s)")
        self.assertEqual(args.split(), ["test", "device=iPhone\\,Duo"])
        lines, args = run("shots", "appstore=iphone-6.9")
        self.assertEqual(lines[0], "ios-live: device the 6.9-inch iPhone the appstore= scene takes")
        self.assertNotIn("device=", args)


if __name__ == "__main__":
    sys.exit(unittest.main())
