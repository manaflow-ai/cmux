"""Rust crates pack for cmux-doctor."""
from __future__ import annotations

import re

from engine import (
    DoctorPack,
    Finding,
    RuleSpec,
    find_matching_delimiter,
    line_number_at,
)

RULES = (
    RuleSpec(
        id="rust-build-rs-unconditional-write",
        pack="rust",
        severity="warn",
        title="Unconditional fs::write() in build.rs",
        hint="Compare existing bytes (write_if_changed) before calling fs::write() in build.rs to prevent unnecessary rebuild cascades.",
    ),
    RuleSpec(
        id="rust-vec-remove-zero",
        pack="rust",
        severity="warn",
        title="Vec::remove(0) O(n) front shift in non-test code",
        hint="Use VecDeque::pop_front() instead of Vec::remove(0) to avoid quadratic front-shifting.",
    ),
)
RULE_BY_ID = {r.id: r for r in RULES}

CFG_TEST_RE = re.compile(r"#\s*\[\s*cfg\s*\(\s*(?:all\s*\([^)]*\btest\b[^)]*\)|test)\s*\)\s*\]")
FS_WRITE_RE = re.compile(r"\b(?:std::)?fs::write\s*\(")
WRITE_HELPER_FN_RE = re.compile(
    r"\bfn\s+[A-Za-z_]*(?:write_if_changed|write_if_different|sync_file)[A-Za-z0-9_]*\b[^{]*\{"
)
LOCAL_READ_COMPARE_RE = re.compile(
    r"\b(?:std::)?fs::(?:read|read_to_string)\s*\([^)]*\)\s*(?:\.ok\(\)|==|!=|is_ok)"
    r"|==\s*Ok\(|matches!\s*\(\s*(?:std::)?fs::(?:read|read_to_string)"
)
REMOVE_ZERO_RE = re.compile(r"\.remove\s*\(\s*0(?:usize)?\s*\)")
SINGLE_ITEM_GUARD_RE = re.compile(
    r"\b1\s*=>|\.len\s*\(\s*\)\s*==\s*1\b|\[_\]\s*=>|matches!\s*\([^)]*len\(\)\s*,\s*1\b"
)


def _strip_cfg_test_blocks(masked: str) -> str:
    chars = list(masked)
    for m in CFG_TEST_RE.finditer(masked):
        ob = masked.find("{", m.end())
        semi = masked.find(";", m.end())
        if semi != -1 and (ob == -1 or semi < ob):
            continue
        if ob == -1:
            continue
        cb = find_matching_delimiter(masked, ob, "{", "}")
        if cb == -1:
            continue
        for i in range(m.start(), cb + 1):
            if chars[i] != "\n":
                chars[i] = " "
    return "".join(chars)


def _scan_build_rs(rel: str, masked: str) -> list[Finding]:
    if not rel.endswith("/build.rs") and rel != "build.rs":
        return []
    helper_spans: list[tuple[int, int]] = []
    for hm in WRITE_HELPER_FN_RE.finditer(masked):
        ob = hm.end() - 1
        cb = find_matching_delimiter(masked, ob, "{", "}")
        if cb != -1:
            helper_spans.append((ob, cb))

    spec = RULE_BY_ID["rust-build-rs-unconditional-write"]
    findings: list[Finding] = []
    lines = masked.splitlines()
    for m in FS_WRITE_RE.finditer(masked):
        if any(s < m.start() < e for (s, e) in helper_spans):
            continue
        ln = line_number_at(masked, m.start())
        window = "\n".join(lines[max(0, ln - 13) : ln])
        if LOCAL_READ_COMPARE_RE.search(window):
            continue
        findings.append(Finding(
            rule_id=spec.id,
            pack=spec.pack,
            severity=spec.severity,
            file=rel,
            line=ln,
            message="Unconditional `fs::write(...)` in build.rs without reading/comparing existing bytes first",
            hint=spec.hint,
        ))
    return findings


def _scan_vec_remove_zero(rel: str, masked: str) -> list[Finding]:
    prod = _strip_cfg_test_blocks(masked)
    spec = RULE_BY_ID["rust-vec-remove-zero"]
    findings: list[Finding] = []
    lines = prod.splitlines()

    for m in REMOVE_ZERO_RE.finditer(prod):
        ln = line_number_at(prod, m.start())
        ctx = "\n".join(lines[max(0, ln - 3) : ln])
        if SINGLE_ITEM_GUARD_RE.search(ctx):
            continue
        findings.append(Finding(
            rule_id=spec.id,
            pack=spec.pack,
            severity=spec.severity,
            file=rel,
            line=ln,
            message="`.remove(0)` shifts all remaining elements O(n); prefer `VecDeque::pop_front()`",
            hint=spec.hint,
        ))
    return findings


def scan_file(rel: str, raw: str, masked: str) -> list[Finding]:
    findings = _scan_build_rs(rel, masked)
    findings.extend(_scan_vec_remove_zero(rel, masked))
    return findings


PACK = DoctorPack(
    name="rust",
    description="Rust crate build-time and runtime hot-path rules",
    roots=("cmux-tui/crates",),
    extensions=(".rs",),
    rules=RULES,
    scan_file=scan_file,
    prefilter_pattern=r"fs::write|\.remove\([ \t]*0",
    should_scan_raw=lambda rel, raw: rel.endswith("/build.rs") or rel == "build.rs" or ".remove(" in raw,
)
