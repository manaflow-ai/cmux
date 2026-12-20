#!/usr/bin/env python3
"""No here-string (`<<<`) in the shell scripts under scripts/: each list goes in as `< <(printf '%s\\n' "$x")`.

bash 5.1 and later write a here-string shorter than the pipe size they measured at build time into a pipe that the
same process reads only after the write ends. On macOS 27, under memory pressure, a new pipe holds 512 bytes and does
not grow while it holds data, so a here-string over 512 bytes blocks that write for good. Homebrew's bash 5.3 is the
`bash` on PATH there (`#!/usr/bin/env bash`, `bash x.sh`): check-no-godfiles.sh's `done <<<"$files"` hung landing
gates for 20 min to 3 h on 2026-12-02 with 8 --file paths (594 bytes). A process substitution has a writer of its
own, which drains as the reader reads. macOS /bin/bash 3.2 and zsh use temporary files and do not hang; a script
cannot know which bash runs it, so none of them uses a here-string.

The check reads each shell file with tests/shell_tree.py: a hit is a `<<<` redirection the shell would perform, at
any depth (command and process substitutions, and the text an eval, a trap or a shell's -c runs). Text that only
looks like one (a merge marker `<<<<<<<` in a string, a `# <<< block` marker in quotes, a comment) is not. A file the
parser cannot read is checked by text, comments dropped. A here-document's body is text, not shell, here: a script a
test writes out with a here-document is read only if it is a shell file of its own.

Two differences the rewrite brings, for whoever writes the next one. The printf runs in a subshell: under `set -u` an
unset variable there fails that subshell only, and the command reads an empty line (`! grep -q x < <(printf '%s\n'
"$typo")` passes), where `<<<"$typo"` stopped the script; use `${x-}` or test the variable first. And a process
substitution in the main shell is a background job of its own: in bash 5.1 and later it sets `$!` and ends a `wait -n`,
so none goes between `cmd &` and the `$!` or `wait -n` that is meant for cmd.
"""
from __future__ import annotations

import functools
import multiprocessing
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import shell_tree  # noqa: E402

SHELL_SUFFIXES = (".sh", ".bash", ".bats")
TEXT_HIT = re.compile(r"(?<!<)<<<(?!<)")


def is_shell(path: Path) -> bool:
    if path.suffix in SHELL_SUFFIXES:
        return True
    if path.suffix:
        return False
    try:
        with path.open("rb") as stream:
            first = stream.read(200).split(b"\n", 1)[0]
    except OSError:
        return False
    return first.startswith(b"#!") and re.search(rb"\b(ba)?sh\b", first) is not None and b"zsh" not in first


def hits(text: str) -> list[str]:
    """Each here-string in TEXT, as 'line N' (or 'in a string' for one inside -c or eval text)."""
    # A literal nested script can assemble < from separate quoted parts, or
    # decode it from an ANSI-C backslash escape. Without either character no
    # direct or decoded here-string can exist. Keep parsing all other inputs.
    if "<" not in text and "\\" not in text:
        return []
    try:
        script = shell_tree.parse(text)
    except shell_tree.Unparsed:
        return [f"line {n} (unparsed file, by text)" for n, ln in enumerate(shell_tree.code(text).splitlines(), 1)
                if TEXT_HIT.search(ln)]
    found = [r for cmd in shell_tree.commands(script) for r in cmd.redirects if r.op == "<<<"]
    # The repository normally has zero findings. A second walk to distinguish
    # original offsets from decoded-script offsets is only needed for diagnostics.
    if not found:
        return []
    # Offsets of a redirection inside -c or eval text index that text, not the file's: name those by kind only.
    in_file = {id(r) for cmd in shell_tree.commands(script, strings=False) for r in cmd.redirects if r.op == "<<<"}
    return [f"line {text.count(chr(10), 0, r.target.start) + 1}" if id(r) in in_file else "in a -c, eval or trap string"
            for r in found]


@functools.lru_cache(maxsize=1)
def _cached_shell_files() -> tuple[Path, ...]:
    listed = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--", "scripts"], capture_output=True,
                            check=True, timeout=60).stdout
    paths = [ROOT / p.decode() for p in listed.split(b"\0") if p]
    return tuple(p for p in paths if not p.is_symlink() and p.is_file() and is_shell(p))


def shell_files() -> list[Path]:
    return list(_cached_shell_files())


_HERE_STRING_FILES: tuple[Path, ...] | None = None


def _scan_here_strings_slice(args: tuple[int, int]) -> list[tuple[int, list[str]]]:
    assert _HERE_STRING_FILES is not None
    start, stride = args
    files = _HERE_STRING_FILES
    out: list[tuple[int, list[str]]] = []
    for pos in range(start, len(files), stride):
        path = files[pos]
        file_hits = hits(path.read_text(errors="replace"))
        if file_hits:
            rel = path.relative_to(ROOT)
            out.append((pos, [f"{rel}: {h}" for h in file_hits]))
    return out


class NoHereStrings(unittest.TestCase):
    def test_the_check_finds_here_strings_and_only_them(self) -> None:
        cases = {
            'grep -q x <<<"$report"\n': 1,
            'while read -r l; do :; done <<< "$files"\n': 1,
            'v="$(head -n1 <<<"$runs")"\n': 1,
            "bash -c 'grep -q x <<<\"$y\"'\n": 1,
            'diff <(sort <<<"$a") b\n': 1,
            'grep -q x < <(printf \'%s\\n\' "$report")\n': 0,
            "echo '<<<<<<< HEAD'\n": 0,
            'begin="# <<< block $$"\n': 0,
            "# a comment says <<< here\n": 0,
            "cat <<'EOF'\nbody <<< text\nEOF\n": 0,
        }
        for text, want in cases.items():
            with self.subTest(text=text):
                found = hits(text)
                self.assertEqual(len(found), want, found)

    def test_nested_and_decoded_findings_keep_their_diagnostics(self) -> None:
        for text in (
            "bash -c 'grep x <''<< y'\n",
            r"bash -c $'grep x \x3c\x3c\x3c y'" + "\n",
        ):
            with self.subTest(text=text):
                self.assertEqual(hits(text), ["in a -c, eval or trap string"])
        self.assertEqual(hits("echo clean\n"), [])
        self.assertEqual(hits("echo clean\nread x <<<y\n"), ["line 2"])

    def test_is_shell(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            for name, head, want in [("a.sh", "", True), ("b", "#!/usr/bin/env bash\n", True), ("c", "#!/bin/sh\n", True),
                                     ("d", "#!/bin/zsh\n", False), ("e.py", "#!/usr/bin/env bash\n", False),
                                     ("f", "#!/usr/bin/env python3\n", False)]:
                p = Path(d) / name
                p.write_text(head + "true\n")
                self.assertEqual(is_shell(p), want, name)

    def test_the_printf_form_reads_what_a_here_string_reads(self) -> None:
        # The conversion is `<<<WORD` -> `< <(printf '%s\n' WORD)`: the same bytes (WORD and one newline, also for an
        # empty WORD), so `read`, `read -a` and a `while read` loop see the same input, under each bash on this host.
        # Values stay under 512 bytes, so the here-string side cannot hang on macOS 27.
        probe = r'''
        for v in "" "a,b" " lead and trail " $'two\nlines' "$(printf 'x%.0s' {1..300})"; do
          h=$(cat <<<"$v"; echo .); p=$(cat < <(printf '%s\n' "$v"); echo .)
          [[ "$h" == "$p" ]] || { printf 'bytes differ for %q\n' "$v"; exit 1; }
          IFS=, read -r -a ha <<<"$v,"; IFS=, read -r -a pa < <(printf '%s\n' "$v,")
          [[ "${ha[*]-}|${#ha[@]}" == "${pa[*]-}|${#pa[@]}" ]] || { printf 'read -a differs for %q\n' "$v"; exit 1; }
          read -r h1 h2 <<<"$v"; read -r p1 p2 < <(printf '%s\n' "$v")
          [[ "$h1|$h2" == "$p1|$p2" ]] || { printf 'read differs for %q\n' "$v"; exit 1; }
          hn=0; while IFS= read -r _; do hn=$((hn + 1)); done <<<"$v"
          pn=0; while IFS= read -r _; do pn=$((pn + 1)); done < <(printf '%s\n' "$v")
          [[ $hn == "$pn" ]] || { printf 'line count differs for %q\n' "$v"; exit 1; }
        done
        '''
        shells = {s for s in (shutil.which("bash"), "/bin/bash") if s and Path(s).exists()}
        self.assertTrue(shells)
        for sh in sorted(shells):
            with self.subTest(bash=sh):
                r = subprocess.run([sh, "-c", probe], capture_output=True, text=True, timeout=60)
                self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))

    def test_plistbuddy_reads_a_file_not_a_pipe(self) -> None:
        # PlistBuddy reads /dev/stdin with one read: from a pipe it gets the first 64 KB and stops ("Encountered
        # unexpected EOF"). A here-string was a temporary file for a large plist, so `/dev/stdin <<<"$x"` worked at
        # any size; `/dev/stdin < <(printf ...)` is a pipe. Pass PlistBuddy a file.
        found = []
        for path in shell_files():
            lines = path.read_text(errors="replace").splitlines()
            # The command may continue from the line before (`PlistBuddy -c ... \` then `/dev/stdin ...`).
            found += [f"{path.relative_to(ROOT)}:{n}" for n, ln in enumerate(lines, 1)
                      if "/dev/stdin" in ln and "PlistBuddy" in (lines[n - 2] if n > 1 else "") + ln]
        self.assertEqual(found, [], "PlistBuddy reads /dev/stdin; give it a file:\n" + "\n".join(found))

    def test_no_here_strings_in_scripts(self) -> None:
        files = _cached_shell_files()
        global _HERE_STRING_FILES
        prev_files = _HERE_STRING_FILES
        _HERE_STRING_FILES = files
        try:
            try:
                cpus = len(os.sched_getaffinity(0))
            except (AttributeError, OSError):
                cpus = os.cpu_count() or 1
            workers = min(cpus, 8)
            if (
                len(files) >= 64
                and workers >= 2
                and threading.active_count() == 1
                and getattr(sys.modules.get(__name__), "_scan_here_strings_slice", None) is _scan_here_strings_slice
            ):
                slices = [(w, workers) for w in range(workers)]
                try:
                    ctx = multiprocessing.get_context("fork")
                    with ctx.Pool(processes=workers) as pool:
                        parts = pool.map(_scan_here_strings_slice, slices)
                        pool.close()
                        pool.join()
                except (OSError, ValueError):
                    parts = [_scan_here_strings_slice((0, 1))]
            else:
                parts = [_scan_here_strings_slice((0, 1))]
        finally:
            _HERE_STRING_FILES = prev_files
        ordered = [entry for part in parts for entry in part]
        ordered.sort(key=lambda entry: entry[0])
        found = [item for _, file_hits in ordered for item in file_hits]
        self.assertEqual(found, [], f"{len(found)} here-strings; write `< <(printf '%s\\n' \"$x\")` "
                                    "(see this test's docstring):\n" + "\n".join(found[:80]))


if __name__ == "__main__":
    unittest.main()
