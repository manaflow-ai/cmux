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



class PackageRustTarget(unittest.TestCase):
    def test_package_step_checks_exact_local_target_before_installing(self) -> None:
        import os
        import tempfile
        import textwrap

        target = "x86_64-apple-darwin"
        workflow = (ROOT / ".github/workflows/cmux-tui-build-package.yml").read_text()
        step = workflow.split("      - name: Install Rust target\n", 1)[1].split("\n      - name:", 1)[0]
        run = re.search(r"(?m)^        run: (.*)$", step)
        self.assertIsNotNone(run)
        if run.group(1) == "|":
            script = textwrap.dedent(re.search(r"(?m)^        run: \|\n((?: {10}[^\n]*(?:\n|$))+)", step).group(1))
        else:
            script = run.group(1).replace("$" + "{{ matrix.target }}", target)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "cmux-tui").mkdir()
            (root / "cmux-tui/rust-toolchain.toml").write_text('[toolchain]\nchannel = "1.95.0"\n')
            helper = root / HELPER
            helper.parent.mkdir(parents=True)
            helper.write_text((ROOT / HELPER).read_text())
            rustup = root / "rustup"
            rustup.write_text(
                '#!/bin/bash\nprintf "%s\\n" "$*" >> calls\n'
                'case "$*" in\n'
                '  "target list --toolchain 1.95.0 --installed")\n'
                '    printf "%s\\n" x86_64-unknown-linux-gnu\n'
                '    [[ "$HAVE_INTEL" != 1 ]] || printf "%s\\n" x86_64-apple-darwin ;;\n'
                '  "target add --toolchain 1.95.0 x86_64-apple-darwin") [[ "$HAVE_INTEL" == 0 ]] ;;\n'
                '  *) exit 92 ;;\n'
                'esac\n'
            )
            rustup.chmod(0o755)
            for have in ("1", "0"):
                with self.subTest(have=have):
                    (root / "calls").write_text("")
                    result = subprocess.run(
                        ["bash", "-c", script], cwd=root, capture_output=True, text=True,
                        env={**os.environ, "PATH": f"{root}:{os.environ['PATH']}",
                             "CMUX_RUST_PACKAGE_TARGET": target, "HAVE_INTEL": have,
                             "RUSTUP_TOOLCHAIN": "unrelated-1.97.0", "RUST_TARGETS_ATTEMPTS": "1"},
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    expected = ["target list --toolchain 1.95.0 --installed"]
                    if have == "0":
                        expected.append(f"target add --toolchain 1.95.0 {target}")
                    self.assertEqual((root / "calls").read_text().splitlines(), expected)


if __name__ == "__main__":
    unittest.main()
