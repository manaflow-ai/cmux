#!/usr/bin/env python3
"""scripts/ios-live/ios-live pair: leases on the always-on Mac+iPhone pairs, the reservation and its idle fallback.

Each call runs in its own bash with a fake `reach` that runs host.sh locally (tests/test_ios_live_lease_owner.py's
harness): two pairs on one fake host, two agents (two checkouts) and a reserved person.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import unittest.mock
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
                "CODEX_SESSION_ID", "IOS_LIVE_HOST", "IOS_LIVE_AT", "IOS_LIVE_PAIRS", "IOS_LIVE_AT_PAIR")


class IosLivePairs(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-live-pairs-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        self.host_home = self.tmp / "host-home"
        self.host_home.mkdir()
        reach = bin_dir / "reach"
        reach.write_text('#!/usr/bin/env bash\nshift\n'
                         'HOME="$FAKE_HOST_HOME" CMUX_CI_STEP_GLAEDA_MIRROR_DIR="$FAKE_MIRROR_DIR" exec bash -c "$*"\n')
        reach.chmod(0o755)
        repo = self.tmp / "repo"
        shutil.copytree(SRC, repo / "scripts" / "ios-live")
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
                        XDG_CACHE_HOME=str(self.tmp / "cache"), IOS_LIVE_PAIRS="fakehost/1,fakehost/2",
                        IOS_LIVE_PAIR_WAIT="0", IOS_LIVE_SUPERVISE="0", IOS_LIVE_PAIR_TAKE_DOWN="1")
        self.checkouts = {}
        for name in ("a", "b", "c"):
            d = self.tmp / f"checkout-{name}"
            d.mkdir()
            subprocess.run(["git", "init", "-q", str(d)], check=True)
            self.checkouts[name] = d

    def call(self, checkout: str, *args: str, **extra: str) -> subprocess.CompletedProcess:
        env = dict(self.env, **extra)
        return subprocess.run(["bash", "-c", '"$0" "$@"', str(self.client), *args], cwd=self.checkouts[checkout],
                              env=env, capture_output=True, text=True, timeout=60)

    def ok(self, checkout: str, *args: str, **extra: str) -> str:
        r = self.call(checkout, *args, **extra)
        self.assertEqual(r.returncode, 0, f"ios-live {' '.join(args)}: {r.stdout}\n{r.stderr}")
        return r.stdout.strip()

    def take(self, checkout: str, **extra: str) -> subprocess.CompletedProcess:
        return self.call(checkout, "pair", "take", **extra)

    def test_take_renews_yours_then_the_next_free_pair_and_refuses_when_all_are_held(self) -> None:
        self.assertEqual(self.ok("a", "pair", "take").splitlines()[-1], "fakehost/1")
        self.assertEqual(self.ok("a", "pair", "take").splitlines()[-1], "fakehost/1")  # a renewal, not a second pair
        self.assertEqual(self.ok("b", "pair", "take").splitlines()[-1], "fakehost/2")
        busy = self.take("c")
        self.assertNotEqual(busy.returncode, 0)
        self.assertIn("every pair is held", busy.stderr)
        listed = [json.loads(line) for line in self.ok("a", "pair", "list").splitlines() if line.startswith("{")]
        self.assertEqual([(p["pair"], p["up"], bool(p["holder"])) for p in listed], [(1, False, True), (2, False, True)])
        self.ok("a", "pair", "release", "--keep")
        self.assertEqual(self.take("c").stdout.strip().splitlines()[-1], "fakehost/1")

    def test_a_pair_that_is_not_up_is_skipped_for_one_that_is(self) -> None:
        # fakehost/2 is up: its pair.json names a live process (this test's own); fakehost/1 has none (building).
        two = self.host_home / "ios-live" / "pairs" / "2"
        two.mkdir(parents=True, exist_ok=True)
        (two / "pair.json").write_text(json.dumps({"mac_pid": os.getpid(), "paired_at": int(time.time())}))
        self.assertEqual(self.ok("a", "pair", "take", IOS_LIVE_PAIR_TAKE_DOWN="").splitlines()[-1], "fakehost/2")
        # The other agent gets neither: fakehost/2 is held, fakehost/1 is not up (and is not leased by the refusal).
        none = self.take("b", IOS_LIVE_PAIR_TAKE_DOWN="")
        self.assertNotEqual(none.returncode, 0)
        listed = {p["pair"]: p for p in (json.loads(line) for line in self.ok("a", "pair", "list").splitlines()
                                         if line.startswith("{"))}
        self.assertFalse(listed[1]["holder"])

    def test_reserved_pair_takes_only_its_person_until_idle(self) -> None:
        self.ok("a", "pair", "reserve", "fakehost/1", "aziz", "4")
        # Another agent skips the reserved pair, and with the other pair held it gets none.
        self.assertEqual(self.ok("b", "pair", "take").splitlines()[-1], "fakehost/2")
        refused = self.take("c")
        self.assertNotEqual(refused.returncode, 0)
        # Aziz and his agents (aziz/...) take it.
        self.assertEqual(self.ok("c", "pair", "take", IOS_LIVE_OWNER="aziz/agent-1").splitlines()[-1], "fakehost/1")
        self.ok("c", "pair", "release", "--keep", IOS_LIVE_OWNER="aziz/agent-1")
        # Idle past IDLE_H (the reservation is backdated), it is shared.
        res = self.host_home / "ios-live" / "pairs" / "1" / "reserved.json"
        doc = json.loads(res.read_text())
        doc["since"] = int(time.time()) - 5 * 3600
        res.write_text(json.dumps(doc))
        log = self.host_home / "ios-live" / "leases.jsonl"
        log.write_text("\n".join(line for line in log.read_text().splitlines() if '"pair/1"' not in line) + "\n")
        self.assertEqual(self.ok("a", "pair", "take").splitlines()[-1], "fakehost/1")
        self.assertIn('"reserved_for": "aziz"', self.ok("a", "pair", "list"))

    def without_reach(self, home: Path) -> dict:
        """PATH without the fake reach (or any other), HOME with nothing where ws-sync or leo-workspace puts one.
        A folder that holds a reach is replaced by a copy of it made of links to everything else in it, so git or
        python3 beside a reach (~/.local/bin, /opt/homebrew/bin) stay on PATH."""
        dirs = []
        for n, d in enumerate(d for d in os.environ["PATH"].split(os.pathsep) if d):
            if not (Path(d) / "reach").exists():
                dirs.append(d)
                continue
            mirror = home.parent / f"{home.name}-path-{n}"
            mirror.mkdir(parents=True, exist_ok=True)
            for entry in Path(d).iterdir():
                if entry.name != "reach" and not (mirror / entry.name).exists():
                    (mirror / entry.name).symlink_to(entry)
            dirs.append(str(mirror))
        home.mkdir(parents=True, exist_ok=True)
        return dict(PATH=os.pathsep.join(dirs), HOME=str(home))

    def test_no_reach_keeps_every_other_tool_in_reachs_folder(self) -> None:
        # A reach that shares a folder with git or python3 (~/.local/bin, /opt/homebrew/bin) took them off PATH too,
        # and ios-live then failed on the missing tool, not on the missing reach.
        tools = self.tmp / "tools"
        tools.mkdir()
        for name in ("reach", "only-here"):
            (tools / name).write_text("#!/bin/sh\n")
            (tools / name).chmod(0o755)
        with unittest.mock.patch.dict(os.environ, PATH=f"{tools}{os.pathsep}{os.environ['PATH']}"):
            path = self.without_reach(self.tmp / "tools-home")["PATH"]
        self.assertIsNone(shutil.which("reach", path=path))
        self.assertIsNotNone(shutil.which("only-here", path=path))
        self.assertIsNotNone(shutil.which("git", path=path))

    def test_with_no_reach_a_host_call_says_reach_is_missing(self) -> None:
        # Before: every pair said {"up": false, "error": "no answer"} and exited 0: "reach: command not found" went
        # to /dev/null, so a machine without reach looked like a fleet of dead pairs.
        for args in (("pair", "list"), ("pair", "take"), ("slots",)):
            r = self.call("a", *args, **self.without_reach(self.tmp / "empty-home"))
            self.assertNotEqual(r.returncode, 0, f"ios-live {' '.join(args)}: {r.stdout}")
            self.assertIn("no reach", r.stderr)
            self.assertNotIn("no answer", r.stdout)
        # Help needs no host, so it needs no reach.
        r = self.call("a", "pair", "help", **self.without_reach(self.tmp / "empty-home"))
        self.assertNotIn("no reach", r.stderr)

    def test_a_reach_where_ws_sync_deploys_it_is_the_one_every_call_uses(self) -> None:
        # pool_flag found a reach there, but every call ran a bare `reach` off PATH, which was not there.
        home = self.tmp / "ws-home"
        env = self.without_reach(home)
        deployed = home / ".local" / "share" / "ws-sync" / "deploy" / "tools" / "reach"
        deployed.parent.mkdir(parents=True)
        shutil.copy2(self.tmp / "bin" / "reach", deployed)
        self.assertEqual(self.ok("a", "pair", "take", **env).splitlines()[-1], "fakehost/1")
        listed = [json.loads(line) for line in self.ok("a", "pair", "list", **env).splitlines() if line.startswith("{")]
        self.assertEqual([p["pair"] for p in listed], [1, 2])

    def test_a_pair_that_does_not_answer_says_why(self) -> None:
        down = self.tmp / "down-bin"
        down.mkdir()
        reach = down / "reach"
        reach.write_text('#!/usr/bin/env bash\necho "ssh: connect to host $1 port 22: Connection \\"refused\\"" >&2\nexit 255\n')
        reach.chmod(0o755)
        r = self.call("a", "pair", "list", PATH=f"{down}{os.pathsep}{self.env['PATH']}")
        listed = [json.loads(line) for line in r.stdout.splitlines() if line.startswith("{")]
        # The fields host.sh's own line has: the pair's number and its host.
        self.assertEqual([(p["pair"], p["host"]) for p in listed], [(1, "fakehost"), (2, "fakehost")], r.stdout + r.stderr)
        for p in listed:
            self.assertFalse(p["up"])
            self.assertIn('Connection "refused"', p["error"])


class OwnTag(unittest.TestCase):
    """cmux_next_pair_e2e.py step_tag: a held pair's tag (host.sh pair_tag) is the run's own, as a step's is."""

    def test_a_pair_tag_and_a_step_tag_are_a_runs_own_and_nothing_else_is(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("pair_e2e", ROOT / "scripts" / "ci" / "cmux_next_pair_e2e.py")
        text = spec.loader.get_source("pair_e2e")
        import re
        own = re.compile(re.search(r'OWN_TAG = re.compile\(r"([^"]+)"\)', text).group(1))
        for tag in ("livepair-aws-m4pro-7-1", "livepair-cmux10s-mac-mini-1", "iospair-a14909c3-41250"):
            self.assertTrue(own.fullmatch(tag), tag)
        for tag in ("", "nightly", "livepair-", "iospair-x-1", "livepair-Host-1"):
            self.assertFalse(own.fullmatch(tag), tag)


class BrokenTip(unittest.TestCase):
    """host.sh: a tip whose Mac app does not compile does not leave a pair down until someone runs `pair setup`."""

    def setUp(self):
        self.text = (ROOT / "scripts" / "ios-live" / "host.sh").read_text()

    def test_pair_up_builds_once_more_at_a_newer_tip_and_records_the_base_that_failed(self):
        self.assertIn('IOS_LIVE_PAIR_UP_AGAIN=1 exec bash "$self" pair-up "$@"', self.text)
        self.assertIn('state_set failed_base="$base"', self.text)
        self.assertIn('tag="$tag" failed_base= ', self.text)

    def test_the_hold_builds_again_once_the_tip_moves_past_the_failed_base(self):
        hold = self.text[self.text.index("  _pair-hold)"):]
        hold = hold[:hold.index("ensure_device")]
        self.assertIn("hold_heal", hold)
        heal = self.text[self.text.index("hold_heal() {"):]
        heal = heal[:heal.index("\n}\n")]
        for needle in ('failed="$(state_get failed_base)"', '! lock_busy "$drive_lock"', '"$tip" != "$failed"',
                       'bash "$self" pair-start'):
            self.assertIn(needle, heal)
        # Its behavior (a vanished Mac app with no failed_base, once per tip): tests/test_ios_live_pair_selfheal.py.


class StaleMirror(unittest.TestCase):
    """host.sh checkout: a host mirror that stopped fetching does not pin a pair to its old tip."""

    def test_the_tip_comes_from_github_when_the_mirror_lags(self):
        text = (ROOT / "scripts" / "ios-live" / "host.sh").read_text()
        body = text[text.index("checkout() {"):]
        body = body[:body.index("\n}\n")]
        self.assertIn('ls-remote "$repo_url" "refs/heads/$branch"', body)
        self.assertIn('fetch --no-recurse-submodules -q "$repo_url" "+refs/heads/$branch:refs/remotes/origin/$branch"', body)


class MacShot(unittest.TestCase):
    """host.sh pair-mac-shot: the app's own window screenshot first (it works over ssh), screencapture after."""

    def test_the_app_capture_comes_first_with_an_absolute_path(self):
        text = (ROOT / "scripts" / "ios-live" / "host.sh").read_text()
        body = text[text.index("  pair-mac-shot)"):]
        body = body[:body.index(";;")]
        self.assertIn('[[ "$out" == /* ]] || out="$PWD/$out"', body)
        self.assertLess(body.index("window screenshot --out"), body.index("screencapture -x"))
        self.assertIn('die "no Mac screenshot', body)


class Axe(unittest.TestCase):
    """host.sh: AXe is pinned and fetched like xcodegen; setup, pair-up and tap/type/tree make sure of the device-set
    AXe (tests/test_ios_live_pair_device.py runs them)."""

    def test_axe_is_ensured_by_setup_and_every_command_that_uses_it(self):
        text = (ROOT / "scripts" / "ios-live" / "host.sh").read_text()
        self.assertRegex(text, r"axe_sha256=[0-9a-f]{64}")
        self.assertIn('[[ "$cmd" == pair-start ]] && { ensure_axe_set; keep_pair_runtimes || true; }', text)
        self.assertIn("ensure_device --model; t1=$(now_ms)\n    (ensure_axe_set) ||", text)
        for cmd in ('    ensure_device; axe_set tap --udid "$udid" "$@" ;;', "  type) ensure_device; axe_set type",
                    "    ensure_device; axe_set describe-ui"):
            self.assertIn(cmd, text)
        self.assertIn("axe_set() {\n  ensure_axe_set\n", text)
        self.assertNotIn("brew install cameroncooke", text)
        client = (ROOT / "scripts" / "ios-live" / "ios-live").read_text()
        self.assertIn('pull_file() {\n  rm -f "$2"', client)

    def test_pair_install_waits_out_the_bootout_and_retries_the_bootstrap(self):
        text = (ROOT / "scripts" / "ios-live" / "host.sh").read_text()
        body = text[text.index("  pair-install)"):]
        body = body[:body.index(";;")]
        self.assertIn('launchctl print "$domain/$label"', body)
        self.assertIn('launchctl bootstrap "$domain" "$plist" 2>/dev/null && { loaded=1; break; }', body)



class SupervisePair(unittest.TestCase):
    """host.sh supervise_one: a pair's phone is relaunched only while its hold has pair.json, checked again right
    before the launch (cmux13s-mac-mini pair 1, 2026-12-05: a phone launched under a hold that had just stopped it
    paired before the hold asked, so the hold said NOT paired and started again, over and over)."""

    def test_the_launch_is_skipped_once_the_hold_moved_pair_json_aside(self):
        text = (ROOT / "scripts" / "ios-live" / "host.sh").read_text()
        body = text[text.index("supervise_one() {"):]
        body = body[:body.index("\n}\n")]
        guard = body.index('[[ -z "$pair" || -f "$root/pair.json" ]] || return 0')
        self.assertLess(body.index("app_running || running=$?"), body.index("(( running == 1 )); then"))
        self.assertLess(body.index("(( running == 1 )); then"), guard)
        self.assertLess(guard, body.index('bash "$self" _launch'))


class StaleSimService(unittest.TestCase):
    """host.sh sim_create: a device create that says "runtime path not found" restarts this user's stale
    CoreSimulatorService once and creates again, only while no simulator of the user runs (cmux25, 2026-12-05)."""

    def test_the_service_restarts_only_with_no_simulator_running(self):
        text = (ROOT / "scripts" / "ios-live" / "host.sh").read_text()
        body = text[text.index("sim_create() {"):]
        body = body[:body.index("\n}\n")]
        guard = body.index('grep -q "runtime path not found" "$err" || pgrep -u "$(id -u)" -x launchd_sim')
        # By its launchd job in this user's domain, so no other process whose arguments name the service is hit.
        restart = body.index('launchctl kill SIGTERM "user/$(id -u)/com.apple.CoreSimulator.CoreSimulatorService"')
        self.assertLess(guard, restart)
        self.assertLess(restart, body.rindex('simctl create "$@"'))
        self.assertIn('udid="$(sim_create "$device_name" "$dtype" "$runtime")"', text)
        self.assertNotIn('udid="$(simctl create ', text)


class FleetNode(unittest.TestCase):
    """host.sh: the Mac app's web bundles get the fleet's newest node on PATH, as bun (cmux25/cmux28, 2026-12-05:
    "the webviews app build needs node 22.18 or newer on PATH (found: none)" after an hour of building)."""

    def test_the_fleet_node_is_put_on_path_next_to_bun(self):
        text = (ROOT / "scripts" / "ios-live" / "host.sh").read_text()
        bun = text.index('export PATH="$fleet_bun:$PATH"')
        node = text.index('fleet_node="$(ls -d /Users/Shared/cmux-build-fleet/tools/node-[0-9]* 2>/dev/null')
        self.assertLess(bun, node)
        self.assertLess(node, text.index("own_home() {"), "before any build runs")
        self.assertIn('if [[ -n "$fleet_node" && -x "$fleet_node/bin/node" ]]; then export PATH="$fleet_node/bin:$PATH"; fi',
                      text)

    def test_the_newest_fleet_node_wins(self):
        with tempfile.TemporaryDirectory() as root:
            for v in ("node-22.9.0", "node-24.22.1", "node-24.3.0"):
                Path(root, v, "bin").mkdir(parents=True)
                Path(root, v, "bin", "node").write_text("#!/bin/sh\n")
                Path(root, v, "bin", "node").chmod(0o755)
            out = subprocess.run(["bash", "-c", f'ls -d {root}/node-[0-9]* | sort -t- -k2 -V | tail -n 1'],
                                 capture_output=True, text=True, check=True).stdout.strip()
            self.assertEqual(Path(out).name, "node-24.22.1")


class PairPhoneSetupDone(unittest.TestCase):
    """host.sh install_and_launch: a pair's phone launches with setup done. A pair's phone is a fresh install signed
    in at launch, which drops the plist's setupComplete, so every relaunch and swap opened on setup's intro over the
    shell (cmux28 and cmux13s-mac-mini pair 1, 2026-12-05: phone.png showed the intro, not the paired app)."""

    def test_a_pairs_phone_launch_says_setup_is_done(self):
        text = (ROOT / "scripts" / "ios-live" / "host.sh").read_text()
        body = text[text.index("install_and_launch() {"):]
        body = body[:body.index("\n}\n")]
        guard = body.index('[[ -z "$pair" ]] || setup=(-cmuxMobile.setupComplete YES)')
        launch = body.index('launch "$udid" "$bundle_id" ${setup[@]+"${setup[@]}"}')
        self.assertLess(guard, launch)
        self.assertLess(launch, body.index('${launch_args[@]+"${launch_args[@]}"}', launch), "the caller's arguments last")

    def test_the_e2e_pairing_launches_say_setup_is_done(self):
        text = (ROOT / "scripts" / "ci" / "cmux_next_pair_e2e.py").read_text()
        self.assertEqual(text.count('"-cmux-mobile-settings-page", "devices"] + SETUP_DONE'), 2)
        self.assertNotIn('"-cmux-mobile-settings-page", "devices"],', text)


if __name__ == "__main__":
    sys.exit(unittest.main())
