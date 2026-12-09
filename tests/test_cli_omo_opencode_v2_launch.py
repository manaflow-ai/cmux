#!/usr/bin/env python3
"""
Regression test: `cmux omo` omits the removed top-level `--port` flag when
OpenCode reports major version 2+, keeps `--port` on OpenCode 1 or an unknown
version, preserves a user's own `--port`, and bounds `--version` output
collection even when a descendant keeps stdout open with partial UTF-8 bytes.
https://github.com/manaflow-ai/cmux/issues/74559
"""

from __future__ import annotations

import os
import signal
import subprocess
import tempfile
import time
from pathlib import Path

from claude_teams_test_utils import resolve_cmux_cli


def make_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(0o755)


def make_isolated_env(root: Path, fake_bin: Path, extra: dict[str, str] | None = None) -> dict[str, str]:
    plugin_dir = root / ".config" / "opencode" / "node_modules" / "oh-my-openagent"
    plugin_dir.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    env["HOME"] = str(root)
    env["CFFIXED_USER_HOME"] = str(root)
    env["PATH"] = f"{fake_bin}:/usr/bin:/bin"
    env["CMUX_CLI_SENTRY_DISABLED"] = "1"
    env["CMUX_SOCKET_PATH"] = str(root / "missing.sock")
    if extra:
        env.update(extra)
    return env


def run_omo_case(
    cli_path: str,
    opencode_script: str,
    omo_args: list[str],
    *,
    timeout: float = 15,
    extra_env: dict[str, str] | None = None,
) -> tuple[subprocess.CompletedProcess[str], list[str], Path, float]:
    td = tempfile.TemporaryDirectory(prefix="cmux-omo-v2-")
    root = Path(td.name)
    try:
        fake_bin = root / "bin"
        fake_bin.mkdir()
        args_log = root / "args.log"
        make_executable(fake_bin / "opencode", opencode_script)
        env = make_isolated_env(
            root,
            fake_bin,
            {"ARGS_LOG": str(args_log), **(extra_env or {})},
        )
        started = time.monotonic()
        proc = subprocess.run(
            [cli_path, "omo", *omo_args],
            capture_output=True,
            text=True,
            check=False,
            env=env,
            timeout=timeout,
        )
        elapsed = time.monotonic() - started
        recorded = args_log.read_text(encoding="utf-8").splitlines() if args_log.exists() else []
        return proc, recorded, root, elapsed
    finally:
        # Clean up any recorded background pipe holder before removing temp dir.
        holder_pid_file = root / "holder.pid"
        if holder_pid_file.exists():
            try:
                pid = int(holder_pid_file.read_text(encoding="utf-8").strip())
                os.kill(pid, signal.SIGKILL)
            except (ValueError, ProcessLookupError, PermissionError):
                pass
        td.cleanup()


def check_v2_omits_port(cli_path: str, failures: list[str]) -> None:
    script = """#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "--version" ]]; then
  printf '2.4.4\\n'
  exit 0
fi
printf '%s\\n' "$@" > "$ARGS_LOG"
"""
    proc, args, _, _ = run_omo_case(cli_path, script, ["models"])
    if proc.returncode != 0 or args != ["models"]:
        failures.append(f"OpenCode 2 should omit --port; exit={proc.returncode} args={args!r} stderr={proc.stderr.strip()!r}")


def check_v1_keeps_port(cli_path: str, failures: list[str]) -> None:
    script = """#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "--version" ]]; then
  printf 'opencode 1.14.20\\n'
  exit 0
fi
printf '%s\\n' "$@" > "$ARGS_LOG"
"""
    proc, args, _, _ = run_omo_case(cli_path, script, ["models"])
    if proc.returncode != 0 or len(args) != 3 or args[0] != "models" or args[1] != "--port" or not args[2].isdigit():
        failures.append(f"OpenCode 1 should append --port <port>; exit={proc.returncode} args={args!r} stderr={proc.stderr.strip()!r}")


def check_unknown_version_keeps_port(cli_path: str, failures: list[str]) -> None:
    script = """#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "--version" ]]; then
  exit 1
fi
printf '%s\\n' "$@" > "$ARGS_LOG"
"""
    proc, args, _, _ = run_omo_case(cli_path, script, ["models"])
    if proc.returncode != 0 or len(args) != 3 or args[0] != "models" or args[1] != "--port" or not args[2].isdigit():
        failures.append(f"Unknown OpenCode version should keep --port <port>; exit={proc.returncode} args={args!r} stderr={proc.stderr.strip()!r}")


def check_explicit_port_skips_probe_and_passes_through(cli_path: str, failures: list[str]) -> None:
    with tempfile.TemporaryDirectory(prefix="cmux-omo-explicit-port-") as td:
        probe_log = Path(td) / "probe.log"
        script = f"""#!/usr/bin/env bash
set -euo pipefail
if [[ "${{1:-}}" == "--version" ]]; then
  printf 'probed\\n' > {str(probe_log)!r}
  printf '2.4.4\\n'
  exit 0
fi
printf '%s\\n' "$@" > "$ARGS_LOG"
"""
        proc, args, _, _ = run_omo_case(cli_path, script, ["--port", "19777", "models"])
        if proc.returncode != 0 or args != ["--port", "19777", "models"]:
            failures.append(f"User --port should pass through untouched; exit={proc.returncode} args={args!r}")
        if probe_log.exists():
            failures.append("`cmux omo` probed `opencode --version` even though the user already passed `--port`")


def check_bounded_probe_with_open_descendant_and_partial_utf8(cli_path: str, failures: list[str]) -> None:
    script = """#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "--version" ]]; then
  # Write a valid v2 version followed by an incomplete 2-byte UTF-8 lead byte
  # (0xC3 = octal 303), then leave a descendant holding stdout open past the
  # grace period.
  printf '2.4.4 \\303'
  (
    trap '' TERM
    exec sleep 10 </dev/null 2>/dev/null
  ) &
  printf '%s\\n' "$!" > "$(dirname "$ARGS_LOG")/holder.pid"
  exit 0
fi
printf '%s\\n' "$@" > "$ARGS_LOG"
"""
    proc, args, _, elapsed = run_omo_case(cli_path, script, ["models"], timeout=8)
    if proc.returncode != 0 or args != ["models"]:
        failures.append(
            "Bounded probe with descendant and truncated UTF-8 should still detect OpenCode 2; "
            f"exit={proc.returncode} elapsed={elapsed:.2f}s args={args!r} stderr={proc.stderr.strip()!r}"
        )
    elif elapsed >= 6.0:
        failures.append(f"Bounded probe waited too long for descendant holding stdout open: {elapsed:.2f}s")


def main() -> int:
    try:
        cli_path = resolve_cmux_cli()
    except Exception as exc:
        print(f"FAIL: {exc}")
        return 1

    failures: list[str] = []
    check_v2_omits_port(cli_path, failures)
    check_v1_keeps_port(cli_path, failures)
    check_unknown_version_keeps_port(cli_path, failures)
    check_explicit_port_skips_probe_and_passes_through(cli_path, failures)
    check_bounded_probe_with_open_descendant_and_partial_utf8(cli_path, failures)

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}")
        return 1
    print("PASS: cmux omo handles OpenCode 2 launch arguments and bounded version probing")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
