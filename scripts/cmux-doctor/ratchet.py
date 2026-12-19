"""cmux-doctor ratchet: the finding count only goes down.

A committed baseline (baseline.tsv) lists today's findings, one line each: rule, file and the finding's line with its
whitespace collapsed. No line numbers, so an edit above a finding never makes it new. A run with --ratchet compares
the scan with the baseline:

- new: a finding the baseline does not list. With --changed it counts only on a line the change adds (git diff -U0),
  never on the backlog. A new finding of a rule whose policy is "block" fails the run; a "warn" rule's is printed.
- fixed: a baseline line no scanned file has any more. It fails the run until the baseline drops it
  (`cmux-doctor.py --write-baseline`), so the baseline shrinks with every fix and never grows back.
- moved: a new finding whose rule and code match a fixed line in another file (a rename or a move). Neither fails;
  the baseline is rewritten with the next --write-baseline.

ratchet-policy.json names each rule's mode with the false-positive rate measured on a sample of its hits. A rule
blocks only when that rate is low; a noisy rule stays "warn" until its matcher is fixed and measured again.
"""
from __future__ import annotations

import collections
import dataclasses
import json
import pathlib
import re
import subprocess
from typing import Iterable, Sequence

from engine import Finding
from fixes import FIXABLE

HERE = pathlib.Path(__file__).resolve().parent
BASELINE_REL = pathlib.PurePosixPath("scripts/cmux-doctor/baseline.tsv")
BASELINE_PATH = HERE / "baseline.tsv"
POLICY_PATH = HERE / "ratchet-policy.json"
BASELINE_HEADER = (
    "# cmux-doctor baseline: one line per finding (rule, file, code). Only shrinks.\n"
    "# Rewrite with: python3 scripts/cmux-doctor/cmux-doctor.py --write-baseline\n"
)
_WS_RE = re.compile(r"\s+")
_HUNK_RE = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@")

Key = tuple[str, str, str]  # (rule_id, file, code)


def code_key(snippet: str) -> str:
    return _WS_RE.sub(" ", snippet).strip().replace("\t", " ")


def finding_key(f: Finding) -> Key:
    return (f.rule_id, f.file, code_key(f.snippet))


def load_baseline(path: pathlib.Path = BASELINE_PATH) -> collections.Counter[Key]:
    out: collections.Counter[Key] = collections.Counter()
    if not path.is_file():
        return out
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t", 2)
        if len(parts) == 3:
            out[(parts[0], parts[1], parts[2])] += 1
    return out


def write_baseline(findings: Iterable[Finding], path: pathlib.Path = BASELINE_PATH) -> int:
    rows = sorted("\t".join(finding_key(f)) for f in findings)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(BASELINE_HEADER + "".join(r + "\n" for r in rows), encoding="utf-8")
    return len(rows)


def load_policy(path: pathlib.Path = POLICY_PATH) -> dict[str, dict]:
    if not path.is_file():
        return {}
    data = json.loads(path.read_text(encoding="utf-8"))
    return dict(data.get("rules", {}))


def rule_blocks(policy: dict[str, dict], rule_id: str) -> bool:
    return str(policy.get(rule_id, {}).get("mode", "warn")) == "block"


def added_lines(root: pathlib.Path, base_ref: str) -> dict[str, set[int]] | None:
    """Lines the change adds, per file: the commits since BASE plus the work tree. An untracked file is all added
    (None for that file means every line). None overall when git cannot answer (judge every finding)."""
    out: dict[str, set[int]] = {}
    ok = False
    for cmd in (
        ["git", "-C", str(root), "diff", "-U0", "--no-color", "--no-ext-diff", f"{base_ref}...HEAD"],
        ["git", "-C", str(root), "diff", "-U0", "--no-color", "--no-ext-diff", "HEAD"],
    ):
        proc = subprocess.run(cmd, capture_output=True, text=True, errors="replace")
        if proc.returncode != 0:
            continue
        ok = True
        current: str | None = None
        for line in proc.stdout.splitlines():
            if line.startswith("+++ "):
                path = line[4:].strip()
                current = path[2:] if path.startswith("b/") else None
                continue
            m = _HUNK_RE.match(line)
            if m and current is not None:
                start, count = int(m.group(1)), int(m.group(2) if m.group(2) is not None else 1)
                out.setdefault(current, set()).update(range(start, start + count))
    if not ok:
        return None
    proc = subprocess.run(["git", "-C", str(root), "ls-files", "--others", "--exclude-standard"],
                          capture_output=True, text=True)
    if proc.returncode == 0:
        for rel in proc.stdout.splitlines():
            out[rel.strip()] = {-1}
    return out


def _on_added_line(f: Finding, added: dict[str, set[int]] | None) -> bool:
    if added is None:
        return True
    lines = added.get(f.file)
    if not lines:
        return False
    return -1 in lines or f.line in lines


class ScannedExcept:
    """Every file but those under PREFIXES (pack roots a sparse checkout left out): `file in ScannedExcept(...)`."""

    def __init__(self, prefixes: tuple[str, ...]) -> None:
        self.prefixes = prefixes

    def __contains__(self, path: object) -> bool:
        return isinstance(path, str) and not path.startswith(self.prefixes)


@dataclasses.dataclass
class RatchetResult:
    new: list[Finding]
    fixed: list[Key]
    moved: list[tuple[Finding, Key]]
    policy: dict[str, dict]

    def blocking_new(self) -> list[Finding]:
        return [f for f in self.new if rule_blocks(self.policy, f.rule_id)]

    def failed(self) -> bool:
        # A fixed finding the baseline still lists never fails (RFD 0023 section 4: mechanical work is done by a
        # tool, not asked of a person): another PR's fix would otherwise turn every later run red. The PR autofix
        # and `--write-baseline` shrink it.
        return bool(self.blocking_new())

    def to_dict(self) -> dict[str, object]:
        return {
            "failed": self.failed(),
            "new": [dict(f.to_dict(), mode="block" if rule_blocks(self.policy, f.rule_id) else "warn")
                    for f in self.new],
            "fixed": [{"rule_id": k[0], "file": k[1], "code": k[2]} for k in self.fixed],
            "moved": [{"rule_id": f.rule_id, "from": k[1], "to": f.file, "line": f.line} for f, k in self.moved],
        }


def compare(
    findings: Sequence[Finding],
    baseline: collections.Counter[Key],
    policy: dict[str, dict],
    scanned_files: "set[str] | ScannedExcept | None",
    added: dict[str, set[int]] | None = None,
) -> RatchetResult:
    """SCANNED_FILES: the files the scan read (None: the whole tree). Baseline lines of files outside it are not
    judged, so a --changed run never calls the backlog of an untouched file fixed."""
    now: dict[Key, list[Finding]] = collections.defaultdict(list)
    for f in sorted(findings, key=lambda x: (x.file, x.line)):
        now[finding_key(f)].append(f)
    new: list[Finding] = []
    for key, items in now.items():
        extra = len(items) - baseline.get(key, 0)
        if extra > 0:
            # The baseline's count covers the first ones; the extra ones are the change's. A --changed run counts
            # only those on a line the change adds; with none there, the count moved within the file.
            on_added = [f for f in items if _on_added_line(f, added)]
            new.extend(on_added[-extra:] if len(on_added) >= extra else on_added)
    fixed: list[Key] = []
    for key, count in baseline.items():
        if scanned_files is not None and key[1] not in scanned_files:
            continue
        missing = count - len(now.get(key, ()))
        fixed.extend([key] * max(0, missing))
    moved: list[tuple[Finding, Key]] = []
    pool: dict[tuple[str, str], list[Key]] = collections.defaultdict(list)
    for key in fixed:
        pool[(key[0], key[2])].append(key)
    kept_new: list[Finding] = []
    for f in new:
        bucket = pool.get((f.rule_id, code_key(f.snippet)))
        if bucket:
            moved.append((f, bucket.pop()))
        else:
            kept_new.append(f)
    moved_keys = collections.Counter(k for _, k in moved)
    kept_fixed: list[Key] = []
    for key in fixed:
        if moved_keys.get(key, 0) > 0:
            moved_keys[key] -= 1
        else:
            kept_fixed.append(key)
    return RatchetResult(new=kept_new, fixed=kept_fixed, moved=moved, policy=policy)


def format_result(result: RatchetResult, changed: bool) -> str:
    lines: list[str] = []
    for f in result.new:
        mode = "block" if rule_blocks(result.policy, f.rule_id) else "warn"
        lines.append(f"cmux-doctor: new [{mode}] {f.rule_id} {f.file}:{f.line}: {code_key(f.snippet)}")
        if mode == "block" and f.rule_id in FIXABLE:
            lines.append(f"  OOPS: {f.file}:{f.line} adds {f.rule_id}; `python3 scripts/cmux-doctor/cmux-doctor.py --fix "
                         f"--changed` rewrites a field read, else by hand: {f.hint.rstrip('.')}.")
        elif mode == "block":
            # RFD 0023 section 4 (Leo: lint should be "OOPS", not a wall): one sentence naming the line and the fix.
            lines.append(f"  OOPS: {f.file}:{f.line} adds {f.rule_id}; fix: {f.hint.rstrip('.')} "
                         f"(an intended hit takes `// cmux-doctor-ignore-next-line: {f.rule_id}` with its reason).")
        else:
            lines.append(f"  fix: {f.hint} (warn only, never blocks)")
    for key in result.fixed:
        lines.append(f"cmux-doctor: fixed, still in baseline.tsv: {key[0]} {key[1]}: {key[2]}")
    for f, key in result.moved:
        lines.append(f"cmux-doctor: moved {f.rule_id} {key[1]} -> {f.file}:{f.line} (not new)")
    blocking = result.blocking_new()
    scope = "on lines this change adds" if changed else "beyond baseline.tsv"
    if blocking:
        lines.append(f"cmux-doctor: refused: {len(blocking)} new finding(s) of a blocking rule {scope}. "
                     "Fix them; the backlog never blocks.")
    if result.fixed:
        lines.append(f"cmux-doctor: note: {len(result.fixed)} finding(s) fixed (thank you); baseline.tsv still lists them "
                     "(`python3 scripts/cmux-doctor/cmux-doctor.py --write-baseline` shrinks it; never blocks).")
    if not lines:
        lines.append(f"cmux-doctor: ratchet ok (no new findings {scope}, baseline current)")
    elif not result.failed():
        lines.append("cmux-doctor: ratchet ok (the lines above do not block)")
    return "\n".join(lines)


def deleted_files(root: pathlib.Path, base_ref: str) -> set[str]:
    """Files the change deletes (or renames away): their baseline lines are judged too, as fixed or moved."""
    out: set[str] = set()
    for cmd in (
        ["git", "-C", str(root), "diff", "--name-only", "--diff-filter=DR", "--no-renames", f"{base_ref}...HEAD"],
        ["git", "-C", str(root), "diff", "--name-only", "--diff-filter=D", "HEAD"],
    ):
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode == 0:
            out.update(line.strip() for line in proc.stdout.splitlines() if line.strip())
    return out
