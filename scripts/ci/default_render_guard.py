#!/usr/bin/env python3
"""Default render: a change that moves a default the no-settings render draws updates that render's baseline too.

Packages/macOS/CmuxNext/Tests/Fixtures/default-render/native.txt is what a person with no settings sees
(DefaultRenderBaselineTests): every `sidebar.*` preference and every toggle and choice tunable, one line each. Eight
pull requests from 2026-11-27 to 2026-12-03 moved a default it draws without updating it (#53441, #59065, #43027,
#45803, #63692, #67606, #73364, #73676), and #53099 added the file from a tree older than seven more (#55721, #55935,
#56767, #57317, #57694, #58348, #46857). The Swift test did not stop them: its Set line
changed order from run to run, so it was red on the base anyway, and a check red on the base holds up no pull request.

This gate reads git objects at BASE and HEAD, in about a second, and fails when the change
- changes the literal default of a toggle or choice Tunable, or of a VariantSwitch, whose `tunable KEY = ` line
  native.txt has, and that line stays as it was;
- adds a toggle or choice Tunable or a VariantSwitch (its key is nowhere in BASE's sources) and native.txt has no
  `tunable KEY = ` line;
- removes one (its key is nowhere in HEAD's sources) and native.txt keeps its line;
- adds or removes a stored property of SidebarSectionsPreferences (the test lists each by Mirror) and native.txt's
  `sidebar.NAME = ` line is not added or removed with it, or changes a property's literal default;
- changes the `default` of a settings row `sidebar.NAME[.more]` (schemas/settings/source) whose line native.txt has
  (`sidebar.NAME`, else the segments joined in camel case, `sidebar.groupHeader.memberCount` ->
  `sidebar.groupHeaderMemberCount`), and that line stays as it was.
A moved default counts only while native.txt's line still shows the old value and the new one differs: a revert to
the value native.txt already shows passes, and so does a settings row that shares a line's name but not its value
(`sidebar.look` the setting is not the `look` property), because regenerating could not change either.
It reads only the Swift files the change touches. A default that is not a literal (`devDefault`, a call) is skipped,
never guessed. It cannot see the group header and row lines, or tunables declared through a helper of their own
(DropOverlayTunables' `toggle(...)`); the Swift test still covers those.

  python3 scripts/ci/default_render_guard.py --base BASE [--head HEAD] [--repo PATH]

Exit 1 with one `error:` line per default, else 0. The fast gates run it on every feat-cmux-next pull request merged
with its base (scripts/ci/cmux_next_fast_gates.py).
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import defaults_guard as guard  # noqa: E402  (TUNABLE_RE, call_arguments, strip_swift_comments)

BASELINE = "Packages/macOS/CmuxNext/Tests/Fixtures/default-render/native.txt"
SOURCES = "Packages/macOS/CmuxNext/Sources"
PREFERENCES = "Packages/macOS/CmuxNext/Sources/CmuxNextDesignTokens/SidebarSectionsPreferences.swift"
SETTINGS = "schemas/settings/source"
VARIANT_RE = re.compile(r'\bVariantSwitch\(\s*"([^"\\]+)"\s*,\s*default:\s*"([^"\\]*)"')
LITERAL = re.compile(r'true|false|\.[A-Za-z_]\w*|"[^"\\]*"')
DRAWN = re.compile(r"^(tunable \S+|sidebar\.\w+) = (.*)$")
STORED = re.compile(r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|package|fileprivate|private)(?:\(set\))?\s+|lazy\s+)*"
                    r"(?:var|let)\s+(\w+)\b(?:\s*:\s*[^=]+?)?(?:\s*=\s*(.+?))?\s*$")
FIX = ("Regenerate the baseline on a Mac test host: CMUX_UPDATE_DEFAULT_RENDER=1 swift test --package-path "
       "Packages/macOS/CmuxNext --filter DefaultRenderBaselineTests, and commit native.txt with the change. A new "
       "tunable that regenerating still leaves out is missing from TunableCatalog.all (DebugSettingsService.swift): "
       "add it there.")


def git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, check=check)


def show(repo: Path, ref: str, path: str) -> str | None:
    result = git(repo, "show", f"{ref}:{path}", check=False)
    return result.stdout.decode("utf-8", "replace") if result.returncode == 0 else None


def declared(repo: Path, ref: str, key: str) -> bool:
    """Whether a toggle or choice Tunable or a VariantSwitch for KEY is declared in any Swift source at REF (a key
    moved to another file stays declared; the same string as a settings key or a log line does not count)."""
    needle = '"' + key.removeprefix("variants.") + '"'
    listed = git(repo, "grep", "-l", "-F", "-e", needle, ref, "--", SOURCES, check=False).stdout.decode()
    for entry in listed.splitlines():
        text = show(repo, ref, entry.split(":", 1)[1]) if ":" in entry else None
        if text and key in tunables(text):
            return True
    return False


def plain(value: object) -> str:
    """A default as native.txt prints it, for comparing: `"x"`, `.x` and `x` are all `x`; JSON true is `true`; a
    number keeps its float value (`0.25`, `1` and `1.0` match)."""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return repr(float(value))
    text = str(value).strip()
    if len(text) >= 2 and text[0] == text[-1] == '"':
        text = text[1:-1]
    text = text.removeprefix(".")
    try:
        return repr(float(text))
    except ValueError:
        return text


def line_at(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def tunables(text: str) -> dict[str, tuple[str | None, int]]:
    """Each toggle and choice Tunable and VariantSwitch: key -> (its literal default or None, line)."""
    code = guard.strip_swift_comments(text)
    found: dict[str, tuple[str | None, int]] = {}
    for match in guard.TUNABLE_RE.finditer(code):
        kind, key = match.groups()
        if kind not in ("toggle", "choice"):
            continue
        value = next((argument.partition(":")[2].strip() for argument in guard.call_arguments(code, match.end())
                      if re.match(r"^default\s*:", argument)), None)
        found[key] = (value if value and LITERAL.fullmatch(value) else None, line_at(code, match.start()))
    for match in VARIANT_RE.finditer(code):
        found[f"variants.{match.group(1)}"] = (f'"{match.group(2)}"', line_at(code, match.start()))
    return found


def stored_properties(text: str) -> dict[str, tuple[int, str | None]]:
    """SidebarSectionsPreferences' stored properties (what its Mirror lists): name -> (line, literal default)."""
    code = guard.strip_swift_comments(text)
    start = re.search(r"\bstruct\s+SidebarSectionsPreferences\b[^{]*\{", code)
    if start is None:
        return {}
    found, depth, at = {}, 1, start.end()
    for line in code[at:].split("\n"):
        if depth == 1 and not re.search(r"\bstatic\b|\bclass\s+var\b", line):
            match = STORED.match(line)
            # `var x: T {` and `var x: T { get }` are computed; a stored one has no body on its line.
            if match and "{" not in line.split("=", 1)[0]:
                value = (match.group(2) or "").strip()
                found[match.group(1)] = (line_at(code, at), value if LITERAL.fullmatch(value) else None)
        # Braces inside a string literal (a default, a message) do not open a body.
        bare = re.sub(r'"(?:[^"\\\n]|\\.)*"', '""', line)
        depth += bare.count("{") - bare.count("}")
        at += len(line) + 1
        if depth <= 0:
            break
    return found


def settings(repo: Path, ref: str, paths: list[str]) -> dict[str, object]:
    """Each `sidebar.*` settings row's default in PATHS at REF."""
    found: dict[str, object] = {}
    for path in paths:
        text = show(repo, ref, path)
        try:
            stack = [json.loads(text)] if text else []
        except json.JSONDecodeError:
            continue
        while stack:
            node = stack.pop()
            if isinstance(node, dict):
                key = node.get("key")
                if isinstance(key, str) and key.startswith("sidebar.") and "default" in node and "kind" in node:
                    found[key] = node["default"]
                stack.extend(node.values())
            elif isinstance(node, list):
                stack.extend(node)
    return found


def drawn(text: str | None) -> dict[str, str]:
    """native.txt's `tunable KEY` and `sidebar.NAME` lines: name -> value."""
    lines = {}
    for line in (text or "").splitlines():
        match = DRAWN.match(line)
        if match:
            lines[match.group(1)] = match.group(2)
    return lines


def problems(repo: Path, base: str, head: str) -> list[str]:
    head_text = show(repo, head, BASELINE)
    if head_text is None:
        return []  # a tree without the baseline (older than DefaultRenderBaselineTests)
    changed = [name for name in git(repo, "diff", "--name-only", "--no-renames", "-z", base, head).stdout.decode()
               .split("\0") if name]
    swift = [name for name in changed if name.startswith(SOURCES + "/") and name.endswith(".swift")]
    schema = [name for name in changed if name.startswith(SETTINGS + "/") and name.endswith(".json")]
    if not swift and not schema:
        return []
    before, after = drawn(show(repo, base, BASELINE)), drawn(head_text)
    found: list[str] = []

    def moved(name: str) -> bool:
        return name in after and before.get(name) != after.get(name)

    def shows(name: str, value: object, field: str | None = None) -> bool:
        """Whether NAME's line in native.txt shows VALUE: the whole line, or with FIELD, that field of a struct
        line (`WorkspaceRowPreferences(..., statusPlacement: X.trailing, ...)`)."""
        if name not in before:
            return False
        if field is None:
            return plain(before[name]) == plain(value)
        shown = re.search(rf"\b{re.escape(field)}: ([\w.\"]+)", before[name])
        return bool(shown) and plain(shown.group(1).rsplit(".", 1)[-1]) == plain(value)

    def stale(name: str, was: object, now: object, field: str | None = None) -> bool:
        """NAME's line still shows WAS, and NOW differs: regenerating would move it, and the change did not."""
        return shows(name, was, field) and not moved(name) and plain(was) != plain(now)

    old: dict[str, tuple[str | None, int, str]] = {}
    new: dict[str, tuple[str | None, int, str]] = {}
    for path in swift:
        for ref, into in ((base, old), (head, new)):
            text = show(repo, ref, path)
            if text and ("Tunable<" in text or "VariantSwitch(" in text):
                for key, (value, line) in tunables(text).items():
                    into[key] = (value, line, path)
    for key in sorted(old.keys() | new.keys()):
        name = f"tunable {key}"
        if key in old and key in new:
            (was, _, _), (now, line, path) = old[key], new[key]
            if was and now and stale(name, was, now):
                found.append(f"{path}:{line}: the default of tunable {key} moves from {was} to {now}, and native.txt "
                             f"still draws `{name} = {before[name]}`")
        elif key in new and name not in after and name not in before and not declared(repo, base, key):
            _, line, path = new[key]
            found.append(f"{path}:{line}: new tunable {key}, and native.txt draws no `{name} = ` line")
        elif key in old and key not in new and name in after and not declared(repo, head, key):
            _, line, path = old[key]
            found.append(f"{path}:{line}: tunable {key} is removed, and native.txt still draws "
                         f"`{name} = {after[name]}`")
    if PREFERENCES in swift:
        was = stored_properties(show(repo, base, PREFERENCES) or "")
        now = stored_properties(show(repo, head, PREFERENCES) or "")
        if was and now:  # a struct moved to another file is not judged
            for prop in sorted(now.keys() - was.keys()):
                if f"sidebar.{prop}" not in after:
                    found.append(f"{PREFERENCES}:{now[prop][0]}: new sidebar preference {prop}, and native.txt draws "
                                 f"no `sidebar.{prop} = ` line")
            for prop in sorted(now.keys() & was.keys()):
                (_, old_value), (line, new_value) = was[prop], now[prop]
                if old_value and new_value and stale(f"sidebar.{prop}", old_value, new_value):
                    found.append(f"{PREFERENCES}:{line}: the default of sidebar preference {prop} moves from "
                                 f"{old_value} to {new_value}, and native.txt still draws "
                                 f"`sidebar.{prop} = {before[f'sidebar.{prop}']}`")
            for prop in sorted(was.keys() - now.keys()):
                if f"sidebar.{prop}" in after:
                    found.append(f"{PREFERENCES}: sidebar preference {prop} is removed, and native.txt still draws "
                                 f"`sidebar.{prop} = {after[f'sidebar.{prop}']}`")
    if schema:
        was, now = settings(repo, base, schema), settings(repo, head, schema)
        for key in sorted(was.keys() & now.keys()):
            parts = key.split(".")[1:]
            joined = "sidebar." + parts[0] + "".join(part[:1].upper() + part[1:] for part in parts[1:])
            # The row's own line, its camel-case line, or a field of its parent's struct line.
            places = [("sidebar." + parts[0], None), (joined, None)]
            if len(parts) > 1:
                places.append(("sidebar." + parts[0], parts[-1]))
            name, field = next(((each, at) for each, at in places if shows(each, was[key], at)), (None, None))
            if name and stale(name, was[key], now[key], field):
                found.append(f"setting {key}: its default moves from {json.dumps(was[key])} to {json.dumps(now[key])}, "
                             f"and native.txt still draws `{name} = {before[name]}`")
    return found


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args(argv)
    found = problems(args.repo, args.base, args.head)
    for problem in found:
        print(f"error: {problem}")
    if found:
        print(f"default render: {len(found)} default(s) moved without {BASELINE}. {FIX}")
        return 1
    print("default render: native.txt follows every default this change moves")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
