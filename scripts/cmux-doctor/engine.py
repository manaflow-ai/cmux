"""Core engine for cmux-doctor: extensible multi-pack static analyzer."""
from __future__ import annotations

import concurrent.futures
import dataclasses
import functools
import math
import os
import pathlib
import re
import shutil
import subprocess
import time
from typing import Callable, Iterable, Sequence

SEVERITY_RANK = {"error": 0, "warn": 1, "info": 2}
RULE_SCORE_PARAMS: dict[str, tuple[float, float]] = {
    # (max_deduction_per_rule, exponential_scale)
    "error": (20.0, 5.0),
    "warn": (8.0, 30.0),
    "info": (3.0, 50.0),
}

IGNORE_RE = re.compile(r"cmux-doctor-ignore(?:-next-line)?\s*:\s*([A-Za-z0-9_,* -]+)")

SKIP_DIR_NAMES = frozenset({
    ".git",
    "node_modules",
    "target",
    "dist",
    "build",
    ".build",
    ".next",
    ".turbo",
    "__pycache__",
    "vendor",
    "DerivedData",
    "fixtures",
    "__fixtures__",
    "__mocks__",
    "__tests__",
})

_MASK_ALL_RE = re.compile(
    r"//[^\n]*|/\*[^*]*(?:\*(?!/)[^*]*)*\*/|\"[^\"\\]*(?:\\.[^\"\\]*)*\"|'[^'\\]*(?:\\.[^'\\]*)*'|`[^`\\]*(?:\\.[^`\\]*)*`"
)
_NON_NEWLINE_RE = re.compile(r"[^\n]")
_SKIP_DIR_ALL = SKIP_DIR_NAMES | frozenset({"tests", "benches", "examples"})
_TEST_NAME_SUFFIXES = ("Tests.swift", "Test.swift", "_test.rs", "_tests.rs")
_TEST_EXACT_NAMES = frozenset({"tests.rs", "test.rs"})
_PY_ONLY_REGEX_TOKENS = (r"\b", r"\s", r"\d", r"\w", "(?")


def _blank_preserve_newlines(match: re.Match[str]) -> str:
    s = match.group(0)
    if "\n" not in s:
        return " " * len(s)
    return _NON_NEWLINE_RE.sub(" ", s)


def _blank_comments_keep_strings(match: re.Match[str]) -> str:
    s = match.group(0)
    if s[0] == "/":
        if "\n" not in s:
            return " " * len(s)
        return _NON_NEWLINE_RE.sub(" ", s)
    return s


@dataclasses.dataclass(frozen=True)
class RuleSpec:
    id: str
    pack: str
    severity: str
    title: str
    hint: str


@dataclasses.dataclass(frozen=True)
class Finding:
    rule_id: str
    pack: str
    severity: str
    file: str
    line: int
    message: str
    hint: str
    snippet: str = ""

    def to_dict(self) -> dict[str, object]:
        return {
            "rule_id": self.rule_id,
            "pack": self.pack,
            "severity": self.severity,
            "file": self.file,
            "line": self.line,
            "message": self.message,
            "hint": self.hint,
            "snippet": self.snippet,
        }


@dataclasses.dataclass
class DoctorPack:
    name: str
    description: str
    roots: tuple[str, ...]
    extensions: tuple[str, ...]
    rules: tuple[RuleSpec, ...]
    scan_file: Callable[[str, str, str], list[Finding]]
    prefilter_pattern: str | None = None
    should_scan_raw: Callable[[str, str], bool] | None = None

    def compiled_prefilter(self) -> re.Pattern[str] | None:
        return re.compile(self.prefilter_pattern, re.MULTILINE) if self.prefilter_pattern else None


@dataclasses.dataclass
class DoctorReport:
    score: int
    elapsed_ms: int
    files_scanned: int
    packs: list[str]
    findings: list[Finding]
    rules_by_id: dict[str, RuleSpec]

    def counts(self) -> dict[str, int]:
        out = {"error": 0, "warn": 0, "info": 0, "total": len(self.findings)}
        for f in self.findings:
            out[f.severity] = out.get(f.severity, 0) + 1
        return out

    def by_rule(self) -> list[dict[str, object]]:
        grouped: dict[str, list[Finding]] = {}
        for f in self.findings:
            grouped.setdefault(f.rule_id, []).append(f)
        rows = []
        for rule_id, items in grouped.items():
            spec = self.rules_by_id.get(rule_id)
            sev = items[0].severity
            rows.append({
                "rule_id": rule_id,
                "pack": items[0].pack,
                "severity": sev,
                "count": len(items),
                "files": len({i.file for i in items}),
                "title": spec.title if spec else rule_id,
                "hint": items[0].hint,
            })
        rows.sort(
            key=lambda r: (
                SEVERITY_RANK.get(str(r["severity"]), 9),
                -int(r["count"]),
                str(r["rule_id"]),
            )
        )
        return rows

    def ranked_findings(self, top: int | None = None) -> list[Finding]:
        rule_counts: dict[str, int] = {}
        for f in self.findings:
            rule_counts[f.rule_id] = rule_counts.get(f.rule_id, 0) + 1
        ordered = sorted(
            self.findings,
            key=lambda f: (
                SEVERITY_RANK.get(f.severity, 9),
                -rule_counts.get(f.rule_id, 0),
                f.rule_id,
                f.file,
                f.line,
            ),
        )
        return ordered[:top] if top is not None else ordered

    def to_dict(self, top: int | None = None) -> dict[str, object]:
        ranked = self.ranked_findings(top)
        return {
            "schema_version": 1,
            "score": self.score,
            "elapsed_ms": self.elapsed_ms,
            "files_scanned": self.files_scanned,
            "packs": self.packs,
            "counts": self.counts(),
            "by_rule": self.by_rule(),
            "findings": [f.to_dict() for f in ranked],
        }


def is_test_or_generated_path(rel_path: str) -> bool:
    slash = rel_path.rfind("/")
    if slash >= 0:
        for part in rel_path[:slash].split("/"):
            if part in _SKIP_DIR_ALL or part.endswith("Tests"):
                return True
        name = rel_path[slash + 1 :]
    else:
        name = rel_path
    if name.endswith(_TEST_NAME_SUFFIXES) or name in _TEST_EXACT_NAMES:
        return True
    lower = name.lower()
    if lower.startswith("test_"):
        return True
    return (
        ".test." in lower
        or ".spec." in lower
        or ".stories." in lower
        or ".bench." in lower
        or ".generated." in lower
        or ".d.ts" in lower
    )


def mask_c_style_comments_and_strings(text: str, keep_strings: bool = False) -> str:
    """Replace // and /* */ comments (and optionally quoted strings) with spaces, preserving newlines."""
    if keep_strings:
        if "//" not in text and "/*" not in text:
            return text
        return _MASK_ALL_RE.sub(_blank_comments_keep_strings, text)
    if "/" not in text and '"' not in text and "'" not in text and "`" not in text:
        return text
    return _MASK_ALL_RE.sub(_blank_preserve_newlines, text)


@functools.lru_cache(maxsize=16)
def _delim_re(open_ch: str, close_ch: str) -> re.Pattern[str]:
    return re.compile(f"[{re.escape(open_ch)}{re.escape(close_ch)}]")


def find_matching_delimiter(text: str, open_idx: int, open_ch: str, close_ch: str) -> int:
    depth = 0
    for m in _delim_re(open_ch, close_ch).finditer(text, open_idx):
        if m.group(0) == open_ch:
            depth += 1
        else:
            depth -= 1
            if depth == 0:
                return m.start()
    return -1


def line_number_at(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def line_snippet(raw_lines: Sequence[str], line_no: int, max_len: int = 120) -> str:
    if 1 <= line_no <= len(raw_lines):
        s = raw_lines[line_no - 1].strip()
        return s if len(s) <= max_len else s[: max_len - 1] + "..."
    return ""


def is_ignored(raw_lines: Sequence[str], line_no: int, rule_id: str) -> bool:
    for idx in (line_no - 1, line_no - 2):
        if 0 <= idx < len(raw_lines):
            m = IGNORE_RE.search(raw_lines[idx])
            if m:
                tokens = [t.strip() for t in re.split(r"[\s,]+", m.group(1)) if t.strip()]
                if "*" in tokens or "all" in tokens or rule_id in tokens:
                    return True
    return False


def compute_score(findings: Sequence[Finding]) -> int:
    if not findings:
        return 100
    per_rule: dict[str, int] = {}
    per_rule_sev: dict[str, str] = {}
    for f in findings:
        per_rule[f.rule_id] = per_rule.get(f.rule_id, 0) + 1
        per_rule_sev[f.rule_id] = f.severity
    total_deduction = 0.0
    for rule_id, count in per_rule.items():
        cap, scale = RULE_SCORE_PARAMS.get(per_rule_sev[rule_id], (8.0, 30.0))
        total_deduction += cap * (1.0 - math.exp(-count / scale))
    score = round(100.0 - total_deduction)
    return max(0, min(99, score))


def list_changed_files(root: pathlib.Path, base_ref: str) -> set[str]:
    changed: set[str] = set()
    cmds = [
        ["git", "-C", str(root), "diff", "--name-only", "--diff-filter=ACMRT", f"{base_ref}...HEAD"],
        ["git", "-C", str(root), "diff", "--name-only", "--diff-filter=ACMRT"],
        ["git", "-C", str(root), "ls-files", "--others", "--exclude-standard"],
    ]
    for cmd in cmds:
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode == 0:
            for line in proc.stdout.splitlines():
                line = line.strip()
                if line:
                    changed.add(line)
    return changed


def _count_tracked_pack_files(root: pathlib.Path, pack: DoctorPack) -> int | None:
    if not (root / ".git").exists():
        return None
    scan_args = [r for r in pack.roots if (root / r).exists()] if pack.roots else ["."]
    if not scan_args:
        return 0
    proc = subprocess.run(
        ["git", "-C", str(root), "ls-files", "--", *scan_args],
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        return None
    count = 0
    for rel in proc.stdout.splitlines():
        if rel.endswith(pack.extensions) and not is_test_or_generated_path(rel):
            count += 1
    return count


def _path_in_roots(rel: str, roots: Sequence[str]) -> bool:
    if not roots:
        return True
    for r in roots:
        prefix = r.rstrip("/")
        if prefix in ("", ".") or rel == prefix or rel.startswith(prefix + "/"):
            return True
    return False


def _git_ls_files(root: pathlib.Path, args: Sequence[str], *, others: bool = False) -> list[str] | None:
    if not (root / ".git").exists():
        return None
    cmd = ["git", "-C", str(root), "ls-files"]
    if others:
        cmd.extend(["--others", "--exclude-standard"])
    cmd.append("--")
    cmd.extend(args)
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        return None
    return proc.stdout.splitlines()


def _collect_via_git_grep(
    root: pathlib.Path,
    pack: DoctorPack,
    untracked_all: list[str] | None = None,
    prematched_out: set[str] | None = None,
    untracked_future: concurrent.futures.Future[list[str] | None] | None = None,
) -> list[tuple[str, pathlib.Path]] | None:
    if not pack.prefilter_pattern or not (root / ".git").exists():
        return None
    roots = [r for r in pack.roots if (root / r).exists()] if pack.roots else ["."]
    if not roots:
        return []
    pathspecs = [f"{r}/*{ext}" if r != "." else f"*{ext}" for r in roots for ext in pack.extensions]
    cmd = ["git", "-C", str(root), "grep", "-l", "-E", pack.prefilter_pattern, "--", *pathspecs]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode not in (0, 1):
        return None
    grep_hits = [line.strip() for line in proc.stdout.splitlines() if line.strip()]
    if prematched_out is not None and not any(tok in pack.prefilter_pattern for tok in _PY_ONLY_REGEX_TOKENS):
        prematched_out.update(grep_hits)
    candidates = list(grep_hits)
    # Include any newly created untracked source files under the pack roots
    if untracked_future is not None:
        untracked_all = untracked_future.result()
    if untracked_all is not None:
        for rel in untracked_all:
            if rel.endswith(pack.extensions) and _path_in_roots(rel, pack.roots):
                candidates.append(rel)
    else:
        untracked = subprocess.run(
            ["git", "-C", str(root), "ls-files", "--others", "--exclude-standard", "--", *pathspecs],
            capture_output=True,
            text=True,
        )
        if untracked.returncode == 0 and untracked.stdout:
            candidates.extend(untracked.stdout.splitlines())
    results: list[tuple[str, pathlib.Path]] = []
    seen: set[str] = set()
    for rel in candidates:
        rel = rel.strip()
        if not rel or rel in seen or not rel.endswith(pack.extensions) or is_test_or_generated_path(rel):
            continue
        full = root / rel
        if full.is_file():
            seen.add(rel)
            results.append((rel, full))
    results.sort(key=lambda item: item[0])
    return results


def _collect_via_rg(root: pathlib.Path, pack: DoctorPack) -> list[tuple[str, pathlib.Path]] | None:
    if not pack.prefilter_pattern or shutil.which("rg") is None:
        return None
    scan_roots = [root / r for r in pack.roots if (root / r).exists()] if pack.roots else [root]
    if not scan_roots:
        return []
    cmd = ["rg", "-l", "--no-messages", "--color=never"]
    for ext in pack.extensions:
        cmd.extend(["-g", f"*{ext}"])
    for skip in ("node_modules", "target", "dist", ".build", "DerivedData", "fixtures", "__tests__"):
        cmd.extend(["-g", f"!{skip}/**"])
    cmd.append(pack.prefilter_pattern)
    cmd.extend(str(p) for p in scan_roots)
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode not in (0, 1):
        return None
    results: list[tuple[str, pathlib.Path]] = []
    seen: set[str] = set()
    for line in proc.stdout.splitlines():
        full = pathlib.Path(line)
        try:
            rel = full.relative_to(root).as_posix()
        except ValueError:
            continue
        if rel not in seen and not is_test_or_generated_path(rel) and full.is_file():
            seen.add(rel)
            results.append((rel, full))
    results.sort(key=lambda item: item[0])
    return results


def collect_pack_files(
    root: pathlib.Path,
    pack: DoctorPack,
    changed_only: set[str] | None = None,
    *,
    tracked_all: list[str] | None = None,
    untracked_all: list[str] | None = None,
    tracked_future: concurrent.futures.Future[list[str] | None] | None = None,
    untracked_future: concurrent.futures.Future[list[str] | None] | None = None,
    prematched_out: set[str] | None = None,
) -> tuple[list[tuple[str, pathlib.Path]], int]:
    results: list[tuple[str, pathlib.Path]] = []
    seen: set[str] = set()

    if changed_only is not None:
        for rel in sorted(changed_only):
            if not rel.endswith(pack.extensions):
                continue
            if pack.roots and not _path_in_roots(rel, pack.roots):
                continue
            if is_test_or_generated_path(rel):
                continue
            full = root / rel
            if full.is_file() and rel not in seen:
                seen.add(rel)
                results.append((rel, full))
        return results, len(results)

    def _tracked_count() -> int | None:
        files_list = tracked_future.result() if tracked_future is not None else tracked_all
        if files_list is not None:
            return sum(
                1
                for rel in files_list
                if _path_in_roots(rel, pack.roots)
                and rel.endswith(pack.extensions)
                and not is_test_or_generated_path(rel)
            )
        return _count_tracked_pack_files(root, pack)

    git_hits = _collect_via_git_grep(root, pack, untracked_all=untracked_all, prematched_out=prematched_out, untracked_future=untracked_future)
    if git_hits is not None:
        tracked_count = _tracked_count()
        return git_hits, (tracked_count if tracked_count is not None else len(git_hits))

    rg_hits = _collect_via_rg(root, pack)
    if rg_hits is not None:
        tracked_count = _tracked_count()
        return rg_hits, (tracked_count if tracked_count is not None else len(rg_hits))

    scan_roots = [root / r for r in pack.roots] if pack.roots else [root]
    for scan_root in scan_roots:
        if not scan_root.exists():
            continue
        if scan_root.is_file():
            rel = scan_root.relative_to(root).as_posix()
            if rel.endswith(pack.extensions) and not is_test_or_generated_path(rel):
                results.append((rel, scan_root))
            continue
        for dirpath, dirnames, filenames in os.walk(scan_root):
            dirnames[:] = [
                d for d in dirnames
                if d not in _SKIP_DIR_ALL and not d.endswith("Tests")
            ]
            dp = pathlib.Path(dirpath)
            for fname in filenames:
                if not fname.endswith(pack.extensions):
                    continue
                full = dp / fname
                rel = full.relative_to(root).as_posix()
                if rel in seen or is_test_or_generated_path(rel):
                    continue
                seen.add(rel)
                results.append((rel, full))
    results.sort(key=lambda item: item[0])
    return results, len(results)


def _scan_pack(
    root: pathlib.Path,
    pack: DoctorPack,
    changed_only: set[str] | None,
    *,
    tracked_all: list[str] | None = None,
    untracked_all: list[str] | None = None,
    tracked_future: concurrent.futures.Future[list[str] | None] | None = None,
    untracked_future: concurrent.futures.Future[list[str] | None] | None = None,
) -> tuple[list[Finding], int]:
    prematched: set[str] = set()
    targets, file_count = collect_pack_files(
        root,
        pack,
        changed_only=changed_only,
        tracked_all=tracked_all,
        untracked_all=untracked_all,
        tracked_future=tracked_future,
        untracked_future=untracked_future,
        prematched_out=prematched,
    )
    prefilter = pack.compiled_prefilter()
    should_scan_raw = pack.should_scan_raw
    scan_file = pack.scan_file
    findings: list[Finding] = []
    for rel, full in targets:
        try:
            raw = full.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        if should_scan_raw is not None and not should_scan_raw(rel, raw):
            continue
        if prefilter is not None and rel not in prematched and not prefilter.search(raw):
            continue
        masked = mask_c_style_comments_and_strings(raw, keep_strings=False)
        raw_findings = scan_file(rel, raw, masked)
        if not raw_findings:
            continue
        raw_lines = raw.splitlines()
        for finding in raw_findings:
            if not is_ignored(raw_lines, finding.line, finding.rule_id):
                if not finding.snippet:
                    finding = dataclasses.replace(finding, snippet=line_snippet(raw_lines, finding.line))
                findings.append(finding)
    return findings, file_count


def run_doctor(
    root: pathlib.Path,
    packs: Iterable[DoctorPack],
    changed_base: str | None = None,
) -> DoctorReport:
    t0 = time.perf_counter()
    pack_list = list(packs)
    changed_only = list_changed_files(root, changed_base) if changed_base else None
    all_findings: list[Finding] = []
    rules_by_id: dict[str, RuleSpec] = {}
    total_files = 0

    for pack in pack_list:
        for spec in pack.rules:
            rules_by_id[spec.id] = spec

    if len(pack_list) <= 1:
        for pack in pack_list:
            fnds, cnt = _scan_pack(root, pack, changed_only)
            all_findings.extend(fnds)
            total_files += cnt
    else:
        tracked_all: list[str] | None = None
        untracked_all: list[str] | None = None
        shared_roots: list[str] | None = None
        if changed_only is None and (root / ".git").exists():
            if all(p.roots for p in pack_list):
                seen_r: set[str] = set()
                shared_roots = []
                for p in pack_list:
                    for r in p.roots:
                        if r not in seen_r and (root / r).exists():
                            seen_r.add(r)
                            shared_roots.append(r)
            else:
                shared_roots = ["."]
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(pack_list) + 2)) as pool:
            fut_tracked: concurrent.futures.Future[list[str] | None] | None = None
            fut_untracked: concurrent.futures.Future[list[str] | None] | None = None
            if shared_roots is not None:
                if shared_roots:
                    fut_tracked = pool.submit(_git_ls_files, root, shared_roots, others=False)
                    fut_untracked = pool.submit(_git_ls_files, root, shared_roots, others=True)
                else:
                    tracked_all = []
                    untracked_all = []
            futures = [
                pool.submit(
                    _scan_pack,
                    root,
                    pack,
                    changed_only,
                    tracked_all=tracked_all,
                    untracked_all=untracked_all,
                    tracked_future=fut_tracked,
                    untracked_future=fut_untracked,
                )
                for pack in pack_list
            ]
            for fut in futures:
                fnds, cnt = fut.result()
                all_findings.extend(fnds)
                total_files += cnt

    elapsed_ms = int((time.perf_counter() - t0) * 1000)
    return DoctorReport(
        score=compute_score(all_findings),
        elapsed_ms=elapsed_ms,
        files_scanned=total_files,
        packs=[p.name for p in pack_list],
        findings=all_findings,
        rules_by_id=rules_by_id,
    )
