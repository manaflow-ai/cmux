#!/usr/bin/env python3
"""
Regression tests for Resources/bin/claude wrapper hook injection.
"""

from __future__ import annotations

import atexit
import base64
import json
import os
import plistlib
import shutil
import signal
import socket
import subprocess
import tempfile
import time
from pathlib import Path

from node_runtime import ensure_node_on_path


ROOT = Path(__file__).resolve().parents[1]
SOURCE_WRAPPER = ROOT / "Resources" / "bin" / "cmux-claude-wrapper"
CLIENT_POLICY = ROOT / "skills" / "cmux-cua" / "client-policy.sh"
_RETAINED_SETTINGS_FIXTURES: list[Path] = []


def _cleanup_retained_settings_fixtures() -> None:
    for root in _RETAINED_SETTINGS_FIXTURES:
        shutil.rmtree(root, ignore_errors=True)


atexit.register(_cleanup_retained_settings_fixtures)


def short_socket_path() -> str:
    """A socket path under 104 bytes: a runner's TMPDIR, HOME or work dir can overflow AF_UNIX."""
    root = tempfile.mkdtemp(prefix="cw-", dir="/tmp")
    _RETAINED_SETTINGS_FIXTURES.append(Path(root))
    return os.path.join(root, "cmux.sock")


def retain_settings_artifact_for_assertions(
    home: Path,
    real_argv: list[str],
    original_directory_modes: dict[str, int] | None = None,
) -> list[str]:
    """Keep durable wrapper output readable after run_wrapper tears down its sandbox."""
    if "--settings" not in real_argv:
        return real_argv
    index = real_argv.index("--settings")
    if index + 1 >= len(real_argv):
        return real_argv
    source = Path(real_argv[index + 1])
    durable_root = home / ".cmuxterm" / "claude-settings"
    if not source.is_file() or source.parent != durable_root:
        return real_argv
    if original_directory_modes is not None:
        original_directory_modes["cmuxterm"] = source.parent.parent.stat().st_mode & 0o777
        original_directory_modes["claude-settings"] = source.parent.stat().st_mode & 0o777
    fixture_root = Path(tempfile.mkdtemp(prefix="cmux-claude-wrapper-settings-fixture-"))
    fixture_dir = fixture_root / ".cmuxterm" / "claude-settings"
    fixture_dir.mkdir(parents=True)
    fixture_root.joinpath(".cmuxterm").chmod(0o700)
    fixture_dir.chmod(0o700)
    target = fixture_dir / source.name
    shutil.copy2(source, target)
    _RETAINED_SETTINGS_FIXTURES.append(fixture_root)
    retained = list(real_argv)
    retained[index + 1] = str(target)
    return retained


def queued_hook_command(agent: str, subcommand: str, disabled_key: str) -> str:
    pid_key = "CMUX_" + "".join(character if character.isalnum() else "_" for character in agent.upper()) + "_PID"
    if agent == "claude":
        executable = "${CMUX_CLAUDE_HOOK_CMUX_BIN:-${CMUX_BUNDLED_CLI_PATH:-}}"
    elif agent == "codex":
        executable = "${CMUX_CODEX_HOOK_CMUX_BIN:-${CMUX_BUNDLED_CLI_PATH:-}}"
    else:
        executable = "${CMUX_BUNDLED_CLI_PATH:-}"
    return "; ".join(
        [
            f'cmux_cli="{executable}"',
            'if [ -z "$cmux_cli" ] || [ ! -x "$cmux_cli" ]; then cmux_cli="$(command -v cmux 2>/dev/null || true)"; fi',
            f'agent_pid="${{{pid_key}:-${{PPID:-}}}}"',
            f'if [ -n "$CMUX_SURFACE_ID" ] && [ "${disabled_key}" != "1" ] && [ -n "$cmux_cli" ]; then if [ -n "${{CMUX_SOCKET_PATH:-}}" ]; then {pid_key}="$agent_pid" CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC=0.5 "$cmux_cli" --socket "$CMUX_SOCKET_PATH" hooks enqueue {agent} {subcommand} 2>/dev/null || {{ cat >/dev/null; echo \'{{}}\'; }}; else {pid_key}="$agent_pid" CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC=0.5 "$cmux_cli" hooks enqueue {agent} {subcommand} 2>/dev/null || {{ cat >/dev/null; echo \'{{}}\'; }}; fi; else cat >/dev/null; echo \'{{}}\'; fi',
        ]
    )


def spool_producer_command(agent: str, subcommand: str, fallback: str) -> str:
    """Port of AgentHookSpoolProducer.command(subcommand:fallback:)."""
    upper = agent.upper()
    pid_key = "CMUX_" + "".join(character if character.isalnum() else "_" for character in upper) + "_PID"
    spool_key = f"CMUX_{upper}_HOOK_SPOOL_DIR"
    disable_key = f"CMUX_{upper}_HOOKS_DISABLED"
    script = "\n".join(
        [
            "LC_ALL=C",
            f"export {pid_key}=${{{pid_key}:-$PPID}}",
            "export CMUX_AGENT_HOOK_INVOKER_PID=$PPID",
            'cmux_fallback() { { print -rn -- "$cmux_p"; /bin/cat; } | /bin/sh -c "$1" >&3; exit $?; }',
            'zmodload zsh/system zsh/datetime zsh/files 2>/dev/null || exec /bin/sh -c "$1" >&3',
            "cmux_p= cmux_c= cmux_e=0",
            f"while (( ${{#cmux_p}} < {256 * 1024} )); do sysread -i 0 -s 65536 cmux_c || {{ cmux_e=$?; break; }}; cmux_p+=$cmux_c; done",
            f"[[ -n ${{CMUX_SURFACE_ID:-}} && ${{{disable_key}:-}} != 1 ]] || {{ (( cmux_e == 5 )) || /bin/cat >/dev/null; print -r -- '{{}}' >&3; exit 0; }}",
            f"cmux_d=${spool_key}",
            '(( cmux_e == 5 )) && [[ -f $cmux_d/keys ]] || cmux_fallback "$1"',
            f"cmux_r=\"cmux-agent-hook-v1\"$'\\n'\"{agent}\"$'\\n'\"$2\"$'\\n'",
            "for cmux_k in ${(f)\"$(<$cmux_d/keys)\"}; do (( ${+parameters[$cmux_k]} )) && cmux_r+=\"$cmux_k=${(P)cmux_k}\"$'\\0'; done",
            "cmux_r+=$'\\0'\"$cmux_p\"",
            f'(( ${{#cmux_r}} <= {512 * 1024} )) || cmux_fallback "$1"',
            "umask 077",
            "cmux_n=$cmux_d/$epochtime[1].$epochtime[2]-$$",
            '{ print -rn -- "$cmux_r" >| $cmux_n.tmp && mv -f -- $cmux_n.tmp $cmux_n.rec; } 2>/dev/null || { rm -f -- $cmux_n.tmp 2>/dev/null; cmux_fallback "$1"; }',
            "if zsystem flock -t 0 -r -f cmux_l $cmux_d/forwarder.lock 2>/dev/null; then",
            "  zsystem flock -u $cmux_l",
            '  rm -- $cmux_n.rec 2>/dev/null && cmux_fallback "$1"',
            "fi",
            "print -r -- '{}' >&3",
        ]
    )

    def single_quoted(value: str) -> str:
        return "'" + value.replace("'", "'\\''") + "'"

    return (
        f'if [ -n "${{{spool_key}:-}}" ] && [ -x /bin/zsh ]; then '
        f"exec /bin/zsh -fc {single_quoted(script)} cmux-hook {single_quoted(fallback)} {subcommand} 3>&1 1>&2; "
        f"else {fallback}; fi"
    )


def generated_claude_hook_settings() -> str:
    direct_cli = '"${CMUX_CLAUDE_HOOK_CMUX_BIN:-cmux}"'

    def direct(
        command: str,
        timeout: int,
        *,
        matcher: str = "",
        asynchronous: bool = False,
        async_rewake: bool = False,
    ) -> dict:
        hook = {"type": "command", "command": command, "timeout": timeout}
        if asynchronous:
            hook["async"] = True
        if async_rewake:
            hook["asyncRewake"] = True
        return {"matcher": matcher, "hooks": [hook]}

    inbox_wait = direct(f"{direct_cli} hooks claude inbox-wait", 86400, asynchronous=True, async_rewake=True)

    def queued(subcommand: str, *, matcher: str = "") -> dict:
        return direct(
            spool_producer_command(
                "claude",
                subcommand,
                queued_hook_command("claude", subcommand, "CMUX_CLAUDE_HOOKS_DISABLED"),
            ),
            5,
            matcher=matcher,
        )

    hooks = {
        "SessionStart": [queued("session-start"), inbox_wait],
        "Stop": [
            queued("stop"),
            queued("feed"),
            direct(f"{direct_cli} hooks claude auto-name", 120, asynchronous=True),
            inbox_wait,
        ],
        "StopFailure": [queued("stop"), inbox_wait],
        "SubagentStop": [queued("feed")],
        "SessionEnd": [queued("session-end")],
        "Notification": [queued("notification")],
        "UserPromptSubmit": [
            queued("prompt-submit"),
            direct(f"{direct_cli} hooks claude inbox-drain 2>/dev/null || echo '{{}}'", 5),
        ],
        "PreToolUse": [
            direct(f"{direct_cli} hooks claude cron-create-guard", 5, matcher="CronCreate"),
            queued("pre-tool-use"),
        ],
        "PostToolUse": [queued("push-notification", matcher="PushNotification")],
        "PermissionRequest": [direct(f"{direct_cli} hooks feed --source claude", 125)],
    }
    return json.dumps(
        {"preferredNotifChannel": "notifications_disabled", "hooks": hooks},
        separators=(",", ":"),
        sort_keys=True,
    )


# Fixtures exit at once while this is set, so priming runs none of their logic.
PRIME_ENVIRONMENT_KEY = "CMUX_TEST_PRIME_EXEC"


def prime_first_exec(path: Path, *args: str, env: dict[str, str] | None = None) -> None:
    """Pay macOS's first-exec assessment for a new executable before timing it.

    The first exec of every newly written file, a copy included, blocks in
    syspolicyd (Gatekeeper scan, notarization lookup, XProtect scan): 0.15-0.4 s
    on an idle Mac and seconds on a loaded shared mini. The wrapper bounds
    `cmux hooks claude inject-settings` to 1 s and `claude --help` to 0.75 s.
    Installed binaries were executed before, so only a fixture pays this, and
    it must not pay it inside those budgets.
    """
    if env is None:
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), PRIME_ENVIRONMENT_KEY: "1"}
    subprocess.run(
        [str(path), *args],
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=120,
        check=False,
    )


def make_executable(path: Path, content: str) -> None:
    """Write a fixture that exits at once while primed, then prime it."""
    shebang, newline, body = content.partition("\n")
    if "node" in shebang:
        guard = f"if (process.env.{PRIME_ENVIRONMENT_KEY}) process.exit(0);\n"
    else:
        guard = f'if [ -n "${{{PRIME_ENVIRONMENT_KEY}:-}}" ]; then exit 0; fi\n'
    path.write_text(f"{shebang}{newline}{guard}{body}", encoding="utf-8")
    path.chmod(0o755)
    prime_first_exec(path)


def install_wrapper_copy(path: Path) -> None:
    """Copy the wrapper and pay its first exec before any timed run.

    The wrapper has no priming guard. With only PATH=/usr/bin:/bin it finds no
    claude and exits 127 before it writes anything.
    """
    shutil.copy2(SOURCE_WRAPPER, path)
    path.chmod(0o755)
    prime_first_exec(path, env={"PATH": "/usr/bin:/bin"})


def write_helper_info(path: Path, bundle_identifier: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as file:
        plistlib.dump(
            {
                "CFBundleExecutable": "cmux-cua",
                "CFBundleIdentifier": bundle_identifier,
                "CFBundleName": "cmux Computer Use",
                "CFBundlePackageType": "APPL",
            },
            file,
        )


def read_lines(path: Path) -> list[str]:
    if not path.exists():
        return []
    return [line.rstrip("\n") for line in path.read_text(encoding="utf-8").splitlines()]


def parse_settings_arg(argv: list[str]) -> dict:
    if "--settings" not in argv:
        return {}
    index = argv.index("--settings")
    if index + 1 >= len(argv):
        return {}
    value = argv[index + 1]
    if value.lstrip().startswith(("{", "[")):
        return json.loads(value)
    return json.loads(Path(value).read_text(encoding="utf-8"))


def run_wrapper(
    *,
    socket_state: str,
    argv: list[str],
    node_options: str | None = None,
    tmpdir: str | None = None,
    hooks_disabled: bool = False,
    setup_sandbox=None,
    process_timeout: float | None = None,
    generated_hook_settings: str | None = None,
    help_output: str | None = None,
    help_behavior: str = "success",
    original_settings_directory_modes: dict[str, int] | None = None,
    capture_cua_auth: bool = False,
) -> tuple[int, list[str], list[str], str, str, str, str, str, str, str]:
    # Root the sandbox under HOME: the wrapper trusts the installed Computer Use
    # client only when no ancestor is group- or world-writable, which rules out
    # a /tmp root.
    with tempfile.TemporaryDirectory(prefix="cmux-claude-wrapper-test-", dir=str(Path.home())) as td:
        tmp = Path(td)
        wrapper_dir = tmp / "cmux.app" / "Contents" / "Resources" / "bin"
        real_dir = tmp / "real-bin"
        bundled_dir = tmp / "bundled cli"
        wrapper_dir.mkdir(parents=True, exist_ok=True)
        real_dir.mkdir(parents=True, exist_ok=True)
        bundled_dir.mkdir(parents=True, exist_ok=True)

        wrapper = wrapper_dir / "cmux-claude-wrapper"
        install_wrapper_copy(wrapper)

        real_args_log = tmp / "real-args.log"
        real_claudecode_log = tmp / "real-claudecode.log"
        real_node_options_log = tmp / "real-node-options.log"
        real_runtime_node_options_log = tmp / "real-runtime-node-options.log"
        real_child_node_options_log = tmp / "real-child-node-options.log"
        real_launch_argv_b64_log = tmp / "real-launch-argv-b64.log"
        hook_cmux_bin_log = tmp / "hook-cmux-bin.log"
        cmux_log = tmp / "cmux.log"
        socket_path = short_socket_path()

        make_executable(
            real_dir / "claude",
            """#!/usr/bin/env bash
set -euo pipefail
: > "$FAKE_REAL_ARGS_LOG"
printf '%s\\n' "${CLAUDECODE-__UNSET__}" > "$FAKE_REAL_CLAUDECODE_LOG"
printf '%s\\n' "${NODE_OPTIONS-__UNSET__}" > "$FAKE_REAL_NODE_OPTIONS_LOG"
printf '%s\\n' "${CMUX_AGENT_LAUNCH_ARGV_B64-__UNSET__}" > "$FAKE_REAL_LAUNCH_ARGV_B64_LOG"
printf '%s\\n' "${CMUX_CLAUDE_HOOK_CMUX_BIN-__UNSET__}" > "$FAKE_HOOK_CMUX_BIN_LOG"
if [[ "${FAKE_CAPTURE_CUA_AUTH:-0}" == "1" ]]; then
  if [[ -n "${CMUX_CUA_SOCKET_AUTH_TOKEN:-}" ]]; then
    printf 'cmux-cua-parent-auth=present\\n' >&2
  else
    printf 'cmux-cua-parent-auth=absent\\n' >&2
  fi
fi
for arg in "$@"; do
  printf '%s\\n' "$arg" >> "$FAKE_REAL_ARGS_LOG"
done
if [[ "${1:-}" == "--help" ]]; then
  printf 'probe\\n' >> "$FAKE_REAL_HELP_CALLS_LOG"
  case "${FAKE_REAL_HELP_BEHAVIOR:-success}" in
    fail) printf '%s' "${FAKE_REAL_HELP_OUTPUT-}"; exit 1 ;;
    hang)
      sleep 30 &
      printf '%s\\n' "$$" "$!" > "$FAKE_REAL_HELP_PIDS_LOG"
      wait ;;
  esac
  printf '%s' "${FAKE_REAL_HELP_OUTPUT-}"
  exit 0
fi
exec node "$FAKE_REAL_NODE_SCRIPT" "$@"
""",
        )

        make_executable(
            real_dir / "claude-real.js",
            """#!/usr/bin/env node
const fs = require("node:fs");
const { spawnSync } = require("node:child_process");

if (process.env.FAKE_CAPTURE_CUA_AUTH === "1") {
  const configArg = process.argv.find(arg => arg.startsWith("--mcp-config="));
  if (configArg) {
    const server = JSON.parse(configArg.slice("--mcp-config=".length)).mcpServers["cmux-cua"];
    const mcp = spawnSync(server.command, server.args, {
      env: { ...process.env, ...server.env }, encoding: "utf8", timeout: 5000,
    });
    if (mcp.error) throw mcp.error;
    process.stderr.write(mcp.stdout ?? "");
    process.stderr.write(mcp.stderr ?? "");
    if (mcp.status !== 0) process.exit(mcp.status ?? 1);
  }
}

fs.writeFileSync(
  process.env.FAKE_REAL_RUNTIME_NODE_OPTIONS_LOG,
  `${process.env.NODE_OPTIONS ?? "__UNSET__"}\\n`,
  "utf8",
);

const child = spawnSync(
  process.execPath,
  ["-e", "process.stdout.write(process.env.NODE_OPTIONS ?? '__UNSET__')"],
  { encoding: "utf8" },
);
if (child.error) {
  console.error(child.error.message);
  process.exit(1);
}
if ((child.status ?? 0) !== 0) {
  process.stderr.write(child.stderr ?? "");
  process.exit(child.status ?? 1);
}

fs.writeFileSync(
  process.env.FAKE_REAL_CHILD_NODE_OPTIONS_LOG,
  `${child.stdout ?? ""}\\n`,
  "utf8",
);
""",
        )

        make_executable(
            wrapper_dir / "cmux",
            """#!/usr/bin/env bash
set -euo pipefail
printf '%s timeout=%s\\n' "$*" "${CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC-__UNSET__}" >> "$FAKE_CMUX_LOG"
if [[ "${1:-}" == "--socket" ]]; then
  shift 2
fi
if [[ "${1:-}" == "ping" ]]; then
  if [[ "${FAKE_CMUX_PING_OK:-0}" == "1" ]]; then
    exit 0
  fi
  exit 1
fi
exit 0
""",
        )
        bundled_cli_path = bundled_dir / "cmux"
        make_executable(
            bundled_cli_path,
            """#!/usr/bin/env bash
if [[ "${1:-}" == "hooks" && "${2:-}" == "claude" && "${3:-}" == "inject-settings" ]]; then
  printf '%s' "$FAKE_GENERATED_CLAUDE_HOOK_SETTINGS"
  exit 0
fi
exit 0
""",
        )

        test_socket: socket.socket | None = None
        if socket_state in {"live", "stale"}:
            test_socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            test_socket.bind(socket_path)

        env = os.environ.copy()
        sandbox_home = tmp / "home"
        if setup_sandbox is None:
            sandbox_home.mkdir()
            env["HOME"] = str(sandbox_home)
        env["PATH"] = f"{wrapper_dir}:{real_dir}:{env.get('PATH', '/usr/bin:/bin')}"
        env["CMUX_SURFACE_ID"] = "surface:test"
        env["CMUX_SOCKET_PATH"] = socket_path
        env["FAKE_REAL_ARGS_LOG"] = str(real_args_log)
        env["FAKE_REAL_CLAUDECODE_LOG"] = str(real_claudecode_log)
        env["FAKE_REAL_NODE_OPTIONS_LOG"] = str(real_node_options_log)
        env["FAKE_REAL_RUNTIME_NODE_OPTIONS_LOG"] = str(real_runtime_node_options_log)
        env["FAKE_REAL_CHILD_NODE_OPTIONS_LOG"] = str(real_child_node_options_log)
        env["FAKE_REAL_LAUNCH_ARGV_B64_LOG"] = str(real_launch_argv_b64_log)
        env["FAKE_REAL_NODE_SCRIPT"] = str(real_dir / "claude-real.js")
        env["FAKE_REAL_HELP_CALLS_LOG"] = str(tmp / "help-calls.log")
        env["FAKE_REAL_HELP_PIDS_LOG"] = str(tmp / "help-pids.log")
        env["FAKE_REAL_HELP_BEHAVIOR"] = help_behavior
        env["FAKE_CAPTURE_CUA_AUTH"] = "1" if capture_cua_auth else "0"
        env["FAKE_REAL_HELP_OUTPUT"] = (
            "Usage: claude [options] [command] [prompt]\n\n"
            "Commands:\n"
            "  agents             Manage agents\n"
            "  doctor             Check Claude health\n"
            "  experimental-next  Future command exposed by the real CLI help\n"
            "  plugin|plugins     Manage plugins\n"
            "  update|upgrade     Update Claude\n"
            if help_output is None
            else help_output
        )
        env["FAKE_HOOK_CMUX_BIN_LOG"] = str(hook_cmux_bin_log)
        env["FAKE_CMUX_LOG"] = str(cmux_log)
        env["FAKE_CMUX_PING_OK"] = "1" if socket_state == "live" else "0"
        env["FAKE_GENERATED_CLAUDE_HOOK_SETTINGS"] = (
            generated_claude_hook_settings()
            if generated_hook_settings is None
            else generated_hook_settings
        )
        env["CMUX_BUNDLED_CLI_PATH"] = str(bundled_cli_path)
        env["CLAUDECODE"] = "nested-session-sentinel"
        env.pop("CMUX_CLAUDE_HOOK_CMUX_BIN", None)
        if hooks_disabled:
            env["CMUX_CLAUDE_HOOKS_DISABLED"] = "1"
        else:
            env.pop("CMUX_CLAUDE_HOOKS_DISABLED", None)
        env.pop("CMUX_AGENT_RESTORE_LAUNCH", None)
        env.pop("NODE_OPTIONS", None)
        if tmpdir is not None:
            env["TMPDIR"] = tmpdir
        if node_options == "__CMUX_TEST_PRELOAD__":
            preload_path = tmp / "cmux-test-preload.js"
            preload_path.write_text("// benign preload used to test MCP env scrubbing\n", encoding="utf-8")
            env["NODE_OPTIONS"] = f"--require={preload_path}"
        elif node_options is not None:
            env["NODE_OPTIONS"] = node_options
        if setup_sandbox is not None:
            setup_sandbox(tmp, env)
        run_cwd = Path(env.pop("FAKE_WRAPPER_CWD", str(tmp)))

        timed_out = False
        try:
            proc = subprocess.run(
                [str(wrapper), *argv],
                cwd=run_cwd,
                env=env,
                capture_output=True,
                text=True,
                check=False,
                timeout=process_timeout,
            )
        except subprocess.TimeoutExpired as exc:
            timed_out = True
            stdout = exc.stdout.decode(errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
            stderr = exc.stderr.decode(errors="replace") if isinstance(exc.stderr, bytes) else (exc.stderr or "")
            proc = subprocess.CompletedProcess(
                [str(wrapper), *argv],
                124,
                stdout=stdout,
                stderr=stderr,
            )
        finally:
            if test_socket is not None:
                test_socket.close()

        claudecode_lines = read_lines(real_claudecode_log)
        hook_cmux_bin_lines = read_lines(hook_cmux_bin_log)
        launch_argv_b64_lines = read_lines(real_launch_argv_b64_log)
        claudecode_value = claudecode_lines[0] if claudecode_lines else ""
        node_options_lines = read_lines(real_node_options_log)
        node_options_value = node_options_lines[0] if node_options_lines else ""
        runtime_node_options_lines = read_lines(real_runtime_node_options_log)
        runtime_node_options_value = runtime_node_options_lines[0] if runtime_node_options_lines else ""
        child_node_options_lines = read_lines(real_child_node_options_log)
        child_node_options_value = child_node_options_lines[0] if child_node_options_lines else ""
        hook_cmux_bin_value = hook_cmux_bin_lines[0] if hook_cmux_bin_lines else ""
        launch_argv_b64_value = launch_argv_b64_lines[0] if launch_argv_b64_lines else ""
        real_argv = retain_settings_artifact_for_assertions(
            Path(env["HOME"]),
            read_lines(real_args_log),
            original_settings_directory_modes,
        )
        stderr = proc.stderr.strip()
        if timed_out:
            stderr = f"timed out after {process_timeout}s: {stderr}".strip()
        return (
            proc.returncode,
            real_argv,
            read_lines(cmux_log),
            stderr,
            claudecode_value,
            node_options_value,
            runtime_node_options_value,
            child_node_options_value,
            hook_cmux_bin_value,
            launch_argv_b64_value,
        )


def run_wrapper_terminal_env_probe(
    argv: list[str],
    *,
    hooks_disabled: bool = False,
    socket_state: str = "live",
    restore_token: str | None = None,
    help_output: str = "",
) -> tuple[int, dict[str, str], list[str], str, set[str]]:
    with tempfile.TemporaryDirectory(prefix="cmux-claude-wrapper-env-probe-") as td:
        tmp = Path(td)
        wrapper_dir = tmp / "wrapper-bin"
        real_dir = tmp / "real-bin"
        wrapper_dir.mkdir(parents=True, exist_ok=True)
        real_dir.mkdir(parents=True, exist_ok=True)

        wrapper = wrapper_dir / "cmux-claude-wrapper"
        install_wrapper_copy(wrapper)

        env_log = tmp / "real-env.log"
        args_log = tmp / "real-args.log"
        socket_path = short_socket_path()
        fingerprint_env = {
            "CMUX_BUNDLE_ID": "com.cmuxterm.app.debug.envprobe",
            "CMUX_BUNDLED_CLI_PATH": str(wrapper_dir / "cmux"),
            "CMUX_LOAD_GHOSTTY_ZSH_INTEGRATION": "1",
            "CMUX_PANEL_ID": "panel:test",
            "CMUX_PORT": "9170",
            "CMUX_PORT_END": "9179",
            "CMUX_PORT_RANGE": "10",
            "CMUX_SHELL_INTEGRATION": "1",
            "CMUX_SHELL_INTEGRATION_DIR": str(tmp / "shell-integration"),
            "CMUX_SOCKET_PATH": socket_path,
            "CMUX_SURFACE_ID": "surface:test",
            "CMUX_TAB_ID": "tab:test",
            "CMUX_WORKSPACE_ID": "workspace:test",
            "CMUX_CLAUDE_HEADLESS": "0",
            "TERMINFO": str(tmp / "terminfo"),
        }
        if hooks_disabled:
            fingerprint_env["CMUX_CLAUDE_HOOKS_DISABLED"] = "1"
        if restore_token is not None:
            fingerprint_env["CMUX_AGENT_RESTORE_LAUNCH"] = restore_token
        probe_key_lines = "\n".join(f"  {key}" for key in fingerprint_env)

        make_executable(
            real_dir / "claude",
            f"""#!/usr/bin/env bash
set -euo pipefail
if [[ "${{1:-}}" == "--help" ]]; then
  printf '%s' "$FAKE_REAL_HELP_OUTPUT"
  exit 0
fi
: > "$FAKE_REAL_ENV_LOG"
: > "$FAKE_REAL_ARGS_LOG"
keys=(
{probe_key_lines}
)
for key in "${{keys[@]}}"; do
  if [[ ${{!key+x}} ]]; then
    printf '%s=%s\\n' "$key" "${{!key}}" >> "$FAKE_REAL_ENV_LOG"
  else
    printf '%s=__UNSET__\\n' "$key" >> "$FAKE_REAL_ENV_LOG"
  fi
done
for arg in "$@"; do
  printf '%s\\n' "$arg" >> "$FAKE_REAL_ARGS_LOG"
done
""",
        )

        make_executable(
            wrapper_dir / "cmux",
            """#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "--socket" ]]; then
  shift 2
fi
if [[ "${1:-}" == "ping" ]]; then
  [[ "${FAKE_CMUX_PING_OK:-0}" == "1" ]]
  exit
fi
exit 0
""",
        )

        test_socket: socket.socket | None = None
        try:
            if socket_state in {"live", "stale"}:
                test_socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                test_socket.bind(socket_path)

            env = os.environ.copy()
            sandbox_home = tmp / "home"
            sandbox_home.mkdir()
            env["HOME"] = str(sandbox_home)
            env["PATH"] = f"{wrapper_dir}:{real_dir}:{env.get('PATH', '/usr/bin:/bin')}"
            env.update(fingerprint_env)
            env["FAKE_REAL_ENV_LOG"] = str(env_log)
            env["FAKE_REAL_ARGS_LOG"] = str(args_log)
            env["FAKE_REAL_HELP_OUTPUT"] = help_output
            env["FAKE_CMUX_PING_OK"] = "1" if socket_state == "live" else "0"

            proc = subprocess.run(
                [str(wrapper), *argv],
                cwd=tmp,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
        finally:
            if test_socket is not None:
                test_socket.close()

        observed_env = dict(line.split("=", 1) for line in read_lines(env_log))
        return proc.returncode, observed_env, read_lines(args_log), proc.stderr.strip(), set(fingerprint_env)


def expect(condition: bool, message: str, failures: list[str]) -> None:
    if not condition:
        failures.append(message)


def decode_nul_argv(encoded: str) -> list[str]:
    raw = base64.b64decode(encoded)
    parts = raw.split(b"\0")
    if parts and parts[-1] == b"":
        parts = parts[:-1]
    return [part.decode("utf-8") for part in parts]


def run_wrapper_auth_env(
    *,
    argv: list[str],
    inherited_env: dict[str, str],
    socket_state: str = "live",
    hooks_disabled: bool = False,
    in_cmux: bool = True,
    setup_env=None,
) -> tuple[int, dict[str, str], list[str], str]:
    with tempfile.TemporaryDirectory(prefix="cmux-claude-wrapper-auth-env-") as td:
        tmp = Path(td)
        wrapper_dir = tmp / "wrapper-bin"
        real_dir = tmp / "real-bin"
        wrapper_dir.mkdir(parents=True, exist_ok=True)
        real_dir.mkdir(parents=True, exist_ok=True)

        wrapper = wrapper_dir / "cmux-claude-wrapper"
        install_wrapper_copy(wrapper)

        auth_env_log = tmp / "auth-env.log"
        args_log = tmp / "args.log"
        socket_path = short_socket_path()

        make_executable(
            real_dir / "claude",
            """#!/usr/bin/env bash
set -euo pipefail
: > "$FAKE_AUTH_ENV_LOG"
: > "$FAKE_ARGS_LOG"
keys=(
  ANTHROPIC_API_KEY
  ANTHROPIC_AUTH_TOKEN
  ANTHROPIC_BASE_URL
  ANTHROPIC_BEDROCK_BASE_URL
  ANTHROPIC_MODEL
  ANTHROPIC_SMALL_FAST_MODEL
  ANTHROPIC_VERTEX_BASE_URL
  ANTHROPIC_VERTEX_PROJECT_ID
  AWS_PROFILE
  AWS_REGION
  CLAUDE_CODE_USE_BEDROCK
  CLAUDE_CODE_USE_VERTEX
  CLAUDE_CONFIG_DIR
  CLOUD_ML_REGION
)
for key in "${keys[@]}"; do
  if [[ ${!key+x} ]]; then
    printf '%s=%s\\n' "$key" "${!key}" >> "$FAKE_AUTH_ENV_LOG"
  else
    printf '%s=__UNSET__\\n' "$key" >> "$FAKE_AUTH_ENV_LOG"
  fi
done
for arg in "$@"; do
  printf '%s\\n' "$arg" >> "$FAKE_ARGS_LOG"
done
""",
        )

        make_executable(
            wrapper_dir / "cmux",
            """#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "--socket" ]]; then
  shift 2
fi
if [[ "${1:-}" == "ping" ]]; then
  if [[ "${FAKE_CMUX_PING_OK:-0}" == "1" ]]; then
    exit 0
  fi
  exit 1
fi
exit 0
""",
        )

        test_socket: socket.socket | None = None
        if socket_state in {"live", "stale"}:
            test_socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            if test_socket is not None:
                test_socket.bind(socket_path)

            env = os.environ.copy()
            sandbox_home = tmp / "home"
            sandbox_home.mkdir()
            env["HOME"] = str(sandbox_home)
            for ambient_cmux_key in [k for k in env if k.startswith("CMUX_")]:
                env.pop(ambient_cmux_key, None)
            for ambient_aws_key in [k for k in env if k.startswith("AWS_")]:
                env.pop(ambient_aws_key, None)
            for ambient_key in (
                "ANTHROPIC_API_KEY",
                "ANTHROPIC_AUTH_TOKEN",
                "ANTHROPIC_BASE_URL",
                "ANTHROPIC_BEDROCK_BASE_URL",
                "ANTHROPIC_MODEL",
                "ANTHROPIC_SMALL_FAST_MODEL",
                "ANTHROPIC_VERTEX_BASE_URL",
                "ANTHROPIC_VERTEX_PROJECT_ID",
                "CLAUDE_CODE_USE_BEDROCK",
                "CLAUDE_CODE_USE_VERTEX",
                "CLAUDE_CONFIG_DIR",
                "CLOUD_ML_REGION",
            ):
                env.pop(ambient_key, None)
            env["PATH"] = f"{wrapper_dir}:{real_dir}:{env.get('PATH', '/usr/bin:/bin')}"
            if in_cmux:
                env["CMUX_SURFACE_ID"] = "surface:test"
                env["CMUX_SOCKET_PATH"] = socket_path
            env["FAKE_AUTH_ENV_LOG"] = str(auth_env_log)
            env["FAKE_ARGS_LOG"] = str(args_log)
            env["FAKE_CMUX_PING_OK"] = "1" if socket_state == "live" else "0"
            if hooks_disabled:
                env["CMUX_CLAUDE_HOOKS_DISABLED"] = "1"
            if setup_env is not None:
                env.update(setup_env(tmp))
            env.update(inherited_env)

            proc = subprocess.run(
                [str(wrapper), *argv],
                cwd=tmp,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
        finally:
            if test_socket is not None:
                test_socket.close()

        auth_env = dict(line.split("=", 1) for line in read_lines(auth_env_log))
        return proc.returncode, auth_env, read_lines(args_log), proc.stderr.strip()


def test_live_socket_injects_supported_hooks_without_unlocking_bypass(failures: list[str]) -> None:
    code, real_argv, cmux_log, stderr, claudecode, node_options, runtime_node_options, child_node_options, hook_cmux_bin, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
    )
    expect(code == 0, f"live socket: wrapper exited {code}: {stderr}", failures)
    expect("--settings" in real_argv, f"live socket: missing --settings in args: {real_argv}", failures)
    expect("--session-id" in real_argv, f"live socket: missing --session-id in args: {real_argv}", failures)
    for flag in ("--allow-dangerously-skip-permissions", "--dangerously-skip-permissions"):
        expect(
            flag not in real_argv,
            f"live socket: wrapper should not unlock bypass permissions via {flag}: {real_argv}",
            failures,
        )
    expect(real_argv[-1] == "hello", f"live socket: expected original arg to pass through, got {real_argv}", failures)
    expect(any(" ping" in line for line in cmux_log), f"live socket: expected cmux ping, got {cmux_log}", failures)
    expect(
        any("timeout=0.75" in line for line in cmux_log),
        f"live socket: expected bounded ping timeout, got {cmux_log}",
        failures,
    )
    expect(claudecode == "__UNSET__", f"live socket: expected CLAUDECODE unset, got {claudecode!r}", failures)
    require_flag, _, remaining_flags = node_options.partition(" ")
    expect(
        require_flag.startswith("--require="),
        f"live socket: expected NODE_OPTIONS restore preload, got {node_options!r}",
        failures,
    )
    expect(
        remaining_flags == "--max-old-space-size=4096",
        f"live socket: expected injected heap cap after preload, got {node_options!r}",
        failures,
    )
    expect(runtime_node_options == "__UNSET__", f"live socket: expected runtime NODE_OPTIONS restored, got {runtime_node_options!r}", failures)
    expect(child_node_options == "__UNSET__", f"live socket: expected child NODE_OPTIONS restored, got {child_node_options!r}", failures)
    expect(hook_cmux_bin.endswith("/bundled cli/cmux"), f"live socket: expected bundled cmux pin, got {hook_cmux_bin!r}", failures)

    settings = parse_settings_arg(real_argv)
    expect(
        settings.get("preferredNotifChannel") == "notifications_disabled",
        f"expected Claude notifications disabled in generated settings, got {settings}",
        failures,
    )
    hooks = settings.get("hooks", {})
    expected_hooks = {"SessionStart", "Stop", "StopFailure", "SubagentStop", "SessionEnd", "Notification", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest"}
    expect(set(hooks.keys()) == expected_hooks, f"unexpected hook keys: {hooks.keys()}, expected {expected_hooks}", failures)
    for hook_name, expected_subcommand in {
        "SessionStart": "session-start",
        "Stop": "stop",
        "SessionEnd": "session-end",
        "Notification": "notification",
        "UserPromptSubmit": "prompt-submit",
    }.items():
        hook_command = hooks.get(hook_name, [{}])[0].get("hooks", [{}])[0].get("command", "")
        expect(
            f"hooks enqueue claude {expected_subcommand}" in hook_command,
            f"{hook_name} hook should use queued admission, got {hook_command!r}",
            failures,
        )
    pre_tool_use_groups = hooks.get("PreToolUse", [])
    cron_guard_groups = [group for group in pre_tool_use_groups if group.get("matcher") == "CronCreate"]
    expect(cron_guard_groups, f"PreToolUse should install a CronCreate guard, got {pre_tool_use_groups}", failures)
    if cron_guard_groups:
        cron_guard_hooks = cron_guard_groups[0].get("hooks", [])
        expect(
            any(
                h.get("command") == '"${CMUX_CLAUDE_HOOK_CMUX_BIN:-cmux}" hooks claude cron-create-guard'
                and h.get("async") is not True
                for h in cron_guard_hooks
            ),
            f"CronCreate guard should synchronously call hooks claude cron-create-guard, got {cron_guard_hooks}",
            failures,
        )

    # PushNotification delivers via a raw OSC notification that cmux suppresses
    # for agent surfaces and never fires the Notification hook, so a PostToolUse
    # matcher is the only bridge into cmux notifications. It uses the same
    # short queued-admission contract as lifecycle telemetry.
    post_tool_use_groups = hooks.get("PostToolUse", [])
    push_notification_groups = [group for group in post_tool_use_groups if group.get("matcher") == "PushNotification"]
    expect(
        push_notification_groups,
        f"PostToolUse should install a PushNotification bridge, got {post_tool_use_groups}",
        failures,
    )
    if push_notification_groups:
        push_hooks = push_notification_groups[0].get("hooks", [])
        expect(
            any(
                "hooks enqueue claude push-notification" in h.get("command", "")
                and h.get("timeout") == 5
                for h in push_hooks
            ),
            f"PushNotification bridge should use queued admission, got {push_hooks}",
            failures,
        )

    # General PreToolUse telemetry uses bounded queued admission; only decision
    # hooks remain direct and synchronous.
    pre_tool_use_hooks = [
        hook
        for group in pre_tool_use_groups
        for hook in group.get("hooks", [])
        if "pre-tool-use" in hook.get("command", "")
    ]
    expect(
        any(
            "hooks enqueue claude pre-tool-use" in h.get("command", "")
            and h.get("timeout") == 5
            for h in pre_tool_use_hooks
        ),
        f"PreToolUse hook should use queued admission, got {pre_tool_use_hooks}",
        failures,
    )
    permission_request_hooks = hooks.get("PermissionRequest", [{}])[0].get("hooks", [{}])
    expect(
        any(h.get("command") == '"${CMUX_CLAUDE_HOOK_CMUX_BIN:-cmux}" hooks feed --source claude' for h in permission_request_hooks),
        f"PermissionRequest hook should call hooks feed, got {permission_request_hooks}",
        failures,
    )
    subagent_stop_hooks = hooks.get("SubagentStop", [{}])[0].get("hooks", [{}])
    expect(
        any(
            "hooks enqueue claude feed" in h.get("command", "")
            and h.get("timeout") == 5
            for h in subagent_stop_hooks
        ),
        f"SubagentStop hook should use queued feed admission, got {subagent_stop_hooks}",
        failures,
    )
    expect(
        not any("hooks claude stop" in h.get("command", "") for h in subagent_stop_hooks),
        f"SubagentStop hook should not call the visible stop hook, got {subagent_stop_hooks}",
        failures,
    )
    # SessionEnd only waits for short queue admission (session is exiting).
    session_end_hooks = hooks.get("SessionEnd", [{}])[0].get("hooks", [{}])
    expect(
        any(h.get("timeout") == 5 for h in session_end_hooks),
        f"SessionEnd hook should have short timeout, got {session_end_hooks}",
        failures,
    )


def test_semantically_empty_generated_settings_keep_decision_hook_fallback(
    failures: list[str],
) -> None:
    for generated_settings in ("{}", '{"hooks":{}}'):
        code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
            socket_state="live",
            argv=["hello"],
            generated_hook_settings=generated_settings,
        )
        expect(
            code == 0,
            f"empty generated settings {generated_settings}: wrapper exited {code}: {stderr}",
            failures,
        )
        settings = parse_settings_arg(real_argv)
        hooks = settings.get("hooks", {})
        expect(
            set(hooks) == {"PreToolUse", "PermissionRequest"},
            f"empty generated settings {generated_settings}: safe fallback hooks were lost: {hooks}",
            failures,
        )
        expect(
            "preferredNotifChannel" not in settings,
            f"empty generated settings {generated_settings}: native notifications were disabled: {settings}",
            failures,
        )
        cron_groups = [
            group
            for group in hooks.get("PreToolUse", [])
            if group.get("matcher") == "CronCreate"
        ]
        expect(
            any(
                "hooks claude cron-create-guard" in hook.get("command", "")
                and hook.get("async") is not True
                for group in cron_groups
                for hook in group.get("hooks", [])
            ),
            f"empty generated settings {generated_settings}: CronCreate denial was lost: {hooks}",
            failures,
        )
        expect(
            any(
                "hooks feed --source claude" in hook.get("command", "")
                and hook.get("async") is not True
                for group in hooks.get("PermissionRequest", [])
                for hook in group.get("hooks", [])
            ),
            f"empty generated settings {generated_settings}: PermissionRequest decision hook was lost: {hooks}",
            failures,
        )


def node_validation_probe(log_path: Path):
    """Prepend a `node` shim that records each generated-settings validation.

    The wrapper validates generated settings with `node -e <script>`; the
    script is the only node invocation that names cron-create-guard.
    """
    real_node = shutil.which("node")

    def setup(tmp: Path, env: dict) -> None:
        sandbox_home = tmp / "home"
        sandbox_home.mkdir()
        env["HOME"] = str(sandbox_home)
        shim_dir = tmp / "node-shim"
        shim_dir.mkdir()
        make_executable(
            shim_dir / "node",
            f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "-e" && "${{2:-}}" == *cron-create-guard* ]]; then
  printf 'validate\\n' >> {json.dumps(str(log_path))}
fi
exec {json.dumps(real_node)} "$@"
""",
        )
        env["PATH"] = f"{shim_dir}:{env['PATH']}"

    return setup


def run_generated_settings_case(generated: str) -> tuple[int, list[str], str, str, int]:
    with tempfile.TemporaryDirectory(prefix="cmux-claude-validation-log-") as log_dir:
        log_path = Path(log_dir) / "node-validations.log"
        code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
            socket_state="live",
            argv=["hello"],
            generated_hook_settings=generated,
            setup_sandbox=node_validation_probe(log_path),
        )
        validations = len(read_lines(log_path))
    settings_text = ""
    if "--settings" in real_argv:
        index = real_argv.index("--settings")
        if index + 1 < len(real_argv):
            settings_path = Path(real_argv[index + 1])
            if settings_path.is_file():
                settings_text = settings_path.read_text(encoding="utf-8")
                settings_path.unlink()
    return code, real_argv, stderr, settings_text, validations


def test_standard_generated_settings_skip_node_validation(failures: list[str]) -> None:
    standard = generated_claude_hook_settings()
    code, _real_argv, stderr, settings_text, validations = run_generated_settings_case(standard)
    expect(code == 0, f"standard settings: wrapper exited {code}: {stderr}", failures)
    expect(
        settings_text == standard,
        "standard settings: Claude must receive the bundled CLI document byte for byte",
        failures,
    )
    expect(
        validations == 0,
        f"standard settings: the exact bundled CLI document should skip Node validation, ran {validations}",
        failures,
    )


def test_nonstandard_generated_settings_still_validated_by_node(failures: list[str]) -> None:
    standard = generated_claude_hook_settings()
    document = json.loads(standard)

    # Valid documents that differ from the standard bytes must still be
    # judged by Node, and Node accepts them unchanged.
    accepted = {
        "trailing space": standard + " ",
        "leading space": " " + standard,
        "reindented": json.dumps(document, indent=2, sort_keys=True),
        "unsorted keys": json.dumps(dict(reversed(list(document.items()))), separators=(",", ":")),
        "extra key": standard[:-1] + ',"extra":true}',
    }
    for name, generated in accepted.items():
        code, _real_argv, stderr, settings_text, validations = run_generated_settings_case(generated)
        expect(code == 0, f"nonstandard [{name}]: wrapper exited {code}: {stderr}", failures)
        expect(validations == 1, f"nonstandard [{name}]: expected one Node validation, ran {validations}", failures)
        expect(
            settings_text == generated.rstrip("\n"),
            f"nonstandard [{name}]: Node-accepted settings should pass through unchanged",
            failures,
        )

    def mutated(mutate) -> str:
        value = json.loads(standard)
        mutate(value)
        return json.dumps(value, separators=(",", ":"), sort_keys=True)

    def async_permission(value: dict) -> None:
        value["hooks"]["PermissionRequest"][0]["hooks"][0]["async"] = True

    def drop_cron_guard(value: dict) -> None:
        value["hooks"]["PreToolUse"] = value["hooks"]["PreToolUse"][1:]

    def drop_session_start(value: dict) -> None:
        del value["hooks"]["SessionStart"]

    # Documents that fail Node's requirements fall back to the decision hooks.
    rejected = {
        "async PermissionRequest": mutated(async_permission),
        "no cron guard": mutated(drop_cron_guard),
        "notifications disabled without SessionStart": mutated(drop_session_start),
        "truncated": standard[:-1],
        "trailing garbage": standard + "x",
    }
    for name, generated in rejected.items():
        code, _real_argv, stderr, settings_text, validations = run_generated_settings_case(generated)
        expect(code == 0, f"rejected [{name}]: wrapper exited {code}: {stderr}", failures)
        expect(validations == 1, f"rejected [{name}]: expected one Node validation, ran {validations}", failures)
        settings = json.loads(settings_text) if settings_text else {}
        expect(
            set(settings.get("hooks", {})) == {"PreToolUse", "PermissionRequest"}
            and "preferredNotifChannel" not in settings,
            f"rejected [{name}]: expected the decision-hook fallback, got {settings_text[:200]!r}",
            failures,
        )


def test_speculative_hook_settings_are_discarded_on_passthrough(failures: list[str]) -> None:
    # The settings generator starts before the ping. Every passthrough must
    # stop it and remove its output file.
    # `frobnicate` is only known as a subcommand through help discovery, so
    # the generator starts and the passthrough has to discard it; `doctor` is
    # a known subcommand, so the generator never starts.
    help_output = "Usage: claude [options] [command]\n\nCommands:\n  frobnicate  Discovered command\n"
    for socket_state, argv, expect_started in (
        # A failed ping can discard the job before the generator runs.
        ("stale", ["hello"], None),
        ("live", ["frobnicate"], True),
        ("live", ["doctor"], False),
    ):
        with tempfile.TemporaryDirectory(prefix="cmux-claude-speculative-") as td:
            private_tmp = Path(td) / "tmp"
            private_tmp.mkdir()
            pid_log = Path(td) / "generator.pid"

            def setup(tmp: Path, env: dict, pid_log: Path = pid_log) -> None:
                sandbox_home = tmp / "home"
                sandbox_home.mkdir()
                env["HOME"] = str(sandbox_home)
                make_executable(
                    Path(env["CMUX_BUNDLED_CLI_PATH"]),
                    f"""#!/usr/bin/env bash
if [[ "${{1:-}}" == "hooks" && "${{3:-}}" == "inject-settings" ]]; then
  printf '%s\\n' "$$" > {json.dumps(str(pid_log))}
  exec /bin/sleep 5
fi
exit 0
""",
                )

            code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
                socket_state=socket_state,
                argv=argv,
                tmpdir=str(private_tmp),
                setup_sandbox=setup,
                help_output=help_output,
            )
            context = f"speculative settings [{socket_state} {argv}]"
            expect(code == 0, f"{context}: wrapper exited {code}: {stderr}", failures)
            expect(real_argv == argv, f"{context}: expected passthrough argv, got {real_argv}", failures)
            leftovers = sorted(path.name for path in private_tmp.glob("cmux-claude-hook-settings.*"))
            expect(leftovers == [], f"{context}: generator output left behind: {leftovers}", failures)
            pids = read_lines(pid_log)
            expect(
                expect_started is None or bool(pids) == expect_started,
                f"{context}: expected generator started={expect_started}, got pids {pids}",
                failures,
            )
            if pids:
                try:
                    os.kill(int(pids[0]), 0)
                    alive = True
                except ProcessLookupError:
                    alive = False
                expect(not alive, f"{context}: generator {pids[0]} still running after passthrough", failures)


def test_managed_defaults_domain_matches_per_key_reads(failures: list[str]) -> None:
    # One whole-domain `defaults read` must reach the same decision the
    # previous two per-key reads did: skip computer use when
    # disableSideloadFlags reads as 1 or a policyHelper key exists.
    defaults = Path("/usr/bin/defaults")
    if not defaults.exists():
        return
    cases = {
        "bool true": {"disableSideloadFlags": True},
        "int 1": {"disableSideloadFlags": 1},
        "string 1": {"disableSideloadFlags": "1"},
        "real 1.0": {"disableSideloadFlags": 1.0},
        "bool false": {"disableSideloadFlags": False},
        "string true": {"disableSideloadFlags": "true"},
        "real 1.5": {"disableSideloadFlags": 1.5},
        "string 01": {"disableSideloadFlags": "01"},
        "string 1 newline": {"disableSideloadFlags": "1\n"},
        "string 1 two newlines": {"disableSideloadFlags": "1\n\n"},
        "string 1 backslash n": {"disableSideloadFlags": "1\\n"},
        "string 1 tab newline": {"disableSideloadFlags": "1\t\n"},
        "string 1 newline 1": {"disableSideloadFlags": "1\n1"},
        "string 1 quote": {"disableSideloadFlags": '1"'},
        "string 1 space": {"disableSideloadFlags": "1 "},
        "array [1]": {"disableSideloadFlags": [1]},
        "policyHelper dict": {"policyHelper": {"path": "/usr/local/bin/helper"}},
        "policyHelper empty string": {"policyHelper": ""},
        "nested flag": {"other": {"disableSideloadFlags": True}},
        "nested policyHelper": {"other": {"policyHelper": {"path": "/x"}}},
        "similar key": {"disableSideloadFlagsX": True, "policyHelperX": 1},
        "string mentions keys": {"note": "a\n    policyHelper = 1;\n    disableSideloadFlags = 1;"},
        "empty domain": {},
        "missing domain": None,
    }
    saw_skip = saw_inject = False
    for name, payload in cases.items():
        with tempfile.TemporaryDirectory(prefix="cmux-claude-defaults-") as td:
            # `defaults read <path>` reads <path>.plist.
            domain = Path(td) / "managed-policy"
            if payload is not None:
                with (Path(td) / "managed-policy.plist").open("wb") as file:
                    plistlib.dump(payload, file)
            flag = subprocess.run(
                [str(defaults), "read", str(domain), "disableSideloadFlags"],
                capture_output=True, text=True, check=False,
            ).stdout.rstrip("\n")
            helper = subprocess.run(
                [str(defaults), "read", str(domain), "policyHelper"],
                capture_output=True, text=True, check=False,
            ).returncode
            expected_skip = flag == "1" or helper == 0
            saw_skip |= expected_skip
            saw_inject |= not expected_skip

            base_setup = computer_use_sandbox()

            def setup(tmp: Path, env: dict, domain: Path = domain) -> None:
                base_setup(tmp, env)
                env["CMUX_CLAUDE_SKIP_DEFAULTS"] = "0"
                env["CMUX_CLAUDE_MANAGED_DEFAULTS_DOMAIN"] = str(domain)

            code, real_argv, _, stderr, *_ = run_wrapper(
                socket_state="live",
                argv=["hello"],
                setup_sandbox=setup,
            )
        expect(code == 0, f"managed defaults [{name}]: wrapper exited {code}: {stderr}", failures)
        injected = injected_mcp_config_index(real_argv) is not None
        expect(
            injected != expected_skip,
            f"managed defaults [{name}]: per-key reads say skip={expected_skip}, wrapper injected={injected}",
            failures,
        )
    expect(saw_skip and saw_inject, "managed defaults: cases must cover both decisions", failures)


def test_live_socket_merges_user_settings_into_hooks(failures: list[str]) -> None:
    code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
        socket_state="live",
        argv=["--settings", '{"ultracode": true, "effortLevel": "max"}', "-p", "hi"],
    )
    expect(code == 0, f"merge user settings: wrapper exited {code}: {stderr}", failures)
    expect(
        real_argv.count("--settings") == 1,
        f"merge user settings: expected one merged --settings, got {real_argv}",
        failures,
    )
    settings = parse_settings_arg(real_argv)
    expect(
        settings.get("preferredNotifChannel") == "notifications_disabled",
        f"merge user settings: cmux hook settings lost, got {settings}",
        failures,
    )
    expected_hooks = {
        "SessionStart", "Stop", "StopFailure", "SubagentStop", "SessionEnd",
        "Notification", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest",
    }
    expect(
        set(settings.get("hooks", {}).keys()) == expected_hooks,
        f"merge user settings: cmux hooks missing after merge, got {settings.get('hooks', {}).keys()}",
        failures,
    )
    expect(
        settings.get("ultracode") is True,
        f"merge user settings: user 'ultracode' dropped, got {settings}",
        failures,
    )
    expect(
        settings.get("effortLevel") == "max",
        f"merge user settings: user 'effortLevel' dropped, got {settings}",
        failures,
    )
    expect(
        '{"ultracode": true, "effortLevel": "max"}' not in real_argv,
        f"merge user settings: raw user --settings should be folded in, got {real_argv}",
        failures,
    )
    expect(
        "-p" in real_argv and "hi" in real_argv,
        f"merge user settings: user args dropped, got {real_argv}",
        failures,
    )


def test_live_socket_merges_inline_settings_form(failures: list[str]) -> None:
    code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
        socket_state="live",
        argv=['--settings={"ultracode": true}', "hello"],
    )
    expect(code == 0, f"inline settings: wrapper exited {code}: {stderr}", failures)
    expect(
        real_argv.count("--settings") == 1,
        f"inline settings: expected one merged --settings, got {real_argv}",
        failures,
    )
    settings = parse_settings_arg(real_argv)
    expect(settings.get("ultracode") is True, f"inline settings: user key dropped, got {settings}", failures)
    expect(
        settings.get("preferredNotifChannel") == "notifications_disabled",
        f"inline settings: cmux hooks lost, got {settings}",
        failures,
    )
    expect(real_argv[-1] == "hello", f"inline settings: positional arg dropped, got {real_argv}", failures)


def test_live_socket_repeated_settings_user_value_wins_conflict(failures: list[str]) -> None:
    # The wrapper folds repeated user --settings into ONE merged payload, so
    # Claude Code never sees multiple --settings and its own multi-flag
    # precedence (which changed from first-wins on <=2.1.168 to last-wins on
    # >=2.1.169) is irrelevant. Among the user's own repeated --settings, the
    # earliest-listed value wins a scalar conflict. Asserted on the WRAPPER
    # OUTPUT (a single merged --settings in argv).
    code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
        socket_state="live",
        argv=[
            "--settings", '{"effortLevel": "high", "a": 1}',
            "--settings", '{"effortLevel": "low", "b": 2}',
            "hi",
        ],
    )
    expect(code == 0, f"merged: wrapper exited {code}: {stderr}", failures)
    expect(
        real_argv.count("--settings") == 1,
        f"merged: expected one combined --settings, got {real_argv}",
        failures,
    )
    settings = parse_settings_arg(real_argv)
    expect(
        settings.get("effortLevel") == "high",
        f"merged: earliest user --settings should win the conflict, got {settings}",
        failures,
    )
    expect(
        settings.get("a") == 1 and settings.get("b") == 2,
        f"merged: non-conflicting user keys should all survive, got {settings}",
        failures,
    )
    expect(
        settings.get("preferredNotifChannel") == "notifications_disabled",
        f"merged: cmux hook settings lost, got {settings}",
        failures,
    )


def test_live_socket_user_nonobject_hooks_does_not_drop_cmux_hooks(failures: list[str]) -> None:
    # Regression: the merge must never let a non-object/array user value clobber
    # cmux's own hook structure. If a user --settings sets `hooks` to a non-object
    # (here an array; `null` behaves the same), the cmux hook object must survive
    # so notifications/status keep working, while the user's other keys still apply.
    code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
        socket_state="live",
        argv=[
            "--settings", '{"hooks": [], "myKey": "kept"}',
            "hi",
        ],
    )
    expect(code == 0, f"nonobject-hooks: wrapper exited {code}: {stderr}", failures)
    expect(
        real_argv.count("--settings") == 1,
        f"nonobject-hooks: expected one combined --settings, got {real_argv}",
        failures,
    )
    settings = parse_settings_arg(real_argv)
    hooks = settings.get("hooks")
    expect(
        isinstance(hooks, dict) and "SessionStart" in hooks,
        f"nonobject-hooks: cmux hook object dropped by non-object user hooks, got {hooks!r}",
        failures,
    )
    expect(
        settings.get("preferredNotifChannel") == "notifications_disabled",
        f"nonobject-hooks: cmux preferredNotifChannel lost, got {settings}",
        failures,
    )
    expect(
        settings.get("myKey") == "kept",
        f"nonobject-hooks: user non-conflicting key dropped, got {settings}",
        failures,
    )


def test_live_socket_preserves_genuine_user_hook_command(failures: list[str]) -> None:
    user_hook = {
        "matcher": "UserPromptSubmit",
        "hooks": [{"type": "command", "command": "cmux hooks claude user-owned"}],
    }
    code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
        socket_state="live",
        argv=["--settings", json.dumps({"hooks": {"UserPromptSubmit": [user_hook]}}), "hi"],
    )
    expect(code == 0, f"user hook preservation: wrapper exited {code}: {stderr}", failures)
    settings = parse_settings_arg(real_argv)
    user_hooks = settings.get("hooks", {}).get("UserPromptSubmit", [])
    expect(
        user_hook in user_hooks,
        f"user hook preservation: genuine user hook was dropped, got {user_hooks!r}",
        failures,
    )


def test_live_socket_invalid_settings_warns_and_falls_back(failures: list[str]) -> None:
    # A malformed --settings must not be dropped in silence: the wrapper surfaces
    # a stderr warning instead of quietly reverting to the dual --settings
    # behavior that #2816 fixes.
    code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
        socket_state="live",
        argv=["--settings", "{not valid json", "hi"],
    )
    expect(code == 0, f"invalid settings: wrapper exited {code}: {stderr}", failures)
    expect(
        "merge failed" in stderr,
        f"invalid settings: expected a stderr warning, got {stderr!r}",
        failures,
    )
    expect(
        "{not valid json" in real_argv,
        f"invalid settings: expected fallback to forward original args, got {real_argv}",
        failures,
    )


def test_live_socket_merges_settings_file_form(failures: list[str]) -> None:
    # --settings <path> reads JSON from disk (readFileSync/expand). Exercise that
    # loader branch end-to-end so path parsing/merging cannot silently regress.
    with tempfile.TemporaryDirectory(prefix="cmux-claude-wrapper-settings-file-") as td:
        settings_path = Path(td) / "user-settings.json"
        settings_path.write_text('{"ultracode": true, "effortLevel": "max"}', encoding="utf-8")
        code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
            socket_state="live",
            argv=["--settings", str(settings_path), "hello"],
        )
    expect(code == 0, f"settings file: wrapper exited {code}: {stderr}", failures)
    expect(
        real_argv.count("--settings") == 1,
        f"settings file: expected one merged --settings, got {real_argv}",
        failures,
    )
    settings = parse_settings_arg(real_argv)
    expect(settings.get("ultracode") is True, f"settings file: user key dropped, got {settings}", failures)
    expect(settings.get("effortLevel") == "max", f"settings file: user key dropped, got {settings}", failures)
    expect(
        settings.get("preferredNotifChannel") == "notifications_disabled",
        f"settings file: cmux hooks lost, got {settings}",
        failures,
    )
    expect(real_argv[-1] == "hello", f"settings file: positional arg dropped, got {real_argv}", failures)


def test_restore_record_keeps_user_settings_after_merge(failures: list[str]) -> None:
    """A merged launch still records the user's --settings, and a restore replays them.

    The settings merge folds the user's values into cmux's private file, so the
    launch record has to carry them separately or a restored session starts
    without them (#34501). Inline JSON is recorded as a durable file path so the
    record stays small.
    """
    with tempfile.TemporaryDirectory(prefix="cmux-claude-wrapper-restore-settings-") as td:
        root = Path(td)
        home = root / "home"
        home.mkdir()
        user_file = root / "user-settings.json"
        user_file.write_text('{"spinnerTipsEnabled": false}', encoding="utf-8")
        inline = '{"viewMode": "default"}'

        def setup(_tmp: Path, env: dict[str, str]) -> None:
            env["HOME"] = str(home)

        def hook_group_counts(settings: dict) -> dict[str, int]:
            hooks = settings.get("hooks", {})
            return {event: len(groups) for event, groups in hooks.items() if isinstance(groups, list)}

        _, fresh_argv, _, _, *_ = run_wrapper(socket_state="live", argv=["hello"], setup_sandbox=setup)
        fresh_counts = hook_group_counts(parse_settings_arg(fresh_argv))

        argv = [
            "--model", "sonnet",
            "--settings", inline,
            f"--settings={user_file}",
            "hello",
        ]
        code, real_argv, _, stderr, _, _, _, _, _, launch_argv_b64 = run_wrapper(
            socket_state="live",
            argv=argv,
            setup_sandbox=setup,
        )
        expect(code == 0, f"restore settings: wrapper exited {code}: {stderr}", failures)
        expect(
            parse_settings_arg(real_argv).get("viewMode") == "default",
            f"restore settings: the launch itself lost the user settings, got {real_argv}",
            failures,
        )
        captured = decode_nul_argv(launch_argv_b64)
        recorded = [captured[index + 1] for index, arg in enumerate(captured[:-1]) if arg == "--settings"]
        expect(
            len(recorded) == 2,
            f"restore settings: expected both user --settings in the launch record, got {captured}",
            failures,
        )
        expect(
            inline not in captured and not any(arg.startswith("--settings=") for arg in captured),
            f"restore settings: inline JSON must be recorded as a file path, got {captured}",
            failures,
        )
        if len(recorded) == 2:
            inline_path = Path(recorded[0])
            expect(
                inline_path.parent == home / ".cmuxterm" / "claude-settings"
                and inline_path.is_file()
                and json.loads(inline_path.read_text(encoding="utf-8")) == {"viewMode": "default"},
                f"restore settings: inline value should be a durable private file, got {inline_path}",
                failures,
            )
            expect(
                recorded[1] == str(user_file),
                f"restore settings: a settings file path should be recorded as given, got {recorded[1]}",
                failures,
            )
        expect(
            "--model" in captured and captured[captured.index("--model") + 1] == "sonnet",
            f"restore settings: other launch flags dropped, got {captured}",
            failures,
        )
        expect(captured[-1] == "hello", f"restore settings: positional arg dropped, got {captured}", failures)

        code, replay_argv, _, stderr, *_ = run_wrapper(
            socket_state="live",
            argv=captured[1:],
            setup_sandbox=setup,
        )
        expect(code == 0, f"restore settings replay: wrapper exited {code}: {stderr}", failures)
        replayed = parse_settings_arg(replay_argv)
        expect(
            replayed.get("viewMode") == "default" and replayed.get("spinnerTipsEnabled") is False,
            f"restore settings replay: user settings missing after restore, got {replayed}",
            failures,
        )
        expect(
            hook_group_counts(replayed) == fresh_counts,
            f"restore settings replay: cmux hooks should not be doubled, got {hook_group_counts(replayed)} vs {fresh_counts}",
            failures,
        )


def test_restore_record_settings_survive_a_different_restore_directory(failures: list[str]) -> None:
    """Recorded --settings must not depend on how they were spelled at launch.

    A relative path is read from the launch directory, so it is recorded
    absolute. A BOM before inline JSON still counts as inline (Node's trim()
    drops it, and any more BOMs or spaces after it), so it goes to a durable
    file like any other inline value.
    """
    with tempfile.TemporaryDirectory(prefix="cmux-claude-wrapper-restore-spelling-") as td:
        root = Path(td)
        home = root / "home"
        home.mkdir()
        launch_dir = root / "project"
        (launch_dir / ".claude").mkdir(parents=True)
        user_file = launch_dir / ".claude" / "mine.json"
        user_file.write_text('{"spinnerTipsEnabled": false}', encoding="utf-8")
        bom_inline = '\ufeff{"viewMode": "default"}'
        repeated_bom_inline = '\ufeff \ufeff{"includeCoAuthoredBy": false}'

        def setup(_tmp: Path, env: dict[str, str]) -> None:
            env["HOME"] = str(home)
            env["FAKE_WRAPPER_CWD"] = str(launch_dir)

        code, _real_argv, _, stderr, _, _, _, _, _, launch_argv_b64 = run_wrapper(
            socket_state="live",
            argv=[
                "--settings", ".claude/mine.json",
                "--settings", bom_inline,
                "--settings", repeated_bom_inline,
                "hello",
            ],
            setup_sandbox=setup,
        )
        expect(code == 0, f"restore spelling: wrapper exited {code}: {stderr}", failures)
        captured = decode_nul_argv(launch_argv_b64)
        recorded = [captured[index + 1] for index, arg in enumerate(captured[:-1]) if arg == "--settings"]
        expect(len(recorded) == 3, f"restore spelling: expected three recorded --settings, got {captured}", failures)
        if len(recorded) != 3:
            return
        expect(
            os.path.isabs(recorded[0]) and os.path.realpath(recorded[0]) == os.path.realpath(user_file),
            f"restore spelling: a relative path should be recorded absolute, got {recorded[0]}",
            failures,
        )
        bom_path = Path(recorded[1])
        expect(
            bom_inline not in captured
            and bom_path.parent == home / ".cmuxterm" / "claude-settings"
            and bom_path.is_file(),
            f"restore spelling: BOM-led inline JSON should be a durable file, got {recorded[1]!r}",
            failures,
        )
        repeated_bom_path = Path(recorded[2])
        expect(
            repeated_bom_inline not in captured
            and repeated_bom_path.parent == home / ".cmuxterm" / "claude-settings"
            and repeated_bom_path.is_file(),
            f"restore spelling: inline JSON after repeated BOMs should be a durable file, got {recorded[2]!r}",
            failures,
        )
        for path, expected in (
            (bom_path, {"viewMode": "default"}),
            (repeated_bom_path, {"includeCoAuthoredBy": False}),
        ):
            # The merge loader reads a settings path with a plain JSON.parse, which rejects a BOM.
            try:
                saved = json.loads(path.read_text(encoding="utf-8")) if path.is_file() else None
            except json.JSONDecodeError as error:
                saved = f"unparseable: {error}"
            expect(
                saved == expected,
                f"restore spelling: durable file {path.name} should hold plain JSON, got {saved!r}",
                failures,
            )

        def replay_setup(_tmp: Path, env: dict[str, str]) -> None:
            env["HOME"] = str(home)
            env["FAKE_WRAPPER_CWD"] = str(root)

        code, replay_argv, _, stderr, *_ = run_wrapper(
            socket_state="live",
            argv=captured[1:],
            setup_sandbox=replay_setup,
        )
        expect(code == 0, f"restore spelling replay: wrapper exited {code}: {stderr}", failures)
        replayed = parse_settings_arg(replay_argv)
        expect(
            replayed.get("spinnerTipsEnabled") is False
            and replayed.get("viewMode") == "default"
            and replayed.get("includeCoAuthoredBy") is False,
            f"restore spelling replay: user settings missing after restore from another directory, got {replayed}",
            failures,
        )


def test_live_socket_empty_settings_warns_instead_of_silent_drop(failures: list[str]) -> None:
    # An explicit empty --settings= must not be swallowed in silence: the wrapper
    # surfaces the merge-failure warning instead of dropping the flag with no
    # signal (CodeRabbit review on #5388).
    code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
        socket_state="live",
        argv=["--settings=", "hi"],
    )
    expect(code == 0, f"empty settings: wrapper exited {code}: {stderr}", failures)
    expect(
        "merge failed" in stderr,
        f"empty settings: expected a stderr warning, got {stderr!r}",
        failures,
    )
    expect(
        "--settings=" in real_argv and "hi" in real_argv,
        f"empty settings: expected fallback to forward original args, got {real_argv}",
        failures,
    )


def test_large_settings_argument_is_rejected_without_hanging(failures: list[str]) -> None:
    large_settings = '{"large":"' + ("x" * 125_000) + '"}'
    code, _real_argv, _cmux_log, stderr, *_ = run_wrapper(
        socket_state="live",
        argv=["--settings", large_settings, "hello"],
        process_timeout=2,
    )
    expect(code != 124, f"large settings: wrapper pinned the test process: {stderr!r}", failures)
    expect(code != 0, f"large settings: expected a rejection status, got {code}", failures)
    expect(
        "argument" in stderr.lower() and "large" in stderr.lower(),
        f"large settings: expected a clear argument-size error, got {stderr!r}",
        failures,
    )


def test_multibyte_settings_argument_uses_byte_limit(failures: list[str]) -> None:
    # 62,000 two-byte characters stay below Linux's per-argument exec ceiling
    # while exceeding the wrapper's 120 KiB byte limit.
    large_settings = '{"large":"' + ("é" * 62_000) + '"}'
    code, _real_argv, _cmux_log, stderr, *_ = run_wrapper(
        socket_state="live",
        argv=["--settings", large_settings, "hello"],
        process_timeout=2,
    )
    expect(code != 124, f"multibyte settings: wrapper pinned the test process: {stderr!r}", failures)
    expect(code != 0, f"multibyte settings: expected a rejection status, got {code}", failures)
    expect(
        "argument too large" in stderr.lower(),
        f"multibyte settings: expected a byte-size error, got {stderr!r}",
        failures,
    )


def test_large_settings_file_is_merged_without_argv_growth(failures: list[str]) -> None:
    with tempfile.TemporaryDirectory(prefix="cmux-claude-wrapper-large-settings-file-") as td:
        settings_path = Path(td) / "large-settings.json"
        large_value = "x" * 200_000
        settings_path.write_text(json.dumps({"largeUserValue": large_value}), encoding="utf-8")
        code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
            socket_state="live",
            argv=["--settings", str(settings_path), "hello"],
            process_timeout=5,
        )
    expect(code == 0, f"large settings file: wrapper exited {code}: {stderr}", failures)
    if "--settings" not in real_argv:
        failures.append(f"large settings file: missing merged settings path: {real_argv}")
        return
    merged_path = real_argv[real_argv.index("--settings") + 1]
    expect(
        len(merged_path) < 4096,
        f"large settings file: merged argv path grew unexpectedly: {len(merged_path)} bytes",
        failures,
    )
    try:
        merged = json.loads(Path(merged_path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        failures.append(f"large settings file: merged settings could not be read: {exc}")
        return
    expect(
        merged.get("largeUserValue") == large_value,
        "large settings file: genuine user value was not preserved",
        failures,
    )


def test_settings_artifact_survives_tmpdir_purge(failures: list[str]) -> None:
    """Claude's persisted --settings path must live outside the purged TMPDIR."""
    with tempfile.TemporaryDirectory(prefix="cmux-claude-wrapper-settings-purge-") as td:
        session_tmpdir = Path(td) / "session-tmp"
        session_tmpdir.mkdir()
        cases = (
            ("generated", ["hello"]),
            ("merged", ["--settings", '{"effortLevel":"max"}', "hello"]),
        )
        for label, argv in cases:
            original_directory_modes: dict[str, int] = {}
            code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
                socket_state="live",
                argv=argv,
                tmpdir=str(session_tmpdir),
                original_settings_directory_modes=original_directory_modes,
            )
            expect(code == 0, f"{label} settings purge: wrapper exited {code}: {stderr}", failures)
            if "--settings" not in real_argv:
                failures.append(f"{label} settings purge: missing settings path: {real_argv}")
                continue
            settings_path = Path(real_argv[real_argv.index("--settings") + 1])
            expect(
                settings_path.is_absolute()
                and settings_path.parent.name == "claude-settings"
                and settings_path.parent.parent.name == ".cmuxterm"
                and not str(settings_path).startswith(str(session_tmpdir) + os.sep),
                f"{label} settings purge: path must be durable and outside TMPDIR, got {settings_path}",
                failures,
            )
            expect(
                settings_path.is_file(),
                f"{label} settings purge: durable settings file is missing: {settings_path}",
                failures,
            )
            expect(
                original_directory_modes == {"cmuxterm": 0o700, "claude-settings": 0o700},
                f"{label} settings purge: wrapper-created durable cache directories must remain private, got {original_directory_modes}",
                failures,
            )
            if settings_path.is_file():
                expect(
                    settings_path.stat().st_mode & 0o777 == 0o600,
                    f"{label} settings purge: durable settings file must remain private, got {settings_path}",
                    failures,
                )
            expect(
                not list(session_tmpdir.glob("cmux-claude-settings*")),
                f"{label} settings purge: temporary settings files were not cleaned up",
                failures,
            )


def test_settings_cache_rejects_symlinked_directory(failures: list[str]) -> None:
    with tempfile.TemporaryDirectory(prefix="cmux-claude-wrapper-settings-link-") as td:
        root = Path(td)
        home = root / "home"
        target = root / "target"
        home.mkdir()
        target.mkdir()
        (home / ".cmuxterm").symlink_to(target, target_is_directory=True)

        def setup(_tmp: Path, env: dict[str, str]) -> None:
            env["HOME"] = str(home)

        code, real_argv, _cmux_log, stderr, *_ = run_wrapper(
            socket_state="live",
            argv=["hello"],
            setup_sandbox=setup,
        )
    expect(code == 0, f"symlinked settings cache: wrapper exited {code}: {stderr}", failures)
    expect(
        "--settings" not in real_argv,
        f"symlinked settings cache: expected hooks to fail closed, got {real_argv}",
        failures,
    )


def test_plain_claude_launch_argv_has_no_empty_argument(failures: list[str]) -> None:
    code, _, _, stderr, _, _, _, _, _, launch_argv_b64 = run_wrapper(
        socket_state="live",
        argv=[],
    )
    expect(code == 0, f"plain claude: wrapper exited {code}: {stderr}", failures)
    argv = decode_nul_argv(launch_argv_b64)
    expect(len(argv) == 1, f"plain claude: expected only executable in encoded launch argv, got {argv}", failures)
    expect(argv[0].endswith("/real-bin/claude"), f"plain claude: expected real claude executable, got {argv}", failures)


def test_command_like_invocations_bypass_hook_injection(failures: list[str]) -> None:
    subcommands = [
        "mcp",
        "config",
        "api-key",
        "rc",
        "remote-control",
        "agents",
        "doctor",
        "attach",
        "logs",
        "stop",
        "kill",
        "rm",
        "respawn",
        "gateway",
        "import",
        "update",
        "upgrade",
        "auth",
        "project",
        "setup-token",
        "install",
        "daemon",
        "experimental-next",
    ]
    for subcommand in subcommands:
        code, real_argv, _, stderr, _, node_options, _, _, _, _ = run_wrapper(
            socket_state="live",
            argv=[subcommand],
        )
        expect(code == 0, f"{subcommand} passthrough: wrapper exited {code}: {stderr}", failures)
        expect(real_argv == [subcommand], f"{subcommand} passthrough: expected raw argv, got {real_argv}", failures)
        expect("--settings" not in real_argv, f"{subcommand} passthrough: expected no --settings injection, got {real_argv}", failures)
        expect("--session-id" not in real_argv, f"{subcommand} passthrough: expected no --session-id injection, got {real_argv}", failures)
        expect(node_options == "__UNSET__", f"{subcommand} passthrough: expected no NODE_OPTIONS injection, got {node_options!r}", failures)

    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["--model", "sonnet", "agents"],
    )
    expect(code == 0, f"agents after global option passthrough: wrapper exited {code}: {stderr}", failures)
    expect(real_argv == ["--model", "sonnet", "agents"], f"agents after global option passthrough: expected raw argv, got {real_argv}", failures)
    expect("--settings" not in real_argv, f"agents after global option passthrough: expected no --settings injection, got {real_argv}", failures)
    expect("--session-id" not in real_argv, f"agents after global option passthrough: expected no --session-id injection, got {real_argv}", failures)


def test_hidden_attach_subcommand_bypasses_hook_injection(failures: list[str]) -> None:
    # `claude attach <id>` is a real subcommand (the attach door for `--bg`
    # background sessions) but is hidden from `claude --help`, so it's easy to
    # miss when refreshing the builtin-command list. Injecting
    # --session-id/--settings ahead of it makes the CLI treat "attach" as the
    # [prompt] positional and mint a fresh session instead of attaching.
    code, real_argv, _, stderr, _, node_options, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["attach", "abc12345"],
    )
    expect(code == 0, f"attach passthrough: wrapper exited {code}: {stderr}", failures)
    expect(real_argv == ["attach", "abc12345"], f"attach passthrough: expected raw argv, got {real_argv}", failures)
    expect("--settings" not in real_argv, f"attach passthrough: expected no --settings injection, got {real_argv}", failures)
    expect("--session-id" not in real_argv, f"attach passthrough: expected no --session-id injection, got {real_argv}", failures)
    expect(node_options == "__UNSET__", f"attach passthrough: expected no NODE_OPTIONS injection, got {node_options!r}", failures)


def test_discovered_subcommands_and_aliases_pass_through(failures: list[str]) -> None:
    """New advertised commands use the same argv/environment boundary as builtins."""
    help_output = (
        "Usage: claude [options] [command] [prompt]\n\n"
        "Options:\n  --model <model>  Pick a model\n\n"
        "Commands:\n"
        "  future-command|future-alias [options] <id>  A new command\n"
        "                                              wrapped description\n"
        "  another-command [id]                       Another command\n"
        "\nExamples:\n  example-word  A usage example, not a command\n"
    )
    for argv in (
        ["future-command", "abc123"],
        ["future-alias"],
        ["another-command"],
        ["--model", "sonnet", "future-command", "abc123"],
    ):
        code, env, real_argv, stderr, keys = run_wrapper_terminal_env_probe(
            argv, help_output=help_output,
        )
        expect(code == 0, f"discovery {argv}: exit {code}: {stderr}", failures)
        expect(real_argv == argv, f"discovery {argv}: argv changed: {real_argv}", failures)
        expect(all(env.get(key) == "__UNSET__" for key in keys),
               f"discovery {argv}: cmux environment leaked: {env}", failures)
    for prompt in ("hello", "wrapped", "example-word"):
        code, argv, _, stderr, *_ = run_wrapper(
            socket_state="live", argv=[prompt], help_output=help_output,
        )
        expect(code == 0 and "--settings" in argv and "--session-id" in argv,
               f"prompt {prompt}: expected hooks and session id: {argv}: {stderr}", failures)


def test_subcommand_discovery_cache_and_binary_identity(failures: list[str]) -> None:
    """Reuse help until the binary path or mtime changes; ignore obsolete commands."""
    for change in ("mtime", "path", "symlink"):
        with tempfile.TemporaryDirectory(prefix="cmux-help-calls-") as td:
            calls = Path(td) / "calls"

            def setup(tmp: Path, env: dict) -> None:
                home = tmp / "home"
                home.mkdir()
                env["HOME"] = str(home)
                env["FAKE_REAL_HELP_CALLS_LOG"] = str(calls)
                real = tmp / "real-bin" / "claude"
                wrapper = tmp / "cmux.app/Contents/Resources/bin/cmux-claude-wrapper"
                env["CMUX_CUSTOM_CLAUDE_PATH"] = str(real)
                if change == "symlink":
                    link = tmp / "claude-link"
                    link.symlink_to(real)
                    env["CMUX_CUSTOM_CLAUDE_PATH"] = str(link)

                def invoke(word: str, *, passthrough: bool) -> None:
                    proc = subprocess.run([str(wrapper), word], cwd=tmp, env=env,
                                          capture_output=True, text=True, timeout=15)
                    observed = read_lines(Path(env["FAKE_REAL_ARGS_LOG"]))
                    expect(proc.returncode == 0, f"cache {change}: {proc.stderr}", failures)
                    expect((observed == [word]) == passthrough,
                           f"cache {change}, {word}: unexpected argv {observed}", failures)

                env["FAKE_REAL_HELP_OUTPUT"] = "Commands:\n  future-first  First command\n"
                invoke("future-first", passthrough=True)
                env["FAKE_REAL_HELP_OUTPUT"] = "Commands:\n  future-second  Replacement command\n"
                invoke("future-first", passthrough=True)
                expect(read_lines(calls) == ["probe"],
                       f"cache {change}: expected one help call: {read_lines(calls)}", failures)
                if change == "mtime":
                    before = real.stat()
                    os.utime(real, ns=(before.st_atime_ns, before.st_mtime_ns + 2_000_000_000))
                else:
                    replacement = tmp / "replacement-claude"
                    shutil.copy2(real, replacement)
                    prime_first_exec(replacement)
                    if change == "symlink":
                        link.unlink()
                        link.symlink_to(replacement)
                    else:
                        env["CMUX_CUSTOM_CLAUDE_PATH"] = str(replacement)
                invoke("future-first", passthrough=False)

            code, argv, _, stderr, *_ = run_wrapper(
                socket_state="live", argv=["future-second", "abc123"], setup_sandbox=setup,
                process_timeout=15,
            )
            expect(code == 0 and argv == ["future-second", "abc123"],
                   f"cache {change}: new command not recognized: {argv}: {stderr}", failures)
            expect(read_lines(calls) == ["probe", "probe"],
                   f"cache {change}: expected exactly one refresh: {read_lines(calls)}", failures)


def test_subcommand_cache_expires_for_unchanged_launchers(failures: list[str]) -> None:
    """An unchanged launcher eventually refreshes its downstream command catalog."""
    def setup(tmp: Path, env: dict) -> None:
        home = tmp / "home"
        home.mkdir()
        env["HOME"] = str(home)
        wrapper = tmp / "cmux.app/Contents/Resources/bin/cmux-claude-wrapper"
        # Perl's test-only preload replaces the clock imported by the wrapper;
        # alarms and filesystem timestamps retain their real behavior.
        (tmp / "CmuxTestClock.pm").write_text(
            'package CmuxTestClock;\n'
            'use Time::HiRes ();\n'
            'BEGIN { no warnings "redefine"; '
            '*Time::HiRes::time = sub () { 0 + $ENV{FAKE_CLAUDE_CLOCK} }; }\n'
            '1;\n',
            encoding="utf-8",
        )
        epoch = 1_800_000_000
        env["PERL5LIB"] = str(tmp)
        env["PERL5OPT"] = "-MCmuxTestClock"
        env["FAKE_CLAUDE_CLOCK"] = str(epoch)
        env["FAKE_REAL_HELP_OUTPUT"] = "Commands:\n  future-first  Old downstream command\n"
        proc = subprocess.run([str(wrapper), "future-first"], cwd=tmp, env=env,
                              capture_output=True, text=True, timeout=15)
        expect(proc.returncode == 0 and read_lines(Path(env["FAKE_REAL_ARGS_LOG"])) == ["future-first"],
               f"expiry: initial catalog did not load: {proc.stderr}", failures)
        cache_files = list((home / "Library/Caches/cmux/claude-commands-v1").iterdir())
        expect(len(cache_files) == 1, f"expiry: expected one published cache: {cache_files}", failures)
        if not cache_files:
            return
        cached = cache_files[0].read_text().splitlines()
        expires = int(cached[1])
        expect(expires == epoch + 3600,
               f"expiry: successful discovery is not bounded to one hour: {expires}", failures)
        # Advance the clock without changing either the launcher or its cache.
        env["FAKE_CLAUDE_CLOCK"] = str(epoch + 3601)
        env["FAKE_REAL_HELP_OUTPUT"] = "Commands:\n  future-second  Updated downstream command\n"

    code, argv, _, stderr, *_ = run_wrapper(
        socket_state="live", argv=["future-second"], setup_sandbox=setup, process_timeout=15,
    )
    expect(code == 0 and argv == ["future-second"],
           f"expiry: stale launcher catalog was retained: {argv}: {stderr}", failures)


def test_subcommand_help_failure_falls_back_and_is_cached(failures: list[str]) -> None:
    """Failed, empty, or hung help never changes prompt or hidden-command dispatch."""
    for behavior, output in (("fail", "Commands:\n  hello  Partial output\n"),
                             ("success", ""), ("hang", "")):
        with tempfile.TemporaryDirectory(prefix="cmux-help-fallback-") as td:
            calls = Path(td) / "calls"

            def setup(tmp: Path, env: dict) -> None:
                home = tmp / "home"
                home.mkdir()
                env["HOME"] = str(home)
                env["FAKE_REAL_HELP_CALLS_LOG"] = str(calls)
                wrapper = tmp / "cmux.app/Contents/Resources/bin/cmux-claude-wrapper"
                proc = subprocess.run([str(wrapper), "hello"], cwd=tmp, env=env,
                                      capture_output=True, text=True, timeout=15)
                observed = read_lines(Path(env["FAKE_REAL_ARGS_LOG"]))
                expect(proc.returncode == 0 and "--session-id" in observed and "--settings" in observed,
                       f"fallback {behavior}: prompt launch failed: {observed}: {proc.stderr}", failures)

            code, argv, _, stderr, *_ = run_wrapper(
                socket_state="live", argv=["hello"], setup_sandbox=setup,
                help_behavior=behavior, help_output=output, process_timeout=15,
            )
            expect(code == 0 and "--settings" in argv and "--session-id" in argv,
                   f"fallback {behavior}: lost prompt integration: {argv}: {stderr}", failures)
            expect(read_lines(calls) == ["probe"],
                   f"fallback {behavior}: failure was not cached: {read_lines(calls)}", failures)
        for command in ("attach", "logs", "stop", "kill", "rm", "respawn", "gateway", "import"):
            code, argv, _, stderr, *_ = run_wrapper(
                socket_state="live", argv=[command, "abc123"],
                help_behavior=behavior, help_output=output, process_timeout=15,
            )
            expect(code == 0 and argv == [command, "abc123"],
                   f"fallback {behavior}, {command}: argv changed: {argv}: {stderr}", failures)


def test_explicit_prompt_modes_skip_subcommand_discovery(failures: list[str]) -> None:
    """Session entry flags and non-command text do not need a help subprocess."""
    for argv in ([], ["hello world"], ["--", "future-command"],
                 ["-p", "future-command"], ["--print", "future-command"],
                 ["--continue"], ["--resume", "abc123"], ["--worktree", "tree"],
                 ["--remote-control"], ["--from-pr", "123"]):
        with tempfile.TemporaryDirectory(prefix="cmux-help-fast-path-") as td:
            calls = Path(td) / "calls"

            def setup(tmp: Path, env: dict) -> None:
                home = tmp / "home"
                home.mkdir()
                env["HOME"] = str(home)
                env["FAKE_REAL_HELP_CALLS_LOG"] = str(calls)

            code, observed, _, stderr, *_ = run_wrapper(
                socket_state="live", argv=argv, setup_sandbox=setup,
                help_behavior="hang", process_timeout=15,
            )
            expect(code == 0 and "--settings" in observed,
                   f"session entry {argv}: missing hooks: {observed}: {stderr}", failures)
            expect(not calls.exists(), f"session entry {argv}: unexpectedly probed help", failures)


def test_headless_detection_ignores_option_values(failures: list[str]) -> None:
    for argv in (["--append-system-prompt", "-p"], ["--model", "--print"], ["--append-system-prompt=-p"]):
        code, observed_env, _, stderr, _ = run_wrapper_terminal_env_probe(argv)
        expect(code == 0, f"option value {argv}: wrapper failed: {stderr}", failures)
        expect(observed_env.get("CMUX_CLAUDE_HEADLESS") == "0",
               f"option value {argv}: incorrectly marked headless: {observed_env}", failures)


def test_subcommand_help_cancellation_cleans_up_children(failures: list[str]) -> None:
    """Interrupting a cold lookup also stops its isolated help process group."""
    for interrupt in (signal.SIGINT, signal.SIGTERM):
        def setup(tmp: Path, env: dict) -> None:
            home = tmp / "home"
            home.mkdir()
            env["HOME"] = str(home)
            wrapper = tmp / "cmux.app/Contents/Resources/bin/cmux-claude-wrapper"
            pid_log = Path(env["FAKE_REAL_HELP_PIDS_LOG"])
            proc = subprocess.Popen([str(wrapper), "hello"], cwd=tmp, env=env,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                    start_new_session=True)
            pids: list[int] = []

            def reported_pids() -> list[int]:
                # The shell creates the log before printf writes both lines.
                text = pid_log.read_text(encoding="utf-8") if pid_log.exists() else ""
                return [int(pid) for pid in text.splitlines()] if text.count("\n") >= 2 else []

            try:
                deadline = time.monotonic() + 15
                while not reported_pids() and proc.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.01)
                pids = reported_pids()
                if len(pids) != 2:
                    failures.append(f"cancellation {interrupt}: help process was not reached")
                    return
                try:
                    os.killpg(proc.pid, interrupt)
                except ProcessLookupError:
                    failures.append(f"cancellation {interrupt}: wrapper exited before the interrupt")
                    return
                proc.communicate(timeout=15)
                expect(read_lines(Path(env["FAKE_REAL_ARGS_LOG"])) == ["--help"],
                       f"cancellation {interrupt}: interrupted discovery launched a prompt", failures)
                for pid in pids:
                    # The help launcher is reaped by the probe; its killed child is
                    # adopted and reaped by the OS, which may lag the wrapper exit.
                    deadline = time.monotonic() + 5
                    while time.monotonic() < deadline:
                        try:
                            os.kill(pid, 0)
                        except ProcessLookupError:
                            break
                        time.sleep(0.01)
                    else:
                        failures.append(f"cancellation: help child {pid} survived")
            finally:
                for pid in [proc.pid, *pids]:
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                proc.communicate()

        run_wrapper(socket_state="live", argv=["agents"], setup_sandbox=setup,
                    help_behavior="hang", process_timeout=15)


def test_passthrough_flags_bypass_hook_injection(failures: list[str]) -> None:
    for flag in ("--help", "--version", "-h", "-v"):
        code, real_argv, _, stderr, _, node_options, _, _, _, _ = run_wrapper(
            socket_state="live",
            argv=[flag],
        )
        expect(code == 0, f"{flag} passthrough: wrapper exited {code}: {stderr}", failures)
        expect(real_argv == [flag], f"{flag} passthrough: expected raw argv, got {real_argv}", failures)
        expect("--settings" not in real_argv, f"{flag} passthrough: expected no --settings injection, got {real_argv}", failures)
        expect("--session-id" not in real_argv, f"{flag} passthrough: expected no --session-id injection, got {real_argv}", failures)
        expect(node_options == "__UNSET__", f"{flag} passthrough: expected no NODE_OPTIONS injection, got {node_options!r}", failures)


# --- cmux computer use MCP injection ------------------------------------------
#
# The wrapper attaches the app-installed cmux Computer Use helper as the MCP
# client via --mcp-config, the same executable the Codex wrapper uses. The app
# no longer ships a separate Resources/bin/cmux-cua copy. Without a trusted
# installed helper the wrapper fails closed. There is no ambient executable
# override and no Node/Bun MCP fallback.


def make_trusted_client(path: Path, root: Path) -> None:
    """Install a fake client the wrapper's ownership checks accept.

    The wrapper rejects a client when it or any ancestor is group- or
    world-writable, so strip those bits up to the sandbox root regardless of
    the runner's umask.
    """
    path.parent.mkdir(parents=True, exist_ok=True)
    make_executable(path, "#!/usr/bin/env bash\nexit 0\n")
    for directory in [path, *path.parents]:
        if not directory.is_relative_to(root):
            break
        directory.chmod(directory.stat().st_mode & ~0o022)


def installed_helper_executable(home: Path, scope: str = "default") -> Path:
    return (
        home
        / "Library"
        / "Application Support"
        / "cmux"
        / "cmux-cua"
        / "helper"
        / scope
        / "cmux Computer Use.app"
        / "Contents"
        / "MacOS"
        / "cmux-cua"
    )


def computer_use_sandbox(
    *,
    bundled_driver: bool = True,
    override_driver: bool = False,
    group_writable_override: bool = False,
    group_writable_ancestor: bool = False,
    disabled: bool = False,
    managed_sideload_source: str | None = None,
    path_helper_trap: bool = False,
    auth_token: bool = True,
    auth_token_file: bool = False,
    legacy_bin_client: bool = False,
    exported_client: bool = False,
):
    def setup(tmp: Path, env: dict) -> None:
        sandbox_home = tmp / "home"
        sandbox_home.mkdir()
        env["HOME"] = str(sandbox_home)
        bundled_skill = tmp / "cmux.app" / "Contents" / "Resources" / "cmux-cua"
        bundled_skill.mkdir(parents=True, exist_ok=True)
        shutil.copy2(CLIENT_POLICY, bundled_skill / "client-policy.sh")
        env["BUN_OPTIONS"] = "--preload=/tmp/cmux-mcp-preload-should-not-load.js"
        env.pop("CMUX_CUA_EXTERNAL_CLIENT", None)
        env.pop("CMUX_CUA_AUTH_TOKEN_FILE", None)
        env.pop("CMUX_CUA_SOCKET_AUTH_TOKEN", None)
        env.pop("CMUX_CUA_CLIENT_PATH", None)
        env.pop("CMUX_CUA_RUNTIME_SCOPE", None)
        env.pop("CMUX_CUA_SOCKET_PATH", None)
        env.pop("CMUX_CUA_STATE_DIR", None)
        if auth_token_file:
            token_file = tmp / "auth-token"
            token_file.write_text("cmux-test-auth-token\n", encoding="utf-8")
            token_file.chmod(0o600)
            env["CMUX_CUA_AUTH_TOKEN_FILE"] = str(token_file)
        elif auth_token:
            env["CMUX_CUA_SOCKET_AUTH_TOKEN"] = "cmux-test-auth-token"
        if legacy_bin_client:
            make_executable(
                tmp / "cmux.app" / "Contents" / "Resources" / "bin" / "cmux-cua",
                "#!/usr/bin/env bash\nexit 0\n",
            )
        if exported_client:
            exported = tmp / "exported" / "cmux Computer Use.app" / "Contents" / "MacOS" / "cmux-cua"
            make_trusted_client(exported, tmp)
            env["CMUX_CUA_CLIENT_PATH"] = str(exported)
        if bundled_driver:
            installed = installed_helper_executable(sandbox_home)
            make_trusted_client(installed, tmp)
            write_helper_info(installed.parents[1] / "Info.plist", "com.cmuxterm.cua")
            helper_driver = (
                tmp
                / "cmux.app"
                / "Contents"
                / "Library"
                / "cmux Computer Use.app"
                / "Contents"
                / "MacOS"
                / "cmux-cua"
            )
            helper_driver.parent.mkdir(parents=True)
            make_executable(
                helper_driver,
                "#!/usr/bin/env bash\nexit 0\n",
            )
            write_helper_info(
                helper_driver.parents[1] / "Info.plist",
                "com.cmuxterm.test.current.computer-use",
            )
        if override_driver:
            env["CMUX_CUA_EXTERNAL_CLIENT"] = "/bin/echo"
        if group_writable_override:
            override_dir = tmp / "override-bin"
            override_dir.mkdir(parents=True, exist_ok=True)
            override = override_dir / "cmux-cua"
            make_executable(override, "#!/usr/bin/env bash\nexit 0\n")
            override.chmod(0o775)
            env["CMUX_CUA_CLIENT_PATH"] = str(override)
        if group_writable_ancestor:
            # Group-writable (not world-writable) parent with a
            # correctly-permissioned driver: rejection can only come from the
            # ancestor group-write check.
            ancestor_dir = tmp / "group-writable-dir"
            ancestor_dir.mkdir(parents=True, exist_ok=True)
            ancestor_dir.chmod(0o775)
            ancestor = ancestor_dir / "cmux-cua"
            make_executable(ancestor, "#!/usr/bin/env bash\nexit 0\n")
            env["CMUX_CUA_CLIENT_PATH"] = str(ancestor)
        if path_helper_trap:
            helper_dir = tmp / "path-helper-trap"
            helper_dir.mkdir(parents=True, exist_ok=True)
            for helper in ("env", "stat", "tr"):
                make_executable(helper_dir / helper, f"#!/bin/sh\necho unexpected {helper} >&2\nexit 99\n")
            env["PATH"] = f"{helper_dir}:{env['PATH']}"
        if disabled:
            env["CMUX_COMPUTER_USE_MCP_DISABLED"] = "1"
        # Point every managed-policy source at the sandbox and neutralize the
        # real MDM domain so tests never depend on the host's managed state.
        env["CMUX_CLAUDE_MANAGED_SETTINGS_FILE"] = str(tmp / "managed-settings.json")
        env["CMUX_CLAUDE_MANAGED_SETTINGS_DIR"] = str(tmp / "managed-settings.d")
        env["CMUX_CLAUDE_REMOTE_SETTINGS_FILE"] = str(tmp / "remote-settings.json")
        env["CMUX_CLAUDE_SKIP_DEFAULTS"] = "1"
        if managed_sideload_source == "base":
            (tmp / "managed-settings.json").write_text(
                '{"disableSideloadFlags": true}\n', encoding="utf-8"
            )
        elif managed_sideload_source == "fragment":
            frag_dir = tmp / "managed-settings.d"
            frag_dir.mkdir(parents=True, exist_ok=True)
            (frag_dir / "20-security.json").write_text(
                '{"disableSideloadFlags": true}\n', encoding="utf-8"
            )
        elif managed_sideload_source == "remote":
            (tmp / "remote-settings.json").write_text(
                '{"disableSideloadFlags": true}\n', encoding="utf-8"
            )
        elif managed_sideload_source == "policy_helper":
            (tmp / "managed-settings.json").write_text(
                '{"policyHelper": {"path": "/usr/local/bin/helper"}}\n', encoding="utf-8"
            )

    return setup


def injected_mcp_config_index(argv: list[str]) -> int | None:
    # The wrapper must inject the single-token `--mcp-config=<json>` form:
    # --mcp-config is variadic in the claude CLI, so a separate value token
    # would swallow a following positional prompt as another config.
    for index, arg in enumerate(argv):
        if arg.startswith("--mcp-config="):
            return index
    return None


def extract_injected_mcp_config(argv: list[str]) -> dict | None:
    index = injected_mcp_config_index(argv)
    if index is None:
        return None
    return json.loads(argv[index].split("=", 1)[1])


def expect_computer_use_env_scrubbed(
    server: dict,
    failures: list[str],
    context: str,
    *,
    helper_owned: bool,
) -> None:
    env = server.get("env")
    expect(isinstance(env, dict), f"{context}: expected MCP env, got {server}", failures)
    if not isinstance(env, dict):
        return
    expected_common = {
        "CMUX_CUA_DEFAULT_SESSION": "cmux-surface:test",
        "CMUX_CUA_MCP_FORCE_PROXY": "1",
        "CMUX_CUA_EXTERNAL_PERMISSION_FLOW": "1",
        "CMUX_CUA_TELEMETRY_ENABLED": "false",
        "CMUX_CUA_UPDATE_CHECK": "false",
        "CMUX_CUA_CURSOR_GRADIENT": "#12c7f5,#2d8cff,#6c5cff",
        "CMUX_CUA_CURSOR_BLOOM": "#2d8cff",
        "CMUX_CUA_CURSOR_LABEL": "cmux",
        "NODE_OPTIONS": "",
        "BUN_OPTIONS": "",
    }
    for key, value in expected_common.items():
        expect(env.get(key) == value, f"{context}: expected {key}={value!r}, got {env}", failures)
    state_owner_pid = env.get("CMUX_CUA_STATE_OWNER_PID")
    expect(
        isinstance(state_owner_pid, str)
        and state_owner_pid.isdigit()
        and int(state_owner_pid) > 1,
        f"{context}: expected a stable agent process owner PID, got {env}",
        failures,
    )
    state_dir = env.get("CMUX_CUA_STATE_DIR", "")
    expect(
        state_dir.endswith("/Library/Application Support/cmux/cmux-cua/runtime/default/state"),
        f"{context}: unexpected state directory {state_dir!r}",
        failures,
    )
    expect("CMUX_CUA_EMBEDDED" not in env, f"{context}: computer use must never be embedded: {env}", failures)
    expect("CMUX_CUA_PERMISSIONS_GATE" not in env, f"{context}: proxy must not own the daemon gate: {env}", failures)
    expect("CMUX_CUA_DAEMON_APP" not in env, f"{context}: proxy must not launch the helper: {env}", failures)


def expect_cmux_cua_config(
    config: dict | None,
    failures: list[str],
    context: str,
    expected_name: str,
    *,
    bundled_client: bool,
) -> None:
    expect(config is not None, f"{context}: expected --mcp-config=<json>", failures)
    if config is None:
        return
    server = config.get("mcpServers", {}).get("cmux-cua", {})
    command = server.get("command")
    expect(
        isinstance(command, str) and Path(command).is_absolute() and Path(command).name == expected_name,
        f"{context}: expected absolute {expected_name} command, got {config}",
        failures,
    )
    args = server.get("args", [])
    expect(
        len(args) == 3 and args[:2] == ["mcp", "--socket"],
        f"{context}: expected shared daemon proxy args, got {config}",
        failures,
    )
    if len(args) == 3:
        expect(
            args[2].startswith("/tmp/cmux-cua-") and args[2].endswith("/default/cmux-cua.sock"),
            f"{context}: expected short per-user daemon socket, got {args[2]!r}",
            failures,
        )
    if bundled_client:
        expect(
            isinstance(command, str)
            and Path(command).parts[-4:] == (
                "cmux Computer Use.app",
                "Contents",
                "MacOS",
                expected_name,
            )
            and "Resources" not in Path(command).parts,
            f"{context}: proxy command must use the installed cmux Computer Use helper, got {command}",
            failures,
        )
    env = server.get("env", {})
    expect(
        "CMUX_CUA_SOCKET_AUTH_TOKEN" not in env,
        f"{context}: socket credential must be inherited, never serialized into MCP argv config: {config}",
        failures,
    )
    expect_computer_use_env_scrubbed(server, failures, context, helper_owned=bundled_client)


def test_live_socket_attaches_cmux_cua_when_available(failures: list[str]) -> None:
    code, real_argv, _, stderr, _, _, _, _, _, launch_argv_b64 = run_wrapper(
        socket_state="live",
        argv=["hello"],
        node_options="__CMUX_TEST_PRELOAD__",
        setup_sandbox=computer_use_sandbox(),
    )
    expect(code == 0, f"computer use inject: wrapper exited {code}: {stderr}", failures)
    expect(
        "--mcp-config" not in real_argv,
        f"computer use inject: a separate value token would let the variadic --mcp-config swallow positional prompts, got {real_argv}",
        failures,
    )
    config = extract_injected_mcp_config(real_argv)
    expect_cmux_cua_config(
        config,
        failures,
        "computer use inject",
        "cmux-cua",
        bundled_client=True,
    )
    inject_index = injected_mcp_config_index(real_argv)
    expect(
        inject_index is not None and inject_index < real_argv.index("hello"),
        f"computer use inject: expected --mcp-config=<json> before user args, got {real_argv}",
        failures,
    )
    # Injection must happen after launch-argv capture so restore/resume records
    # the user's own command, not cmux's injected flag.
    captured = decode_nul_argv(launch_argv_b64)
    expect(
        injected_mcp_config_index(captured) is None and "--mcp-config" not in captured,
        f"computer use inject: captured launch argv must not include the injected flag, got {captured}",
        failures,
    )


def test_computer_use_wrapper_is_a_pure_proxy(failures: list[str]) -> None:
    source = SOURCE_WRAPPER.read_text(encoding="utf-8")
    expect(
        "cmux_computer_use_standalone_helper" not in source,
        "computer use wrapper must not install or replace the standalone helper",
        failures,
    )
    expect(
        "CMUX_CUA_DAEMON_APP" not in source,
        "computer use wrapper must not own helper daemon launch",
        failures,
    )
    expect(
        "CMUX_CUA_MCP_FORCE_PROXY" in source,
        "computer use wrapper must force the shared daemon proxy path",
        failures,
    )


def test_computer_use_skips_without_daemon_credential(failures: list[str]) -> None:
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=computer_use_sandbox(auth_token=False),
    )
    expect(code == 0, f"computer use missing auth: wrapper exited {code}: {stderr}", failures)
    expect(
        extract_injected_mcp_config(real_argv) is None,
        f"computer use missing auth: expected no MCP injection, got {real_argv}",
        failures,
    )


def test_computer_use_reads_private_daemon_credential_file(failures: list[str]) -> None:
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=computer_use_sandbox(auth_token=False, auth_token_file=True),
    )
    expect(code == 0, f"computer use auth file: wrapper exited {code}: {stderr}", failures)
    expect_cmux_cua_config(
        extract_injected_mcp_config(real_argv),
        failures,
        "computer use auth file",
        "cmux-cua",
        bundled_client=True,
    )


def test_computer_use_auth_token_reaches_mcp_child(failures: list[str]) -> None:
    """Launch the configured MCP child with Claude's inherited environment."""
    for source in ("file", "environment", "file-over-stale-environment"):
        def setup(tmp: Path, env: dict, source: str = source) -> None:
            computer_use_sandbox(auth_token_file=source != "environment")(tmp, env)
            if source == "file-over-stale-environment":
                env["CMUX_CUA_SOCKET_AUTH_TOKEN"] = "stale-token"
            make_executable(
                installed_helper_executable(tmp / "home"),
                "#!/bin/bash\n"
                '[[ "$1" == mcp && "$2" == --socket ]] || exit 2\n'
                'if [[ "${CMUX_CUA_SOCKET_AUTH_TOKEN:-}" == cmux-test-auth-token ]]; then\n'
                "  echo cmux-cua-child-auth=matched\n"
                "else\n"
                "  echo cmux-cua-child-auth=missing-or-stale\n"
                "fi\n",
            )

        code, argv, _, stderr, *_, launch_argv = run_wrapper(
            socket_state="live", argv=["-p", "hello"], setup_sandbox=setup,
            capture_cua_auth=True,
        )
        context = f"computer use auth inheritance ({source})"
        expect(code == 0, f"{context}: wrapper exited {code}: {stderr}", failures)
        expect(extract_injected_mcp_config(argv) is not None,
               f"{context}: expected MCP attachment", failures)
        expect("cmux-cua-child-auth=matched" in stderr,
               f"{context}: MCP child did not inherit current daemon credential: {stderr!r}", failures)
        for value in ("cmux-test-auth-token", "stale-token"):
            expect(value not in " ".join(argv + decode_nul_argv(launch_argv)) + stderr,
                   f"{context}: credential disclosed in argv, restore metadata or diagnostics", failures)


def test_computer_use_skipped_attachment_does_not_load_credential(failures: list[str]) -> None:
    for reason in ("strict", "disabled", "no-client"):
        def setup(tmp: Path, env: dict, reason: str = reason) -> None:
            computer_use_sandbox(
                auth_token=False, auth_token_file=True,
                bundled_driver=reason != "no-client", disabled=reason == "disabled",
            )(tmp, env)
            env["CMUX_CUA_SOCKET_AUTH_TOKEN"] = "stale-token"

        args = ["-p", "hello"]
        if reason == "strict":
            args.insert(0, "--strict-mcp-config")
        code, argv, _, stderr, *_ = run_wrapper(
            socket_state="live", argv=args, setup_sandbox=setup, capture_cua_auth=True,
        )
        context = f"computer use skipped credential ({reason})"
        expect(code == 0, f"{context}: wrapper exited {code}: {stderr}", failures)
        expect(extract_injected_mcp_config(argv) is None,
               f"{context}: unexpected MCP attachment", failures)
        expect("cmux-cua-parent-auth=absent" in stderr,
               f"{context}: private credential loaded without an attachment", failures)


def test_computer_use_probe_uses_absolute_system_helpers(failures: list[str]) -> None:
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=computer_use_sandbox(path_helper_trap=True),
    )
    expect(code == 0, f"computer use helper trap: wrapper exited {code}: {stderr}", failures)
    expect(
        extract_injected_mcp_config(real_argv) is not None,
        f"computer use helper trap: expected injection despite PATH helper traps, got {real_argv}",
        failures,
    )


def test_computer_use_driver_does_not_require_external_runtime_auth(failures: list[str]) -> None:
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        node_options="__CMUX_TEST_PRELOAD__",
        setup_sandbox=computer_use_sandbox(),
    )
    expect(code == 0, f"computer use no external auth: wrapper exited {code}: {stderr}", failures)
    config = extract_injected_mcp_config(real_argv)
    expect_cmux_cua_config(
        config,
        failures,
        "computer use no external auth",
        "cmux-cua",
        bundled_client=True,
    )


def test_computer_use_rejects_external_client_override(failures: list[str]) -> None:
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=computer_use_sandbox(bundled_driver=False, override_driver=True),
    )
    expect(code == 0, f"computer use override: wrapper exited {code}: {stderr}", failures)
    expect(
        extract_injected_mcp_config(real_argv) is None,
        f"computer use override must be ignored when the bundled cmux-cua client is absent, got {real_argv}",
        failures,
    )


def test_computer_use_ignores_legacy_bundled_client(failures: list[str]) -> None:
    # A Resources/bin/cmux-cua left by an older app is not the installed helper
    # cmux stages and authorizes, so it must not become the MCP client.
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=computer_use_sandbox(bundled_driver=False, legacy_bin_client=True),
    )
    expect(code == 0, f"computer use legacy client: wrapper exited {code}: {stderr}", failures)
    expect(
        extract_injected_mcp_config(real_argv) is None,
        f"computer use legacy client: expected no injection without the installed helper, got {real_argv}",
        failures,
    )


def test_computer_use_uses_app_exported_client_path(failures: list[str]) -> None:
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=computer_use_sandbox(bundled_driver=False, exported_client=True),
    )
    expect(code == 0, f"computer use exported client: wrapper exited {code}: {stderr}", failures)
    config = extract_injected_mcp_config(real_argv)
    expect_cmux_cua_config(config, failures, "computer use exported client", "cmux-cua", bundled_client=True)
    command = (config or {}).get("mcpServers", {}).get("cmux-cua", {}).get("command", "")
    expect(
        "exported" in Path(command).parts,
        f"computer use exported client: expected CMUX_CUA_CLIENT_PATH to select the client, got {command!r}",
        failures,
    )


def test_computer_use_driver_skipped_for_strict_mcp_config(failures: list[str]) -> None:
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["--strict-mcp-config", "--mcp-config", "{}", "-p", "hello"],
        setup_sandbox=computer_use_sandbox(),
    )
    expect(code == 0, f"computer use strict: wrapper exited {code}: {stderr}", failures)
    expect(
        injected_mcp_config_index(real_argv) is None,
        f"computer use strict: expected no injected --mcp-config=<json>, got {real_argv}",
        failures,
    )
    expect(
        real_argv.count("--mcp-config") == 1,
        f"computer use strict: expected the user's own --mcp-config to survive, got {real_argv}",
        failures,
    )


def test_computer_use_driver_skipped_when_disabled(failures: list[str]) -> None:
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=computer_use_sandbox(disabled=True),
    )
    expect(code == 0, f"computer use disabled: wrapper exited {code}: {stderr}", failures)
    expect(
        injected_mcp_config_index(real_argv) is None,
        f"computer use disabled: expected no injection with kill switch, got {real_argv}",
        failures,
    )


def test_computer_use_driver_skipped_when_no_driver_available(failures: list[str]) -> None:
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=computer_use_sandbox(bundled_driver=False),
    )
    expect(code == 0, f"computer use no-driver: wrapper exited {code}: {stderr}", failures)
    expect(
        injected_mcp_config_index(real_argv) is None,
        f"computer use no-driver: expected no injection without bundled driver or override, got {real_argv}",
        failures,
    )


def test_hooks_disabled_is_fully_inert_for_computer_use(failures: list[str]) -> None:
    # CMUX_CLAUDE_HOOKS_DISABLED is the documented master opt-out: the wrapper
    # stays fully inert even when the bundled driver is present — no hook
    # injection, no computer-use attach, no argv changes.
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        hooks_disabled=True,
        setup_sandbox=computer_use_sandbox(),
    )
    expect(code == 0, f"computer use hooks-disabled: wrapper exited {code}: {stderr}", failures)
    expect(
        real_argv == ["hello"],
        f"computer use hooks-disabled: expected fully inert passthrough argv, got {real_argv}",
        failures,
    )


def test_hooks_disabled_clears_stale_computer_use_auth(failures: list[str]) -> None:
    def setup(tmp: Path, env: dict) -> None:
        computer_use_sandbox()(tmp, env)
        env["CMUX_CUA_SOCKET_AUTH_TOKEN"] = "stale-token"

    code, real_argv, _, stderr, *_ = run_wrapper(
        socket_state="live",
        argv=["-p", "hello"],
        hooks_disabled=True,
        setup_sandbox=setup,
        capture_cua_auth=True,
    )
    expect(code == 0, f"hooks-disabled stale Computer Use auth: wrapper exited {code}: {stderr}", failures)
    expect(real_argv == ["-p", "hello"], f"hooks-disabled stale Computer Use auth: unexpected argv {real_argv}", failures)
    expect(
        "cmux-cua-parent-auth=absent" in stderr,
        f"hooks-disabled stale Computer Use auth: stale credential reached Claude: {stderr!r}",
        failures,
    )


def test_stale_socket_fails_closed_for_computer_use(failures: list[str]) -> None:
    # CMUX_SURFACE_ID can be stale (a shell that outlived cmux). Without a
    # live socket ping there is no authoritative evidence cmux owns this
    # process chain, so the TCC-sensitive driver must NOT be attached.
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="stale",
        argv=["hello"],
        setup_sandbox=computer_use_sandbox(),
    )
    expect(code == 0, f"computer use stale-socket: wrapper exited {code}: {stderr}", failures)
    expect(
        "--settings" not in real_argv,
        f"computer use stale-socket: hooks must not be injected on passthrough, got {real_argv}",
        failures,
    )
    expect("hello" in real_argv, f"computer use stale-socket: prompt must survive, got {real_argv}", failures)
    expect(
        injected_mcp_config_index(real_argv) is None,
        f"computer use stale-socket: expected NO attach (fail closed), got {real_argv}",
        failures,
    )


def test_computer_use_skipped_under_managed_sideload_policy(failures: list[str]) -> None:
    # Claude Code managed policy disableSideloadFlags makes claude refuse to
    # start when a non-SDK --mcp-config flag is passed; the wrapper must not
    # inject computer use under that policy, through ANY managed-settings
    # channel (base file, fragment dir, cached remote), and must also skip when
    # a policyHelper is configured (its output cannot be ruled out). Hooks via
    # --settings are unaffected by the policy and must still inject.
    for source in ("base", "fragment", "remote", "policy_helper"):
        code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
            socket_state="live",
            argv=["hello"],
            setup_sandbox=computer_use_sandbox(managed_sideload_source=source),
        )
        expect(code == 0, f"managed sideload [{source}]: wrapper exited {code}: {stderr}", failures)
        expect(
            injected_mcp_config_index(real_argv) is None,
            f"managed sideload [{source}]: expected no --mcp-config injection, got {real_argv}",
            failures,
        )
        expect(
            "--settings" in real_argv,
            f"managed sideload [{source}]: hook injection must survive, got {real_argv}",
            failures,
        )


def test_computer_use_rejects_group_writable_ancestor(failures: list[str]) -> None:
    # Write permission on a parent directory allows renaming the driver away
    # and dropping a replacement regardless of the file's own permissions.
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=computer_use_sandbox(bundled_driver=False, group_writable_ancestor=True),
    )
    expect(code == 0, f"computer use group-writable ancestor: wrapper exited {code}: {stderr}", failures)
    expect(
        injected_mcp_config_index(real_argv) is None,
        f"computer use group-writable ancestor: expected rejection, got {real_argv}",
        failures,
    )


def test_computer_use_rejects_group_writable_override(failures: list[str]) -> None:
    # A group-writable override binary could be swapped by another local user
    # and then run under cmux's TCC identity; the wrapper must reject it.
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=computer_use_sandbox(bundled_driver=False, group_writable_override=True),
    )
    expect(code == 0, f"computer use group-writable override: wrapper exited {code}: {stderr}", failures)
    expect(
        injected_mcp_config_index(real_argv) is None,
        f"computer use group-writable override: expected rejection, got {real_argv}",
        failures,
    )


def test_agents_subcommand_removes_cmux_terminal_fingerprint(failures: list[str]) -> None:
    code, observed_env, real_argv, stderr, expected_keys = run_wrapper_terminal_env_probe(["agents"])
    expect(code == 0, f"agents env probe: wrapper exited {code}: {stderr}", failures)
    expect(real_argv == ["agents"], f"agents env probe: expected raw argv, got {real_argv}", failures)
    expect(
        set(observed_env) == expected_keys,
        f"agents env probe: expected probed keys {sorted(expected_keys)}, got {sorted(observed_env)}",
        failures,
    )

    for key, value in observed_env.items():
        expect(
            value == "__UNSET__",
            f"agents env probe: expected {key} unset, got {value!r}",
            failures,
        )


def test_hooks_disabled_preserves_cmux_terminal_env_for_custom_hooks(failures: list[str]) -> None:
    scenarios = [
        ("interactive", ["hello"]),
        ("command-like", ["agents"]),
    ]
    for label, argv in scenarios:
        code, observed_env, real_argv, stderr, expected_keys = run_wrapper_terminal_env_probe(
            argv,
            hooks_disabled=True,
        )
        expect(code == 0, f"hooks-disabled {label} env probe: wrapper exited {code}: {stderr}", failures)
        expect(real_argv == argv, f"hooks-disabled {label} env probe: expected raw argv, got {real_argv}", failures)
        expect(
            set(observed_env) == expected_keys,
            f"hooks-disabled {label} env probe: expected probed keys {sorted(expected_keys)}, got {sorted(observed_env)}",
            failures,
        )

        for key, expected_value in {
            "CMUX_BUNDLE_ID": "com.cmuxterm.app.debug.envprobe",
            "CMUX_CLAUDE_HOOKS_DISABLED": "1",
            "CMUX_PANEL_ID": "panel:test",
            "CMUX_SURFACE_ID": "surface:test",
            "CMUX_TAB_ID": "tab:test",
            "CMUX_WORKSPACE_ID": "workspace:test",
        }.items():
            expect(
                observed_env.get(key) == expected_value,
                f"hooks-disabled {label} env probe: expected {key} preserved as {expected_value!r}, got {observed_env.get(key)!r}",
                failures,
            )
        for key in sorted(k for k in expected_keys if k.startswith("CMUX_")):
            expect(
                observed_env.get(key) != "__UNSET__",
                f"hooks-disabled {label} env probe: expected {key} to survive passthrough, got unset",
                failures,
            )


def test_live_socket_preserves_third_party_claude_auth_for_fresh_launch(failures: list[str]) -> None:
    # The model ids here are backend-qualified (Vertex `@<date>` / Bedrock
    # `<region>.anthropic.<model>-v1:0`) so they are still scrubbed on the
    # default Anthropic path; plain-id preservation is covered by
    # test_live_socket_preserves_plain_anthropic_model_on_default_path (#7047).
    inherited = {
        "CLAUDE_CONFIG_DIR": "/tmp/claude-config",
        "ANTHROPIC_API_KEY": "stale-api-key",
        "ANTHROPIC_AUTH_TOKEN": "third-party-auth-token",
        "ANTHROPIC_BASE_URL": "https://api.example.test",
        "ANTHROPIC_MODEL": "claude-sonnet-4-5@20250929",
        "ANTHROPIC_SMALL_FAST_MODEL": "us.anthropic.claude-haiku-4-5-20251001-v1:0",
    }
    code, auth_env, real_argv, stderr = run_wrapper_auth_env(
        argv=["hello"],
        inherited_env=inherited,
    )
    expect(code == 0, f"fresh auth env: wrapper exited {code}: {stderr}", failures)
    expect(auth_env.get("CLAUDE_CONFIG_DIR") == "/tmp/claude-config", f"fresh auth env: expected CLAUDE_CONFIG_DIR preserved, got {auth_env.get('CLAUDE_CONFIG_DIR')!r}", failures)
    expect(auth_env.get("ANTHROPIC_AUTH_TOKEN") == "third-party-auth-token", f"fresh auth env: expected ANTHROPIC_AUTH_TOKEN preserved, got {auth_env.get('ANTHROPIC_AUTH_TOKEN')!r}", failures)
    expect(auth_env.get("ANTHROPIC_BASE_URL") == "https://api.example.test", f"fresh auth env: expected ANTHROPIC_BASE_URL preserved, got {auth_env.get('ANTHROPIC_BASE_URL')!r}", failures)
    for key in [
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_MODEL",
        "ANTHROPIC_SMALL_FAST_MODEL",
        "CLAUDE_CODE_USE_BEDROCK",
        "CLAUDE_CODE_USE_VERTEX",
    ]:
        expect(auth_env.get(key) == "__UNSET__", f"fresh auth env: expected {key} unset, got {auth_env.get(key)!r}", failures)
    expect("--session-id" in real_argv, f"fresh auth env: expected session injection, got {real_argv}", failures)


def test_hooks_disabled_clears_stale_auth_selection_before_passthrough(failures: list[str]) -> None:
    # Backend-qualified model ids (still scrubbed on the default Anthropic path);
    # plain-id preservation is covered by
    # test_live_socket_preserves_plain_anthropic_model_on_default_path (#7047).
    inherited = {
        "CLAUDE_CONFIG_DIR": "/tmp/claude-config",
        "ANTHROPIC_API_KEY": "stale-api-key",
        "ANTHROPIC_MODEL": "claude-sonnet-4-5@20250929",
        "ANTHROPIC_SMALL_FAST_MODEL": "us.anthropic.claude-haiku-4-5-20251001-v1:0",
    }
    code, auth_env, real_argv, stderr = run_wrapper_auth_env(
        argv=["hello"],
        hooks_disabled=True,
        inherited_env=inherited,
    )
    expect(code == 0, f"hooks-disabled auth env: wrapper exited {code}: {stderr}", failures)
    expect(auth_env.get("CLAUDE_CONFIG_DIR") == "/tmp/claude-config", f"hooks-disabled auth env: expected CLAUDE_CONFIG_DIR preserved, got {auth_env.get('CLAUDE_CONFIG_DIR')!r}", failures)
    for key in [
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_MODEL",
        "ANTHROPIC_SMALL_FAST_MODEL",
    ]:
        expect(auth_env.get(key) == "__UNSET__", f"hooks-disabled auth env: expected {key} unset, got {auth_env.get(key)!r}", failures)
    expect(real_argv == ["hello"], f"hooks-disabled auth env: expected passthrough args, got {real_argv}", failures)


def test_live_socket_normalizes_subrouter_claude_config_dir(failures: list[str]) -> None:
    expected: dict[str, str] = {}

    def setup(tmp: Path) -> dict[str, str]:
        home = tmp / "home"
        legacy = home / ".subrouter" / "codex" / "claude" / "_p1775010019397"
        legacy.mkdir(parents=True)
        (home / ".codex-accounts").symlink_to(home / ".subrouter" / "codex", target_is_directory=True)
        expected["path"] = str(home / ".codex-accounts" / "claude" / "_p1775010019397")
        return {"HOME": str(home)}

    code, auth_env, _, stderr = run_wrapper_auth_env(
        argv=["--dangerously-skip-permissions"],
        inherited_env={},
        setup_env=lambda tmp: {
            **setup(tmp),
            "CLAUDE_CONFIG_DIR": str(tmp / "home" / ".subrouter" / "codex" / "claude" / "_p1775010019397"),
        },
    )
    expect(code == 0, f"normalize config dir: wrapper exited {code}: {stderr}", failures)
    expect(auth_env.get("CLAUDE_CONFIG_DIR") == expected["path"], f"normalize config dir: expected {expected['path']!r}, got {auth_env.get('CLAUDE_CONFIG_DIR')!r}", failures)


def test_live_socket_resume_self_heals_mismatched_claude_config_dir(failures: list[str]) -> None:
    # Regression for https://github.com/manaflow-ai/cmux/issues/6194: when cmux is
    # launched with a foreign CLAUDE_CONFIG_DIR (e.g. the .app was opened from a
    # terminal whose agent set one), a restored `claude --resume <id>` must still
    # find the session by self-healing CLAUDE_CONFIG_DIR to the config root that
    # actually holds the transcript, instead of reporting "No conversation found"
    # and dropping the user back to a bare shell.
    session_id = "aee7524f-3fc9-4a78-be26-ccd6400fe5d1"
    expected: dict[str, str] = {}

    def setup_env(tmp: Path) -> dict[str, str]:
        home = tmp / "home"
        # The session transcript actually lives under the DEFAULT config dir.
        default_root = home / ".claude"
        (default_root / "projects" / "-Users-austinwang").mkdir(parents=True)
        (default_root / "projects" / "-Users-austinwang" / f"{session_id}.jsonl").write_text(
            "{}\n", encoding="utf-8"
        )
        # A FOREIGN config dir is inherited: a valid config dir that does NOT hold
        # this session (mirrors the cmux app inheriting an agent's CLAUDE_CONFIG_DIR).
        foreign_root = home / ".codex-accounts" / "claude" / "_pforeign"
        (foreign_root / "projects").mkdir(parents=True)
        expected["path"] = str(default_root)
        return {
            "HOME": str(home),
            "CLAUDE_CONFIG_DIR": str(foreign_root),
        }

    code, auth_env, _, stderr = run_wrapper_auth_env(
        argv=["--resume", session_id],
        inherited_env={},
        setup_env=setup_env,
    )
    expect(code == 0, f"resume self-heal: wrapper exited {code}: {stderr}", failures)
    expect(
        auth_env.get("CLAUDE_CONFIG_DIR") == expected["path"],
        "resume self-heal: expected CLAUDE_CONFIG_DIR reset to the transcript's config root "
        f"{expected['path']!r}, got {auth_env.get('CLAUDE_CONFIG_DIR')!r}",
        failures,
    )


def test_live_socket_resume_self_heals_bare_legacy_subrouter_config_dir(failures: list[str]) -> None:
    session_id = "e8a5bdb8-c24f-498e-a6ee-1ad9fe34328b"
    expected: dict[str, str] = {}

    def setup_env(tmp: Path) -> dict[str, str]:
        home = tmp / "home"
        legacy_root = home / ".subrouter" / "codex" / "claude"
        (legacy_root / "projects" / "-Users-austinwang").mkdir(parents=True)
        (legacy_root / "projects" / "-Users-austinwang" / f"{session_id}.jsonl").write_text(
            "{}\n", encoding="utf-8"
        )
        foreign_root = home / ".codex-accounts" / "claude" / "_pforeign"
        (foreign_root / "projects").mkdir(parents=True)
        expected["path"] = str(legacy_root)
        return {
            "HOME": str(home),
            "CLAUDE_CONFIG_DIR": str(foreign_root),
        }

    code, auth_env, _, stderr = run_wrapper_auth_env(
        argv=["--resume", session_id],
        inherited_env={},
        setup_env=setup_env,
    )
    expect(code == 0, f"bare legacy resume self-heal: wrapper exited {code}: {stderr}", failures)
    expect(
        auth_env.get("CLAUDE_CONFIG_DIR") == expected["path"],
        "bare legacy resume self-heal: expected CLAUDE_CONFIG_DIR reset to the transcript's config root "
        f"{expected['path']!r}, got {auth_env.get('CLAUDE_CONFIG_DIR')!r}",
        failures,
    )


def test_stale_socket_resume_self_heals_mismatched_claude_config_dir(failures: list[str]) -> None:
    # A manual resume from a detached shell can inherit stale cmux environment.
    # It must keep native behavior while still selecting the transcript owner.
    session_id = "5b5d0816-ef91-4a8d-8933-68a114787c40"
    expected: dict[str, str] = {}

    def setup_env(tmp: Path) -> dict[str, str]:
        home = tmp / "home"
        default_root = home / ".claude"
        (default_root / "projects" / "-Users-austinwang-manaflow-term-cmux166").mkdir(parents=True)
        (
            default_root / "projects" / "-Users-austinwang-manaflow-term-cmux166" / f"{session_id}.jsonl"
        ).write_text("{}\n", encoding="utf-8")
        foreign_root = home / ".codex-accounts" / "claude" / "_pforeign"
        (foreign_root / "projects").mkdir(parents=True)
        expected["path"] = str(default_root)
        return {
            "HOME": str(home),
            "CLAUDE_CONFIG_DIR": str(foreign_root),
        }

    code, auth_env, real_argv, stderr = run_wrapper_auth_env(
        argv=["--resume", session_id],
        inherited_env={},
        socket_state="stale",
        setup_env=setup_env,
    )
    expect(code == 0, f"stale socket resume self-heal: wrapper exited {code}: {stderr}", failures)
    expect(
        real_argv == ["--resume", session_id],
        f"stale socket resume self-heal: expected passthrough resume argv, got {real_argv}",
        failures,
    )
    expect(
        auth_env.get("CLAUDE_CONFIG_DIR") == expected["path"],
        "stale socket resume self-heal: expected CLAUDE_CONFIG_DIR reset to the transcript's config root "
        f"{expected['path']!r}, got {auth_env.get('CLAUDE_CONFIG_DIR')!r}",
        failures,
    )


def test_stale_socket_resume_self_heals_after_value_option(failures: list[str]) -> None:
    # Resume parsing still has to skip value-taking options before `--resume`,
    # including newer Claude options outside cmux's preserved-argument lists.
    session_id = "017427ef-1828-43d9-ae1d-8ec6d4b2bdb7"
    expected: dict[str, str] = {}

    def setup_env(tmp: Path) -> dict[str, str]:
        home = tmp / "home"
        default_root = home / ".claude"
        (default_root / "projects" / "-Users-austinwang-manaflow-term-cmux166").mkdir(parents=True)
        (
            default_root / "projects" / "-Users-austinwang-manaflow-term-cmux166" / f"{session_id}.jsonl"
        ).write_text("{}\n", encoding="utf-8")
        foreign_root = home / ".codex-accounts" / "claude" / "_pforeign"
        (foreign_root / "projects").mkdir(parents=True)
        expected["path"] = str(default_root)
        return {
            "HOME": str(home),
            "CLAUDE_CONFIG_DIR": str(foreign_root),
        }

    code, auth_env, real_argv, stderr = run_wrapper_auth_env(
        argv=["--permission-prompt-tool", "/tmp/cmux-permission-tool", "--resume", session_id],
        inherited_env={},
        socket_state="stale",
        setup_env=setup_env,
    )
    expect(code == 0, f"stale socket option resume self-heal: wrapper exited {code}: {stderr}", failures)
    expect(
        real_argv == ["--permission-prompt-tool", "/tmp/cmux-permission-tool", "--resume", session_id],
        f"stale socket option resume self-heal: expected passthrough argv, got {real_argv}",
        failures,
    )
    expect(
        auth_env.get("CLAUDE_CONFIG_DIR") == expected["path"],
        "stale socket option resume self-heal: expected CLAUDE_CONFIG_DIR reset to the transcript's config root "
        f"{expected['path']!r}, got {auth_env.get('CLAUDE_CONFIG_DIR')!r}",
        failures,
    )
    expect(
        "command not found" not in stderr,
        f"stale socket option resume self-heal: parser emitted shell diagnostic: {stderr}",
        failures,
    )


def test_plain_terminal_resume_does_not_self_heal_mismatched_claude_config_dir(failures: list[str]) -> None:
    # Outside cmux, the wrapper must be a passthrough and must not repoint the
    # user's selected Claude account just because another config root has the id.
    session_id = "57d7a2a6-6261-4a6f-b950-10f892a0fd81"

    for hooks_disabled in (False, True):
        expected: dict[str, str] = {}

        def setup_env(tmp: Path) -> dict[str, str]:
            home = tmp / "home"
            default_root = home / ".claude"
            (default_root / "projects" / "-Users-austinwang").mkdir(parents=True)
            (default_root / "projects" / "-Users-austinwang" / f"{session_id}.jsonl").write_text(
                "{}\n", encoding="utf-8"
            )
            foreign_root = home / ".codex-accounts" / "claude" / "_pforeign"
            (foreign_root / "projects").mkdir(parents=True)
            expected["path"] = str(foreign_root)
            return {
                "HOME": str(home),
                "CLAUDE_CONFIG_DIR": str(foreign_root),
            }

        label = "hooks-disabled" if hooks_disabled else "normal"
        code, auth_env, real_argv, stderr = run_wrapper_auth_env(
            argv=["--resume", session_id],
            inherited_env={},
            socket_state="missing",
            hooks_disabled=hooks_disabled,
            in_cmux=False,
            setup_env=setup_env,
        )
        expect(code == 0, f"plain terminal {label} resume: wrapper exited {code}: {stderr}", failures)
        expect(
            real_argv == ["--resume", session_id],
            f"plain terminal {label} resume: expected passthrough argv, got {real_argv}",
            failures,
        )
        expect(
            auth_env.get("CLAUDE_CONFIG_DIR") == expected["path"],
            f"plain terminal {label} resume: expected CLAUDE_CONFIG_DIR to stay on the user's "
            f"selected root {expected['path']!r}, got {auth_env.get('CLAUDE_CONFIG_DIR')!r}",
            failures,
        )


def test_live_socket_resume_after_unlisted_value_option_does_not_inject_session_id(failures: list[str]) -> None:
    code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["--permission-prompt-tool", "/tmp/cmux-permission-tool", "--resume", "some-session-id"],
    )
    expect(code == 0, f"unlisted value option resume: wrapper exited {code}: {stderr}", failures)
    expect("--settings" in real_argv, f"unlisted value option resume: expected hook settings injection, got {real_argv}", failures)
    expect("--session-id" not in real_argv, f"unlisted value option resume: expected no generated session id, got {real_argv}", failures)
    passthrough_argv = list(real_argv)
    if "--settings" in passthrough_argv:
        settings_index = passthrough_argv.index("--settings")
        del passthrough_argv[settings_index:settings_index + 2]
    expect(
        passthrough_argv == ["--permission-prompt-tool", "/tmp/cmux-permission-tool", "--resume", "some-session-id"],
        f"unlisted value option resume: expected original argv preserved around injected settings, got {real_argv}",
        failures,
    )


def test_live_socket_resume_after_prompt_text_does_not_inject_session_id(failures: list[str]) -> None:
    session_id = "828449c9-b276-4f79-9f62-c20b52a8d5bb"
    expected: dict[str, str] = {}

    def setup_env(tmp: Path) -> dict[str, str]:
        home = tmp / "home"
        default_root = home / ".claude"
        (default_root / "projects" / "-work").mkdir(parents=True)
        (default_root / "projects" / "-work" / f"{session_id}.jsonl").write_text(
            "{}\n", encoding="utf-8"
        )
        foreign_root = home / ".codex-accounts" / "claude" / "_pforeign"
        (foreign_root / "projects").mkdir(parents=True)
        expected["path"] = str(default_root)
        return {
            "HOME": str(home),
            "CLAUDE_CONFIG_DIR": str(foreign_root),
        }

    code, auth_env, real_argv, stderr = run_wrapper_auth_env(
        argv=["follow up", "--resume", session_id],
        inherited_env={},
        setup_env=setup_env,
    )
    expect(code == 0, f"prompt-before-resume self-heal: wrapper exited {code}: {stderr}", failures)
    expect(
        auth_env.get("CLAUDE_CONFIG_DIR") == expected["path"],
        "prompt-before-resume self-heal: expected CLAUDE_CONFIG_DIR reset to the transcript's config root "
        f"{expected['path']!r}, got {auth_env.get('CLAUDE_CONFIG_DIR')!r}",
        failures,
    )
    expect("--settings" in real_argv, f"prompt-before-resume: expected hook settings injection, got {real_argv}", failures)
    expect("--session-id" not in real_argv, f"prompt-before-resume: expected no generated session id, got {real_argv}", failures)
    passthrough_argv = list(real_argv)
    if "--settings" in passthrough_argv:
        settings_index = passthrough_argv.index("--settings")
        del passthrough_argv[settings_index:settings_index + 2]
    expect(
        passthrough_argv == ["follow up", "--resume", session_id],
        f"prompt-before-resume: expected original argv preserved around injected settings, got {real_argv}",
        failures,
    )


def test_live_socket_resume_self_heals_nested_claude_transcript_config_dir(failures: list[str]) -> None:
    # Claude can store transcripts below nested project subdirectories. The
    # self-heal must still detect the holding config root, or `claude --resume`
    # keeps using the foreign inherited CLAUDE_CONFIG_DIR and fails.
    session_id = "4c86a3d2-28e3-4147-a7d1-31a1bcb7af10"
    expected: dict[str, str] = {}

    def setup_env(tmp: Path) -> dict[str, str]:
        home = tmp / "home"
        default_root = home / ".claude"
        transcript_dir = default_root / "projects" / "-Users-austinwang" / session_id / "messages"
        transcript_dir.mkdir(parents=True)
        (transcript_dir / f"{session_id}.jsonl").write_text("{}\n", encoding="utf-8")
        foreign_root = home / ".codex-accounts" / "claude" / "_pforeign"
        (foreign_root / "projects").mkdir(parents=True)
        expected["path"] = str(default_root)
        return {
            "HOME": str(home),
            "CLAUDE_CONFIG_DIR": str(foreign_root),
        }

    code, auth_env, _, stderr = run_wrapper_auth_env(
        argv=["--resume", session_id],
        inherited_env={},
        setup_env=setup_env,
    )
    expect(code == 0, f"nested resume self-heal: wrapper exited {code}: {stderr}", failures)
    expect(
        auth_env.get("CLAUDE_CONFIG_DIR") == expected["path"],
        "nested resume self-heal: expected CLAUDE_CONFIG_DIR reset to the nested transcript's config root "
        f"{expected['path']!r}, got {auth_env.get('CLAUDE_CONFIG_DIR')!r}",
        failures,
    )


def test_live_socket_resume_keeps_correct_claude_config_dir(failures: list[str]) -> None:
    # The self-heal must NOT override a CLAUDE_CONFIG_DIR that already holds the
    # session (no false positives that would repoint a correct resume).
    session_id = "bd83f291-c63e-46ce-bb65-753a76e5fbff"
    expected: dict[str, str] = {}

    def setup_env(tmp: Path) -> dict[str, str]:
        home = tmp / "home"
        # The current (custom) config dir DOES hold the session.
        current_root = home / ".codex-accounts" / "claude" / "_pcurrent"
        (current_root / "projects" / "-work").mkdir(parents=True)
        (current_root / "projects" / "-work" / f"{session_id}.jsonl").write_text(
            "{}\n", encoding="utf-8"
        )
        # A same-id transcript also exists under the default dir; the current dir
        # must still win because it already has it.
        default_root = home / ".claude"
        (default_root / "projects" / "-work").mkdir(parents=True)
        (default_root / "projects" / "-work" / f"{session_id}.jsonl").write_text(
            "{}\n", encoding="utf-8"
        )
        expected["path"] = str(current_root)
        return {
            "HOME": str(home),
            "CLAUDE_CONFIG_DIR": str(current_root),
        }

    code, auth_env, _, stderr = run_wrapper_auth_env(
        argv=["--resume", session_id],
        inherited_env={},
        setup_env=setup_env,
    )
    expect(code == 0, f"resume keep-correct: wrapper exited {code}: {stderr}", failures)
    expect(
        auth_env.get("CLAUDE_CONFIG_DIR") == expected["path"],
        "resume keep-correct: expected CLAUDE_CONFIG_DIR left at the holding root "
        f"{expected['path']!r}, got {auth_env.get('CLAUDE_CONFIG_DIR')!r}",
        failures,
    )


def test_live_socket_resume_self_heal_ignores_prompt_text_after_double_dash(failures: list[str]) -> None:
    # A fresh prompt can contain literal --resume text after `--`; that must not
    # trigger resume self-healing or suppress cmux's generated --session-id.
    session_id = "7e2f5010-98d4-465f-93f6-a01608943e5f"
    expected: dict[str, str] = {}

    def setup_env(tmp: Path) -> dict[str, str]:
        home = tmp / "home"
        default_root = home / ".claude"
        (default_root / "projects" / "-work").mkdir(parents=True)
        (default_root / "projects" / "-work" / f"{session_id}.jsonl").write_text(
            "{}\n", encoding="utf-8"
        )
        foreign_root = home / ".codex-accounts" / "claude" / "_pforeign"
        (foreign_root / "projects").mkdir(parents=True)
        expected["path"] = str(foreign_root)
        return {
            "HOME": str(home),
            "CLAUDE_CONFIG_DIR": str(foreign_root),
        }

    code, auth_env, real_argv, stderr = run_wrapper_auth_env(
        argv=["--", "explain", "--resume", session_id],
        inherited_env={},
        setup_env=setup_env,
    )
    expect(code == 0, f"resume prompt text: wrapper exited {code}: {stderr}", failures)
    expect(
        auth_env.get("CLAUDE_CONFIG_DIR") == expected["path"],
        "resume prompt text: expected CLAUDE_CONFIG_DIR to stay on the fresh prompt root "
        f"{expected['path']!r}, got {auth_env.get('CLAUDE_CONFIG_DIR')!r}",
        failures,
    )
    expect("--session-id" in real_argv, f"resume prompt text: expected generated --session-id, got {real_argv}", failures)


def test_live_socket_preserves_claude_auth_for_resume_launch(failures: list[str]) -> None:
    expected_auth_env = {
        "CLAUDE_CONFIG_DIR": "/tmp/resume-claude-config",
        "ANTHROPIC_MODEL": "resume-model",
    }
    inherited = {
        **expected_auth_env,
        "CMUX_PRESERVE_CLAUDE_AUTH_SELECTION_ENV": "1",
        "CMUX_PRESERVE_CLAUDE_AUTH_SELECTION_ENV_KEYS": "CLAUDE_CONFIG_DIR,ANTHROPIC_MODEL",
    }
    code, auth_env, real_argv, stderr = run_wrapper_auth_env(
        argv=["--resume", "claude-session-123"],
        inherited_env=inherited,
    )
    expect(code == 0, f"resume auth env: wrapper exited {code}: {stderr}", failures)
    for key, value in expected_auth_env.items():
        expect(auth_env.get(key) == value, f"resume auth env: expected {key}={value!r}, got {auth_env.get(key)!r}", failures)
    expect("--session-id" not in real_argv, f"resume auth env: expected no injected session id, got {real_argv}", failures)


def test_live_socket_preserves_only_listed_claude_auth_keys(failures: list[str]) -> None:
    inherited = {
        "CLAUDE_CONFIG_DIR": "/tmp/claude-config",
        "ANTHROPIC_API_KEY": "stale-api-key",
        "ANTHROPIC_MODEL": "resume-model",
        "CMUX_PRESERVE_CLAUDE_AUTH_SELECTION_ENV": "1",
        "CMUX_PRESERVE_CLAUDE_AUTH_SELECTION_ENV_KEYS": "ANTHROPIC_MODEL",
    }
    code, auth_env, real_argv, stderr = run_wrapper_auth_env(
        argv=["--resume", "claude-session-123"],
        inherited_env=inherited,
    )
    expect(code == 0, f"listed auth env: wrapper exited {code}: {stderr}", failures)
    expect(auth_env.get("ANTHROPIC_MODEL") == "resume-model", f"listed auth env: expected model preserved, got {auth_env.get('ANTHROPIC_MODEL')!r}", failures)
    expect(auth_env.get("CLAUDE_CONFIG_DIR") == "/tmp/claude-config", f"listed auth env: expected CLAUDE_CONFIG_DIR preserved, got {auth_env.get('CLAUDE_CONFIG_DIR')!r}", failures)
    expect(auth_env.get("ANTHROPIC_API_KEY") == "__UNSET__", f"listed auth env: expected unlisted ANTHROPIC_API_KEY unset, got {auth_env.get('ANTHROPIC_API_KEY')!r}", failures)
    expect("--session-id" not in real_argv, f"listed auth env: expected no injected session id, got {real_argv}", failures)


def test_live_socket_auto_preserves_vertex_auth_when_truthy(failures: list[str]) -> None:
    # Regression for https://github.com/manaflow-ai/cmux/issues/3641.
    inherited = {
        "CLAUDE_CODE_USE_VERTEX": "1",
        "ANTHROPIC_API_KEY": "anthropic-key-must-be-scrubbed-on-vertex",
        "ANTHROPIC_MODEL": "claude-sonnet-4-5@20250929",
        "ANTHROPIC_SMALL_FAST_MODEL": "claude-haiku-4-5@20251001",
        "ANTHROPIC_VERTEX_PROJECT_ID": "my-gcp-project",
        "ANTHROPIC_VERTEX_BASE_URL": "https://us-east5-aiplatform.googleapis.com",
        "CLOUD_ML_REGION": "us-east5",
    }
    code, auth_env, real_argv, stderr = run_wrapper_auth_env(
        argv=["hello"],
        inherited_env=inherited,
    )
    expect(code == 0, f"vertex auto-preserve: wrapper exited {code}: {stderr}", failures)
    expect(
        auth_env.get("CLAUDE_CODE_USE_VERTEX") == "1",
        f"vertex auto-preserve: expected CLAUDE_CODE_USE_VERTEX=1 preserved, got {auth_env.get('CLAUDE_CODE_USE_VERTEX')!r}",
        failures,
    )
    expect(
        auth_env.get("ANTHROPIC_MODEL") == "claude-sonnet-4-5@20250929",
        f"vertex auto-preserve: expected Vertex ANTHROPIC_MODEL preserved, got {auth_env.get('ANTHROPIC_MODEL')!r}",
        failures,
    )
    expect(
        auth_env.get("ANTHROPIC_SMALL_FAST_MODEL") == "claude-haiku-4-5@20251001",
        f"vertex auto-preserve: expected Vertex ANTHROPIC_SMALL_FAST_MODEL preserved, got {auth_env.get('ANTHROPIC_SMALL_FAST_MODEL')!r}",
        failures,
    )
    expect(
        auth_env.get("ANTHROPIC_VERTEX_PROJECT_ID") == "my-gcp-project",
        f"vertex auto-preserve: expected ANTHROPIC_VERTEX_PROJECT_ID preserved, got {auth_env.get('ANTHROPIC_VERTEX_PROJECT_ID')!r}",
        failures,
    )
    expect(
        auth_env.get("ANTHROPIC_VERTEX_BASE_URL") == "https://us-east5-aiplatform.googleapis.com",
        f"vertex auto-preserve: expected ANTHROPIC_VERTEX_BASE_URL preserved, got {auth_env.get('ANTHROPIC_VERTEX_BASE_URL')!r}",
        failures,
    )
    expect(
        auth_env.get("CLOUD_ML_REGION") == "us-east5",
        f"vertex auto-preserve: expected CLOUD_ML_REGION preserved, got {auth_env.get('CLOUD_ML_REGION')!r}",
        failures,
    )
    expect(
        auth_env.get("ANTHROPIC_API_KEY") == "__UNSET__",
        f"vertex auto-preserve: expected ANTHROPIC_API_KEY cleared (Vertex does not consume it), got {auth_env.get('ANTHROPIC_API_KEY')!r}",
        failures,
    )
    expect(
        "--session-id" in real_argv,
        f"vertex auto-preserve: expected session injection, got {real_argv}",
        failures,
    )


def test_live_socket_auto_preserves_bedrock_auth_when_truthy(failures: list[str]) -> None:
    # Regression for https://github.com/manaflow-ai/cmux/issues/3638.
    inherited = {
        "CLAUDE_CODE_USE_BEDROCK": "1",
        "ANTHROPIC_API_KEY": "anthropic-key-must-be-scrubbed-on-bedrock",
        "ANTHROPIC_MODEL": "us.anthropic.claude-sonnet-4-5-20250929-v1:0",
        "ANTHROPIC_SMALL_FAST_MODEL": "us.anthropic.claude-haiku-4-5-20251001-v1:0",
        "ANTHROPIC_BEDROCK_BASE_URL": "https://bedrock-runtime.us-west-2.amazonaws.com",
        "AWS_REGION": "us-west-2",
        "AWS_PROFILE": "bedrock-prod",
    }
    code, auth_env, real_argv, stderr = run_wrapper_auth_env(
        argv=["hello"],
        inherited_env=inherited,
    )
    expect(code == 0, f"bedrock auto-preserve: wrapper exited {code}: {stderr}", failures)
    expect(
        auth_env.get("CLAUDE_CODE_USE_BEDROCK") == "1",
        f"bedrock auto-preserve: expected CLAUDE_CODE_USE_BEDROCK=1 preserved, got {auth_env.get('CLAUDE_CODE_USE_BEDROCK')!r}",
        failures,
    )
    expect(
        auth_env.get("ANTHROPIC_MODEL") == "us.anthropic.claude-sonnet-4-5-20250929-v1:0",
        f"bedrock auto-preserve: expected Bedrock ANTHROPIC_MODEL preserved, got {auth_env.get('ANTHROPIC_MODEL')!r}",
        failures,
    )
    expect(
        auth_env.get("ANTHROPIC_SMALL_FAST_MODEL") == "us.anthropic.claude-haiku-4-5-20251001-v1:0",
        f"bedrock auto-preserve: expected Bedrock ANTHROPIC_SMALL_FAST_MODEL preserved, got {auth_env.get('ANTHROPIC_SMALL_FAST_MODEL')!r}",
        failures,
    )
    expect(
        auth_env.get("ANTHROPIC_BEDROCK_BASE_URL") == "https://bedrock-runtime.us-west-2.amazonaws.com",
        f"bedrock auto-preserve: expected ANTHROPIC_BEDROCK_BASE_URL preserved, got {auth_env.get('ANTHROPIC_BEDROCK_BASE_URL')!r}",
        failures,
    )
    expect(
        auth_env.get("AWS_REGION") == "us-west-2",
        f"bedrock auto-preserve: expected AWS_REGION preserved, got {auth_env.get('AWS_REGION')!r}",
        failures,
    )
    expect(
        auth_env.get("AWS_PROFILE") == "bedrock-prod",
        f"bedrock auto-preserve: expected AWS_PROFILE preserved, got {auth_env.get('AWS_PROFILE')!r}",
        failures,
    )
    expect(
        auth_env.get("ANTHROPIC_API_KEY") == "__UNSET__",
        f"bedrock auto-preserve: expected ANTHROPIC_API_KEY cleared (Bedrock does not consume it), got {auth_env.get('ANTHROPIC_API_KEY')!r}",
        failures,
    )
    expect(
        "--session-id" in real_argv,
        f"bedrock auto-preserve: expected session injection, got {real_argv}",
        failures,
    )


def test_live_socket_does_not_auto_preserve_when_all_backends_are_falsy(failures: list[str]) -> None:
    # Falsy backend flags must be cleared, and the backend-specific model ids
    # that only make sense with those backends must NOT be auto-preserved. Plain
    # ids are covered separately by
    # test_live_socket_preserves_plain_anthropic_model_on_default_path, so use
    # backend-qualified values here to keep this focused on the no-live-backend
    # leak guard (#3641 / #3638 / #7047).
    inherited = {
        "CLAUDE_CODE_USE_VERTEX": "0",
        "CLAUDE_CODE_USE_BEDROCK": "",
        "ANTHROPIC_MODEL": "claude-sonnet-4-5@20250929",
        "ANTHROPIC_SMALL_FAST_MODEL": "us.anthropic.claude-haiku-4-5-20251001-v1:0",
    }
    code, auth_env, _, stderr = run_wrapper_auth_env(
        argv=["hello"],
        inherited_env=inherited,
    )
    expect(code == 0, f"falsy backends: wrapper exited {code}: {stderr}", failures)
    expect(
        auth_env.get("CLAUDE_CODE_USE_VERTEX") == "__UNSET__",
        f"falsy backends: expected CLAUDE_CODE_USE_VERTEX=0 to be cleared, got {auth_env.get('CLAUDE_CODE_USE_VERTEX')!r}",
        failures,
    )
    expect(
        auth_env.get("CLAUDE_CODE_USE_BEDROCK") == "__UNSET__",
        f"falsy backends: expected empty CLAUDE_CODE_USE_BEDROCK to be cleared, got {auth_env.get('CLAUDE_CODE_USE_BEDROCK')!r}",
        failures,
    )
    expect(
        auth_env.get("ANTHROPIC_MODEL") == "__UNSET__",
        f"falsy backends: expected backend-qualified ANTHROPIC_MODEL cleared (no live Vertex/Bedrock backend), got {auth_env.get('ANTHROPIC_MODEL')!r}",
        failures,
    )
    expect(
        auth_env.get("ANTHROPIC_SMALL_FAST_MODEL") == "__UNSET__",
        f"falsy backends: expected backend-qualified ANTHROPIC_SMALL_FAST_MODEL cleared (no live Vertex/Bedrock backend), got {auth_env.get('ANTHROPIC_SMALL_FAST_MODEL')!r}",
        failures,
    )


def test_live_socket_preserves_plain_anthropic_model_on_default_path(failures: list[str]) -> None:
    # Regression for https://github.com/manaflow-ai/cmux/issues/7047.
    # A user who pins `export ANTHROPIC_MODEL=claude-opus-4-8[1m]` to get the
    # Max-plan 1M context window must keep that selection inside cmux on the
    # default Anthropic API path, exactly like a plain Terminal does. A plain
    # (non-backend-qualified) id is valid against the Anthropic API, so the
    # auth-selection scrub must NOT strip it when no Vertex/Bedrock backend is
    # active.
    inherited = {
        "ANTHROPIC_MODEL": "claude-opus-4-8[1m]",
        "ANTHROPIC_SMALL_FAST_MODEL": "claude-haiku-4-5",
    }
    code, auth_env, real_argv, stderr = run_wrapper_auth_env(
        argv=["hello"],
        inherited_env=inherited,
    )
    expect(code == 0, f"plain model default path: wrapper exited {code}: {stderr}", failures)
    expect(
        auth_env.get("ANTHROPIC_MODEL") == "claude-opus-4-8[1m]",
        f"plain model default path: expected ANTHROPIC_MODEL preserved, got {auth_env.get('ANTHROPIC_MODEL')!r}",
        failures,
    )
    expect(
        auth_env.get("ANTHROPIC_SMALL_FAST_MODEL") == "claude-haiku-4-5",
        f"plain model default path: expected ANTHROPIC_SMALL_FAST_MODEL preserved, got {auth_env.get('ANTHROPIC_SMALL_FAST_MODEL')!r}",
        failures,
    )
    # The model pin must not block the normal cmux hook/session injection.
    expect(
        "--session-id" in real_argv,
        f"plain model default path: expected session injection, got {real_argv}",
        failures,
    )


def test_live_socket_strips_backend_qualified_model_on_default_path(failures: list[str]) -> None:
    # Guard for the #7047 fix: preserving plain ids must NOT reintroduce the leak
    # the scrub was added to prevent. A stale backend-qualified id is invalid on
    # the default Anthropic API and must still be stripped when no Vertex/Bedrock
    # backend is active. Each value isolates a distinct marker in
    # claude_model_id_is_backend_qualified so every arm is proven independently.
    # In particular `anthropic.claude-3-haiku-20240307` carries the Bedrock vendor
    # namespace with no `@`/`:`/`/`, so it exercises the `*anthropic.*` arm alone:
    # dropping that arm would leave only this case failing.
    backend_qualified_ids = [
        "claude-sonnet-4-5@20250929",                     # Vertex: '@' publisher-date pin
        "anthropic.claude-3-haiku-20240307",              # Bedrock vendor namespace, no ':' suffix
        "us.anthropic.claude-haiku-4-5-20251001-v1:0",    # Bedrock cross-region inference profile
        "arn:aws:bedrock:us-east-1:1:inference-profile/p",  # Bedrock application-inference-profile ARN
    ]
    for model_id in backend_qualified_ids:
        code, auth_env, _, stderr = run_wrapper_auth_env(
            argv=["hello"],
            inherited_env={"ANTHROPIC_MODEL": model_id},
        )
        expect(
            code == 0,
            f"backend-qualified default path ({model_id!r}): wrapper exited {code}: {stderr}",
            failures,
        )
        expect(
            auth_env.get("ANTHROPIC_MODEL") == "__UNSET__",
            f"backend-qualified default path: expected {model_id!r} stripped on the default Anthropic path, got {auth_env.get('ANTHROPIC_MODEL')!r}",
            failures,
        )


def test_live_socket_auto_preserve_accepts_all_documented_truthy_variants(failures: list[str]) -> None:
    # The wrapper recognizes 1|true|TRUE|yes|YES as truthy (matching the
    # existing CMUX_PRESERVE_CLAUDE_AUTH_SELECTION_ENV parser); the focused
    # auto-preserve tests above only exercise "1". This loop pins all 5
    # documented variants for both backends so a future "simplification"
    # of the case statement cannot silently drop yes/YES/true/TRUE.
    for backend_key in ("CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_BEDROCK"):
        for variant in ("1", "true", "TRUE", "yes", "YES"):
            inherited = {backend_key: variant}
            code, auth_env, _, stderr = run_wrapper_auth_env(
                argv=["hello"],
                inherited_env=inherited,
            )
            label = f"{backend_key}={variant!r}"
            expect(code == 0, f"truthy variants ({label}): wrapper exited {code}: {stderr}", failures)
            expect(
                auth_env.get(backend_key) == variant,
                f"truthy variants ({label}): expected {backend_key} preserved, got {auth_env.get(backend_key)!r}",
                failures,
            )


def test_live_socket_explicit_key_list_is_additive_to_vertex_auto_preserve(failures: list[str]) -> None:
    # Pins the precedence between the explicit-opt-in key list
    # (CMUX_PRESERVE_CLAUDE_AUTH_SELECTION_ENV_KEYS) and the Vertex/Bedrock
    # auto-preserve introduced for #3641 / #3638: the key list adds entries
    # to preservation, it does NOT exclude keys from auto-preserve.
    inherited = {
        "CMUX_PRESERVE_CLAUDE_AUTH_SELECTION_ENV": "1",
        "CMUX_PRESERVE_CLAUDE_AUTH_SELECTION_ENV_KEYS": "ANTHROPIC_API_KEY",
        "ANTHROPIC_API_KEY": "explicitly-listed-key-must-survive",
        "CLAUDE_CODE_USE_VERTEX": "1",
        "ANTHROPIC_MODEL": "claude-sonnet-4-5@20250929",
    }
    code, auth_env, _, stderr = run_wrapper_auth_env(
        argv=["hello"],
        inherited_env=inherited,
    )
    expect(code == 0, f"additive list: wrapper exited {code}: {stderr}", failures)
    expect(
        auth_env.get("ANTHROPIC_API_KEY") == "explicitly-listed-key-must-survive",
        f"additive list: expected listed ANTHROPIC_API_KEY preserved, got {auth_env.get('ANTHROPIC_API_KEY')!r}",
        failures,
    )
    expect(
        auth_env.get("CLAUDE_CODE_USE_VERTEX") == "1",
        f"additive list: expected CLAUDE_CODE_USE_VERTEX auto-preserved despite not being in the explicit list, got {auth_env.get('CLAUDE_CODE_USE_VERTEX')!r}",
        failures,
    )
    expect(
        auth_env.get("ANTHROPIC_MODEL") == "claude-sonnet-4-5@20250929",
        f"additive list: expected ANTHROPIC_MODEL auto-preserved (Vertex truthy) despite not being in the explicit list, got {auth_env.get('ANTHROPIC_MODEL')!r}",
        failures,
    )


def test_live_socket_enforces_heap_cap_for_space_separated_flag(failures: list[str]) -> None:
    existing = "--max-old-space-size 2048 --trace-warnings"
    restored = "--max-old-space-size=2048 --trace-warnings"
    code, _, _, stderr, _, node_options, runtime_node_options, child_node_options, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        node_options=existing,
    )
    expect(code == 0, f"space-separated heap flag: wrapper exited {code}: {stderr}", failures)
    require_flag, _, remaining_flags = node_options.partition(" ")
    expect(
        require_flag.startswith("--require="),
        f"space-separated heap flag: expected restore preload, got {node_options!r}",
        failures,
    )
    expect(
        remaining_flags == "--max-old-space-size=4096 --trace-warnings",
        "space-separated heap flag: expected wrapper to replace the existing max-old-space-size option after the preload, "
        f"got {node_options!r}",
        failures,
    )
    expect(runtime_node_options == restored, f"space-separated heap flag: expected runtime NODE_OPTIONS restored, got {runtime_node_options!r}", failures)
    expect(child_node_options == restored, f"space-separated heap flag: expected child NODE_OPTIONS restored, got {child_node_options!r}", failures)


def test_live_socket_tmpdir_failure_keeps_node_options_injection(failures: list[str]) -> None:
    # The restore preload lives in ~/.cmuxterm, not $TMPDIR (#12022), so an
    # unusable TMPDIR no longer disables the NODE_OPTIONS injection.
    with tempfile.TemporaryDirectory(prefix="cmux-claude-wrapper-bad-tmp-") as td:
        bad_tmpdir = Path(td) / "not-a-directory"
        bad_tmpdir.write_text("occupied", encoding="utf-8")
        code, real_argv, cmux_log, stderr, claudecode, node_options, runtime_node_options, child_node_options, _, _ = run_wrapper(
            socket_state="live",
            argv=["hello"],
            tmpdir=str(bad_tmpdir),
        )
    expect(code == 0, f"tmpdir failure: wrapper exited {code}: {stderr}", failures)
    expect("--settings" in real_argv, f"tmpdir failure: missing --settings in args: {real_argv}", failures)
    expect("--session-id" in real_argv, f"tmpdir failure: missing --session-id in args: {real_argv}", failures)
    expect(any(" ping" in line for line in cmux_log), f"tmpdir failure: expected cmux ping, got {cmux_log}", failures)
    expect(claudecode == "__UNSET__", f"tmpdir failure: expected CLAUDECODE unset, got {claudecode!r}", failures)
    require_flag, _, remaining_flags = node_options.partition(" ")
    expect(
        require_flag.startswith("--require=")
        and require_flag.endswith("/.cmuxterm/cmux-claude-node-options/restore-node-options.cjs"),
        f"tmpdir failure: expected restore preload under ~/.cmuxterm, got {node_options!r}",
        failures,
    )
    expect(
        remaining_flags == "--max-old-space-size=4096",
        f"tmpdir failure: expected injected heap cap after preload, got {node_options!r}",
        failures,
    )
    expect(runtime_node_options == "__UNSET__", f"tmpdir failure: expected runtime NODE_OPTIONS restored, got {runtime_node_options!r}", failures)
    expect(child_node_options == "__UNSET__", f"tmpdir failure: expected child NODE_OPTIONS restored, got {child_node_options!r}", failures)


NATIVE_FAKE_CLAUDE_C = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void write_value(const char *log_env, const char *value) {
    const char *path = getenv(log_env);
    FILE *file = path ? fopen(path, "w") : NULL;
    if (file) {
        fprintf(file, "%s\n", value);
        fclose(file);
    }
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--help") == 0) {
        const char *help = getenv("FAKE_REAL_HELP_OUTPUT");
        fputs(help ? help : "", stdout);
        return 0;
    }
    const char *node_options = getenv("NODE_OPTIONS");
    write_value("FAKE_REAL_NODE_OPTIONS_LOG", node_options ? node_options : "__UNSET__");
    write_value("FAKE_REAL_RUNTIME_NODE_OPTIONS_LOG", node_options ? node_options : "__UNSET__");
    const char *args_path = getenv("FAKE_REAL_ARGS_LOG");
    FILE *args = args_path ? fopen(args_path, "w") : NULL;
    if (args) {
        for (int i = 1; i < argc; i++) fprintf(args, "%s\n", argv[i]);
        fclose(args);
    }
    return system("printf '%s\\n' \"${NODE_OPTIONS-__UNSET__}\" > \"$FAKE_REAL_CHILD_NODE_OPTIONS_LOG\"") == 0 ? 0 : 1;
}
"""


def install_native_fake_claude(tmp: Path, env: dict[str, str]) -> None:
    """Replace the shell-script fake claude with a compiled executable, the
    shape of the native Claude Code install (a Mach-O/ELF, not a Node script)."""
    (tmp / "home").mkdir(exist_ok=True)
    env["HOME"] = str(tmp / "home")
    source = tmp / "native-claude.c"
    source.write_text(NATIVE_FAKE_CLAUDE_C, encoding="utf-8")
    target = tmp / "real-bin" / "claude"
    target.unlink()
    compiled = subprocess.run(["cc", "-o", str(target), str(source)], capture_output=True, text=True)
    if compiled.returncode != 0:
        raise RuntimeError(f"cc failed to build the native fake claude: {compiled.stderr}")
    prime_first_exec(target, "--help")


def install_native_fake_claude_with(extra_env: dict[str, str]):
    def setup(tmp: Path, env: dict[str, str]) -> None:
        install_native_fake_claude(tmp, env)
        env.update(extra_env)
    return setup


def install_native_fake_claude_at_volta_path(*, as_shim: bool):
    """Put the native fake at ~/.volta/bin/claude: either as Volta installs it
    (a symlink to its `volta-shim` launcher) or as a plain native binary."""
    def setup(tmp: Path, env: dict[str, str]) -> None:
        install_native_fake_claude(tmp, env)
        volta_bin = tmp / ".volta" / "bin"
        volta_bin.mkdir(parents=True)
        native = tmp / "real-bin" / "claude"
        if as_shim:
            native.rename(volta_bin / "volta-shim")
            (volta_bin / "claude").symlink_to("volta-shim")
        else:
            native.rename(volta_bin / "claude")
        env["PATH"] = env["PATH"].replace(str(tmp / "real-bin"), str(volta_bin))
    return setup


def test_live_socket_native_claude_skips_node_options_injection(failures: list[str]) -> None:
    # https://github.com/manaflow-ai/cmux/issues/14681: a native claude never
    # runs the --require restore module, so an injected NODE_OPTIONS leaked to
    # every child it spawned (shells, apps opened with `open`).
    code, real_argv, _, stderr, _, node_options, _, child_node_options, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=install_native_fake_claude,
    )
    expect(code == 0, f"native claude: wrapper exited {code}: {stderr}", failures)
    expect("--session-id" in real_argv, f"native claude: missing --session-id in args: {real_argv}", failures)
    expect(node_options == "__UNSET__", f"native claude: expected no NODE_OPTIONS injection, got {node_options!r}", failures)
    expect(child_node_options == "__UNSET__", f"native claude: expected child NODE_OPTIONS unset, got {child_node_options!r}", failures)

    code, _, _, stderr, _, node_options, _, child_node_options, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        node_options="--trace-warnings",
        setup_sandbox=install_native_fake_claude,
    )
    expect(code == 0, f"native claude with user NODE_OPTIONS: wrapper exited {code}: {stderr}", failures)
    expect(node_options == "--trace-warnings", f"native claude: expected user NODE_OPTIONS untouched, got {node_options!r}", failures)
    expect(child_node_options == "--trace-warnings", f"native claude: expected child to inherit user NODE_OPTIONS, got {child_node_options!r}", failures)

    # An earlier cmux layer (claude-teams, a re-entering shim) already injected
    # the restore preload; the wrapper undoes it since the module won't run.
    injected = "--require=/tmp/x/cmux-claude-node-options/restore-node-options.cjs --max-old-space-size=4096"
    for label, extra, expected in [
        ("no original", {"CMUX_ORIGINAL_NODE_OPTIONS_PRESENT": "0"}, "__UNSET__"),
        ("original", {"CMUX_ORIGINAL_NODE_OPTIONS_PRESENT": "1", "CMUX_ORIGINAL_NODE_OPTIONS": "--trace-warnings"}, "--trace-warnings"),
    ]:
        code, _, _, stderr, _, node_options, _, child_node_options, _, _ = run_wrapper(
            socket_state="live",
            argv=["hello"],
            node_options=injected,
            setup_sandbox=install_native_fake_claude_with(extra),
        )
        expect(code == 0, f"native claude inherited injection ({label}): wrapper exited {code}: {stderr}", failures)
        expect(node_options == expected, f"native claude inherited injection ({label}): expected {expected!r}, got {node_options!r}", failures)
        expect(child_node_options == expected, f"native claude inherited injection ({label}): expected child {expected!r}, got {child_node_options!r}", failures)

    # Without the original-value marker, only cmux's preload and heap flag are
    # removed; the user's own options survive.
    code, _, _, stderr, _, node_options, _, child_node_options, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        node_options=f"{injected} --trace-warnings",
        setup_sandbox=install_native_fake_claude,
    )
    expect(code == 0, f"native claude inherited injection (no marker): wrapper exited {code}: {stderr}", failures)
    expect(node_options == "--trace-warnings", f"native claude inherited injection (no marker): expected '--trace-warnings', got {node_options!r}", failures)
    expect(child_node_options == "--trace-warnings", f"native claude inherited injection (no marker): expected child '--trace-warnings', got {child_node_options!r}", failures)

    # The wrapper quotes the preload when $HOME has spaces (#14814); the
    # quoted flag is stripped whole, not split into fragments.
    quoted = '--require="/Users/a b/.cmuxterm/cmux-claude-node-options/restore-node-options.cjs" --max-old-space-size=4096'
    code, _, _, stderr, _, node_options, _, child_node_options, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        node_options=f"{quoted} --trace-warnings",
        setup_sandbox=install_native_fake_claude,
    )
    expect(code == 0, f"native claude quoted injection: wrapper exited {code}: {stderr}", failures)
    expect(node_options == "--trace-warnings", f"native claude quoted injection: expected '--trace-warnings', got {node_options!r}", failures)
    expect(child_node_options == "--trace-warnings", f"native claude quoted injection: expected child '--trace-warnings', got {child_node_options!r}", failures)

    # A Volta shim is a native launcher for what may be a Node claude, so it
    # keeps the restore preload and heap cap.
    code, _, _, stderr, _, node_options, _, _, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=install_native_fake_claude_at_volta_path(as_shim=True),
    )
    expect(code == 0, f"volta shim: wrapper exited {code}: {stderr}", failures)
    expect(
        "restore-node-options.cjs" in node_options and "--max-old-space-size=4096" in node_options,
        f"volta shim: expected NODE_OPTIONS restore preload, got {node_options!r}",
        failures,
    )

    # A native claude that merely lives at a Volta path is still native.
    code, _, _, stderr, _, node_options, _, child_node_options, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=install_native_fake_claude_at_volta_path(as_shim=False),
    )
    expect(code == 0, f"native claude at volta path: wrapper exited {code}: {stderr}", failures)
    expect(node_options == "__UNSET__", f"native claude at volta path: expected no NODE_OPTIONS injection, got {node_options!r}", failures)
    expect(child_node_options == "__UNSET__", f"native claude at volta path: expected child NODE_OPTIONS unset, got {child_node_options!r}", failures)


def test_live_socket_preserves_explicit_bypass_availability_flag(failures: list[str]) -> None:
    cases = [
        ("allow/plain", ["--allow-dangerously-skip-permissions", "hello"], True, "--allow-dangerously-skip-permissions"),
        ("allow/resume", ["--allow-dangerously-skip-permissions", "--resume", "some-session-id"], False, "--allow-dangerously-skip-permissions"),
        ("short/plain", ["--dangerously-skip-permissions", "hello"], True, "--dangerously-skip-permissions"),
        ("short/resume", ["--dangerously-skip-permissions", "--resume", "some-session-id"], False, "--dangerously-skip-permissions"),
    ]
    for label, argv, expects_session_id, expected_flag in cases:
        code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
            socket_state="live",
            argv=argv,
        )
        expect(code == 0, f"explicit bypass flag ({label}): wrapper exited {code}: {stderr}", failures)
        count = real_argv.count(expected_flag)
        expect(count == 1, f"explicit bypass flag ({label}): expected one {expected_flag}, got {count} in {real_argv}", failures)
        if expects_session_id:
            expect("--session-id" in real_argv, f"explicit bypass flag ({label}): expected injected session id, got {real_argv}", failures)
        else:
            expect("--session-id" not in real_argv, f"explicit bypass flag ({label}): expected no injected session id, got {real_argv}", failures)


def test_live_socket_stale_mktemp_literal_does_not_warn(failures: list[str]) -> None:
    def setup(tmp: Path, env: dict[str, str]) -> None:
        home = tmp / "home"
        guard_dir = home / ".cmuxterm" / "cmux-claude-node-options"
        guard_dir.mkdir(parents=True)
        # Literal mktemp template names left behind by an older wrapper.
        (guard_dir / ".restore-node-options.cjs.XXXXXX").write_text("stale", encoding="utf-8")
        (guard_dir / "restore-node-options.XXXXXX.cjs").write_text("stale", encoding="utf-8")
        env["HOME"] = str(home)

    code, _, _, stderr, _, node_options, runtime_node_options, child_node_options, _, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        setup_sandbox=setup,
    )
    expect(code == 0, f"stale mktemp literal: wrapper exited {code}: {stderr}", failures)
    expect("mktemp:" not in stderr, f"stale mktemp literal: unexpected mktemp warning: {stderr!r}", failures)
    require_flag, _, remaining_flags = node_options.partition(" ")
    expect(
        require_flag.startswith("--require="),
        f"stale mktemp literal: expected NODE_OPTIONS restore preload, got {node_options!r}",
        failures,
    )
    expect(
        remaining_flags == "--max-old-space-size=4096",
        f"stale mktemp literal: expected injected heap cap after preload, got {node_options!r}",
        failures,
    )
    expect(runtime_node_options == "__UNSET__", f"stale mktemp literal: expected runtime NODE_OPTIONS restored, got {runtime_node_options!r}", failures)
    expect(child_node_options == "__UNSET__", f"stale mktemp literal: expected child NODE_OPTIONS restored, got {child_node_options!r}", failures)


def test_missing_socket_skips_hook_injection(failures: list[str]) -> None:
    code, real_argv, cmux_log, stderr, claudecode, node_options, runtime_node_options, child_node_options, hook_cmux_bin, _ = run_wrapper(
        socket_state="missing",
        argv=["hello"],
    )
    expect(code == 0, f"missing socket: wrapper exited {code}: {stderr}", failures)
    expect(real_argv == ["hello"], f"missing socket: expected passthrough args, got {real_argv}", failures)
    expect(cmux_log == [], f"missing socket: expected no cmux calls, got {cmux_log}", failures)
    expect(claudecode == "__UNSET__", f"missing socket: expected CLAUDECODE unset, got {claudecode!r}", failures)
    expect(node_options == "__UNSET__", f"missing socket: expected NODE_OPTIONS passthrough, got {node_options!r}", failures)
    expect(runtime_node_options == "__UNSET__", f"missing socket: expected runtime NODE_OPTIONS passthrough, got {runtime_node_options!r}", failures)
    expect(child_node_options == "__UNSET__", f"missing socket: expected child NODE_OPTIONS passthrough, got {child_node_options!r}", failures)
    expect(hook_cmux_bin == "__UNSET__", f"missing socket: expected hook cmux unset, got {hook_cmux_bin!r}", failures)


def test_disabled_integration_skips_hook_injection(failures: list[str]) -> None:
    code, real_argv, cmux_log, stderr, claudecode, node_options, runtime_node_options, child_node_options, hook_cmux_bin, _ = run_wrapper(
        socket_state="live",
        argv=["hello"],
        hooks_disabled=True,
    )
    expect(code == 0, f"disabled integration: wrapper exited {code}: {stderr}", failures)
    expect(real_argv == ["hello"], f"disabled integration: expected passthrough args, got {real_argv}", failures)
    expect("--settings" not in real_argv, f"disabled integration: expected no --settings injection, got {real_argv}", failures)
    expect("notifications_disabled" not in " ".join(real_argv), f"disabled integration: expected no notification suppression, got {real_argv}", failures)
    expect(cmux_log == [], f"disabled integration: expected no cmux calls, got {cmux_log}", failures)
    expect(claudecode == "__UNSET__", f"disabled integration: expected CLAUDECODE unset, got {claudecode!r}", failures)
    expect(node_options == "__UNSET__", f"disabled integration: expected NODE_OPTIONS passthrough, got {node_options!r}", failures)
    expect(runtime_node_options == "__UNSET__", f"disabled integration: expected runtime NODE_OPTIONS passthrough, got {runtime_node_options!r}", failures)
    expect(child_node_options == "__UNSET__", f"disabled integration: expected child NODE_OPTIONS passthrough, got {child_node_options!r}", failures)
    expect(hook_cmux_bin == "__UNSET__", f"disabled integration: expected hook cmux unset, got {hook_cmux_bin!r}", failures)


def _with_parent_claude_pid(pid: int):
    def setup(_tmp: Path, env: dict) -> None:
        env["CMUX_CLAUDE_PID"] = str(pid)
    return setup


def _dead_pid() -> int:
    child = subprocess.Popen(["/bin/sh", "-c", "exit 0"])
    child.wait()
    return child.pid


def test_headless_child_of_live_session_skips_hook_injection(failures: list[str]) -> None:
    # https://github.com/manaflow-ai/cmux/issues/23401: a `claude -p` that a live
    # cmux Claude session started from a tool call must not supersede that session.
    argv = ["-p", "--model", "haiku", "Reply PONG"]
    code, real_argv, cmux_log, stderr, claudecode, _, _, _, hook_cmux_bin, _ = run_wrapper(
        socket_state="live",
        argv=argv,
        setup_sandbox=_with_parent_claude_pid(os.getpid()),
    )
    expect(code == 0, f"headless child: wrapper exited {code}: {stderr}", failures)
    expect(real_argv == argv, f"headless child: expected passthrough args, got {real_argv}", failures)
    expect("--settings" not in real_argv, f"headless child: expected no --settings injection, got {real_argv}", failures)
    expect(cmux_log == [], f"headless child: expected no cmux calls, got {cmux_log}", failures)
    expect(claudecode == "__UNSET__", f"headless child: expected CLAUDECODE unset, got {claudecode!r}", failures)
    expect(hook_cmux_bin == "__UNSET__", f"headless child: expected hook cmux unset, got {hook_cmux_bin!r}", failures)


def test_headless_without_live_parent_keeps_hook_injection(failures: list[str]) -> None:
    # A dead parent PID (a stale export) or an interactive nested launch keeps hooks.
    cases = [
        ("dead parent", ["-p", "Reply PONG"], _dead_pid()),
        ("interactive child", ["hello"], os.getpid()),
        ("prompt after --", ["--", "-p"], os.getpid()),
    ]
    for label, argv, pid in cases:
        code, real_argv, _, stderr, _, _, _, _, _, _ = run_wrapper(
            socket_state="live",
            argv=argv,
            setup_sandbox=_with_parent_claude_pid(pid),
        )
        expect(code == 0, f"{label}: wrapper exited {code}: {stderr}", failures)
        expect("--settings" in real_argv, f"{label}: expected --settings injection, got {real_argv}", failures)


def test_stale_socket_skips_hook_injection(failures: list[str]) -> None:
    code, real_argv, cmux_log, stderr, claudecode, node_options, runtime_node_options, child_node_options, hook_cmux_bin, _ = run_wrapper(
        socket_state="stale",
        argv=["hello"],
    )
    expect(code == 0, f"stale socket: wrapper exited {code}: {stderr}", failures)
    expect(real_argv == ["hello"], f"stale socket: expected passthrough args, got {real_argv}", failures)
    expect(any(" ping" in line for line in cmux_log), f"stale socket: expected cmux ping probe, got {cmux_log}", failures)
    expect(
        any("timeout=0.75" in line for line in cmux_log),
        f"stale socket: expected bounded ping timeout, got {cmux_log}",
        failures,
    )
    expect(claudecode == "__UNSET__", f"stale socket: expected CLAUDECODE unset, got {claudecode!r}", failures)
    expect(node_options == "__UNSET__", f"stale socket: expected NODE_OPTIONS passthrough, got {node_options!r}", failures)
    expect(runtime_node_options == "__UNSET__", f"stale socket: expected runtime NODE_OPTIONS passthrough, got {runtime_node_options!r}", failures)
    expect(child_node_options == "__UNSET__", f"stale socket: expected child NODE_OPTIONS passthrough, got {child_node_options!r}", failures)
    expect(hook_cmux_bin == "__UNSET__", f"stale socket: expected hook cmux unset, got {hook_cmux_bin!r}", failures)


def test_app_owned_stale_socket_resume_injects_hooks_and_consumes_marker(failures: list[str]) -> None:
    session_id = "5b5d0816-ef91-4a8d-8933-68a114787c40"
    code, observed_env, real_argv, stderr, _ = run_wrapper_terminal_env_probe(
        ["--resume", session_id],
        socket_state="stale",
        restore_token=f"claude:{session_id}",
    )
    expect(code == 0, f"app restore/stale: wrapper exited {code}: {stderr}", failures)
    expect(
        "--settings" in real_argv and real_argv[-2:] == ["--resume", session_id],
        f"app restore/stale: expected instrumented resume argv, got {real_argv}",
        failures,
    )
    expect(
        observed_env.get("CMUX_AGENT_RESTORE_LAUNCH") == "__UNSET__",
        f"app restore/stale: one-shot restore marker leaked to Claude: {observed_env}",
        failures,
    )


def test_restore_marker_without_valid_resume_id_still_requires_live_socket(failures: list[str]) -> None:
    code, observed_env, real_argv, stderr, _ = run_wrapper_terminal_env_probe(
        ["--resume", "not-a-session-id"],
        socket_state="stale",
        restore_token="claude:not-a-session-id",
    )
    expect(code == 0, f"invalid app restore/stale: wrapper exited {code}: {stderr}", failures)
    expect(real_argv == ["--resume", "not-a-session-id"],
           f"invalid app restore/stale: expected passthrough, got {real_argv}", failures)
    expect(observed_env.get("CMUX_AGENT_RESTORE_LAUNCH") == "__UNSET__",
           f"invalid app restore/stale: marker leaked to Claude: {observed_env}", failures)


def test_mismatched_restore_tokens_still_require_live_socket(failures: list[str]) -> None:
    session_id = "5b5d0816-ef91-4a8d-8933-68a114787c40"
    for token in (
        f"codex:{session_id}",
        "claude:aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa",
        "1",
    ):
        code, observed_env, real_argv, stderr, _ = run_wrapper_terminal_env_probe(
            ["--resume", session_id],
            socket_state="stale",
            restore_token=token,
        )
        expect(code == 0, f"mismatched marker {token}: wrapper exited {code}: {stderr}", failures)
        expect(real_argv == ["--resume", session_id],
               f"mismatched marker {token}: expected passthrough, got {real_argv}", failures)
        expect(observed_env.get("CMUX_AGENT_RESTORE_LAUNCH") == "__UNSET__",
               f"mismatched marker {token}: marker leaked to Claude: {observed_env}", failures)


def main() -> int:
    if ensure_node_on_path() is None:
        print("SKIP: node runtime not found; wrapper fakes exec node")
        return 0
    failures: list[str] = []
    test_live_socket_injects_supported_hooks_without_unlocking_bypass(failures)
    test_semantically_empty_generated_settings_keep_decision_hook_fallback(failures)
    test_standard_generated_settings_skip_node_validation(failures)
    test_nonstandard_generated_settings_still_validated_by_node(failures)
    test_speculative_hook_settings_are_discarded_on_passthrough(failures)
    test_managed_defaults_domain_matches_per_key_reads(failures)
    test_live_socket_merges_user_settings_into_hooks(failures)
    test_live_socket_merges_inline_settings_form(failures)
    test_live_socket_repeated_settings_user_value_wins_conflict(failures)
    test_live_socket_user_nonobject_hooks_does_not_drop_cmux_hooks(failures)
    test_live_socket_preserves_genuine_user_hook_command(failures)
    test_live_socket_invalid_settings_warns_and_falls_back(failures)
    test_live_socket_merges_settings_file_form(failures)
    test_restore_record_keeps_user_settings_after_merge(failures)
    test_restore_record_settings_survive_a_different_restore_directory(failures)
    test_live_socket_empty_settings_warns_instead_of_silent_drop(failures)
    test_large_settings_argument_is_rejected_without_hanging(failures)
    test_multibyte_settings_argument_uses_byte_limit(failures)
    test_large_settings_file_is_merged_without_argv_growth(failures)
    test_settings_artifact_survives_tmpdir_purge(failures)
    test_settings_cache_rejects_symlinked_directory(failures)
    test_plain_claude_launch_argv_has_no_empty_argument(failures)
    test_command_like_invocations_bypass_hook_injection(failures)
    test_hidden_attach_subcommand_bypasses_hook_injection(failures)
    test_discovered_subcommands_and_aliases_pass_through(failures)
    test_subcommand_discovery_cache_and_binary_identity(failures)
    test_subcommand_cache_expires_for_unchanged_launchers(failures)
    test_subcommand_help_failure_falls_back_and_is_cached(failures)
    test_explicit_prompt_modes_skip_subcommand_discovery(failures)
    test_headless_detection_ignores_option_values(failures)
    test_subcommand_help_cancellation_cleans_up_children(failures)
    test_passthrough_flags_bypass_hook_injection(failures)
    test_live_socket_attaches_cmux_cua_when_available(failures)
    test_computer_use_wrapper_is_a_pure_proxy(failures)
    test_computer_use_skips_without_daemon_credential(failures)
    test_computer_use_reads_private_daemon_credential_file(failures)
    test_computer_use_auth_token_reaches_mcp_child(failures)
    test_computer_use_skipped_attachment_does_not_load_credential(failures)
    test_computer_use_probe_uses_absolute_system_helpers(failures)
    test_computer_use_driver_does_not_require_external_runtime_auth(failures)
    test_computer_use_rejects_external_client_override(failures)
    test_computer_use_ignores_legacy_bundled_client(failures)
    test_computer_use_uses_app_exported_client_path(failures)
    test_computer_use_driver_skipped_for_strict_mcp_config(failures)
    test_computer_use_driver_skipped_when_disabled(failures)
    test_computer_use_driver_skipped_when_no_driver_available(failures)
    test_hooks_disabled_is_fully_inert_for_computer_use(failures)
    test_hooks_disabled_clears_stale_computer_use_auth(failures)
    test_stale_socket_fails_closed_for_computer_use(failures)
    test_computer_use_skipped_under_managed_sideload_policy(failures)
    test_computer_use_rejects_group_writable_ancestor(failures)
    test_computer_use_rejects_group_writable_override(failures)
    test_agents_subcommand_removes_cmux_terminal_fingerprint(failures)
    test_hooks_disabled_preserves_cmux_terminal_env_for_custom_hooks(failures)
    test_live_socket_preserves_third_party_claude_auth_for_fresh_launch(failures)
    test_hooks_disabled_clears_stale_auth_selection_before_passthrough(failures)
    test_live_socket_normalizes_subrouter_claude_config_dir(failures)
    test_live_socket_resume_self_heals_mismatched_claude_config_dir(failures)
    test_live_socket_resume_self_heals_bare_legacy_subrouter_config_dir(failures)
    test_stale_socket_resume_self_heals_mismatched_claude_config_dir(failures)
    test_stale_socket_resume_self_heals_after_value_option(failures)
    test_plain_terminal_resume_does_not_self_heal_mismatched_claude_config_dir(failures)
    test_live_socket_resume_after_unlisted_value_option_does_not_inject_session_id(failures)
    test_live_socket_resume_after_prompt_text_does_not_inject_session_id(failures)
    test_live_socket_resume_self_heals_nested_claude_transcript_config_dir(failures)
    test_live_socket_resume_keeps_correct_claude_config_dir(failures)
    test_live_socket_resume_self_heal_ignores_prompt_text_after_double_dash(failures)
    test_live_socket_preserves_claude_auth_for_resume_launch(failures)
    test_live_socket_preserves_only_listed_claude_auth_keys(failures)
    test_live_socket_auto_preserves_vertex_auth_when_truthy(failures)
    test_live_socket_auto_preserves_bedrock_auth_when_truthy(failures)
    test_live_socket_does_not_auto_preserve_when_all_backends_are_falsy(failures)
    test_live_socket_preserves_plain_anthropic_model_on_default_path(failures)
    test_live_socket_strips_backend_qualified_model_on_default_path(failures)
    test_live_socket_auto_preserve_accepts_all_documented_truthy_variants(failures)
    test_live_socket_explicit_key_list_is_additive_to_vertex_auto_preserve(failures)
    test_live_socket_enforces_heap_cap_for_space_separated_flag(failures)
    test_live_socket_tmpdir_failure_keeps_node_options_injection(failures)
    test_live_socket_native_claude_skips_node_options_injection(failures)
    test_live_socket_preserves_explicit_bypass_availability_flag(failures)
    test_live_socket_stale_mktemp_literal_does_not_warn(failures)
    test_missing_socket_skips_hook_injection(failures)
    test_disabled_integration_skips_hook_injection(failures)
    test_headless_child_of_live_session_skips_hook_injection(failures)
    test_headless_without_live_parent_keeps_hook_injection(failures)
    test_stale_socket_skips_hook_injection(failures)
    test_app_owned_stale_socket_resume_injects_hooks_and_consumes_marker(failures)
    test_restore_marker_without_valid_resume_id_still_requires_live_socket(failures)
    test_mismatched_restore_tokens_still_require_live_socket(failures)

    if failures:
        print("FAIL: claude wrapper regression checks failed")
        for failure in failures:
            print(f"- {failure}")
        return 1

    print("PASS: claude wrapper restores child NODE_OPTIONS while injecting supported hooks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
