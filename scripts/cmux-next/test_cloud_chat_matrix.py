#!/usr/bin/env python3
"""cloud-chat-matrix.py offline: every fixture builds, the manifest here and the machine's agree on a
tree with nothing left out, and what a copy leaves out (skips.rs) is left out of the expected tree.
No app and no Cloud: `python3 scripts/cmux-next/test_cloud_chat_matrix.py`."""
import importlib.util
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("cloud_chat_matrix", HERE / "cloud-chat-matrix.py")
matrix = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(matrix)


def remote_manifest(folder: Path, canary: str = "") -> dict:
    """MANIFEST_PY as the machine runs it."""
    done = subprocess.run([sys.executable, "-c", matrix.MANIFEST_PY, str(folder), canary, "100000"],
                          capture_output=True, text=True, check=True)
    return json.loads(done.stdout)


class FixtureTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="cwm-test-"))
        self.args = matrix.parse_args(["--cli", "/bin/true", "--out", str(self.root / "out"), "--big-files", "50",
                                       "--monorepo", str(self.root / "mono-source")])

    def tearDown(self):
        shutil.rmtree(self.root, ignore_errors=True)

    def test_every_fixture_builds_and_hashes_like_the_machine(self):
        matrix.small_repo(self.root / "mono-source")
        for kind in matrix.WORKSPACES:
            if kind == "big-plain":
                continue  # 128 MiB of random blobs; its shape is the plain folder's
            if kind in matrix.FIRST_PASS_CELLS:
                continue  # a first pass: no manifest is compared, and 21 GiB of zeros is no fixture to hash
            folder, note = matrix.build_fixture(kind, self.root, self.args, "cmxcanarytest")
            if folder is None:
                self.assertTrue(note.startswith("skipped"), kind)
                continue
            expected = matrix.local_manifest(folder, "cmxcanarytest")
            if not expected["left_out"] or set(expected["left_out"]) == {"symlink"}:
                self.assertEqual(remote_manifest(folder)["sha256"], expected["sha256"], kind)

    def test_a_parent_of_repositories_is_no_repository_and_holds_each(self):
        for kind in ("parent-repos", "huge-parent-repos"):
            folder, _ = matrix.build_fixture(kind, self.root, self.args, "")
            self.assertFalse((folder / ".git").exists(), kind)
            for name in matrix.PARENT_REPOS:
                self.assertTrue((folder / name / ".git").is_dir(), (kind, name))
        self.assertEqual((self.root / "huge-parent-repos/disk.img").stat().st_size, matrix.HUGE_PLAIN_BYTES)
        self.assertEqual(set(matrix.FIRST_PASS_CELLS), {"huge-plain", "huge-repo", "huge-parent-repos"})

    def test_a_huge_repo_is_one_repository_with_its_big_file_untracked(self):
        folder, _ = matrix.build_fixture("huge-repo", self.root, self.args, "")
        self.assertTrue((folder / ".git").is_dir())
        self.assertEqual((folder / matrix.FIRST_PASS_LEFT).stat().st_size, matrix.HUGE_PLAIN_BYTES)

    def test_projection_kinds_build_with_small_overrides(self):
        args = matrix.parse_args(["--cli", "/bin/true", "--out", str(self.root / "out"),
                                  "--projection-kinds", "--projection-big-files", "12",
                                  "--projection-sparse-bytes", "4096"])
        self.assertEqual(set(matrix.PROJECTION_KINDS), {
            "bare-folder", "public-remote", "private-remote", "local-only-repo", "huge-monorepo",
            "build-output", "symlinks"})
        for kind in matrix.PROJECTION_KINDS:
            folder, note = matrix.build_fixture(kind, self.root, args, "")
            self.assertIsNotNone(folder, (kind, note))
        self.assertEqual((self.root / "huge-monorepo/build-image.bin").stat().st_size, 4096)
        self.assertTrue((self.root / "build-output/Cargo.toml").is_file())
        self.assertTrue((self.root / "symlinks/dangling-link").is_symlink())

    def test_projection_verdict_allows_expected_upper_layer_changes(self):
        cell = {"projection": True, "start_exit": 0, "hash_match": False, "git_match": False,
                "reply": {"form_ok": True, "word_ok": True, "canary_in_reply": False},
                "agent_actions_ok": True, "machine_killed": True,
                "estimate": {"mode": "whole"}}
        self.assertEqual(matrix.verdict(cell, "c"), "pass")

    def test_cli_measurement_fields_are_read_from_nested_answers(self):
        answer = {"stages_ms": {"steps": [{"step": "send", "ms": 50},
                                              {"step": "first_text", "ms": 250}]},
                  "copy": {"bytes": 1234}}
        self.assertEqual(matrix.first_text_ms(answer["stages_ms"]), 250)
        self.assertEqual(matrix.copy_bytes(answer), (1234, "copy.bytes"))

    def test_a_first_pass_cell_must_leave_its_big_file_on_the_mac(self):
        cell = {"workspace": "huge-repo", "agent": "claude", "start_exit": 0, "hash_match": True,
                "reply": {"form_ok": True, "word_ok": True, "canary_in_reply": False, "text": "MATRIX_OK"},
                "create_to_reply_s": 20, "machine_killed": True, "left_on_mac": 0,
                "estimate": {"mode": "seed", "copy_mode": "first_pass"}}
        self.assertIn("nothing left on the Mac", matrix.verdict(cell, "c"))
        cell["left_on_mac"] = 1
        self.assertEqual(matrix.verdict(cell, "c"), "pass")

    def test_every_start_names_its_copy_before_the_lease(self):
        cell = {"workspace": "huge-parent-repos", "agent": "claude", "start_exit": 0, "hash_match": None,
                "reply": {"form_ok": True, "word_ok": True, "canary_in_reply": False, "text": "MATRIX_OK"},
                "create_to_reply_s": 20, "machine_killed": True, "left_on_mac": 3}
        cell["hash_match"] = True
        self.assertIn("no copy estimate before the lease", matrix.verdict(cell, "c"))
        cell["estimate"] = {"mode": "whole"}
        self.assertIn("estimate said whole", matrix.verdict(cell, "c"))
        cell["estimate"] = {"mode": "first_pass"}
        self.assertEqual(matrix.verdict(cell, "c"), "pass")
        # A cell under the limits that a slow link made a first pass: its partial tree is no failure.
        slow = dict(cell, workspace="big-plain", hash_match=False, left_on_mac=4,
                    estimate={"mode": "first_pass", "why": "time"})
        self.assertEqual(matrix.verdict(slow, "c"), "pass")
        whole = dict(slow, estimate={"mode": "whole"})
        self.assertIn("tree differs", matrix.verdict(whole, "c"))

    def test_secrets_are_left_out_and_the_canary_is_found_where_it_is(self):
        folder, _ = matrix.build_fixture("secrets", self.root, self.args, "cmxcanarytest")
        expected = matrix.local_manifest(folder, "cmxcanarytest")
        self.assertEqual(expected["files"], 1, expected["lines"])  # app.py only
        self.assertGreaterEqual(expected["left_out"]["secret"], 10)
        # A machine that got every file: the canary is found in each secret file.
        self.assertGreaterEqual(len(remote_manifest(folder, "cmxcanarytest")["canary_hits"]), 10)

    def test_heavy_and_symlinks_are_left_out(self):
        folder, _ = matrix.build_fixture("odd-names", self.root, self.args, "")
        expected = matrix.local_manifest(folder, "")
        names = [line.split(" ", 2)[2] for line in expected["lines"]]
        self.assertNotIn("node_modules/pkg/index.js", names)
        self.assertNotIn("build/out.js", names)  # beside package.json
        self.assertIn("with space/file name.txt", names)
        self.assertEqual(expected["left_out"].get("symlink"), 3)

    def test_skip_rules(self):
        self.assertEqual(matrix.skipped("a/.env.local", False, self.root, ".env.local"), "secret")
        self.assertEqual(matrix.skipped("x/.config/gh/hosts.yml", False, self.root, "hosts.yml"), "secret")
        self.assertEqual(matrix.skipped("keys.rs", False, self.root, "keys.rs"), "")
        self.assertEqual(matrix.skipped("target", True, self.root, "target"), "")

    def test_a_claude_start_passes_a_login_only_when_asked(self):
        self.assertEqual(self.args.login, "")
        self.assertEqual(matrix.start_login("claude", self.args.login), [])
        self.assertEqual(matrix.start_login("claude", "none"), [])
        self.assertEqual(matrix.start_login("codex", "none"), [])

    def test_a_stale_machine_list_refusal_is_asked_again(self):
        self.assertTrue(matrix.list_unread("cloudStartSession unavailable: Couldn't read your Cloud machines, so claude "
                                           "didn't start: a machine named x may already exist."))
        self.assertFalse(matrix.list_unread("claude on x waits for your one-time OK to copy your Claude login"))

    def test_a_failed_starts_machines_by_title_are_all_kept_for_the_sweep_agent_first(self):
        # A chat's work machine has its agent machine's title and is made after it: the first row alone
        # left the agent machine running whenever the work machine was listed first.
        rows = [{"title": "other", "machine_id": "vm-x"},
                {"title": "t", "machine_id": "vm-work", "createdAt": 1_800_000_100.0},
                {"title": "t", "machine_id": "vm-agent", "createdAt": "2027-01-15T08:00:00Z"},
                {"title": "t", "machine_id": "vm-undated"},
                {"title": "t"}]
        self.assertEqual([row["machine_id"] for row in matrix.titled_rows(rows, "t")],
                         ["vm-agent", "vm-work", "vm-undated"])
        self.assertEqual(matrix.titled_rows(None, "t"), [])

    def test_verdict_and_grid(self):
        cell = {"workspace": "secrets", "agent": "claude", "start_exit": 0, "hash_match": True,
                "reply": {"form_ok": True, "word_ok": True, "canary_in_reply": False, "text": "MATRIX_OK"},
                "canary_on_machine": [".env"], "machine_killed": True}
        self.assertIn("SECRET LEAKED", matrix.verdict(cell, "c"))
        cell["result"] = matrix.verdict(cell, "c")
        self.assertIn("LEAK", matrix.grid([cell]))


class LaunchTests(unittest.TestCase):
    def test_socket_travels_only_as_the_next_knob(self):
        argv = matrix.launch_argv("/Applications/cmux.app", "/tmp/cmux-debug-t.sock", None, "staging", "/tmp/c.json",
                                  "/tmp/chief")
        envs = [argv[i + 1] for i, word in enumerate(argv) if word == "--env"]
        self.assertEqual(envs, ["CMUX_NEXT_SOCKET_PATH=/tmp/cmux-debug-t.sock", "CMUX_NEXT_CONFIG_FILE=/tmp/c.json",
                                "CMUX_NEXT_ALLOW_SECOND_INSTANCE=1",
                                *matrix.own_chief_args("/tmp/chief")[1::2]])
        self.assertEqual(argv[-3:], ["--args", "--cloud-backend", "staging"])

    def test_credentials_sign_the_launched_app_in(self):
        argv = matrix.launch_argv("/Applications/cmux.app", "/tmp/s.sock", "/tmp/creds.json", "prod", "/tmp/c.json",
                                  "/tmp/chief")
        self.assertIn("CMUX_DEV_AUTH_REPLACE_SESSION=1", argv)
        self.assertFalse(any(word.startswith("CMUX_SOCKET_PATH=") for word in argv))

    def test_the_launcher_environment_carries_no_cmux_marker(self):
        # `open` hands the app the launcher's environment too; CMUX_SOCKET_PATH there made the app take itself for
        # another cmux's child and drop CMUX_NEXT_SOCKET_PATH (the daily proof's app.unreachable from 11-17).
        from app_launch_env import launch_env
        env = launch_env({"CMUX_SOCKET_PATH": "/tmp/s.sock", "CMUX_NEXT_SOCKET_PATH": "/tmp/s.sock",
                          "CMUX_BUNDLE_ID": "x", "CMUX_TAG": "t", "MUX_AGENT_TOKEN_FILE": "/f", "PATH": "/usr/bin"})
        self.assertEqual(env, {"CMUX_NEXT_SOCKET_PATH": "/tmp/s.sock", "PATH": "/usr/bin"})


def quiet_child():
    """A child process that exits 0 with no output: launch() now reads its streams through _run()."""
    child = MagicMock()
    child.communicate.return_value = ("", "")
    child.returncode = 0
    return child


class GrantTests(unittest.TestCase):
    APP = ["--app", "/Applications/cmux.app", "--cloud-backend", "staging",
           "--expected-api-origin", "https://example.invalid", "--out", "/tmp/x"]

    def test_grant_only_for_the_launched_app(self):
        with self.assertRaises(SystemExit):
            matrix.parse_args(["--cli", "/bin/true", "--out", "/tmp/x", "--grant-claude-login"])
        self.assertTrue(matrix.parse_args([*self.APP, "--grant-claude-login"]).grant_claude_login)

    def test_the_consent_lives_only_in_the_runs_own_file(self):
        with tempfile.TemporaryDirectory() as folder:
            path = matrix.scratch_config(Path(folder), True)
            self.assertEqual(json.loads(path.read_text()), {"cloud": {"useMyClaudeLoginOnMyCloudMachines": True}})
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(json.loads(matrix.scratch_config(Path(folder), False).read_text()), {})

    def test_an_app_run_never_reads_the_shared_file_and_cleans_up(self):
        m = matrix.Matrix(matrix.parse_args([*self.APP, "--grant-claude-login"]))
        config = Path(m.env["CMUX_NEXT_CONFIG_FILE"])
        self.assertTrue(config.is_file())
        self.assertNotIn(".config/cmux", str(config))
        m.quit()
        self.assertFalse(config.exists())

    def test_list_machines_never_loading_says_why(self):
        from unittest.mock import patch
        m = matrix.Matrix(matrix.parse_args([*self.APP]))
        app = str(Path(m.args.app).resolve())
        answers = {("app", "identify", "--json"): {"pid": 1, "app_bundle_path": app},
                   ("app", "call", "auth.status", "--json"): {"signed_in": True, "cloud_environment": m.args.cloud_backend,
                                                              "backend": m.args.expected_api_origin or ""},
                   ("cloud", "list-machines", "--json"): {"account": {"signed_in": True}, "loaded": False},
                   ("app", "call", "cloud.machines", "--json"): {"last_error": "machines read: 503", "link_route": None}}
        clock = [0.0]
        with patch.object(m, "cmux", side_effect=lambda *w, timeout: (0, json.dumps({"result": answers[w]}), "")), \
                patch.object(m, "bridge", return_value=(0, json.dumps({"result": {"signed_in": False}}), "")), \
                patch("subprocess.Popen", return_value=quiet_child()), patch("time.monotonic", side_effect=lambda: clock[0]), \
                patch("time.sleep", side_effect=lambda s: clock.__setitem__(0, clock[0] + s)), \
                patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0, "", "")):
            why = m.launch()
            m.launcher = None
            m.quit()
        # launch gates on `cloud doctor` (the machine list is no step of it); list_why still names the list's error.
        self.assertTrue(why.startswith("the app is not ready: cloud doctor after 300 s"), why)
        with patch.object(m, "cmux", side_effect=lambda *w, timeout: (0, json.dumps({"result": answers[w]}), "")):
            self.assertIn("machines read: 503", m.list_why())

    def test_cache_claude_login_stores_for_the_signed_in_account_and_removes_at_quit(self):
        from unittest.mock import patch
        token = "sk-ant-oat01-" + "x" * 40
        with self.assertRaises(SystemExit):
            matrix.parse_args(["--cli", "/bin/true", "--out", "/tmp/x", "--cache-claude-login"])
        with patch.dict("os.environ", {"CLAUDE_CODE_OAUTH_TOKEN": "not-a-login"}), self.assertRaises(SystemExit):
            matrix.parse_args([*self.APP, "--cache-claude-login"])
        with patch.dict("os.environ", {"CLAUDE_CODE_OAUTH_TOKEN": token}), \
                patch.object(matrix.claude_login_cache, "probe", return_value=("ok", "HTTP 200")):
            m = matrix.Matrix(matrix.parse_args([*self.APP, "--grant-claude-login", "--cache-claude-login",
                                                 "--login", "pass"]))
        # No CLI call inherits the token; it goes to `cloud secret set` on stdin only.
        self.assertNotIn("CLAUDE_CODE_OAUTH_TOKEN", m.env)
        status = {"pid": 1, "app_bundle_path": "/Applications/cmux.app", "signed_in": True,
                  "cloud_environment": "staging", "backend": "https://example.invalid",
                  "user_id": "stack-user-1", "team_id": "team-1", "account": {"signed_in": True}, "loaded": True}
        calls = []

        def run(command, *, env, input=None, capture_output, text, timeout):
            calls.append((command[1:], input))
            self.assertNotIn("CLAUDE_CODE_OAUTH_TOKEN", env)
            self.assertNotIn(token, " ".join(command))
            out = ""
            if command[1:4] == ["cloud", "connect", "claude"]:
                self.assertEqual(input, token)
                out = json.dumps({"connection": {"id": "conn-1", "serves_cloud": True},
                                  "keychain": {"account": "claude-token-0a1b2c3d"}})
            return subprocess.CompletedProcess(command, 0, out, "")

        with patch.object(m, "cmux", return_value=(0, json.dumps({"result": status}), "")), \
                patch.object(m, "bridge", return_value=(0, json.dumps({"result": status}), "")), \
                patch("subprocess.Popen", return_value=quiet_child()), patch("subprocess.run", side_effect=run):
            self.assertEqual(m.launch(), "")
            entries = [matrix.claude_login_cache.name("stack-user-1", "team-1"),
                       matrix.claude_login_cache.name("stack-user-1", None)]
            sets = [(words, stdin) for words, stdin in calls if words[:2] == ["cloud", "secret"]]
            self.assertEqual([words for words, _ in sets], [["cloud", "secret", "set", e] for e in entries])
            self.assertTrue(all(json.loads(stdin)["credential"] for _, stdin in sets))
            self.assertEqual(calls[-1][0][:3], ["cloud", "connect", "claude"], "the gate's connection, after the cache")
            calls.clear()
            m.launcher = None
            m.quit()
            self.assertEqual(sorted(words for words, _ in calls), sorted([["cloud", "secret", "rm", e] for e in entries]
                             + [["cloud", "connections", "--remove", "conn-1", "--keychain-account", "claude-token-0a1b2c3d"]]))
        self.assertEqual(matrix.start_login("claude", "pass"), [])


class TrustTests(unittest.TestCase):
    """A fixture is trusted on this Mac before its cell, as a person does: an untrusted folder's Cloud start is
    refused before any machine (#41079), which turned every cell red at 0.0 s. Every decision the run writes is
    put back at teardown, so the person's trust.json is as it was (#41547 review F1)."""

    # `cmux --json setup trust FOLDER [--level L]` over a JSON record at $FAKE_TRUST, answering as the real one
    # does: `recorded` (the level before), `written` (the folder whose record changed; absent when it held it).
    FAKE = """#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
store = os.environ["FAKE_TRUST"]
if os.environ.get("FAKE_FAIL"):
    print(json.dumps({"code": "failed", "message": "no daemon"})); sys.exit(1)
assert args[:3] == ["--json", "setup", "trust"], args
folder = args[3]
level = args[args.index("--level") + 1] if "--level" in args else "trusted"
record = json.load(open(store)) if os.path.exists(store) else {}
before = record.get(folder)
report = {"folder": folder, "recorded": before}
if before != (None if level == "unknown" else level):
    if level == "unknown":
        record.pop(folder, None)
    else:
        record[folder] = level
    with open(store, "w") as f:
        json.dump(record, f, sort_keys=True)
    report["written"] = folder
print(json.dumps({"ok": True, "result": report}))
"""

    def matrix_with_fake(self, folder: Path, **env) -> "matrix.Matrix":
        cli = folder / "cmux"
        cli.write_text(self.FAKE)
        cli.chmod(0o755)
        m = matrix.Matrix(matrix.parse_args(["--cli", str(cli), "--out", "/tmp/x"]))
        m.env.update({"FAKE_TRUST": str(folder / "trust.json"), **env})
        return m

    def test_a_run_leaves_trust_json_as_it_was(self):
        with tempfile.TemporaryDirectory() as folder:
            store = Path(folder) / "trust.json"
            store.write_text(json.dumps({"/kept": "trusted", "/fixtures/dirty": "untrusted"}, sort_keys=True))
            before = store.read_bytes()
            m = self.matrix_with_fake(Path(folder))
            for name in ("small-repo", "dirty", "secrets"):
                self.assertEqual(m.trust(Path("/fixtures") / name), "")
            self.assertEqual(json.loads(store.read_text())["/fixtures/small-repo"], "trusted")
            self.assertEqual(m.forget_trust(), [])
            self.assertEqual(json.loads(store.read_bytes()), json.loads(before))
            self.assertEqual(m.trusted, [])

    def test_a_folder_already_trusted_is_left_trusted(self):
        with tempfile.TemporaryDirectory() as folder:
            store = Path(folder) / "trust.json"
            store.write_text(json.dumps({"/fixtures/small-repo": "trusted"}))
            m = self.matrix_with_fake(Path(folder))
            self.assertEqual(m.trust(Path("/fixtures/small-repo")), "")
            m.forget_trust()
            self.assertEqual(json.loads(store.read_text()), {"/fixtures/small-repo": "trusted"})

    def test_a_trust_that_fails_is_the_cells_failure_and_records_nothing(self):
        with tempfile.TemporaryDirectory() as folder:
            m = self.matrix_with_fake(Path(folder), FAKE_FAIL="1")
            note = m.trust(Path(folder) / "small-repo")
            self.assertTrue(note.startswith("fail: trust: "), note)
            self.assertIn("no daemon", note)
            self.assertEqual(m.trusted, [])


class StopTests(unittest.TestCase):
    def test_a_cancelled_run_starts_no_more_cell_work(self):
        import threading
        m = matrix.Matrix(matrix.parse_args(["--cli", "/bin/sleep", "--out", "/tmp/x"]))
        m.stop()
        self.assertTrue(m.run_cell("small-repo", "claude", Path("/tmp"), "", word="w", canary="",
                                   read_only=False)["result"].startswith("skipped"))
        answer = []
        worker = threading.Thread(target=lambda: answer.append(m.cmux("600")))
        worker.start()
        worker.join(5)
        self.assertEqual(answer[0][0], 130)

    def test_stop_ends_the_calls_cells_wait_on(self):
        import threading
        import time
        m = matrix.Matrix(matrix.parse_args(["--cli", "/bin/sleep", "--out", "/tmp/x"]))
        answer = []
        worker = threading.Thread(target=lambda: answer.append(m.cmux("600", timeout=600)))
        worker.start()
        deadline = time.monotonic() + 5
        while not m.children and time.monotonic() < deadline:
            time.sleep(0.05)
        started = time.monotonic()
        m.stop()
        worker.join(10)
        self.assertLess(time.monotonic() - started, 5)
        self.assertNotEqual(answer[0][0], 0)


    def test_a_child_started_while_stopping_is_ended_too(self):
        import threading
        import time
        m = matrix.Matrix(matrix.parse_args(["--cli", "/bin/sleep", "--out", "/tmp/x"]))
        real = matrix.subprocess.Popen

        def popen_then_stop(*args, **kwargs):  # stop() lands after the check, before registration
            child = real(*args, **kwargs)
            m.stop()
            return child
        matrix.subprocess.Popen = popen_then_stop
        try:
            answer = []
            worker = threading.Thread(target=lambda: answer.append(m.cmux("600", timeout=600)))
            started = time.monotonic()
            worker.start()
            worker.join(10)
        finally:
            matrix.subprocess.Popen = real
        self.assertLess(time.monotonic() - started, 5)
        self.assertNotEqual(answer[0][0], 0)

    def test_sigterm_while_the_main_thread_holds_the_lock_does_not_deadlock(self):
        import os
        import signal
        import threading
        import time
        m = matrix.Matrix(matrix.parse_args(["--cli", "/bin/sleep", "--out", "/tmp/x"]))

        class Cancelled(Exception):
            pass

        def handler(signum, frame):
            m.stop()
            raise Cancelled
        previous = signal.signal(signal.SIGTERM, handler)
        answer = []
        worker = threading.Thread(target=lambda: answer.append(m.cmux("600", timeout=600)))
        worker.start()
        deadline = time.monotonic() + 5
        while not m.children and time.monotonic() < deadline:
            time.sleep(0.05)
        started = time.monotonic()
        try:
            with self.assertRaises(Cancelled):
                with m.lock:  # as launch(), sweep() and kill() hold it
                    os.kill(os.getpid(), signal.SIGTERM)
                    time.sleep(5)  # sleep-ok: the held-lock work the SIGTERM must cut short (the test asserts < 5 s)
        finally:
            signal.signal(signal.SIGTERM, previous)
        worker.join(10)
        self.assertLess(time.monotonic() - started, 5)
        self.assertNotEqual(answer[0][0], 0)


if __name__ == "__main__":
    unittest.main()
