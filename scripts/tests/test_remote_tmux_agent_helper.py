#!/usr/bin/env python3
"""Behavioral tests for the pane-bound ssh-tmux agent launcher."""

import base64
import json
import os
from pathlib import Path
import select
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "Resources/bin/cmux-tmux-agent.py"
OWNER = "a" * 32
REPLACEMENT_OWNER = "b" * 32


def codex_override_paths(argv):
    """Key paths of the -c overrides as Codex applies them: the key is split
    on every '.', ignoring TOML quoting."""
    return [
        (setting.split("=", 1)[0].strip().split("."), setting.split("=", 1)[1])
        for flag, setting in zip(argv, argv[1:])
        if flag == "-c"
    ]


class RemoteTmuxAgentHelperTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="cmux tmux agent ")
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.tmux_log = self.root / "tmux.jsonl"
        self.provider_log = self.root / "provider.json"
        self._write_executable(
            self.bin / "tmux",
            """#!/usr/bin/env python3
import json, os, shlex, sys
from pathlib import Path
log = os.environ['TMUX_LOG']
owner = Path(os.environ['TMUX_OWNER_FILE'])
args = sys.argv[1:]
with open(log, 'a') as f: f.write(json.dumps(args) + '\\n')
if 'set-option' in args and '@cmux_agent_owner' in args:
    owner.write_text(args[args.index('@cmux_agent_owner') + 1])
    if ';' in args:
        with open(log, 'a') as f: f.write(json.dumps(args[:2] + args[args.index(';') + 1:]) + '\\n')
elif args[2] == 'if-shell':
    current = owner.read_text() if owner.exists() else os.environ['TMUX_OWNER']
    if args[6] == '#{==:#{@cmux_agent_owner},' + current + '}':
        update = shlex.split(args[7])
        if 'FAIL_FIRST_CLEAR' in os.environ and not update[-1]:
            if not owner.with_suffix('.failed').exists():
                owner.with_suffix('.failed').touch()
                if 'REPLACE_ON_FAILURE' in os.environ:
                    owner.write_text(os.environ['REPLACE_ON_FAILURE'])
                sys.exit(1)
        with open(log, 'a') as f: f.write(json.dumps(args[:2] + update) + '\\n')
        if 'PI_EXIT_PIPE' in os.environ and not update[-1] and Path(os.environ['PROVIDER_LOG']).exists():
            with open(os.environ['PI_EXIT_PIPE'], 'wb') as pipe: pipe.write(b'0')
elif 'show-options' in args and 'default-command' in args:
    print(os.environ.get('TMUX_DEFAULT_COMMAND', ''))
elif 'show-options' in args and '@cmux_agent_default_command' in args:
    print(os.environ.get('TMUX_OWNED_COMMAND', ''))
elif 'show-options' in args and 'default-shell' in args:
    print(os.environ.get('TMUX_DEFAULT_SHELL', '/bin/sh'))
elif 'list-panes' in args:
    print('%7\\tbash\\t0')
elif 'capture-pane' in args:
    print(os.environ.get('TMUX_PROMPT', 'user@host:~$ '))
elif 'display-message' in args:
    print(os.environ.get('TMUX_CURSOR_Y', '0'))
""",
        )
        self._write_executable(
            self.bin / "codex",
            """#!/usr/bin/env python3
import json, os, sys
with open(os.environ['PROVIDER_LOG'], 'w') as f: json.dump(sys.argv[1:], f)
""",
        )
        shutil.copy2(self.bin / "codex", self.bin / "claude")
        self._write_executable(
            self.bin / "pi",
            """#!/usr/bin/env python3
import json, os, sys
with open(os.environ['PROVIDER_LOG'], 'w') as f: json.dump(sys.argv[1:], f)
if sys.argv[1:2] == ['-e'] and 'PI_TEST_DRIVER' in os.environ:
    node = os.environ['PI_TEST_NODE']
    os.execv(node, [node, '--input-type=module', '-e', os.environ['PI_TEST_DRIVER'], sys.argv[2]])
""",
        )

    def tearDown(self):
        self.temp.cleanup()

    def _write_executable(self, path, source):
        path.write_text(source)
        path.chmod(path.stat().st_mode | stat.S_IXUSR)

    def _run(self, *args, owner=OWNER, extra_env=None, executable=None, input_text=None):
        env = os.environ.copy()
        env.update(
            PATH=str(self.bin) + os.pathsep + os.defpath,
            HOME=str(self.root / "home"),
            TMUX_LOG=str(self.tmux_log),
            PROVIDER_LOG=str(self.provider_log),
            TMUX_OWNER=owner,
            TMUX_OWNER_FILE=str(self.root / "owner"),
            CMUX_PI_HOOKS_DISABLED="0",
            TMUX=f"{self.root}/server,123,0",
            TMUX_PANE="%7",
        )
        if extra_env:
            env.update(extra_env)
        (self.root / "home").mkdir(exist_ok=True)
        return subprocess.run(
            [executable or sys.executable, *([] if executable else [str(HELPER)]), *args],
            env=env, input=input_text, capture_output=True, text=True, timeout=10,
        )

    def _tmux_calls(self):
        if not self.tmux_log.exists():
            return []
        return [json.loads(line) for line in self.tmux_log.read_text().splitlines()]

    def test_codex_launch_embeds_exact_pane_route_and_trust(self):
        result = self._run("--launch", "codex", "exec", "hello")
        self.assertEqual(result.returncode, 0, result.stderr)
        argv = json.loads(self.provider_log.read_text())
        self.assertEqual(argv[0:2], ["--enable", "hooks"])
        self.assertIn("hooks.SessionStart", " ".join(argv))
        self.assertIn("/<session-flags>/config.toml:session_start:0:0", " ".join(argv))
        # Every trust entry must land under hooks.state with its whole key:
        # a dotted override such as hooks.state."/<session-flags>/config.toml:..."
        # is split inside the quotes and never trusts the hook.
        state = [value for path, value in codex_override_paths(argv) if path[:2] == ["hooks", "state"]]
        self.assertEqual(len(state), 1, state)
        self.assertEqual(
            [path for path, _ in codex_override_paths(argv) if path[:2] == ["hooks", "state"]],
            [["hooks", "state"]],
        )
        for label in ("session_start", "user_prompt_submit", "stop"):
            self.assertIn(f'"/<session-flags>/config.toml:{label}:0:0"={{trusted_hash="sha256:', state[0])
        self.assertEqual(argv[-2:], ["exec", "hello"])
        calls = self._tmux_calls()
        self.assertTrue(any("@cmux_agent_owner" in call for call in calls))

    def test_hook_uses_embedded_route_without_environment(self):
        context = {
            "agent": "codex",
            "pane": "%7",
            "socket": str(self.root / "server"),
            "tmux": str(self.bin / "tmux"),
            "owner": OWNER,
        }
        encoded = base64.b64encode(json.dumps(context).encode()).decode()
        env = os.environ.copy()
        env.update(TMUX_LOG=str(self.tmux_log), TMUX_OWNER=OWNER, TMUX_OWNER_FILE=str(self.root / "owner"))
        result = subprocess.run(
            [sys.executable, str(HELPER), "--hook", encoded, "working"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self._tmux_calls()
        set_calls = [call for call in calls if "set-option" in call]
        self.assertTrue(set_calls)
        self.assertIn("%7", set_calls[-1])
        self.assertIn('{"agent":"codex","state":"working"}', set_calls[-1])

    def test_late_hook_from_old_owner_is_ignored(self):
        context = {
            "agent": "claude",
            "pane": "%7",
            "socket": str(self.root / "server"),
            "tmux": str(self.bin / "tmux"),
            "owner": OWNER,
        }
        encoded = base64.b64encode(json.dumps(context).encode()).decode()
        env = os.environ.copy()
        env.update(TMUX_LOG=str(self.tmux_log), TMUX_OWNER=REPLACEMENT_OWNER, TMUX_OWNER_FILE=str(self.root / "owner"))
        result = subprocess.run(
            [sys.executable, str(HELPER), "--hook", encoded, "idle"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0)
        self.assertFalse(any("set-option" in call for call in self._tmux_calls()))

    @unittest.skipUnless(shutil.which("tmux"), "tmux is required for the isolated ownership race test")
    def test_hook_cannot_overwrite_a_replacement_at_the_owner_check(self):
        namespace = {"__name__": "cmux_tmux_agent_test"}
        exec(compile(HELPER.read_text(), str(HELPER), "exec"), namespace)
        executable = shutil.which("tmux")
        check_output = subprocess.check_output
        # Keep the Unix socket path below the platform length limit, even in a deep checkout.
        with tempfile.TemporaryDirectory(prefix="cmux-agent-", dir="/tmp") as directory:
            socket = str(Path(directory) / "s")
            env = {"HOME": directory, "PATH": os.defpath, "TERM": "xterm"}

            def tmux(*args):
                return check_output([executable, "-S", socket, "-f", "/dev/null", *args],
                                    env=env, text=True, timeout=5).rstrip("\n")

            active_pane = tmux("new-session", "-d", "-P", "-F", "#{pane_id}", "/bin/sleep", "30")
            try:
                pane = tmux("split-window", "-d", "-P", "-F", "#{pane_id}", "-t", active_pane, "/bin/sleep", "30")
                context = dict(agent="pi", pane=pane, socket=socket, tmux=executable, owner=OWNER)
                owner_option = ("-p", "-t", pane, "@cmux_agent_owner")
                status_option = ("-p", "-t", pane, "@cmux_agent")
                tmux("set-option", *owner_option, OWNER)
                namespace["report"](context, "working")
                self.assertEqual(tmux("show-options", "-v", *status_option), '{"agent":"pi","state":"working"}')

                replaced = False

                def replace_then_finish(command, **kwargs):
                    # If the owner read is a standalone command, let it complete
                    # before replacing the owner, but before its caller can write.
                    nonlocal replaced
                    if replaced:
                        return check_output(command, env=env, **kwargs)
                    replaced = True
                    result = None
                    if command[3] == "show-options":
                        result = check_output(command, env=env, **kwargs)
                    tmux("set-option", *owner_option, REPLACEMENT_OWNER)
                    tmux("set-option", *status_option, '{"agent":"codex","state":"working"}')
                    return result if result is not None else check_output(command, env=env, **kwargs)

                with mock.patch.object(subprocess, "check_output", side_effect=replace_then_finish):
                    namespace["report"](context, "clear")
                self.assertEqual(tmux("show-options", "-v", *status_option), '{"agent":"codex","state":"working"}')
                namespace["report"](dict(context, agent="codex", owner=REPLACEMENT_OWNER), "clear")
                self.assertEqual(tmux("show-options", "-v", *status_option), "")
            finally:
                tmux("kill-server")

    def test_install_uses_the_existing_tmux_server(self):
        payload = base64.b64encode(HELPER.read_bytes()).decode()
        result = self._run("--install", "$1", payload)
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self._tmux_calls()
        self.assertTrue(any("set-option" in call and "default-command" in call for call in calls))
        self.assertTrue(any(
            call[2:6] == ["list-panes", "-s", "-t", "$1"] for call in calls
        ))
        self.assertTrue(any(
            "show-options" in call and "-Aqv" in call for call in calls
        ))
        self.assertTrue(any("send-keys" in call and "init.sh" in " ".join(call) for call in calls))

    def test_install_does_not_inject_into_busy_shell_input(self):
        payload = base64.b64encode(HELPER.read_bytes()).decode()
        result = self._run(
            "--install", "$1", payload,
            extra_env={"TMUX_PROMPT": "user@host:~$ codex --prompt"},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any("send-keys" in call for call in self._tmux_calls()))

    def test_custom_default_command_still_sources_idle_shells(self):
        payload = base64.b64encode(HELPER.read_bytes()).decode()
        result = self._run(
            "--install", "$1", payload,
            extra_env={"TMUX_DEFAULT_COMMAND": "user-command"},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(any("send-keys" in call and "init.sh" in " ".join(call)
                            for call in self._tmux_calls()))

    def test_install_does_not_inject_into_shell_continuation(self):
        payload = base64.b64encode(HELPER.read_bytes()).decode()
        result = self._run(
            "--install", "$1", payload,
            extra_env={"TMUX_PROMPT": "> "},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any("send-keys" in call for call in self._tmux_calls()))

    def test_install_does_not_inject_into_an_unfinished_comment(self):
        payload = base64.b64encode(HELPER.read_bytes()).decode()
        result = self._run(
            "--install", "$1", payload,
            extra_env={"TMUX_PROMPT": "user@host:~$ rm -rf ~/data #"},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any("send-keys" in call for call in self._tmux_calls()))

    def _installed_pi(self):
        payload = base64.b64encode(HELPER.read_bytes()).decode()
        result = self._run("--install", "$1", payload)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.tmux_log.unlink()
        agent_dir = self.root / "home/.local/share/cmux/tmux-agent"
        return next(agent_dir.glob("*/bin")) / "pi"

    def _run_pi(self, shim, *args, extra_env=None):
        path = os.pathsep.join(map(str, [shim.parent, self.bin, os.defpath]))
        return self._run(
            "-c", 'exec pi "$@"', "sh", *args,
            executable="/bin/sh", extra_env={"PATH": path, **(extra_env or {})},
        )

    def test_pi_installed_shim_preserves_user_extension_and_prompt_args(self):
        shim = self._installed_pi()
        args = ["--model", "list", "--extension", "user.ts", "--", "--no-extensions"]
        result = self._run_pi(shim, *args)
        self.assertEqual(result.returncode, 0, result.stderr)
        argv = json.loads(self.provider_log.read_text())
        self.assertEqual(argv[0], "-e")
        self.assertTrue(Path(argv[1]).is_file())
        self.assertEqual(argv[2:], args)
        # The fake CLI exits without starting a session, so no idle badge is shown.
        self.assertEqual(self._pane_status_values(), [""])

    def test_pi_claim_clears_previous_status_even_if_a_separate_clear_would_fail(self):
        shim = self._installed_pi()
        result = self._run_pi(shim, extra_env={"FAIL_FIRST_CLEAR": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.provider_log.read_text())[:1], ["-e"])
        # Even if the provider exits before session_start, its claim cleared the previous badge.
        self.assertEqual(self._pane_status_values(), [""])

    def test_pi_management_and_opt_outs_pass_through_without_claiming_pane(self):
        shim = self._installed_pi()
        for args, env in [
            *[((command,), {}) for command in ("install", "remove", "uninstall", "update", "list", "config", "auth", "mcp")],
            (("--agent-dir", "config-path", "list"), {}),
            (("-h",), {}), (("-v",), {}), (("--list-models", "sonnet"), {}),
            (("--export", "session.jsonl"), {}),
            (("--no-extensions", "-e", "user.ts"), {}), (("-ne",), {}),
            (("prompt",), {"CMUX_PI_HOOKS_DISABLED": "1"}),
            (("prompt",), {"TMUX_PANE": ""}), (("prompt",), {"TMUX": ""}),
        ]:
            with self.subTest(args=args, env=env):
                result = self._run_pi(shim, *args, extra_env=env)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(self.provider_log.read_text()), list(args))
                self.assertEqual(self._tmux_calls(), [])

    def test_nested_pi_leaves_parent_claim_intact_but_can_claim_another_pane(self):
        shim = self._installed_pi()
        source = """#!/usr/bin/env python3
import json, os, subprocess, sys
if 'NESTED_PANE' in os.environ:
    os.environ['TMUX_PANE'] = os.environ.pop('NESTED_PANE')
    sys.exit(subprocess.call([os.environ['PI_TEST_SHIM'], 'child']))
with open(os.environ['PROVIDER_LOG'], 'w') as f: json.dump(sys.argv[1:], f)
"""
        for parent, pane in [("pi", "%7"), ("claude", "%7"), ("codex", "%7"), ("pi", "%8")]:
            with self.subTest(parent=parent, pane=pane):
                for name in {parent, "pi"}:
                    self._write_executable(self.bin / name, source)
                self.tmux_log.write_text("")
                result = self._run(str(shim.parent.parent / "agent.py"), "--launch", parent,
                                   executable=sys.executable, extra_env={"PI_TEST_SHIM": str(shim), "NESTED_PANE": pane})
                self.assertEqual(result.returncode, 0, result.stderr)
                argv = json.loads(self.provider_log.read_text())
                claims = [call[5] for call in self._tmux_calls() if "set-option" in call and "@cmux_agent_owner" in call]
                if pane == "%7":
                    self.assertEqual(argv, ["child"])
                    self.assertEqual(claims, ["%7"])
                    self.assertEqual(len(self._pane_status_values()), 1)
                else:
                    self.assertEqual(argv[0], "-e")
                    self.assertEqual(claims, ["%7", "%8"])

    def test_pi_retries_final_clear_only_while_it_still_owns_the_pane(self):
        context = dict(agent="pi", pane="%7", socket=str(self.root / "server"),
                       tmux=str(self.bin / "tmux"), owner=OWNER)
        encoded = base64.b64encode(json.dumps(context).encode()).decode()
        for replacement in (None, REPLACEMENT_OWNER):
            with self.subTest(replacement=replacement):
                self.tmux_log.write_text("")
                (self.root / "owner.failed").unlink(missing_ok=True)
                env = {"FAIL_FIRST_CLEAR": "1"}
                if replacement:
                    env["REPLACE_ON_FAILURE"] = replacement
                result = self._run("--pi-status", encoded, extra_env=env, input_text="working\n")
                self.assertEqual(result.returncode, 0, result.stderr)
                expected = ['{"agent":"pi","state":"working"}']
                if not replacement:
                    expected.append("")
                self.assertEqual(self._pane_status_values(), expected)
                self.assertEqual(len([c for c in self._tmux_calls() if "if-shell" in c]), 3)

    def _drive_pi(self, script, version="1.8.0", scope="@earendil-works", **env):
        shim = self._installed_pi()
        if scope:
            package = self.root / "node_modules" / scope / "pi-coding-agent"
            package.mkdir(parents=True, exist_ok=True)
            (package / "package.json").write_text(json.dumps({"type": "module", "exports": "./index.js"}))
            (package / "index.js").write_text(f"export const VERSION = {json.dumps(version)};")
        driver = """
import { execFileSync } from 'node:child_process';
import { copyFileSync, writeFileSync } from 'node:fs';
copyFileSync(process.argv[1], process.argv[1] + '.mjs');
const { default: extension } = await import(process.argv[1] + '.mjs');
const handlers = new Map();
await extension({
    on: (event, handler) => handlers.set(event, handler),
    exec: async (command, args) => execFileSync(command, args, { stdio: 'ignore' }),
});
const payload = { prompt: 'private prompt', messages: ['private transcript'] };
const emit = (event) => handlers.get(event)?.(payload, { isIdle: () => false });
await emit('session_start');
await emit('agent_start');
"""
        return self._run_pi(shim, extra_env={"PI_TEST_NODE": shutil.which("node"), "PI_TEST_DRIVER": driver + script, **env})

    @unittest.skipUnless(shutil.which("node"), "Node is required to exercise the generated Pi extension")
    def test_pi_lifecycle_publishes_only_owned_status_without_event_data(self):
        result = self._drive_pi("""
await emit('agent_end'); // A retry starts before settlement.
await emit('agent_start');
await emit('agent_end');
await emit('agent_settled');
await emit('session_shutdown');
writeFileSync(process.env.TMUX_OWNER_FILE, 'replacement');
await emit('session_start');
await emit('agent_start');
await emit('session_shutdown');
""", version="0.80.4")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self._tmux_calls()
        working, idle = ('{"agent":"pi","state":"working"}', '{"agent":"pi","state":"idle"}')
        self.assertEqual(self._pane_status_values(), ["", idle, working, working, idle, ""])
        self.assertTrue(all(call[:2] == ["-S", str(self.root / "server")] for call in calls))
        serialized_calls = json.dumps(calls)
        self.assertNotIn("private prompt", serialized_calls)
        self.assertNotIn("private transcript", serialized_calls)

    @unittest.skipUnless(shutil.which("node"), "Node is required to exercise the generated Pi extension")
    def test_legacy_pi_completes_at_agent_end_without_waiting_for_streaming_to_reset(self):
        result = self._drive_pi("await emit('agent_end'); await emit('session_shutdown');", version="0.80.3")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self._pane_status_values()[1:-1], [
            '{"agent":"pi","state":"idle"}', '{"agent":"pi","state":"working"}', '{"agent":"pi","state":"idle"}',
        ])

    @unittest.skipUnless(shutil.which("node"), "Node is required to exercise the generated Pi extension")
    def test_pi_0731_with_only_the_original_package_registers_lifecycle(self):
        result = self._drive_pi("await emit('agent_end'); await emit('session_shutdown');",
                                version="0.73.1", scope="@mariozechner")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self._pane_status_values()[-3:], [
            '{"agent":"pi","state":"working"}', '{"agent":"pi","state":"idle"}', "",
        ])

    @unittest.skipUnless(shutil.which("node"), "Node is required to exercise the generated Pi extension")
    def test_missing_pi_package_still_registers_lifecycle(self):
        result = self._drive_pi("await emit('agent_end'); await emit('session_shutdown');", scope=None)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self._pane_status_values()[-3:], [
            '{"agent":"pi","state":"working"}', '{"agent":"pi","state":"idle"}', "",
        ])

    @unittest.skipUnless(shutil.which("node"), "Node is required to exercise the generated Pi extension")
    def test_abrupt_pi_death_clears_working_even_without_shutdown(self):
        pipe = self.root / "updates"
        os.mkfifo(pipe)
        fd = os.open(pipe, os.O_RDWR | os.O_NONBLOCK)
        try:
            result = self._drive_pi("process.kill(process.pid, 'SIGKILL');", PI_EXIT_PIPE=str(pipe))
            self.assertEqual(result.returncode, -signal.SIGKILL, result.stderr)
            # The Pi process is gone; wait for its last owned update, not a fixed delay.
            self.assertTrue(select.select([fd], [], [], 3)[0], self._pane_status_values())
            self.assertEqual(self._pane_status_values()[-2:], ['{"agent":"pi","state":"working"}', ""])
        finally:
            os.close(fd)

    def _pane_status_values(self):
        return [call[7] for call in self._tmux_calls()
                if call[2:7] == ["set-option", "-p", "-t", "%7", "@cmux_agent"]]

    def test_management_commands_pass_through(self):
        module_source = HELPER.read_text()
        namespace = {"__name__": "cmux_tmux_agent_test"}
        exec(compile(module_source, str(HELPER), "exec"), namespace)
        self.assertFalse(namespace["session_launch"]("codex", ["--help"]))
        self.assertFalse(namespace["session_launch"]("codex", ["mcp", "list"]))
        self.assertTrue(namespace["session_launch"]("codex", ["exec", "hello"]))

    def test_managed_bash_and_zsh_keep_interactive_startup(self):
        module_source = HELPER.read_text()
        calls = []

        class ExecCalled(Exception):
            pass

        class FakeOS:
            environ = os.environ

            @staticmethod
            def execv(path, argv):
                calls.append((path, argv))
                raise ExecCalled

        namespace = {"__name__": "cmux_tmux_agent_test", "__file__": str(HELPER)}
        exec(compile(module_source, str(HELPER), "exec"), namespace)
        namespace["os"] = FakeOS
        for shell in ("/bin/bash", "/bin/zsh"):
            with self.assertRaises(ExecCalled):
                namespace["shell_launch"](shell)

        self.assertEqual(calls[0][1][:2], ["/bin/bash", "-lic"])
        self.assertIn("exec /bin/bash -i", calls[0][1][2])
        self.assertNotIn("--norc", calls[0][1][2])
        self.assertEqual(calls[1][1][:2], ["/bin/zsh", "-lic"])
        self.assertIn("exec /bin/zsh -i", calls[1][1][2])
        self.assertNotIn("-f", calls[1][1][2])


if __name__ == "__main__":
    unittest.main()
