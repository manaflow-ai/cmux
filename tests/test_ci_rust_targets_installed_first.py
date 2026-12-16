#!/usr/bin/env python3
"""Build scripts add a Rust target only when it is missing.

`rustup target add` syncs the channel manifest from static.rust-lang.org on
every call, even when the toolchain and the target's rust-std are already
installed. A build step on a fleet machine with everything on disk failed on
exactly that: "info: syncing channel updates for 1.95.0-aarch64-apple-darwin /
error: could not download file from
'https://static.rust-lang.org/dist/channel-rust-1.95.0.toml' ... Operation timed
out". scripts/lib/rust-targets.sh's ensure_rust_targets reads
`rustup target list --installed` first, adds only the missing targets, and
retries the add a bounded number of times.

This guard fails when a tracked script under scripts/ runs `rustup target add`
itself instead of calling ensure_rust_targets. Comments and quoted text (an
error message that tells a person what to run) do not count.

Usage: python3 tests/test_ci_rust_targets_installed_first.py
"""
from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HELPER = "scripts/lib/rust-targets.sh"
SCRIPT_SUFFIXES = (".sh", ".bash", ".py", ".mjs", ".js", ".ts")
# `rustup target add`, with any flags or a `+toolchain` between the words.
SHELL_ADD = re.compile(r"\brustup(?:\s+(?:\+|-)\S*)*\s+target(?:\s+-\S*)*\s+add\b")
# A command string that starts with it: `bash -c "rustup target add x"`.
STRING_ADD = re.compile(r"^\s*(?:\S*/)?" + SHELL_ADD.pattern.removeprefix(r"\b"))
# The same as a Python or JavaScript argv list: "rustup", "target", "add", flags allowed between.
ARGV_ADD = re.compile(r"[\"'](?:\S*/)?rustup[\"']\s*,\s*(?:[\"'][+-][^\"']*[\"']\s*,\s*)*[\"']target[\"']\s*,\s*"
                      r"(?:[\"']-[^\"']*[\"']\s*,\s*)*[\"']add[\"']")
QUOTED = re.compile(r"\"((?:\\.|[^\"\\])*)\"|'([^']*)'")


def tracked_scripts() -> list[str]:
    names = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "scripts"], check=True,
                           capture_output=True, text=True).stdout.split("\0")
    return sorted(name for name in names if name.endswith(SCRIPT_SUFFIXES) and name != HELPER)


def logical_lines(text: str) -> list[tuple[int, str]]:
    """(first line number, text) with backslash-continued lines joined."""
    joined: list[tuple[int, str]] = []
    pending: tuple[int, str] | None = None
    for number, line in enumerate(text.splitlines(), start=1):
        if pending is not None:
            number, line = pending[0], pending[1] + " " + line.lstrip()
        if line.endswith("\\"):
            pending = (number, line[:-1])
            continue
        pending = None
        joined.append((number, line))
    if pending is not None:
        joined.append(pending)
    return joined


def unguarded_target_adds(text: str) -> list[int]:
    """Line numbers in TEXT that run `rustup target add` directly.

    A quoted single word ("rustup") is a command word, so its quotes are dropped. A quoted phrase is
    prose (an error message telling a person what to run) unless it starts with the command itself.
    """
    found = []
    for number, line in logical_lines(text):
        code = line.lstrip()
        if code.startswith(("#", "//")):
            continue
        if ARGV_ADD.search(code):
            found.append(number)
            continue
        phrases: list[str] = []

        def unquote(match: re.Match[str]) -> str:
            body = match.group(1) if match.group(1) is not None else match.group(2)
            if re.search(r"\s", body):
                phrases.append(body)
                return " _ "
            return body

        bare = QUOTED.sub(unquote, code)
        if SHELL_ADD.search(bare) or any(STRING_ADD.search(phrase) for phrase in phrases):
            found.append(number)
    return found


NIGHTLY_STEPS = "scripts/ci/nightly-steps/"
SHELL_TOOLCHAIN_INSTALL = re.compile(r"^\s*(?:if\s+!\s+)?(?:\S*/)?rustup\s+toolchain\s+install\b")


def direct_toolchain_installs(text: str) -> list[int]:
    """Line numbers in TEXT whose command runs `rustup toolchain install` (not prose, not a comment)."""
    return [number for number, line in logical_lines(text)
            if not line.lstrip().startswith("#") and SHELL_TOOLCHAIN_INSTALL.search(line)]


class RustTargetsInstalledFirst(unittest.TestCase):
    def test_cmux_next_sidebar_target_uses_setup_rustup_path(self) -> None:
        workflow = (ROOT / ".github/workflows/cmux-next.yml").read_text(encoding="utf-8")
        self.assertIn('"$CMUX_TUI_RUSTUP" target add aarch64-apple-darwin', workflow)

    def test_nightly_steps_install_the_toolchain_through_the_helper(self) -> None:
        """The nightly's steps run on fleet Macs that already hold the pinned toolchain; a direct
        `rustup toolchain install` still syncs the manifest and failed the nightly on a network blip
        (run 43180668014). ensure_rust_toolchain reads the local list first and retries."""
        offenders = []
        for name in tracked_scripts():
            # install-rust-ci.sh runs in nightly-next-one's "Install compilation dependencies" (run 46427683224).
            if not name.startswith(NIGHTLY_STEPS) and name != "scripts/install-rust-ci.sh":
                continue
            text = (ROOT / name).read_text(encoding="utf-8")
            offenders += [f"{name}:{line}" for line in direct_toolchain_installs(text)]
        self.assertEqual(offenders, [], f"source {HELPER} and call ensure_rust_toolchain instead")
        self.assertEqual(direct_toolchain_installs('rustup toolchain install "$t" --profile minimal'), [1])
        self.assertEqual(direct_toolchain_installs('if ! rustup toolchain install "$t"; then'), [1])
        self.assertEqual(direct_toolchain_installs('ensure_rust_toolchain "$t" --profile minimal'), [])
        self.assertEqual(direct_toolchain_installs('echo "run: rustup toolchain install 1.95"'), [])


    def test_scripts_use_the_helper(self) -> None:
        offenders = []
        for name in tracked_scripts():
            try:
                text = (ROOT / name).read_text(encoding="utf-8")
            except (OSError, UnicodeError):
                continue
            offenders += [f"{name}:{line}" for line in unguarded_target_adds(text)]
        self.assertEqual(
            offenders, [],
            "these scripts run `rustup target add` directly, which reaches static.rust-lang.org even when "
            f"the target is installed; source {HELPER} and call ensure_rust_targets instead",
        )

    def test_the_helper_exists_and_reads_the_installed_list(self) -> None:
        text = (ROOT / HELPER).read_text(encoding="utf-8")
        self.assertIn("ensure_rust_targets()", text)
        self.assertIn("--installed", text)

    def test_detection(self) -> None:
        flagged = [
            'rustup target add aarch64-apple-darwin',
            '(cd "$dir" && rustup target add "${targets[@]}")',
            'rustup +1.95.0 target add x86_64-apple-darwin',
            '  rustup target add --toolchain "$t" "$x" >/dev/null',
            'subprocess.run(["rustup", "target", "add", target], check=True)',
            'subprocess.run(["rustup", "+1.95.0", "target", "add", t])',
            '"rustup" target add x86_64-apple-darwin',
            'rustup --verbose target add x86_64-apple-darwin',
            '/usr/local/bin/rustup target add x86_64-apple-darwin',
            'bash -c "rustup target add x86_64-apple-darwin"',
            'rustup \\\n  target add \\\n  x86_64-apple-darwin',
        ]
        allowed = [
            '# rustup target add aarch64-apple-darwin',
            'die "no compiler_builtins rlib for $target (rustup target add $target)"',
            "echo 'run: rustup target add x86_64-apple-darwin'",
            'ensure_rust_targets aarch64-apple-darwin',
            'rustup target list --installed',
        ]
        for line in flagged:
            with self.subTest(line=line):
                self.assertEqual(unguarded_target_adds(line), [1])
        for line in allowed:
            with self.subTest(line=line):
                self.assertEqual(unguarded_target_adds(line), [])



class ReadOnlyPinnedRust(unittest.TestCase):
    def test_complete_toolchain_needs_no_writes_but_missing_target_falls_back(self) -> None:
        import os
        import tempfile

        action = (ROOT / ".github/actions/setup-cmux-tui-rust/action.yml").read_text()
        body = action.split("        \"$python_cmd\" <<'PY'\n", 1)[1].split("\n        PY\n", 1)[0]
        import textwrap
        prefix = (
            "import os\n"
            "native_access = os.access\n"
            "os.access = lambda path, mode: False if os.fspath(path) == os.environ['FIXTURE_SHARED_RUST'] "
            "else native_access(path, mode)\n"
        )
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            program = root / "action.py"
            program.write_text(prefix + textwrap.dedent(body))
            shared = root / "shared"
            shared.mkdir()
            pin = root / "rust-toolchain.toml"
            pin.write_text('[toolchain]\nchannel = "1.95.0"\nprofile = "minimal"\ncomponents = ["clippy", "rustfmt"]\n')
            tool = root / "tool"
            tool.write_text('#!/bin/sh\necho pinned-tool 1.95.0\n')
            tool.chmod(0o755)
            rustup = root / "rustup"
            rustup.write_text(
                '#!/bin/sh\n'
                'printf "%s %s\\n" "$RUSTUP_HOME" "$*" >> "$FIXTURE_CALLS"\n'
                'case "$*" in\n'
                ' "default") echo "1.95.0-x86_64-unknown-linux-gnu (default)" ;;\n'
                ' "which --toolchain 1.95.0 "*) echo "$FIXTURE_TOOL" ;;\n'
                ' "run 1.95.0 "*) echo pinned-tool 1.95.0 ;;\n'
                ' "component list --toolchain 1.95.0 --installed") printf "%s\\n" clippy-x86_64-unknown-linux-gnu rustfmt-x86_64-unknown-linux-gnu ;;\n'
                ' "target list --installed --toolchain 1.95.0")\n'
                '    if [ -f "$RUSTUP_HOME/.fixture-installed" ] || { [ "$RUSTUP_HOME" = "$FIXTURE_SHARED_RUST" ] && [ "$FIXTURE_HAS_TARGET" = 1 ]; }; then\n'
                '      echo x86_64-apple-darwin; fi ;;\n'
                ' "toolchain install "*) [ "$RUSTUP_HOME" != "$FIXTURE_SHARED_RUST" ] && touch "$RUSTUP_HOME/.fixture-installed" ;;\n'
                ' *) exit 99 ;;\n'
                'esac\n'
            )
            rustup.chmod(0o755)
            for have in ("1", "0"):
                with self.subTest(has_target=have):
                    runner_temp = root / f"run-{have}"
                    runner_temp.mkdir()
                    calls, env_file, path_file = (root / name for name in ("calls", "env", "path"))
                    for file in (calls, env_file, path_file):
                        file.write_text("")
                    result = subprocess.run(
                        ["python3", str(program)], cwd=root, capture_output=True, text=True,
                        env={**os.environ, "PATH": f"{root}:{os.environ['PATH']}",
                             "RUSTUP_HOME": str(shared), "FIXTURE_SHARED_RUST": str(shared),
                             "RUNNER_TEMP": str(runner_temp), "TOOLCHAIN_FILE": str(pin),
                             "CMUX_RUST_TARGETS": "x86_64-apple-darwin", "FIXTURE_HAS_TARGET": have,
                             "FIXTURE_TOOL": str(tool), "FIXTURE_CALLS": str(calls),
                             "GITHUB_ENV": str(env_file), "GITHUB_PATH": str(path_file)},
                        timeout=5,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn(f"CMUX_TUI_RUSTDOC={tool}", env_file.read_text())
                    self.assertFalse((shared / "cmux-toolchain.lock").exists())
                    if have == "1":
                        self.assertNotIn("toolchain install", calls.read_text())
                        self.assertNotIn("RUSTUP_HOME=", env_file.read_text())
                        self.assertFalse((runner_temp / "rustup-home").exists())
                    else:
                        self.assertIn(f"{runner_temp / 'rustup-home'} toolchain install 1.95.0", calls.read_text())
                        self.assertIn("RUSTUP_HOME=", env_file.read_text())


if __name__ == "__main__":
    unittest.main()
