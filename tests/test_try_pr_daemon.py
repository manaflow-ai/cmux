#!/usr/bin/env python3
"""try-pr.sh: a daemon PR swaps its daemon into the app (hot-apply.py apply --branch), no dev build.

A scratch repo holds the scripts and one cmux-tui crate; hot-apply.py, web-overlay.sh and cmux-ci are
stand-ins that record how they were called, and hot-apply's plan is the one each test writes. So this
checks try-pr's path (the plan read, the refusals, the unpublished fallback, the web part), not a swap
itself: scripts/cmux-next/tests/test_hot_apply.py checks that.

    python3 tests/test_try_pr_daemon.py
"""

import json
import os
import plistlib
import shutil
import subprocess
import tempfile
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
# live_apply.py reads its rules from live-apply-rules.json beside it; without the file every sort in the scratch
# repo failed and the suite was red at the base.
SCRIPTS = ["scripts/cmux-next/try-pr.sh", "scripts/cmux-next/side-instance.sh", "scripts/cmux-next/live_apply.py",
           "scripts/cmux-next/live-apply-rules.json"]
RUST = "cmux-tui/crates/cmux-tui-core/src/lib.rs"
WEB = "webviews/src/agent-pane/Hello.tsx"

# hot-apply.py: `plan` prints $PLAN (exit 0, or 3 with no parts); `apply` records its argv.
HOT = '''#!/usr/bin/env python3
import json, os, sys
with open(os.environ["CALLS"], "a") as calls:
    calls.write("hot-apply " + " ".join(sys.argv[1:]) + "\\n")
if sys.argv[1] == "plan":
    plan = json.load(open(os.environ["PLAN"]))
    print(json.dumps(plan))
    sys.exit(0 if plan["parts"] or not plan["left"] else 3)
sys.exit(int(os.environ.get("APPLY_EXIT", "0")))
'''
RECORD = '''#!/bin/sh
echo "$(basename "$0") $*" >> "$CALLS"
[ "$(basename "$0")" = web-overlay.sh ] && exit "${WEB_EXIT:-0}"
exit 0
'''
# side-instance.sh: records each call; `path` names the copy, `launch` exits $LAUNCH_EXIT.
SIDE = '''#!/bin/sh
echo "side-instance.sh $*" >> "$CALLS"
case "$1" in
  path) echo "$CMUX_SIDE_ROOT/$2/cmux PR.app" ;;
  launch) exit "${LAUNCH_EXIT:-0}" ;;
  env) echo ":" ;;
esac
'''
BUDDY = '''#!/usr/bin/env python3
import plistlib, sys
key = sys.argv[2].split(":", 1)[1]
data = plistlib.load(open(sys.argv[3], "rb"))
if key not in data: sys.exit(1)
print(data[key])
'''


def git(cwd, *args):
    return subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True, text=True).stdout.strip()


class TryPrDaemonTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="try-pr-daemon-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        ident = ["-c", "user.name=t", "-c", "user.email=t@localhost"]
        work, origin = self.tmp / "work", self.tmp / "origin"
        work.mkdir()
        git(work, "init", "-q", "-b", "feat-cmux-next")
        for rel in SCRIPTS:
            (work / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / rel, work / rel)
        (work / "scripts/cmux-next/web-overlay.sh").write_text(RECORD)
        (work / "scripts/cmux-next/web-overlay.sh").chmod(0o755)
        for rel in (RUST, WEB):
            (work / rel).parent.mkdir(parents=True, exist_ok=True)
            (work / rel).write_text("// base\n")
        git(work, "add", "-A")
        git(work, *ident, "commit", "-q", "-m", "base")
        self.base = git(work, "rev-parse", "HEAD")
        git_fixture_env.clone_repo(work, origin, "--bare")
        self.work, self.origin, self.ident = work, origin, ident
        self.checkout = self.tmp / "checkout"
        subprocess.run(["git", "clone", "-q", str(origin), str(self.checkout)], check=True)
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        for name, body in {"hot-apply.py": HOT, "cmux-ci": RECORD, "PlistBuddy": BUDDY}.items():
            (bin_dir / name).write_text(body)
            (bin_dir / name).chmod(0o755)
        self.app = self.tmp / "cmux NIGHTLY.app"
        (self.app / "Contents").mkdir(parents=True)
        with open(self.app / "Contents/Info.plist", "wb") as handle:
            plistlib.dump({"CFBundleIdentifier": "com.cmuxterm.app.nightly.next", "CFBundleVersion": "1",
                           "CMUXCommit": self.base}, handle)
        self.calls, self.plan = self.tmp / "calls", self.tmp / "plan.json"
        self.calls.write_text("")
        self.env = {**os.environ, "HOME": str(self.tmp / "home"), "CMUX_SIDE_ROOT": str(self.tmp / "side"),
                    "SIDE_INSTANCE_PLISTBUDDY": str(bin_dir / "PlistBuddy"), "CMUX_CI": str(bin_dir / "cmux-ci"),
                    "CMUX_TRY_PR_HOT_APPLY": str(bin_dir / "hot-apply.py"), "CALLS": str(self.calls),
                    "PLAN": str(self.plan)}

    def push_pr(self, *paths):
        git(self.work, "checkout", "-q", "-b", "pr", self.base)
        for rel in paths:
            (self.work / rel).write_text("// the PR\n")
        git(self.work, "add", "-A")
        git(self.work, *self.ident, "commit", "-q", "-m", "pr")
        subprocess.run(["git", "-C", str(self.work), "push", "-q", str(self.origin), "HEAD:refs/pull/1/head"],
                       check=True, capture_output=True)

    def write_plan(self, parts=("rust",), left=None, published=True):
        self.plan.write_text(json.dumps({"base": self.base, "parts": list(parts), "left": left or {},
                                         "published": published, "notes": []}))

    def try_pr(self, *extra):
        return subprocess.run(["bash", str(self.checkout / "scripts/cmux-next/try-pr.sh"), "1", "--from",
                               str(self.app), *extra], env=self.env, capture_output=True, text=True, timeout=120)

    def calls_of(self, tool):
        return [line for line in self.calls.read_text().splitlines() if line.startswith(tool + " ")]

    def test_a_published_daemon_pr_is_swapped_in_with_no_build(self):
        self.push_pr(RUST)
        self.write_plan()
        out = self.try_pr("--here")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn(": daemon", out.stdout)
        self.assertIn("daemon swapped: your app runs #1's daemon", out.stdout)
        apply = [c for c in self.calls_of("hot-apply") if " apply " in f" {c} "]
        self.assertEqual(len(apply), 1)
        self.assertIn("--branch --parts rust --app " + str(self.app), apply[0])
        self.assertEqual(self.calls_of("cmux-ci"), [], "no fleet build")
        self.assertEqual(self.calls_of("web-overlay.sh"), [], "no web part")

    def test_its_web_part_is_served_from_the_branch(self):
        self.push_pr(RUST, WEB)
        self.write_plan(left={"web (not published for a branch)": [WEB]})
        out = self.try_pr("--here")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("its web UI is patched in too", out.stdout)
        self.assertEqual(self.calls_of("web-overlay.sh"), ["web-overlay.sh follow 1"])

    # Fix list item 3: a nightly behind the PR's base sees the base's Swift in the plan's `left`. Every open
    # daemon PR was refused for that; the daemon fits (no FFI or linked Rust), so it goes in and the Swift
    # is named as left out.
    def test_an_app_behind_the_base_takes_the_daemon_and_names_the_swift_left_out(self):
        self.push_pr(RUST)
        swift = "Packages/macOS/Sources/CmuxNextApp/App.swift"
        self.write_plan(left={"swift-live": [swift], "rebuild": ["Resources/Info.plist"], "strings": ["x.xcstrings"]})
        out = self.try_pr("--here")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("daemon swapped: your app runs #1's daemon", out.stdout)
        self.assertIn("daemon only; Swift left out", out.stdout)
        self.assertIn("swift-live: " + swift, out.stdout)
        self.assertIn("rebuild: Resources/Info.plist", out.stdout)
        self.assertNotIn("refused", out.stdout)
        self.assertEqual(self.calls_of("cmux-ci"), [], "no dev build")
        apply = [c for c in self.calls_of("hot-apply") if " apply " in f" {c} "]
        self.assertEqual(len(apply), 1)
        self.assertIn("--branch --parts rust", apply[0])

    def test_an_app_behind_the_base_leaves_the_base_s_web_out_with_its_swift(self):
        self.push_pr(RUST)
        self.write_plan(left={"swift-live": ["A.swift"], "web (not published for a branch)": ["webviews/src/base.ts"]})
        out = self.try_pr("--here")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("web: webviews/src/base.ts", out.stdout)
        self.assertEqual(self.calls_of("web-overlay.sh"), [], "no branch web over Swift the app lacks")

    def test_an_app_behind_the_base_refuses_the_pr_s_own_web_over_swift_it_lacks(self):
        self.push_pr(RUST, WEB)
        self.write_plan(left={"swift-live": ["A.swift"], "web (not published for a branch)": [WEB]})
        out = self.try_pr("--here", "--no-build")
        self.assertIn("daemon swap refused", out.stdout)
        self.assertIn("web UI on Swift this app lacks: " + WEB, out.stdout)
        self.assertIn("so a dev build", out.stdout)
        self.assertFalse([c for c in self.calls_of("hot-apply") if " apply " in f" {c} "])

    def test_an_app_behind_the_base_still_refuses_rust_the_app_links(self):
        self.push_pr(RUST)
        self.write_plan(parts=(), left={"swift-live": ["A.swift"], "Rust the app links (FFI)": [RUST]})
        out = self.try_pr("--here", "--no-build")
        self.assertIn("daemon swap refused", out.stdout)
        self.assertIn("Rust the app links (FFI): " + RUST, out.stdout)
        self.assertNotIn("swift-live", out.stdout.split("daemon swap refused")[1].split("so a dev build")[0])

    def test_rust_the_app_links_is_refused_for_the_dev_build(self):
        self.push_pr(RUST)
        self.write_plan(parts=(), left={"Rust the app links (FFI)": [RUST]})
        out = self.try_pr("--here", "--no-build")
        self.assertIn("daemon swap refused", out.stdout)
        self.assertIn("Rust the app links (FFI): " + RUST, out.stdout)
        self.assertIn("so a dev build", out.stdout)
        self.assertIn("run again without --no-build", out.stdout)
        self.assertFalse([c for c in self.calls_of("hot-apply") if " apply " in f" {c} "])

    def test_the_dev_build_a_person_opens_targets_production(self):
        # Leo: "why is the stuff so weird to log in to dev builds?" A build a person opens signs in to cmux.com;
        # an agent's build and --dev-backend keep the offline dev backend.
        self.push_pr(RUST)
        self.write_plan(parts=(), left={"Rust the app links (FFI)": [RUST]})
        person = {k: v for k, v in self.env.items() if k != "CLAUDECODE" and not k.startswith("CODEX_")}
        for env, extra, flag in ((person, (), "--production"),
                                 (person, ("--dev-backend",), "--backend-mode local"),
                                 ({**person, "CLAUDECODE": "1"}, (), "--backend-mode local"),
                                 ({**person, "CODEX_THREAD_ID": "t"}, (), "--backend-mode local")):
            with self.subTest(extra=extra, agent="CLAUDECODE" in env or "CODEX_THREAD_ID" in env):
                self.env = env
                out = self.try_pr("--here", "--dry-run", *extra)
                self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
                build = next(line for line in out.stdout.splitlines() if line.startswith("would run:") and " build cmux " in line)
                self.assertIn(flag, build)
                other = "--backend-mode" if flag == "--production" else "--production"
                self.assertNotIn(other, build)
                self.assertIn("backend: production" if flag == "--production" else "backend: local dev backend", out.stdout)

    def test_an_app_with_rust_the_branch_lacks_is_refused(self):
        self.push_pr(RUST)
        self.write_plan(parts=(), left={"unrelated": ["the app's commit has Rust that the PR lacks"]})
        out = self.try_pr("--here", "--no-build")
        self.assertIn("unrelated: the app's commit has Rust", out.stdout)
        self.assertIn("so a dev build", out.stdout)

    def test_a_failed_swap_takes_the_dev_build(self):
        self.push_pr(RUST)
        self.write_plan()
        self.env["APPLY_EXIT"] = "1"
        out = self.try_pr("--here", "--no-build")
        self.assertIn("hot-apply did not apply or check it", out.stdout)
        self.assertIn("so a dev build", out.stdout)

    def test_an_unpublished_tree_swaps_in_the_fleet_build_s_daemon(self):
        self.push_pr(RUST)
        self.write_plan(published=False)
        out = self.try_pr("--here", "--dry-run")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("not published yet", out.stdout)
        self.assertIn("so the fleet dev build, whose daemon is swapped in", out.stdout)
        self.assertIn("would wait for it and swap its bin/cmux into your app", out.stdout)

    def test_a_try_started_beside_another_reads_its_own_pr_head(self):
        # Several PRs tried at once in one checkout: each fetch rewrites FETCH_HEAD, so the head is read from a ref
        # of the PR's own (2026-12-08: #77011's try read #77041's head and queued its build).
        self.push_pr(RUST)
        mine = git(self.work, "rev-parse", "HEAD")
        (self.work / WEB).write_text("// another PR\n")
        git(self.work, "add", "-A")
        git(self.work, *self.ident, "commit", "-q", "-m", "another")
        other = git(self.work, "rev-parse", "HEAD")
        subprocess.run(["git", "-C", str(self.work), "push", "-q", str(self.origin), "HEAD:refs/pull/2/head"],
                       check=True, capture_output=True)
        # A git whose every fetch is followed by the other try's: FETCH_HEAD then names PR 2's head.
        wrap = self.tmp / "gitwrap"
        wrap.mkdir()
        (wrap / "git").write_text(f'''#!/bin/sh
"{shutil.which("git")}" "$@"; code=$?
case " $* " in *" fetch "*) printf '%s\\t\\tbranch of other\\n' {other} > "{self.checkout}/.git/FETCH_HEAD" ;; esac
exit $code
''')
        (wrap / "git").chmod(0o755)
        self.write_plan()
        self.env["PATH"] = f"{wrap}:{self.env['PATH']}"
        out = self.try_pr("--here", "--dry-run")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn(f"#1 at {mine}:", out.stdout)
        self.assertNotIn(other, out.stdout)

    def warm_loop(self, push_exit=0):
        # A stand-in scripts/cmux-next/loop: `push` answers for the PR head on this host, `status` names the app.
        app = self.tmp / "slot" / "cmux warm-a.app"
        (app / "Contents").mkdir(parents=True)
        (app / "Contents/Info.plist").write_text("plist")
        head = git(self.work, "rev-parse", "HEAD")
        host = subprocess.run(["hostname", "-s"], capture_output=True, text=True).stdout.strip()
        loop = self.tmp / "loop"
        loop.write_text(f'''#!/bin/sh
echo "loop $*" >> "$CALLS"
case "$1" in
  push) echo '{{"ok": true, "host": "{host}", "slot": "a", "sha": "{head}", "rung": "rebuild", "total_s": 42}}'; exit {push_exit} ;;
  status) echo '{{"slots": [{{"host": "{host}", "slot": "a", "built_sha": "{head}", "app_path": "{app}"}}]}}' ;;
esac
''')
        loop.chmod(0o755)
        subprocess.run(["git", "-C", str(self.work), "push", "-q", str(self.origin), "HEAD:refs/heads/lane/the-pr"],
                       check=True, capture_output=True)
        self.env["CMUX_TRY_PR_LOOP"] = str(loop)

    def test_a_pr_that_needs_a_build_takes_the_warm_slot_not_the_fleet(self):
        # Leo, 2026-12-08: "we replace the commands that you run. It should just be routed directly over."
        self.push_pr(RUST)
        self.write_plan(parts=(), left={"Rust the app links (FFI)": [RUST]})
        self.stub_side_instance()
        self.warm_loop()
        out = self.try_pr()
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("loop push lane/the-pr --json", self.calls_of("loop"))
        self.assertIn("fast path: warm slot on", out.stdout)
        self.assertEqual(self.calls_of("cmux-ci"), [], "no fleet build")
        make = [c for c in self.calls_of("side-instance.sh") if c.startswith("side-instance.sh make pr-1")]
        self.assertTrue(make and "-warm/cmux warm-a.app" in make[0], self.calls.read_text())

    def test_a_failed_warm_slot_takes_the_fleet_build_and_cold_skips_the_slot(self):
        self.push_pr(RUST)
        self.write_plan(parts=(), left={"Rust the app links (FFI)": [RUST]})
        self.stub_side_instance()
        self.warm_loop(push_exit=1)
        out = self.try_pr()
        self.assertIn("no warm slot took #1 (loop exit 1): the fleet build", out.stdout)
        self.assertTrue([c for c in self.calls_of("cmux-ci") if c.startswith("cmux-ci build cmux")])
        self.calls.write_text("")
        self.try_pr("--cold")
        self.assertEqual(self.calls_of("loop"), [])
        self.assertTrue([c for c in self.calls_of("cmux-ci") if c.startswith("cmux-ci build cmux")])

    def stub_side_instance(self):
        side = self.checkout / "scripts/cmux-next/side-instance.sh"
        side.write_text(SIDE)
        side.chmod(0o755)

    def test_a_web_part_that_fails_puts_the_daemon_back(self):
        self.push_pr(RUST, WEB)
        self.write_plan(left={"web (not published for a branch)": [WEB]})
        self.env["WEB_EXIT"] = "1"
        out = self.try_pr("--here", "--no-build")
        self.assertIn("did not go in, so the daemon goes back", out.stdout)
        self.assertIn("so a dev build", out.stdout)
        rollback = [c for c in self.calls_of("hot-apply") if c.startswith("hot-apply rollback")]
        self.assertEqual(rollback, ["hot-apply rollback --app " + str(self.app)])

    def test_a_side_instance_that_does_not_open_fails_the_try(self):
        self.push_pr(RUST)
        self.write_plan()
        self.stub_side_instance()
        self.env["LAUNCH_EXIT"] = "1"
        out = self.try_pr()
        self.assertEqual(out.returncode, 1, out.stdout + out.stderr)
        self.assertIn("did not open", out.stdout)
        self.assertEqual(self.calls_of("cmux-ci"), [], "no dev build after the daemon went in")

    def test_a_dev_copy_takes_the_daemon_and_the_web_part(self):
        # Every build reads web-dev.json since cmux#36173, so a copy of DEV takes the web overlay too.
        self.push_pr(RUST, WEB)
        self.write_plan(left={"web (not published for a branch)": [WEB]})
        self.stub_side_instance()
        with open(self.app / "Contents/Info.plist", "wb") as handle:
            plistlib.dump({"CFBundleIdentifier": "com.cmuxterm.app.debug.next", "CFBundleVersion": "1",
                           "CMUXCommit": self.base}, handle)
        out = self.try_pr("--no-build")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertTrue([c for c in self.calls_of("hot-apply") if " apply " in f" {c} "])
        self.assertIn("its web UI is patched in too", out.stdout)
        # The side copy's dev server takes its own port (20000 + N % 10000).
        self.assertEqual(self.calls_of("web-overlay.sh")[-1:], ["web-overlay.sh follow 1 --port 20001"])

    def test_a_side_instance_gets_its_own_copy_swapped_before_it_opens(self):
        self.push_pr(RUST)
        self.write_plan()
        out = self.try_pr("--dry-run")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        lines = out.stdout.splitlines()
        make = next(i for i, line in enumerate(lines) if "side-instance.sh make pr-1" in line)
        apply = next(i for i, line in enumerate(lines) if "hot-apply.py apply" in line)
        launch = next(i for i, line in enumerate(lines) if "side-instance.sh launch pr-1" in line)
        self.assertLess(make, apply)
        self.assertLess(apply, launch)
        self.assertIn("--app \\<cmux\\ PR\\ #1\\>", lines[apply])


if __name__ == "__main__":
    unittest.main()
