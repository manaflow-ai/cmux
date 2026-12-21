#!/usr/bin/env python3
"""Exercise the real DEV proof without launching an app or creating a Cloud machine."""

import base64
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/cmux-next/cloud-chat-proof.py"
STAGING_API = "https://cloud-api-staging.cmux.dev"
# A fake `claude setup-token` login, shaped as CloudCredentialTransfer.validate wants.
FAKE_TOKEN = "sk-ant-oat01-" + "x" * 40
sys.path.insert(0, str(SCRIPT.parent))
import claude_login_cache  # noqa: E402
import codex_chatgpt_import  # noqa: E402
import proof_model_stub  # noqa: E402

# A fake Codex auth.json body and the acpmux home its import makes (codex_chatgpt_import.Import, faked here).
FAKE_CODEX_AUTH = '{"tokens": {"id_token": "fake-codex-login"}}'
FAKE_CODEX_HOME = "/tmp/ccp-acp-test"


class FakeCodexImport:
    """codex_chatgpt_import.Import without a daemon: `prepare` answers `answer`, `clear` leaves nothing."""
    made: list = []
    answer: dict = {}

    def __init__(self):
        self.prepared, self.cleared = None, False
        FakeCodexImport.made.append(self)

    def prepare(self, bundle, auth_text, config_file=None):
        self.prepared = (bundle, auth_text)
        self.config_file = config_file
        return dict(FakeCodexImport.answer)

    def clear(self):
        self.cleared = True
        return []


class CloudChatProofTests(unittest.TestCase):
    def run_proof(self, *, backend_name="staging", backend=None, environment=None, wrong_bundle=False,
                  signed_in=True, reply="CLOUD_BROWSER_PROOF_OK title=Example Domain", cleanup_exit=0, app_exits=True,
                  from_folder=False, folder_reply=True, cut_off_chat=False, grant=False, login="", agent="claude",
                  cache=False, secret_exit=0, cli_takes_login=True, shipped=False, codex_import=None,
                  other_machines=(), resuming_kills=None, owner_stop_exit=0, owner_pids=(),
                  list_failure=None, no_start_id=False, changed_machines=None,
                  owner_survives=False, model_stub=False, fixture_failure=False, cut_off_fixture=False,
                  browser_events=None, stub_log_rows=()):
        calls = []
        owners = list(owner_pids)
        signals = []
        stored = {}
        codex = agent == "codex"
        stub_codex_auth = proof_model_stub.codex_login() if model_stub else FAKE_CODEX_AUTH
        stub_claude_token = proof_model_stub.claude_login() if model_stub else FAKE_TOKEN
        FakeCodexImport.made = []
        FakeCodexImport.answer = codex_import or {
            "home": FAKE_CODEX_HOME,
            "connection": {"id": "chatgpt", "kind": "chatgpt-plan", "serves_cloud": True, "signed_in": True}}
        imported = "home" in FakeCodexImport.answer
        folders = []
        configs = []
        claude_homes = set()
        clock = 0.0
        auth_reads = 0
        expected_api = STAGING_API if backend_name == "staging" else "https://cloud-api.cmux.dev"
        backend = expected_api if backend is None else backend
        environment = backend_name if environment is None else environment
        launcher = Mock()
        launcher.wait.return_value = 0
        launcher.poll.return_value = 0  # `open -W` already returned; launch_diagnostics records it
        if not app_exits:
            launcher.wait.side_effect = subprocess.TimeoutExpired("open", 60)

        def sleep(seconds):
            nonlocal clock
            clock += seconds

        with tempfile.TemporaryDirectory(prefix="cloud-chat-proof-test-") as temporary:
            # Both backend proofs must launch the exact same installed bundle.
            app = Path("/Applications/Cloud Proof.app")
            evidence_path = Path(temporary) / "evidence.json"
            if shipped:
                # The published cmux NIGHTLY: a real bundle whose Info.plist names the shipped bundle id.
                app = Path(temporary).resolve() / "cmux NIGHTLY.app"
                (app / "Contents").mkdir(parents=True)
                import plistlib
                (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.cmuxterm.app.nightly"}))

            listings = 0
            chats = []
            fixture = {"exists": False, "installed": False}

            def bridge_run(command, env, timeout, input=None):
                nonlocal listings
                # Cloud v2's command line (#75040), beside the app's `cmux`: it signs in with this app's token
                # command and never gets this runner's model or GitHub login.
                self.assertEqual(json.loads(env["CMUX_CLOUD_V2_TOKEN_COMMAND"]),
                                 [str(app / "Contents/Resources/bin/cmux"), "--json", "auth", "token"])
                self.assertEqual((env["CMUX_CLOUD_V2_GITHUB_LOGIN"], env["CMUX_CLOUD_V2_GIT_IDENTITY"]), ("off", "off"))
                # Cloud v2 on the selected backend's API, as the app hands it to its own bridge (else: localhost).
                self.assertEqual(env["CMUX_CLOUD_V2_URL"], expected_api + "/v1/cloud/v2")
                for name in ("CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "OPENAI_API_KEY", claude_login_cache.TOKEN_ENV,
                             "CODEX_AUTH_JSON"):
                    self.assertNotIn(name, env)
                self.assertFalse(any(FAKE_TOKEN in word or FAKE_CODEX_AUTH in word for word in command))
                self.assertGreater(timeout, 0)
                if command[1] == "mcp":
                    self.assertTrue(model_stub)
                    request = json.loads(input.splitlines()[-1])
                    self.assertEqual(request["params"], {"name": "machine_create", "arguments": {"name": "ccp-999"}})
                    calls.append(["bridge", "machine_create"])
                    fixture["exists"] = not fixture_failure
                    if cut_off_fixture:
                        signal.getsignal(signal.SIGTERM)(signal.SIGTERM, None)
                        self.fail("the cut-off handler must end the proof")
                    result = ({"isError": True, "structuredContent": {"error": {"code": "not_signed_in", "message": "refused"}}}
                              if fixture_failure else {"structuredContent": {"machine_id": "machine-proof"}})
                    return subprocess.CompletedProcess(command, 0, json.dumps({"id": 2, "result": result}), "")
                self.assertEqual(command[1], "cloud")
                words = ["bridge", *command[2:]]
                calls.append(words)
                code, value = 0, None
                if words[1] == "start-chat" and cut_off_chat:
                    chats.append({"thread_id": "thread-proof", "machine_id": "machine-proof", "title": "ccp-999"})
                    signal.getsignal(signal.SIGTERM)(signal.SIGTERM, None)
                    self.fail("the cut-off handler must end the proof")
                elif words[1] == "start-chat":
                    if model_stub and not fixture["installed"]:
                        # A real backend refuses the old holder before fixture installation.
                        fixture["exists"] = False
                        return subprocess.CompletedProcess(command, 1, json.dumps({
                            "error": "no team model route and no login", "code": "cloud_setup_required"}), "")
                    self.assertEqual(words[2:4], ["--prompt", words[3]])
                    self.assertIn("https://example.com/?cmux_browser_proof=", words[3])
                    rest = words[4:]
                    answer = reply
                    folder_answer = None
                    if from_folder:
                        # A plain folder outside home, holding only the one file whose word the prompt never names.
                        self.assertEqual(rest[2], "--folder")
                        folder = Path(rest[3])
                        folders.append(folder)
                        self.assertEqual([path.name for path in folder.iterdir()], ["cmux-folder-proof.txt"])
                        self.assertFalse(str(folder).startswith(str(Path.home()) + "/"))
                        word = (folder / "cmux-folder-proof.txt").read_text().strip()
                        self.assertNotIn(word, words[3])
                        self.assertIn("cmux-folder-proof.txt", words[3])
                        if reply and folder_reply:
                            answer = f"{reply} folder={word}"
                        rest = rest[:2] + rest[4:]
                        folder_answer = {"mode": "copied"}
                    # No `--login`: a v2 chat runs on the Cloud model route, and the bridge never copies a login.
                    if model_stub:
                        self.assertEqual(rest[2:4], ["--machine", "machine-proof"])
                        self.assertIn("--no-model-login", rest)
                        rest = rest[:2] + rest[4:]
                        rest.remove("--no-model-login")
                    self.assertEqual(rest, ["--agent", agent, "--title", "ccp-999", "--no-github-login", "--wait",
                                            "--timeout", "600", "--json"])
                    if no_start_id:
                        return subprocess.CompletedProcess(command, 1, "", "start unavailable")
                    chats.append({"thread_id": "thread-proof", "machine_id": "machine-proof", "title": "ccp-999"})
                    value = {"thread_id": "thread-proof", "machine_id": "machine-proof", "reply": answer,
                             "stages": {"machine_ms": 1, "turn_ms": 2}, **({"folder": folder_answer} if folder_answer else {})}
                elif words[1] == "exec":
                    self.assertTrue(fixture["exists"])
                    self.assertEqual(words[2:6], ["--machine", "machine-proof", "--json", "--"])
                    shell = words[-1]
                    if shell == 'printf %s "$HOME"':
                        stdout = "/home/cmux"
                    elif shell == proof_model_stub.LOG_COMMAND:
                        bearer = proof_model_stub.bearer(not codex, stub_codex_auth if codex else stub_claude_token)
                        stdout = "\n".join(json.dumps({
                            "method": "POST", "step": index, "protocol": "openai" if codex else "anthropic",
                            "cred_sha256": hashlib.sha256(bearer.encode()).hexdigest(), **row,
                        }) for index, row in enumerate(stub_log_rows or ({},)))
                    elif "stub-ready" in shell:
                        fixture["installed"] = True
                        stdout = "stub-ready 4321"
                    else:
                        self.assertTrue(fixture["installed"])
                        stdout = "@@stub-kept"
                    value = {"exit_code": 0, "stdout": stdout, "stderr": ""}
                elif words[1] == "events":
                    self.assertEqual(words[2:], ["thread-proof", "--raw", "--json"])
                    start_words = next(words for words in reversed(calls) if words[1:2] == ["start-chat"])
                    prompt = start_words[start_words.index("--prompt") + 1]
                    browser_url = prompt.split("Navigate to ", 1)[1].split(" with", 1)[0]
                    value = {"events": browser_events(browser_url) if browser_events else [
                        {"seq": 1, "t": "tool", "id": "browser-1", "status": "pending", "title": "Bash",
                         "input": {"command": f"agent-browser open {browser_url}"}},
                        {"seq": 2, "t": "tool", "id": "browser-1", "status": "completed", "title": "Bash",
                         "input": {"command": f"agent-browser open {browser_url}"},
                         "content": [{"text": "Example Domain"}]}]}
                elif words[1:] == ["doctor", "--json"]:
                    # Cloud v2's own sign-in read (no token in its answer): what a shipped build names its user by.
                    value = {"signed_in": signed_in, "user_id": "stack-user-1", "team_id": "team-1"}
                elif words[1:3] == ["machines", "list"]:
                    listings += 1
                    if list_failure == "machines":
                        return subprocess.CompletedProcess(command, 1, "", "list failed")
                    if list_failure == "invalid machines":
                        return subprocess.CompletedProcess(command, 0, "{}", "")
                    rows = changed_machines if listings > 1 and changed_machines is not None else other_machines
                    rows = [{"state": "ready", "keep": False, "pooled": False,
                             "last_active_at": row.get("created_at"), **row} for row in rows]
                    value = {"machines": [*rows, {"machine_id": "machine-other", "name": "another-run"}] + (
                        [{"machine_id": "machine-proof", "name": "ccp-999"}] if fixture["exists"] else [])}
                elif words[1] == "chats":
                    self.assertEqual(words[2:], ["--json"])
                    if list_failure == "chats":
                        return subprocess.CompletedProcess(command, 1, "", "list failed")
                    if list_failure == "invalid chats":
                        return subprocess.CompletedProcess(command, 0, '{"chats": {}}', "")
                    value = {"chats": chats + [{"thread_id": "t-other", "machine_id": "machine-other", "title": "another-run"}]}
                elif words[1:3] == ["machines", "delete"]:
                    self.assertIn(words[3], {"machine-proof", *(row["machine_id"] for row in other_machines)})
                    if (resuming_kills or {}).get(words[3], 0):
                        resuming_kills[words[3]] -= 1
                        return subprocess.CompletedProcess(command, 1, json.dumps({
                            "error": "machine is resuming", "code": "machine.busy"}), "")
                    code = cleanup_exit
                    value = {"deleted": code == 0}
                else:
                    self.fail(f"Unexpected bridge invocation: {words!r}")
                return subprocess.CompletedProcess(command, code, json.dumps(value if code == 0 else {
                    "error": "the machine is busy", "code": "machine.busy"}), "")

            def run(command, *, env=None, capture_output, text, timeout, input=None):
                nonlocal clock, auth_reads
                clock += 0.25
                if command[0] == "/usr/bin/pgrep" and "--headless --session" in command[-1]:
                    # The NIGHTLY session's owner process, left up by an earlier run (run 48136800878).
                    return subprocess.CompletedProcess(command, 0 if owners else 1,
                                                       "".join(f"{pid}\n" for pid in owners), "")
                if command[0] == "/usr/bin/pgrep":
                    # launch_diagnostics (#64908) lists the app's processes when a launch never answers.
                    return subprocess.CompletedProcess(command, 1, "", "")
                if command[0] == str(app / "Contents/Resources/bin/cmux-cloud-v2-bridge"):
                    return bridge_run(command, env, timeout, input)
                self.assertEqual(command[0], str(app / "Contents/Resources/bin/cmux"))
                # The token reaches the CLI on `cloud secret set`'s stdin only, never its environment or argv.
                self.assertNotIn(claude_login_cache.TOKEN_ENV, env)
                self.assertFalse(any(FAKE_TOKEN in word for word in command))
                self.assertEqual(env["CMUX_SOCKET_PATH"], "/tmp/cmux-debug-ccp-999.sock")
                # The Codex login reaches only the import's file, never a CLI's environment or argv.
                self.assertNotIn("CODEX_AUTH_JSON", env)
                self.assertFalse(any(FAKE_CODEX_AUTH in word for word in command))
                if codex:
                    # Every CLI call of a Codex proof reads the home that holds the imported connection.
                    self.assertEqual(env.get("ACPMUX_HOME"), FAKE_CODEX_HOME)
                else:
                    # A Claude proof's CLI calls read the run's own fresh acpmux home, the app's, never ~/.acpmux
                    # (run 46214019386: `cloud connect claude` found no daemon there).
                    home = env.get("ACPMUX_HOME") or ""
                    self.assertTrue(Path(home).name.startswith("ccp-acp-"), home)
                    claude_homes.add(home)
                config = env.get("CMUX_NEXT_CONFIG_FILE")
                if grant:
                    # The app's own scratch cmux.json, private to this run, holding only the consent.
                    path = Path(config)
                    self.assertEqual(path.name, "cmux-next.json")
                    self.assertEqual(path.stat().st_mode & 0o777, 0o600)
                    self.assertEqual(json.loads(path.read_text()), {"cloud": {"useMyClaudeLoginOnMyCloudMachines": True}})
                    if path not in configs:
                        configs.append(path)
                elif codex:
                    if Path(config) not in configs:
                        configs.append(Path(config))
                    # A Codex proof's app runs on a scratch settings file too, the one its import's daemon wrote the
                    # chatgpt route beside (staging run 46680355774: the route went to the default folder and the app
                    # listed only `codex-login`).
                    path = Path(config)
                    self.assertEqual(path.name, "cmux-next.json")
                    self.assertEqual(json.loads(path.read_text()), {})
                    self.assertEqual(FakeCodexImport.made[-1].config_file, path)
                else:
                    self.assertEqual(config, os.environ.get("CMUX_NEXT_CONFIG_FILE"))
                self.assertTrue(capture_output)
                self.assertTrue(text)
                self.assertGreater(timeout, 0)
                words = command[1:]
                calls.append(words)
                code = 0
                if words == ["app", "identify", "--json"]:
                    value = {"pid": 200, "app_bundle_path": "/Applications/Other.app" if wrong_bundle else str(app)}
                elif words == ["app", "call", "auth.status", "--json"]:
                    if shipped:
                        self.fail("a shipped build refuses app call (app.call_debug_only)")
                    auth_reads += 1
                    # The launched app can answer while its session is still restoring.
                    value = {"signed_in": signed_in and auth_reads > 1,
                             "backend": backend, "cloud_environment": environment,
                             "user_id": "stack-user-1", "team_id": "team-1"}
                elif words[:2] == ["setup", "trust"]:
                    # A --from-folder proof trusts its own new folder first (the start refuses an untrusted one).
                    value = {"trusted": True}
                elif words[:3] == ["cloud", "secret", "set"]:
                    code = secret_exit
                    stored[words[3]] = json.loads(input)
                    value = {"stored": code == 0}
                elif words[:3] == ["cloud", "secret", "rm"]:
                    stored.pop(words[3], None)
                    value = {"removed": True}
                elif words[:3] == ["cloud", "connect", "claude"]:
                    # The token reaches `connect` on stdin only; the gate needs this connection (not the cache).
                    self.assertIn("--token-stdin", words)
                    self.assertEqual(input, stub_claude_token)
                    value = {"connection": {"id": "conn-proof", "serves_cloud": True},
                             "keychain": {"service": "cmux-model-key", "account": "claude-token-0a1b2c3d"}}
                elif words[:3] == ["cloud", "connections", "--remove"]:
                    self.assertEqual(words[3:], ["conn-proof", "--keychain-account", "claude-token-0a1b2c3d"])
                    value = {"removed": "conn-proof"}
                elif words == ["vm", "token", "create", "--ttl", "30m", "--json"]:
                    value = {"stored": True}
                elif words == ["vm", "token", "revoke", "--json"]:
                    value = {"revoked": True, "removed": True}
                elif words == ["cloud", "list-machines", "--json"]:
                    return subprocess.CompletedProcess(command, 1, "", "cloudListMachines unavailable")
                elif words == ["app", "quit", "--json"]:
                    value = {"quitting": True}
                elif words == ["daemon", "stop"]:
                    # A shipped app's launch first stops the session's owner (any NIGHTLY copy's).
                    self.assertGreaterEqual(timeout, 120, "the stop waits out the CLI's own 120 s restore wait")
                    code = owner_stop_exit
                    value = {"stopped": code == 0}
                else:
                    self.fail(f"Unexpected CLI invocation: {words!r}")
                return subprocess.CompletedProcess(command, code,
                                                   json.dumps({"result": value}), "")

            argv = [str(SCRIPT), "--app", str(app), "--tag", "ccp-999",
                    "--prompt", "Return the marker.", "--agent", agent,
                    "--cloud-backend", backend_name, "--expected-api-origin", expected_api,
                    "--evidence", str(evidence_path)] + (["--from-folder"] if from_folder else []) \
                + (["--grant-claude-login"] if grant else []) + (["--login", login] if login else []) \
                + (["--cache-claude-login"] if cache else []) + (["--model-stub"] if model_stub else [])
            token_env = {claude_login_cache.TOKEN_ENV: FAKE_TOKEN} if cache else {}
            if codex:
                token_env["CODEX_AUTH_JSON"] = FAKE_CODEX_AUTH
            handlers = {each: signal.getsignal(each) for each in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
            self.addCleanup(lambda: [signal.signal(each, handler) for each, handler in handlers.items()])
            # The app launch is the one Popen the proof makes for itself; a failed launch also streams the app's
            # unified log (launch_diagnostics, #64908), which reads as an empty log here.
            launch = Mock(return_value=launcher)

            def kill(pid, signum):
                # Only the owner pids the fake pgrep names are ever signalled; they go unless they survive.
                self.assertIn(pid, owner_pids)
                signals.append((pid, signum))
                if not owner_survives and pid in owners:
                    owners.remove(pid)

            def popen(command, **kwargs):
                if command[1:2] == ["show"] and "--predicate" in command:
                    log = Mock()
                    log.stdout = iter(())
                    log.wait.return_value = 0
                    return log
                return launch(command, **kwargs)

            proof_output = io.StringIO()
            with patch.object(sys, "argv", argv), patch("subprocess.run", side_effect=run), \
                    patch.dict(os.environ, token_env), \
                    patch.object(claude_login_cache, "probe", return_value=("ok", "HTTP 200")), \
                    patch("subprocess.Popen", side_effect=popen), \
                    patch.object(codex_chatgpt_import, "Import", FakeCodexImport), \
                    patch.object(proof_model_stub, "codex_login", return_value=stub_codex_auth), \
                    patch.object(proof_model_stub, "claude_login", return_value=stub_claude_token), \
                    patch.object(proof_model_stub, "start_check_stub", return_value=(Mock(), "http://127.0.0.1:12345", "")), \
                    patch("time.monotonic", side_effect=lambda: clock), \
                    patch("time.sleep", side_effect=sleep), patch("os.kill", side_effect=kill), \
                    contextlib.redirect_stdout(proof_output):
                with self.assertRaises(SystemExit) as stopped:
                    runpy.run_path(str(SCRIPT), run_name="__main__")
            self.proof_output = proof_output.getvalue()
            self.kill_signals = signals
            if owners:
                # An owner that survives its own process's SIGKILL fails the proof before any launch.
                self.assertEqual(launch.call_count, 0)
                return stopped.exception.code, json.loads(evidence_path.read_text()), calls
            expected_launch = ["/usr/bin/open", "-W", "-g", "-n", "--env", "CMUX_NEXT_SOCKET_PATH=/tmp/cmux-debug-ccp-999.sock",
                               "--env", "CMUX_NEXT_ALLOW_SECOND_INSTANCE=1"]
            if launch.call_count:
                # The app gets its own Chief home, never the runner account's ~/.cmux/chief/default: that home's Chief
                # ran agent turns on a CI runner (run 49577929093).
                chief = [a for a in launch.call_args[0][0] if a.startswith("CMUX_NEXT_CHIEF_HOME=")]
                self.assertEqual(len(chief), 1, "The launch names its own Chief home")
                chief_home = chief[0].split("=", 1)[1]
                self.assertTrue(chief_home.startswith("/tmp/ccp-chief-"), chief_home)
                self.assertFalse(Path(chief_home).exists(), "The proof removes its Chief home")
                expected_launch += ["--env", "CMUX_NEXT_CHIEF_ISOLATED=1", "--env", f"CMUX_NEXT_CHIEF_HOME={chief_home}"]
            if codex:
                # The import ran once, before the launch, on the job's Codex login, and was cleared after the quit.
                self.assertEqual(len(FakeCodexImport.made), 1)
                self.assertEqual(FakeCodexImport.made[0].prepared[1], stub_codex_auth)
                self.assertEqual(FakeCodexImport.made[0].cleared, True)
                if not imported:
                    self.assertEqual(launch.call_count, 0, "A refused import fails before the app launches")
                    self.assertTrue(evidence_path.is_file(), "Every terminal outcome must write its evidence")
                    return stopped.exception.code, json.loads(evidence_path.read_text()), calls
                expected_launch += ["--env", f"ACPMUX_HOME={FAKE_CODEX_HOME}"]
            else:
                self.assertEqual(FakeCodexImport.made, [], "A Claude proof imports no Codex login")
                self.assertEqual(len(claude_homes), 1, evidence_path.read_text())
                home = next(iter(claude_homes))
                expected_launch += ["--env", f"ACPMUX_HOME={home}"]
                if model_stub and cache:
                    expected_launch += ["--env", f"{proof_model_stub.CHECK_BASE_ENV}=http://127.0.0.1:12345"]
                self.assertFalse(Path(home).exists(), "The proof removes its acpmux home")
            if grant or codex:
                self.assertEqual(len(configs), 1, "The CLI and the launch read one scratch cmux.json")
                expected_launch += ["--env", f"CMUX_NEXT_CONFIG_FILE={configs[0]}"]
                self.assertFalse(configs[0].parent.exists(), "The proof removes its scratch cmux.json")
            self.assertEqual(launch.call_count, 1)
            launch_args, launch_kwargs = launch.call_args
            # The app's own stdout and stderr go to the proof's scratch files, read only when it never answers.
            launched = list(launch_args[0])
            output = launched.index("--stdout")
            self.assertEqual(launched[output + 2], "--stderr")
            self.assertEqual([Path(launched[output + 1]).name, Path(launched[output + 3]).name], ["app.stdout", "app.stderr"])
            self.assertFalse(Path(launched[output + 1]).parent.exists(), "The proof removes the app's output files")
            del launched[output:output + 4]
            self.assertEqual(launched, expected_launch + [str(app), "--args", "--cloud-backend", backend_name])
            self.assertEqual(launch_kwargs["stdout"], subprocess.DEVNULL)
            self.assertEqual(launch_kwargs["stderr"], subprocess.DEVNULL)
            self.assertNotIn(claude_login_cache.TOKEN_ENV, launch_kwargs["env"], "The launcher never inherits the Claude token")
            # `open` hands the app the launcher's environment: CMUX_SOCKET_PATH there marks another cmux and the
            # app drops CMUX_NEXT_SOCKET_PATH (the daily proof's app.unreachable from 11-17).
            self.assertNotIn("CMUX_SOCKET_PATH", launch_kwargs["env"], "The launched app never inherits a cmux marker")
            launcher.wait.assert_called_once_with(timeout=60)
            self.assertTrue(evidence_path.is_file(), "Every terminal outcome must write its evidence")
            for folder in folders:
                self.assertFalse(folder.exists(), "The proof removes the folder it made")
            self.assertEqual(stored, {}, "The proof removes every cached login it stored")
            return stopped.exception.code, json.loads(evidence_path.read_text()), calls

    def test_model_fixture_is_ready_before_auth_checked_chat_for_each_backend_and_agent(self):
        for backend in ("staging", "prod"):
            for agent in ("claude", "codex"):
                with self.subTest(backend=backend, agent=agent):
                    code, evidence, calls = self.run_proof(backend_name=backend, agent=agent, model_stub=True,
                                                           cache=agent == "claude", grant=agent == "claude")
                    self.assertEqual(code, 0, evidence)
                    self.assertEqual(evidence["machine_cleanup"], "killed")
                    starts = [c for c in calls if c[:2] == ["bridge", "start-chat"]]
                    self.assertEqual(len(starts), 1, "no unauthenticated holder chat")
                    self.assertIn("--prompt", starts[0])
                    self.assertLess(calls.index(["bridge", "machine_create"]), calls.index(starts[0]))

    def test_fixture_auth_refusal_stops_before_chat(self):
        code, evidence, calls = self.run_proof(agent="codex", model_stub=True, fixture_failure=True)
        self.assertNotEqual(code, 0)
        self.assertFalse(any(c[:2] == ["bridge", "start-chat"] for c in calls))
        self.assertIn("not_signed_in", json.dumps(evidence))

    def test_cancelled_fixture_without_chat_is_cleaned_by_exact_name(self):
        code, evidence, calls = self.run_proof(agent="codex", model_stub=True, cut_off_fixture=True)
        self.assertNotEqual(code, 0)
        self.assertEqual(evidence["machine_cleanup"], "killed")
        self.assertFalse(any(c[:2] == ["bridge", "start-chat"] for c in calls))
        self.assertIn(["bridge", "machines", "delete", "machine-proof", "--json"], calls)

    def test_browser_title_comes_from_the_completed_calls_terminal(self):
        def events(url, tool_id="browser-1", status="completed", terminal_id="term-1", output_terminal_id=None):
            output_terminal_id = output_terminal_id or terminal_id
            return [
                {"t": "tool", "id": "browser-1", "status": "pending", "title": "Example Domain",
                 "input": {"command": f"agent-browser open {url}"}},
                {"t": "tool", "id": "browser-1", "status": status,
                 "content": [{"type": "terminal", "terminalId": terminal_id}]},
                {"t": "tool_output", "id": tool_id, "terminalId": output_terminal_id, "data": "Example "},
                {"t": "tool_output", "id": tool_id, "terminalId": output_terminal_id, "data": "Domain\r\n"},
            ]

        # Cloud v2's raw chat events carry the protocol's ToolStatus (pending, running, done, failed):
        # its machine maps ACP's "completed" to "done" (cloud-ts/apps/machine/src/agents/map.ts toolStatus).
        for tool_id, status, terminal_id, output_terminal_id, passed in (
                ("browser-1", "completed", "term-1", "term-1", True),
                ("browser-1", "done", "term-1", "term-1", True),
                ("other-1", "completed", "term-1", "term-1", True),
                ("other-1", "done", "term-1", "term-1", True),
                ("other-1", "completed", "term-1", "other-term", False),
                ("other-1", "done", "term-1", "other-term", False),
                ("browser-1", "running", "term-1", "term-1", False),
                ("browser-1", "failed", "term-1", "term-1", False)):
            with self.subTest(tool_id=tool_id, status=status, terminal_id=terminal_id,
                              output_terminal_id=output_terminal_id):
                code, evidence, _ = self.run_proof(
                    browser_events=lambda url: events(url, tool_id, status, terminal_id, output_terminal_id)
                )
                proof = next(step["browser_proof"] for step in evidence["steps"]
                             if step["step"] == "cloud browser event proof")
                self.assertEqual(code == 0, passed)
                self.assertEqual(proof["page_read_observed"], passed)

    def test_codex_browser_title_can_use_its_model_stub_exit_receipt(self):
        browser, other = "call_stub0100000001", "call_stub0000000002"
        for status, output_id, data, receipt_id, exit_code, auth, passed in (
            ("running", browser, "Example Domain\n", browser, 0, {}, True),
            ("running", browser, "Example Domain\n", browser, 1, {}, False),
            ("done", browser, "Example Domain\n", browser, 1, {}, False),
            ("running", browser, "Example Domain\n", browser, None, {}, False),
            ("running", browser, "Example Domain\n", other, 0, {}, False),
            ("running", other, "Example Domain\n", browser, 0, {}, False),
            ("running", browser, "no browser read the page\n", browser, 0, {}, False),
            ("failed", browser, "Example Domain\n", browser, 0, {}, False),
            ("running", browser, "Example Domain\n", browser, 0, {"cred_sha256": "other"}, False),
        ):
            with self.subTest(status=status, output_id=output_id, data=data, receipt_id=receipt_id,
                              exit_code=exit_code, auth=auth):
                def events(url):
                    return [
                        {"t": "tool", "id": browser, "status": status,
                         "input": {"cmd": f"agent-browser open {url}"}},
                        {"t": "tool_output", "id": output_id, "data": data},
                    ]

                rows = ({"issued_call_id": browser}, {"issued_call_id": other},
                        {"exec_exits": [] if exit_code is None else [[receipt_id, exit_code]], **auth})
                code, evidence, _ = self.run_proof(
                    agent="codex", model_stub=True, from_folder=True, browser_events=events, stub_log_rows=rows,
                    reply="Model metadata for the stub was missing.\nCLOUD_BROWSER_PROOF_OK title=Example Domain")
                self.assertEqual(code == 0, passed, evidence)
                step = next(s for s in evidence["steps"] if s["step"] == "cloud browser event proof")
                self.assertEqual(step["browser_proof"]["page_read_observed"], passed)

    def test_browser_failure_logs_panes_and_event_target(self):
        def events(url):
            return [{
                "t": "tool",
                "id": "browser-1",
                "status": "failed",
                "input": {
                    "command": f"agent-browser open {url}",
                    "paneId": "pane-stale",
                    "target": {"paneId": "pane-stale"},
                },
            }]

        code, evidence, _ = self.run_proof(
            browser_events=events,
            reply="CLOUD_BROWSER_PROOF_OK title=Example Domain",
        )
        self.assertNotEqual(code, 0)
        self.assertIn("browser pane ids: pane-stale", self.proof_output)
        self.assertIn("event targets: pane-stale", self.proof_output)

    def assert_no_cloud_work(self, calls):
        self.assertFalse(any(words[:2] == ["vm", "token"] for words in calls))
        self.assertFalse(any(words[:2] == ["bridge", "start-chat"] for words in calls))
        self.assertFalse(any(words[:3] == ["bridge", "machines", "delete"] for words in calls))

    def test_same_app_launch_flag_reads_each_actual_backend_then_reply_and_cleanup(self):
        for backend_name, origin in (("staging", STAGING_API), ("prod", "https://cloud-api.cmux.dev")):
            with self.subTest(backend=backend_name):
                code, evidence, calls = self.run_proof(backend_name=backend_name)
                self.assertEqual(code, 0)
                self.assertEqual(evidence["result"], "pass")
                self.assertEqual(evidence["app"], "/Applications/Cloud Proof.app")
                self.assertEqual(evidence["cloud_environment"], backend_name)
                self.assertEqual(evidence["api_origin"], origin)
                steps = {step["step"]: step for step in evidence["steps"]}
                self.assertEqual(steps["launched app ready"]["pid"], 200)
                self.assertEqual(steps["selected backend active and signed in"]["backend"], origin)
                self.assertTrue(steps["selected backend active and signed in"]["signed_in"])
                # The step records how long the wait took, a measurement and not a budget: this mocked
                # run rounds it to 0 ms, so the proof asserts that it was recorded, never that it is
                # above a threshold.
                self.assertIsInstance(steps["selected backend active and signed in"]["elapsed_ms"], int)
                self.assertEqual(steps["cloud start-chat"]["reply"], "CLOUD_BROWSER_PROOF_OK title=Example Domain")
                self.assertEqual(steps["cloud start-chat"]["thread_id"], "thread-proof")
                self.assertEqual(steps["cloud start-chat"]["machine_id"], "machine-proof")
                self.assertEqual(steps["cloud machines delete"]["exit"], 0)
                self.assertTrue(steps["cloud browser event proof"]["browser_proof"]["page_read_observed"])
                auth = ["app", "call", "auth.status", "--json"]
                self.assertEqual(calls.count(auth), 2)
                chat_index = next(index for index, words in enumerate(calls)
                                  if words[:2] == ["bridge", "start-chat"])
                self.assertLess(max(index for index, words in enumerate(calls) if words == auth), chat_index)
                # Cloud v2 makes no VM agent key (#75040), so there is none to create or revoke.
                self.assertNotIn("revoke VM token", steps)
                self.assertFalse(any(words[:2] == ["vm", "token"] for words in calls))
                self.assertEqual(calls[-1], ["app", "quit", "--json"])
                self.assertEqual(steps["app exited"]["exit"], 0)
                self.assertFalse(any(words[:2] == ["cloud", "env"] for words in calls))
                self.assertEqual(evidence["claude_login"], {"consent_granted": False, "login": None, "cached": False})

    def test_a_shipped_nightly_is_read_signed_in_from_its_machine_list_not_app_call(self):
        code, evidence, calls = self.run_proof(backend_name="prod", shipped=True)
        self.assertEqual(code, 0)
        self.assertEqual(evidence["result"], "pass")
        self.assertEqual(evidence["api_origin"], "https://cloud-api.cmux.dev")
        self.assertFalse(any(words[:2] == ["app", "call"] for words in calls))
        steps = {step["step"]: step for step in evidence["steps"]}
        self.assertEqual(steps["selected backend active and signed in"]["exit"], 0)
        # Before its launch it stops the NIGHTLY session's owner, which any proof copy's left up (run 46345728152).
        self.assertIn(["daemon", "stop"], calls)
        self.assertLess(calls.index(["daemon", "stop"]), calls.index(["app", "identify", "--json"]))
        self.assertIn("stop the app session's owner", steps)
        self.assertIn("owners_before_launch", evidence)

    def test_a_shipped_nightly_whose_owner_stop_timed_out_kills_the_owner_process_and_launches(self):
        # Run 48136800878: `daemon stop` timed out after 30 s and was recorded as a pass; the launch then waited on
        # that owner's stalled restore until "launched app ready" timed out. A failed stop is a failed step, and the
        # proof stops the owner's own process (SIGTERM, then SIGKILL) before it launches.
        code, evidence, calls = self.run_proof(backend_name="prod", shipped=True, owner_stop_exit=124,
                                               owner_pids=(4283,))
        self.assertEqual(code, 0, evidence)
        self.assertEqual(evidence["result"], "pass")
        steps = {step["step"]: step for step in evidence["steps"]}
        self.assertEqual(steps["stop the app session's owner"]["exit"], 124)
        self.assertEqual(steps["stop the stuck session owner's process"]["pids"], [4283])
        self.assertEqual(steps["session owner gone"]["exit"], 0)
        self.assertEqual(self.kill_signals, [(4283, signal.SIGTERM)])

    def test_a_shipped_nightly_whose_owner_survives_its_kill_fails_before_its_launch(self):
        code, evidence, calls = self.run_proof(backend_name="prod", shipped=True, owner_stop_exit=124,
                                               owner_pids=(4283,), owner_survives=True)
        self.assertNotEqual(code, 0)
        self.assertEqual(evidence["result"], "fail: stop the app session's owner")
        steps = {step["step"]: step for step in evidence["steps"]}
        self.assertEqual(steps["stop the stuck session owner's process"]["killed"], [4283])
        self.assertEqual(steps["session owner gone"]["left"], [4283])
        self.assertEqual(self.kill_signals, [(4283, signal.SIGTERM), (4283, signal.SIGKILL)])
        self.assertNotIn(["app", "identify", "--json"], calls)

    def test_a_shipped_nightly_caches_the_login_for_the_user_its_machine_list_names(self):
        # Run 45797490933: the shipped path read sign-in from list-machines but the cache step read `actual`,
        # set only by the dev build's auth.status (NameError). The list's account names the same user and team.
        code, evidence, calls = self.run_proof(backend_name="prod", shipped=True, grant=True, login="pass", cache=True)
        self.assertEqual(code, 0, evidence)
        self.assertEqual(evidence["result"], "pass")
        self.assertFalse(any(words[:2] == ["app", "call"] for words in calls))
        self.assertEqual(evidence["claude_login"]["cached"], True)
        entries = [claude_login_cache.name("stack-user-1", "team-1"), claude_login_cache.name("stack-user-1", None)]
        self.assertEqual([words[3] for words in calls if words[:3] == ["cloud", "secret", "set"]], entries)
        self.assertEqual(sorted(words[3] for words in calls if words[:3] == ["cloud", "secret", "rm"]), sorted(entries))

    def test_grant_claude_login_gives_the_launch_its_consent_and_the_chat_its_login(self):
        # CI's unattended Claude chat on either backend: the consent a Release build's headless start waits for,
        # in the launched app's own cmux.json, and `--login none` (the machine's team gateway), which a DEV
        # build's headless start takes where it would refuse with needs-login-choice.
        for backend_name in ("staging", "prod"):
            with self.subTest(backend=backend_name):
                code, evidence, calls = self.run_proof(backend_name=backend_name, grant=True, login="none")
                self.assertEqual(code, 0, evidence)
                # Cloud v2's start-chat takes no --login (#75040): the word is recorded as not sent.
                self.assertEqual(evidence["claude_login"], {"consent_granted": True, "login": None, "cached": False})
                start = next(words for words in calls if words[:3] == ["bridge", "start-chat", "--prompt"])
                self.assertNotIn("--login", start)

    def test_cache_claude_login_gives_the_account_its_cached_login_and_the_chat_copies_it(self):
        # CI's unattended Claude chat: the account's cached login (what a start copies to its own machine), stored
        # for the run under the team's and the personal scope the app reads, then `--login pass` copies it.
        for backend_name in ("staging", "prod"):
            with self.subTest(backend=backend_name):
                code, evidence, calls = self.run_proof(backend_name=backend_name, grant=True, login="pass", cache=True)
                self.assertEqual(code, 0, evidence)
                self.assertEqual(evidence["claude_login"], {"consent_granted": True, "login": None, "cached": True,
                                                             "connection": True,
                                                             "rotation": ["slot 0 of 1 ok (HTTP 200)"]})
                entries = [claude_login_cache.name("stack-user-1", "team-1"),
                           claude_login_cache.name("stack-user-1", None)]
                self.assertEqual([words[3] for words in calls if words[:3] == ["cloud", "secret", "set"]], entries)
                self.assertEqual(sorted(words[3] for words in calls if words[:3] == ["cloud", "secret", "rm"]),
                                 sorted(entries))
                chat = next(index for index, words in enumerate(calls) if words[:3] == ["bridge", "start-chat", "--prompt"])
                last_set = max(index for index, words in enumerate(calls) if words[:3] == ["cloud", "secret", "set"])
                self.assertLess(last_set, chat, "the login is cached before the start reads it")
                self.assertNotIn("--login", calls[chat])
                self.assertNotIn(FAKE_TOKEN, json.dumps(evidence))
                self.assertEqual(sum(words[:3] == ["cloud", "connections", "--remove"] for words in calls), 1,
                                 "the run's connection and its Keychain item go at the end")

    def test_a_failed_cache_fails_before_any_machine_and_still_removes_it(self):
        code, evidence, calls = self.run_proof(grant=True, login="pass", cache=True, secret_exit=1)
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: cache claude login")
        self.assertFalse(any(words[:2] == ["bridge", "start-chat"] for words in calls))
        self.assertTrue(any(words[:3] == ["cloud", "secret", "rm"] for words in calls))

    def test_cache_claude_login_refuses_without_a_setup_token_login(self):
        argv = [str(SCRIPT), "--app", "/Applications/Cloud Proof.app", "--tag", "ccp-999", "--cloud-backend",
                "staging", "--expected-api-origin", STAGING_API, "--evidence", "/dev/null", "--cache-claude-login"]
        for value in ("", "not-a-login", "sk-ant-api03-" + "x" * 40):
            with self.subTest(value=value), patch.object(sys, "argv", argv), \
                    patch.dict(os.environ, {claude_login_cache.TOKEN_ENV: value}), \
                    patch("subprocess.run") as run, contextlib.redirect_stderr(io.StringIO()) as stderr:
                with self.assertRaises(SystemExit) as stopped:
                    runpy.run_path(str(SCRIPT), run_name="__main__")
                self.assertEqual(stopped.exception.code, 2)
                run.assert_not_called()
                if value:
                    self.assertNotIn(value, stderr.getvalue())

    def test_cached_login_entries_are_the_apps_own_names_and_envelope(self):
        # CloudCredentialLogin.name: SHA256("user:team-or-personal:").prefix(12) in hex; store's envelope.
        self.assertEqual(claude_login_cache.name("u", "t"),
                         "CLAUDE_TRANSFER_" + hashlib.sha256(b"u:t:").digest()[:12].hex())
        self.assertEqual(claude_login_cache.name("u", None),
                         "CLAUDE_TRANSFER_" + hashlib.sha256(b"u:personal:").digest()[:12].hex())
        self.assertEqual(claude_login_cache.names({"user_id": "u", "team_id": None}),
                         [claude_login_cache.name("u", None)])
        self.assertEqual(claude_login_cache.names({"team_id": "t"}), [])
        self.assertEqual(json.loads(claude_login_cache.envelope(FAKE_TOKEN, now=5.0)),
                         {"created": 5.0, "credential": base64.b64encode(FAKE_TOKEN.encode()).decode()})

    def test_login_follows_the_folder_and_goes_to_a_claude_chat_only(self):
        code, evidence, _ = self.run_proof(from_folder=True, grant=True, login="none")
        self.assertEqual(code, 0, evidence)
        code, evidence, calls = self.run_proof(agent="codex", grant=True, login="none")
        self.assertEqual(code, 0, evidence)
        self.assertEqual(evidence["claude_login"], {"consent_granted": True, "login": None, "cached": False})
        start = next(words for words in calls if words[:2] == ["bridge", "start-chat"])
        self.assertNotIn("--login", start)

    def test_a_codex_chat_runs_on_the_imported_chatgpt_connection(self):
        # Runs 45999014551 and 46040021553: every agent=codex proof refused "No Cloud connection serves codex yet"
        # before any machine. The proof imports the job's Codex login as a chatgpt-plan connection first.
        code, evidence, calls = self.run_proof(agent="codex")
        self.assertEqual(code, 0, evidence)
        self.assertEqual(evidence["codex_import"]["connection"]["kind"], "chatgpt-plan")
        self.assertIn("import codex chatgpt connection", [step["step"] for step in evidence["steps"]])

    def test_a_codex_proof_never_picks_a_claude_login(self):
        # Run 46278387862: the workflow passes --cache-claude-login to every agent, and the codex prod proof stopped at
        # "pick claude login" (the shared Claude login spent, HTTP 429) before its Codex chat. Codex takes no Claude login.
        spent = Mock(return_value=("spent", "HTTP 429"))
        with patch.object(claude_login_cache, "pick", side_effect=lambda env, ask=None: ("", ["slot 0 of 1 spent (HTTP 429)"])) as pick, \
                patch.object(claude_login_cache, "probe", spent):
            code, evidence, calls = self.run_proof(agent="codex", grant=True, login="pass", cache=True)
        self.assertEqual(code, 0, evidence)
        pick.assert_not_called()
        self.assertEqual(evidence["claude_login"]["cached"], False)
        self.assertNotIn("pick claude login", [step["step"] for step in evidence["steps"]])
        self.assertFalse(any(words[:3] == ["cloud", "secret", "set"] for words in calls))

    def test_a_refused_codex_import_fails_before_the_launch(self):
        code, evidence, calls = self.run_proof(agent="codex", codex_import={
            "error_code": "codex.import_input", "error": "no Codex login: the job passes no CODEX_AUTH_JSON"})
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: codex.import_input")
        self.assert_no_cloud_work(calls)

    def test_login_is_never_sent_to_a_cloud_v2_start(self):
        # cloud-chat-proof run 45643891279: the Rust start-chat refused `--login` (usage.invalid); Cloud v2's has no
        # such word either (#75040), so no start gets it and the evidence says so.
        code, evidence, calls = self.run_proof(grant=True, login="pass", cache=True)
        self.assertEqual(code, 0, evidence)
        self.assertIsNone(evidence["claude_login"]["login"])
        start = next(words for words in calls if words[:3] == ["bridge", "start-chat", "--prompt"])
        self.assertNotIn("--login", start)

    def test_from_folder_reply_must_hold_the_word_only_the_folder_has(self):
        code, evidence, _ = self.run_proof(from_folder=True)
        self.assertEqual(code, 0, evidence)
        self.assertEqual(evidence["result"], "pass")
        self.assertTrue(evidence["from_folder"])
        chat = next(step for step in evidence["steps"] if step["step"] == "cloud start-chat")
        self.assertTrue(chat["folder_proof"]["word_in_reply"])
        self.assertTrue(chat["reply"].startswith("CLOUD_BROWSER_PROOF_OK title=Example Domain folder=folder"))

    def test_from_folder_fails_when_the_reply_lacks_the_folder_word(self):
        code, evidence, calls = self.run_proof(from_folder=True, folder_reply=False)
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: the reply does not hold the word from the chat's folder (not copied, or not read)")
        self.assertIn(["bridge", "machines", "delete", "machine-proof", "--json"], calls)

    def test_configured_staging_does_not_pass_with_actual_development_backend(self):
        code, evidence, calls = self.run_proof(backend="https://cmux-api-development.debussy.workers.dev")
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: selected backend active and signed in")
        actual = next(step for step in evidence["steps"] if step["step"] == "selected backend active and signed in")
        self.assertEqual(actual["cloud_environment"], "staging")
        self.assert_no_cloud_work(calls)

    def test_another_app_on_the_socket_does_not_pass_or_get_quit(self):
        code, evidence, calls = self.run_proof(wrong_bundle=True)
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: launched app ready")
        self.assertFalse(any(words[:3] == ["app", "call", "auth.status"] for words in calls))
        self.assertNotIn(["app", "quit", "--json"], calls)
        self.assert_no_cloud_work(calls)

    def test_matching_backend_does_not_pass_with_wrong_actual_environment(self):
        code, evidence, calls = self.run_proof(environment="dev")
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: selected backend active and signed in")
        self.assert_no_cloud_work(calls)

    def test_selected_backend_does_not_pass_without_sign_in(self):
        code, evidence, calls = self.run_proof(signed_in=False)
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: selected backend active and signed in")
        self.assert_no_cloud_work(calls)

    def test_a_shipped_nightly_signed_out_says_what_its_machine_list_answered(self):
        # Run 45821163961: the NIGHTLY's list never loaded for 4 minutes and the step said only "exit 1".
        code, evidence, calls = self.run_proof(backend_name="prod", shipped=True, signed_in=False)
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: selected backend active and signed in")
        self.assert_no_cloud_work(calls)
        step = {step["step"]: step for step in evidence["steps"]}["selected backend active and signed in"]
        # Cloud v2's `cloud doctor` answers signed_in at its top level (no account block, no `loaded`).
        self.assertIs(step["signed_in"], False)
        self.assertIn('"signed_in": false', step["stderr"])
        self.assertNotIn("stack-user-1", json.dumps(evidence), "The step never names the account's user")

    def test_missing_reply_fails_but_still_deletes_created_machine(self):
        code, evidence, calls = self.run_proof(reply="")
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: cloud start-chat gave no reply")
        self.assertIn(["bridge", "machines", "delete", "machine-proof", "--json"], calls)

    def test_reply_does_not_pass_if_machine_cleanup_fails(self):
        code, evidence, _ = self.run_proof(cleanup_exit=1)
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: the chat replied but its machine was not killed")
        cleanup = {step["step"]: step for step in evidence["steps"]}
        self.assertEqual(cleanup["cloud machines delete"]["exit"], 1)
        self.assertEqual(cleanup["cloud machines delete retry"]["exit"], 1)
        self.assertIn("machine.busy", cleanup["cloud machines delete retry"]["stderr"])

    def test_pass_records_its_machine_killed(self):
        code, evidence, _ = self.run_proof()
        self.assertEqual(code, 0)
        self.assertEqual(evidence["machine_cleanup"], "killed")

    def test_a_cut_off_proof_kills_only_the_machines_named_after_its_run(self):
        code, evidence, calls = self.run_proof(cut_off_chat=True)
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: cut off by SIGTERM")
        self.assertEqual(evidence["machine_cleanup"], "killed")
        kills = [words for words in calls if words[:3] == ["bridge", "machines", "delete"]]
        self.assertEqual(kills, [["bridge", "machines", "delete", "machine-proof", "--json"]])
        self.assertEqual(signal.getsignal(signal.SIGINT), signal.SIG_IGN, "a second signal does not cut the cleanup short")

    def test_cleanup_fails_after_known_delete_when_discovery_is_incomplete(self):
        for failure in ("chats", "machines", "invalid chats", "invalid machines"):
            with self.subTest(failure=failure):
                code, evidence, calls = self.run_proof(list_failure=failure)
                self.assertEqual(code, 1)
                self.assertEqual(evidence["machine_cleanup"], "failed")
                self.assertIn(["bridge", "machines", "delete", "machine-proof", "--json"], calls)

    def test_failed_discovery_without_a_machine_keeps_cleanup_pending_for_workflow(self):
        for failure in ("chats", "machines", "invalid chats", "invalid machines"):
            with self.subTest(failure=failure):
                code, evidence, calls = self.run_proof(list_failure=failure, no_start_id=True)
                self.assertEqual(code, 1)
                self.assertEqual(evidence["machine_cleanup"], "failed")
                self.assertFalse(any(words[:3] == ["bridge", "machines", "delete"] for words in calls))

    def test_cut_off_proof_reports_partial_lookup_even_after_matching_chat_delete(self):
        code, evidence, calls = self.run_proof(list_failure="machines", cut_off_chat=True)
        self.assertEqual(code, 1)
        self.assertEqual(evidence["machine_cleanup"], "failed")
        self.assertIn(["bridge", "machines", "delete", "machine-proof", "--json"], calls)

    def test_stale_machine_scan_reports_unknown_and_does_not_guess(self):
        _, evidence, _ = self.run_proof(list_failure="machines")
        self.assertEqual(evidence["stale_proof_machines"], {"found": None, "left": None})

    def test_recheck_skips_a_renamed_leak(self):
        import time as real_time
        old = real_time.time() - 3 * 3600
        rows = ({"machine_id": "vm-stale-1", "name": "ccp-111", "created_at": old},
                {"machine_id": "vm-stale-2", "name": "ccp-222", "created_at": old + 1})
        code, _, calls = self.run_proof(other_machines=rows, changed_machines=({**rows[1], "name": "repurposed"},))
        self.assertEqual(code, 0)
        self.assertIn(["bridge", "machines", "delete", "vm-stale-1", "--json"], calls)
        self.assertNotIn(["bridge", "machines", "delete", "vm-stale-2", "--json"], calls)

    def test_clears_only_earlier_proof_runs_stale_machines_before_making_one(self):
        import time as real_time
        old = real_time.time() - 3 * 3600
        others = (
            {"machine_id": "vm-stale-1", "name": "ccp-111", "created_at": old},
            {"machine_id": "vm-stale-2", "name": "ccp-222", "created_at": old + 60, "state": "paused"},
            {"machine_id": "vm-fresh", "name": "ccp-333", "created_at": real_time.time() - 600},
            {"machine_id": "vm-kept", "name": "ccp-2220", "created_at": old, "keep": True},
            {"machine_id": "vm-pool", "name": "ccp-2221", "created_at": old, "pooled": True},
            {"machine_id": "vm-active", "name": "ccp-2222", "created_at": old, "last_active_at": real_time.time()},
            {"machine_id": "vm-busy", "name": "ccp-2223", "created_at": old, "state": "busy"},
            {"machine_id": "vm-incomplete", "name": "ccp-7770", "created_at": old, "last_active_at": None},
            {"machine_id": "vm-zero", "name": "ccp-2224", "created_at": 0},
            {"machine_id": "vm-undated", "name": "ccp-444"},
            {"machine_id": "vm-gone", "name": "ccp-555", "created_at": old, "state": "deleting"},
            {"machine_id": "vm-person", "name": "ccp-666-mine", "created_at": old},
            {"machine_id": "vm-matrix", "name": "cwm-777-prod", "created_at": old},
            {"machine_id": "vm-own-run", "name": "ccp-999", "created_at": old},
        )
        code, evidence, calls = self.run_proof(other_machines=others)
        self.assertEqual(code, 0)
        self.assertNotIn(["cloud", "list-machines", "--json"], calls)
        start = next(i for i, words in enumerate(calls) if words[:2] == ["bridge", "start-chat"])
        before = [words[3] for words in calls[:start] if words[:3] == ["bridge", "machines", "delete"]]
        self.assertEqual(before, ["vm-stale-1", "vm-stale-2"], "only earlier runs' stale ccp- machines")
        self.assertEqual(evidence["stale_proof_machines"], {"found": 2, "left": 0})
        after = [words[3] for words in calls[start:] if words[:3] == ["bridge", "machines", "delete"]]
        self.assertEqual(after, ["machine-proof", "vm-own-run"], "Cloud v2 owns the run's cleanup after the bridge chat")

    def test_a_resuming_leak_is_asked_again_until_it_goes(self):
        import time as real_time
        others = ({"machine_id": "vm-stale-1", "name": "ccp-111", "created_at": real_time.time() - 3 * 3600},)
        code, evidence, calls = self.run_proof(other_machines=others, resuming_kills={"vm-stale-1": 4})
        self.assertEqual(code, 0)
        self.assertEqual(evidence["stale_proof_machines"], {"found": 1, "left": 0})
        self.assertEqual(sum(words[3] == "vm-stale-1" for words in calls if words[:3] == ["bridge", "machines", "delete"]), 5)

    def test_a_leak_still_resuming_past_the_bound_is_reported_not_fatal(self):
        import time as real_time
        others = ({"machine_id": "vm-stale-1", "name": "ccp-111", "created_at": real_time.time() - 3 * 3600},)
        code, evidence, _ = self.run_proof(other_machines=others, resuming_kills={"vm-stale-1": 10_000})
        self.assertEqual(code, 0)
        self.assertEqual(evidence["stale_proof_machines"], {"found": 1, "left": 1})

    def test_reply_does_not_pass_until_own_launch_helper_confirms_app_exit(self):
        code, evidence, _ = self.run_proof(app_exits=False)
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: the launched app did not exit")
        self.assertEqual(evidence["steps"][-1]["exit"], 124)


class CloudPausedCaptureTests(unittest.TestCase):
    """--paused-capture: one machine paused, the Cloud page's paused price read and captured, the machine killed."""

    def run_capture(self, *, subtitle="Paused · $0.26/h when running · About $1.00 a month while paused",
                    existing=False, pause_exit=0, cleanup_exit=0, write_images=True):
        calls = []
        clock = 0.0
        state = {"status": "paused" if existing else "starting", "created": existing}
        launcher = Mock()
        launcher.wait.return_value = 0

        def sleep(seconds):
            nonlocal clock
            clock += seconds

        with tempfile.TemporaryDirectory(prefix="cloud-paused-capture-test-") as temporary:
            app = Path("/Applications/Cloud Proof.app")
            evidence_path = Path(temporary) / "evidence.json"
            shots = Path(temporary) / "shots"

            def run(command, *, env, capture_output, text, timeout):
                nonlocal clock
                clock += 0.25
                self.assertEqual(command[0], str(app / "Contents/Resources/bin/cmux"))
                words = command[1:]
                calls.append(words)
                code = 0
                if words == ["app", "identify", "--json"]:
                    value = {"pid": 200, "app_bundle_path": str(app)}
                elif words == ["app", "call", "auth.status", "--json"]:
                    value = {"signed_in": True, "backend": STAGING_API, "cloud_environment": "staging"}
                elif words == ["cloud", "list-machines", "--json"]:
                    value = {"machines": [{"machine_id": "vm_abc", "title": "proof-test", "status": state["status"]}]
                             if state["created"] else []}
                elif words == ["cloud", "new-machine", "--name", "proof-test", "--json"]:
                    state["created"] = True
                    value = {"machine_id": "vm_abc", "title": "proof-test", "status": "starting"}
                elif words == ["cloud", "machine-status", "--target", "machine:vm_abc", "--json"]:
                    # Starting at first, then running: the capture waits on the server, not a sleep.
                    if state["status"] == "starting" and clock > 5:
                        state["status"] = "running"
                    value = {"status": state["status"], "hourly_rate_usd": 0.26}
                elif words == ["cloud", "pause-machine", "--target", "machine:vm_abc", "--json"]:
                    self.assertEqual(state["status"], "running")
                    code = pause_exit
                    if code == 0:
                        state["status"] = "paused"
                    value = {}
                elif words[:3] == ["app", "call", "action.run"]:
                    self.assertEqual(json.loads(words[3]), {"id": "palette.openCloudPane", "focus": True})
                    value = {"ok": True}
                elif words[:3] == ["app", "call", "debug.page"]:
                    params = json.loads(words[3])
                    self.assertEqual(params["page"], "cmux.cloud")
                    action = params["action"]
                    if action == "wait" and params["selector"] == ".cloud-machine":
                        value = {"matched": True, "text": "proof-test"}
                    elif action == "query" and params["selector"] == ".cloud-machine-title":
                        value = {"elements": [{"text": "other"}, {"text": "proof-test"}]}
                    elif action == "query" and params["selector"] == ".cloud-machine-subtitle":
                        value = {"elements": [{"text": "Running 2h"}, {"text": subtitle}]}
                    elif action in ("scroll", "click"):
                        self.assertEqual(params["selector"], ".cloud-machine-list > .cloud-machine:nth-child(2)")
                        value = {"scrolled": True} if action == "scroll" else {"clicked": True}
                    elif action == "wait" and params["selector"] == ".cloud-machine-cost":
                        value = {"matched": True, "text": subtitle.split("Paused · ", 1)[-1]}
                    elif action == "snapshot":
                        if write_images:
                            Path(params["path"]).write_bytes(b"png")
                        value = {"path": params["path"]} if write_images else {"error": "snapshot failed"}
                    else:
                        self.fail(f"Unexpected debug.page call: {params!r}")
                elif words[:3] == ["app", "call", "debug.window_snapshot"]:
                    params = json.loads(words[3])
                    self.assertEqual(params["kind"], "main")
                    if write_images:
                        Path(params["path"]).write_bytes(b"png")
                    value = {"path": params["path"]} if write_images else {"error": "no such window"}
                elif words == ["cloud", "kill-machine", "--target", "machine:vm_abc", "--confirm", "--json"]:
                    code = cleanup_exit
                    value = {"deleted": code == 0}
                elif words == ["app", "quit", "--json"]:
                    value = {"quitting": True}
                else:
                    self.fail(f"Unexpected CLI invocation: {words!r}")
                return subprocess.CompletedProcess(command, code, json.dumps({"result": value}), "")

            argv = [str(SCRIPT), "--app", str(app), "--tag", "proof-test", "--cloud-backend", "staging",
                    "--expected-api-origin", STAGING_API, "--evidence", str(evidence_path),
                    "--paused-capture", str(shots)]
            with patch.object(sys, "argv", argv), patch("subprocess.run", side_effect=run), \
                    patch("subprocess.Popen", return_value=launcher), \
                    patch("time.monotonic", side_effect=lambda: clock), \
                    patch("time.sleep", side_effect=sleep), contextlib.redirect_stdout(io.StringIO()):
                with self.assertRaises(SystemExit) as stopped:
                    runpy.run_path(str(SCRIPT), run_name="__main__")
            images = sorted(path.name for path in shots.glob("*.png")) if shots.is_dir() else []
            return stopped.exception.code, json.loads(evidence_path.read_text()), calls, images

    def test_pauses_reads_the_paused_price_captures_and_kills(self):
        code, evidence, calls, images = self.run_capture()
        self.assertEqual(code, 0, evidence)
        self.assertEqual(evidence["result"], "pass")
        self.assertEqual(images, ["cloud-paused-page.png", "cloud-paused-window.png"])
        self.assertIn("About $1.00 a month while paused", evidence["paused_capture"]["row_text"])
        self.assertIn("a month while paused", evidence["paused_capture"]["detail_text"])
        order = [words[:2] for words in calls if words[0] == "cloud"]
        self.assertLess(order.index(["cloud", "new-machine"]), order.index(["cloud", "pause-machine"]))
        # The capture kills its machine last, before the app quits. Since #67857 kill_titled lists the machines once
        # after the kill (a chat's other machines with its title), so the kill is the last cloud write, not calls[-2].
        kill = calls.index(["cloud", "kill-machine", "--target", "machine:vm_abc", "--confirm", "--json"])
        self.assertGreater(kill, max(i for i, words in enumerate(calls) if words[:2] == ["cloud", "pause-machine"]))
        self.assertEqual(calls[-1], ["app", "quit", "--json"])
        self.assertTrue(all(words == ["cloud", "list-machines", "--json"] for words in calls[kill + 1:-1]), calls[kill:])
        self.assertFalse(any(words[:2] in (["vm", "token"], ["cloud", "start-chat"]) for words in calls))

    def test_reuses_the_machine_its_name_already_has(self):
        code, evidence, calls, _ = self.run_capture(existing=True)
        self.assertEqual(code, 0, evidence)
        self.assertNotIn(["cloud", "new-machine", "--name", "proof-test", "--json"], calls)
        self.assertFalse(any(words[:2] == ["cloud", "pause-machine"] for words in calls))

    def test_fails_without_the_paused_line_but_still_captures_and_kills(self):
        code, evidence, calls, images = self.run_capture(subtitle="Paused · $0.26/h when running")
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: the Cloud page does not say 'a month while paused' for the paused machine")
        self.assertEqual(images, ["cloud-paused-page.png", "cloud-paused-window.png"])
        self.assertIn(["cloud", "kill-machine", "--target", "machine:vm_abc", "--confirm", "--json"], calls)

    def test_failed_pause_fails_and_kills(self):
        code, evidence, calls, _ = self.run_capture(pause_exit=1)
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: cloud pause-machine")
        self.assertIn(["cloud", "kill-machine", "--target", "machine:vm_abc", "--confirm", "--json"], calls)

    def test_no_image_fails(self):
        code, evidence, _, images = self.run_capture(write_images=False)
        self.assertEqual(code, 1)
        self.assertEqual(images, [])
        self.assertEqual(evidence["result"], "fail: no image of the Cloud page was written")

    def test_capture_does_not_pass_if_its_machine_is_not_killed(self):
        code, evidence, _, _ = self.run_capture(cleanup_exit=1)
        self.assertEqual(code, 1)
        self.assertEqual(evidence["result"], "fail: the capture passed but its machine was not killed")


if __name__ == "__main__":
    unittest.main()
