#!/usr/bin/env python3
"""
Regression for issue #2448:
shell integrations should dispatch `claude` through cmux's wrapper even when
GHOSTTY_BIN_DIR is unset and PATH later prefers another binary.
"""

from __future__ import annotations

import concurrent.futures
import os
import shutil
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SOURCE_SHELL_DIR = ROOT / "Resources" / "shell-integration"


def write_executable(path: Path, contents: str) -> None:
    path.write_text(contents, encoding="utf-8")
    path.chmod(0o755)


def read_lines(path: Path) -> list[str]:
    if not path.exists():
        return []
    return [line.rstrip("\n") for line in path.read_text(encoding="utf-8").splitlines()]


def prepare_bundle(tmp: Path) -> tuple[Path, Path]:
    shell_dir = tmp / "bundle" / "Resources" / "shell-integration"
    bin_dir = tmp / "bundle" / "Resources" / "bin"
    shell_dir.mkdir(parents=True, exist_ok=True)
    bin_dir.mkdir(parents=True, exist_ok=True)

    for name in (".zshenv", ".zprofile", ".zshrc", "cmux-zsh-integration.zsh", "cmux-bash-integration.bash"):
        shutil.copy2(SOURCE_SHELL_DIR / name, shell_dir / name)
    (shell_dir / "fish").mkdir(parents=True, exist_ok=True)
    shutil.copy2(SOURCE_SHELL_DIR / "fish" / "config.fish", shell_dir / "fish" / "config.fish")

    return shell_dir, bin_dir


def run_zsh(shell_dir: Path, real_bin: Path, log_path: Path) -> tuple[int, str, list[str]]:
    home = shell_dir.parent.parent.parent / "home"
    orig = shell_dir.parent.parent.parent / "orig-zdotdir"
    home.mkdir(parents=True, exist_ok=True)
    orig.mkdir(parents=True, exist_ok=True)

    for filename in (".zshenv", ".zprofile", ".zshrc"):
        (orig / filename).write_text("", encoding="utf-8")

    env = dict(os.environ)
    env["HOME"] = str(home)
    env["ZDOTDIR"] = str(shell_dir)
    env["CMUX_ZSH_ZDOTDIR"] = str(orig)
    env["CMUX_SHELL_INTEGRATION"] = "1"
    env["CMUX_SHELL_INTEGRATION_DIR"] = str(shell_dir)
    env["CMUX_LOAD_GHOSTTY_ZSH_INTEGRATION"] = "0"
    env["CMUX_TEST_LOG"] = str(log_path)
    env["CMUX_TEST_REAL_BIN"] = str(real_bin)
    env["PATH"] = f"{real_bin}:/usr/bin:/bin"
    env.pop("GHOSTTY_BIN_DIR", None)

    result = subprocess.run(
        ["zsh", "-d", "-i", "-c", 'PATH="$CMUX_TEST_REAL_BIN:$PATH"; claude zsh-case'],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    combined = ((result.stdout or "") + (result.stderr or "")).strip()
    return result.returncode, combined, read_lines(log_path)


def run_zsh_with_alias(shell_dir: Path, real_bin: Path, log_path: Path) -> tuple[int, str, list[str]]:
    env = dict(os.environ)
    env["CMUX_SHELL_INTEGRATION_DIR"] = str(shell_dir)
    env["CMUX_TEST_LOG"] = str(log_path)
    env["CMUX_TEST_REAL_BIN"] = str(real_bin)
    env["PATH"] = f"{real_bin}:/usr/bin:/bin"
    env.pop("GHOSTTY_BIN_DIR", None)

    result = subprocess.run(
        [
            "zsh",
            "-fic",
            f'alias claude="echo alias"; source "{shell_dir / "cmux-zsh-integration.zsh"}"; '
            'PATH="$CMUX_TEST_REAL_BIN:$PATH"; claude zsh-alias-case',
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    combined = ((result.stdout or "") + (result.stderr or "")).strip()
    return result.returncode, combined, read_lines(log_path)


def run_zsh_with_late_user_function(shell_dir: Path, real_bin: Path, log_path: Path) -> tuple[int, str, list[str]]:
    env = dict(os.environ)
    env["CMUX_SHELL_INTEGRATION_DIR"] = str(shell_dir)
    env["CMUX_TEST_LOG"] = str(log_path)
    env["CMUX_TEST_REAL_BIN"] = str(real_bin)
    env["PATH"] = f"{real_bin}:/usr/bin:/bin"
    env.pop("GHOSTTY_BIN_DIR", None)

    result = subprocess.run(
        [
            "zsh",
            "-fic",
            f'source "{shell_dir / "cmux-zsh-integration.zsh"}"; '
            'claude() { "$CMUX_TEST_REAL_BIN/user-claude-function" "$@"; }; '
            '_cmux_fix_path; PATH="$CMUX_TEST_REAL_BIN:$PATH"; claude zsh-late-function-case',
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    combined = ((result.stdout or "") + (result.stderr or "")).strip()
    return result.returncode, combined, read_lines(log_path)


def run_bash(shell_dir: Path, real_bin: Path, log_path: Path) -> tuple[int, str, list[str]]:
    env = dict(os.environ)
    env["CMUX_SHELL_INTEGRATION_DIR"] = str(shell_dir)
    env["CMUX_TEST_LOG"] = str(log_path)
    env["CMUX_TEST_REAL_BIN"] = str(real_bin)
    env["PATH"] = f"{real_bin}:/usr/bin:/bin"
    env.pop("GHOSTTY_BIN_DIR", None)

    result = subprocess.run(
        [
            "bash",
            "--noprofile",
            "--norc",
            "-c",
            f'source "{shell_dir / "cmux-bash-integration.bash"}"; PATH="$CMUX_TEST_REAL_BIN:$PATH"; claude bash-case',
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    combined = ((result.stdout or "") + (result.stderr or "")).strip()
    return result.returncode, combined, read_lines(log_path)


def run_bash_with_alias(shell_dir: Path, real_bin: Path, log_path: Path) -> tuple[int, str, list[str]]:
    env = dict(os.environ)
    env["CMUX_SHELL_INTEGRATION_DIR"] = str(shell_dir)
    env["CMUX_TEST_LOG"] = str(log_path)
    env["CMUX_TEST_REAL_BIN"] = str(real_bin)
    env["PATH"] = f"{real_bin}:/usr/bin:/bin"
    env.pop("GHOSTTY_BIN_DIR", None)

    result = subprocess.run(
        [
            "bash",
            "--noprofile",
            "--norc",
            "-ic",
            f'alias claude="$CMUX_TEST_REAL_BIN/user-claude"\n'
            f'source "{shell_dir / "cmux-bash-integration.bash"}"\n'
            'PATH="$CMUX_TEST_REAL_BIN:$PATH"; claude bash-alias-case',
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    combined = ((result.stdout or "") + (result.stderr or "")).strip()
    return result.returncode, combined, read_lines(log_path)


def run_bash_with_function(shell_dir: Path, real_bin: Path, log_path: Path) -> tuple[int, str, list[str]]:
    env = dict(os.environ)
    env["CMUX_SHELL_INTEGRATION_DIR"] = str(shell_dir)
    env["CMUX_TEST_LOG"] = str(log_path)
    env["CMUX_TEST_REAL_BIN"] = str(real_bin)
    env["PATH"] = f"{real_bin}:/usr/bin:/bin"
    env.pop("GHOSTTY_BIN_DIR", None)

    result = subprocess.run(
        [
            "bash",
            "--noprofile",
            "--norc",
            "-ic",
            f'claude() {{ "$CMUX_TEST_REAL_BIN/user-claude-function" "$@"; }}; '
            f'source "{shell_dir / "cmux-bash-integration.bash"}"; '
            'PATH="$CMUX_TEST_REAL_BIN:$PATH"; claude bash-function-case',
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    combined = ((result.stdout or "") + (result.stderr or "")).strip()
    return result.returncode, combined, read_lines(log_path)


def run_zsh_with_stale_original_wrapper(
    shell_dir: Path,
    real_bin: Path,
    old_wrapper: Path,
    current_cli: Path,
    log_path: Path,
) -> tuple[int, str, list[str]]:
    env = dict(os.environ)
    env["CMUX_SHELL_INTEGRATION_DIR"] = str(shell_dir)
    env["CMUX_TEST_LOG"] = str(log_path)
    env["CMUX_TEST_REAL_BIN"] = str(real_bin)
    env["CMUX_TEST_OLD_WRAPPER"] = str(old_wrapper)
    env["CMUX_BUNDLED_CLI_PATH"] = str(current_cli)
    env["PATH"] = f"{real_bin}:/usr/bin:/bin"
    env.pop("GHOSTTY_BIN_DIR", None)

    result = subprocess.run(
        [
            "zsh",
            "-fic",
            f'source "{shell_dir / "cmux-zsh-integration.zsh"}"; '
            'rm -f "$CMUX_TEST_OLD_WRAPPER"; '
            'PATH="$CMUX_TEST_REAL_BIN:$PATH"; claude zsh-stale-wrapper-case',
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    combined = ((result.stdout or "") + (result.stderr or "")).strip()
    return result.returncode, combined, read_lines(log_path)


def run_bash_with_stale_original_wrapper(
    shell_dir: Path,
    real_bin: Path,
    old_wrapper: Path,
    current_cli: Path,
    log_path: Path,
) -> tuple[int, str, list[str]]:
    env = dict(os.environ)
    env["CMUX_SHELL_INTEGRATION_DIR"] = str(shell_dir)
    env["CMUX_TEST_LOG"] = str(log_path)
    env["CMUX_TEST_REAL_BIN"] = str(real_bin)
    env["CMUX_TEST_OLD_WRAPPER"] = str(old_wrapper)
    env["CMUX_BUNDLED_CLI_PATH"] = str(current_cli)
    env["PATH"] = f"{real_bin}:/usr/bin:/bin"
    env.pop("GHOSTTY_BIN_DIR", None)

    result = subprocess.run(
        [
            "bash",
            "--noprofile",
            "--norc",
            "-c",
            f'source "{shell_dir / "cmux-bash-integration.bash"}"; '
            'rm -f "$CMUX_TEST_OLD_WRAPPER"; '
            'PATH="$CMUX_TEST_REAL_BIN:$PATH"; claude bash-stale-wrapper-case',
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    combined = ((result.stdout or "") + (result.stderr or "")).strip()
    return result.returncode, combined, read_lines(log_path)


def run_fish_with_stale_original_wrapper(
    shell_dir: Path,
    real_bin: Path,
    old_wrapper: Path,
    current_cli: Path,
    log_path: Path,
) -> tuple[int, str, list[str]]:
    fish = shutil.which("fish")
    if fish is None:
        return 0, "fish not installed; skipped", ["skip:fish-not-installed"]

    env = dict(os.environ)
    env["CMUX_SHELL_INTEGRATION_DIR"] = str(shell_dir)
    env["CMUX_TEST_LOG"] = str(log_path)
    env["CMUX_TEST_REAL_BIN"] = str(real_bin)
    env["CMUX_TEST_OLD_WRAPPER"] = str(old_wrapper)
    env["CMUX_BUNDLED_CLI_PATH"] = str(current_cli)
    env["PATH"] = f"{real_bin}:/usr/bin:/bin"
    env.pop("GHOSTTY_BIN_DIR", None)

    result = subprocess.run(
        [
            fish,
            "--no-config",
            "-c",
            f'source "{shell_dir / "fish" / "config.fish"}"; '
            'rm -f "$CMUX_TEST_OLD_WRAPPER"; '
            'set -gx PATH "$CMUX_TEST_REAL_BIN" $PATH; claude fish-stale-wrapper-case',
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    combined = ((result.stdout or "") + (result.stderr or "")).strip()
    return result.returncode, combined, read_lines(log_path)


def main() -> int:
    failures: list[str] = []

    with tempfile.TemporaryDirectory(prefix="cmux-issue-2448-") as td:
        tmp = Path(td)
        shell_dir, bundle_bin = prepare_bundle(tmp)
        real_bin = tmp / "real-bin"
        real_bin.mkdir(parents=True, exist_ok=True)
        current_bin = tmp / "current-bin"
        current_bin.mkdir(parents=True, exist_ok=True)

        write_executable(
            bundle_bin / "cmux-claude-wrapper",
            """#!/bin/sh
set -eu
printf 'wrapper:%s\n' "$*" >> "$CMUX_TEST_LOG"
""",
        )
        write_executable(
            real_bin / "claude",
            """#!/bin/sh
set -eu
printf 'real:%s\n' "$*" >> "$CMUX_TEST_LOG"
""",
        )
        write_executable(
            real_bin / "user-claude",
            """#!/bin/sh
set -eu
printf 'user-alias:%s\n' "$*" >> "$CMUX_TEST_LOG"
""",
        )
        write_executable(
            real_bin / "user-claude-function",
            """#!/bin/sh
set -eu
printf 'user-function:%s\n' "$*" >> "$CMUX_TEST_LOG"
""",
        )
        write_executable(
            current_bin / "cmux",
            """#!/bin/sh
set -eu
printf 'cmux-cli:%s\n' "$*" >> "$CMUX_TEST_LOG"
""",
        )
        write_executable(
            current_bin / "cmux-claude-wrapper",
            """#!/bin/sh
set -eu
printf 'current-wrapper:%s\n' "$*" >> "$CMUX_TEST_LOG"
""",
        )

        wrapper_script = """#!/bin/sh
set -eu
printf 'wrapper:%s\n' "$*" >> "$CMUX_TEST_LOG"
"""

        def _make_stale_bundle(tag: str) -> tuple[Path, Path]:
            sub = tmp / f"stale-{tag}"
            sub.mkdir(parents=True, exist_ok=True)
            s_dir, s_bin = prepare_bundle(sub)
            write_executable(s_bin / "cmux-claude-wrapper", wrapper_script)
            return s_dir, s_bin / "cmux-claude-wrapper"

        zsh_stale_dir, zsh_stale_wrapper = _make_stale_bundle("zsh")
        bash_stale_dir, bash_stale_wrapper = _make_stale_bundle("bash")
        fish_stale_dir, fish_stale_wrapper = _make_stale_bundle("fish")

        cases = [
            ("zsh", "expected wrapper dispatch", ["wrapper:zsh-case"], lambda: run_zsh(shell_dir, real_bin, tmp / "zsh.log")),
            ("bash", "expected wrapper dispatch", ["wrapper:bash-case"], lambda: run_bash(shell_dir, real_bin, tmp / "bash.log")),
            (
                "zsh alias case",
                "expected wrapper dispatch",
                ["wrapper:zsh-alias-case"],
                lambda: run_zsh_with_alias(shell_dir, real_bin, tmp / "zsh-alias.log"),
            ),
            (
                "zsh late function case",
                "expected wrapper dispatch",
                ["wrapper:zsh-late-function-case"],
                lambda: run_zsh_with_late_user_function(shell_dir, real_bin, tmp / "zsh-late-function.log"),
            ),
            (
                "bash alias case",
                "should preserve user alias",
                ["user-alias:bash-alias-case"],
                lambda: run_bash_with_alias(shell_dir, real_bin, tmp / "bash-alias.log"),
            ),
            (
                "bash function case",
                "should preserve user function",
                ["user-function:bash-function-case"],
                lambda: run_bash_with_function(shell_dir, real_bin, tmp / "bash-function.log"),
            ),
            (
                "zsh stale wrapper case",
                "expected current wrapper dispatch",
                ["current-wrapper:zsh-stale-wrapper-case"],
                lambda: run_zsh_with_stale_original_wrapper(
                    zsh_stale_dir, real_bin, zsh_stale_wrapper, current_bin / "cmux", tmp / "zsh-stale-wrapper.log"
                ),
            ),
            (
                "bash stale wrapper case",
                "expected current wrapper dispatch",
                ["current-wrapper:bash-stale-wrapper-case"],
                lambda: run_bash_with_stale_original_wrapper(
                    bash_stale_dir, real_bin, bash_stale_wrapper, current_bin / "cmux", tmp / "bash-stale-wrapper.log"
                ),
            ),
            (
                "fish stale wrapper case",
                "expected current wrapper dispatch",
                ["current-wrapper:fish-stale-wrapper-case"],
                lambda: run_fish_with_stale_original_wrapper(
                    fish_stale_dir, real_bin, fish_stale_wrapper, current_bin / "cmux", tmp / "fish-stale-wrapper.log"
                ),
            ),
        ]

        with concurrent.futures.ThreadPoolExecutor(max_workers=min(len(cases), os.cpu_count() or 4)) as pool:
            results = list(pool.map(lambda item: item[3](), cases))

        for (label, desc, expected, _), (rc, output, lines) in zip(cases, results):
            if label == "fish stale wrapper case" and lines == ["skip:fish-not-installed"]:
                print("SKIP: fish is not installed; fish stale-wrapper dispatch was not exercised")
            elif rc != 0:
                failures.append(f"{label} exited non-zero rc={rc}: {output}")
            elif lines != expected:
                failures.append(f"{label} {desc}, saw {lines!r}")

    if failures:
        print("FAIL: shell integration did not keep claude on the cmux wrapper")
        for failure in failures:
            print(f"- {failure}")
        return 1

    print("PASS: zsh, bash, and fish integrations dispatch claude through the cmux wrapper")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
