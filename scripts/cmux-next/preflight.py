#!/usr/bin/env python3
"""Fast changed-file-scoped pre-push verifier (`cmux-preflight`).

Runs applicable cheap land-gate checks in parallel before `git push` so agents
and developers catch design-token, Fast Refresh export, surface-bypass,
fixed-wait, Rust panic-ratchet, acpmux protocol-IR, Swift logic/arch/egress,
private-name, and PR-title trap issues in <2-3 s instead of waiting 10-15 min
on CI.

Usage:
  python3 scripts/cmux-next/preflight.py [--base REF] [--title "..."] [--body-file PATH] [--json]
  python3 scripts/cmux-next/preflight.py --files path1 path2 ... [--no-subprocesses]
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Callable

_HERE = str(Path(__file__).resolve().parent)
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)
import webviews_motion_literals as _wml  # noqa: E402

ROOT_DEFAULT = Path(__file__).resolve().parents[2]
DEFAULT_BASES = ("origin/feat-cmux-next", "feat-cmux-next", "origin/main", "main", "HEAD~1")

# Rust panic ratchet lint names (mirrors scripts/cmux-next/rust_panic_ratchet.py).
RUST_PANIC_LINTS = (
    "unwrap_used",
    "expect_used",
    "panic",
    "unreachable",
    "todo",
    "unimplemented",
    "indexing_slicing",
    "string_slice",
    "panic_in_result_fn",
    "arithmetic_side_effects",
    "cast_possible_truncation",
)
RUST_PANIC_LINT_SET = frozenset(RUST_PANIC_LINTS)
RUST_FROZEN_CRATES = frozenset({"cmux-holder-v3"})

RUST_PANIC_PATTERNS: tuple[tuple[str, re.Pattern[str], str], ...] = (
    ("clippy::unwrap_used", re.compile(r"\.unwrap\s*\(\s*\)"), "handle the Result/Option explicitly (e.g. `?`, `unwrap_or_else`, or `if let`)"),
    ("clippy::expect_used", re.compile(r"\.expect\s*\("), "return a typed error instead of `.expect(...)` in production Rust"),
    ("clippy::panic", re.compile(r"(?<![\w:])panic!\s*\("), "return Result instead of panicking in production code"),
    ("clippy::unreachable", re.compile(r"(?<![\w:])unreachable!\s*\("), "handle the branch without `unreachable!` or narrow the type"),
    ("clippy::todo", re.compile(r"(?<![\w:])todo!\s*\("), "implement the branch before pushing"),
    ("clippy::unimplemented", re.compile(r"(?<![\w:])unimplemented!\s*\("), "return an explicit error instead of `unimplemented!`"),
)
RUST_ALLOW_ATTR = re.compile(r"#!?\[(?:cfg_attr\([^\]]*?,\s*)?(allow|expect)\(([^\]]*)\)\]")
RUST_CLIPPY_LINT = re.compile(r"clippy::(\w+)")
RUST_REASON = re.compile(r"\breason\s*=")

# Webviews fast diff-scoped rules (mirrors check:design-tokens, check:refresh-exports, check:surface-bypass, check:fixed-waits).
WEB_DURATION_LITERAL = re.compile(r"""(?<![\w-])['"`]\d+(?:\.\d+)?m?s['"`]|:\s*\d+(?:\.\d+)?ms\b""")
WEB_HEX_COLOR = re.compile(r"""(?<![\w&])#[0-9a-fA-F]{3,8}\b""")
WEB_REFRESH_BAD_EXPORT = re.compile(
    r"^\s*export\s+(?:async\s+)?(?:const|let|var|function|enum)\s+([a-z_][A-Za-z0-9_]*)\b"
)
WEB_SURFACE_TITLE_ATTR = re.compile(r"""<[A-Za-z][\w.-]*(?:[^>]|\n)*?\btitle\s*=\s*(?:["'{])""")
WEB_SURFACE_NATIVE_DIALOG = re.compile(r"\bwindow\.(?:alert|confirm|prompt)\s*\(")
WEB_FIXED_WAIT_TIMEOUT = re.compile(
    r"\b(?:setTimeout\s*\([^,\n]+,\s*[1-9]\d*|waitForTimeout\s*\(\s*[1-9]\d*|new\s+Promise\s*\([^)]*setTimeout)"
)

# acpmux protocol IR rules (mirrors scripts/ci/acpmux_protocol_ir_gate.py).
ACPMUX_SPEC_DIR = "cmux-tui/crates/acpmux/spec/"
ACPMUX_PROTOCOL_DIR = "cmux-tui/crates/acpmux/src/protocol/"
ACPMUX_PROTOCOL_JSON = "cmux-tui/crates/acpmux/spec/acpmux-protocol.json"
ACPMUX_ABI_JSON = "cmux-tui/crates/acpmux/spec/acpmux-abi.surface.json"
ACPMUX_SCHEMA_CRATES = re.compile(r"^cmux-tui/crates/(acpmux|acpmux-[a-z0-9-]+|cmux-wallpaper|cmux-wallpaper-signature)/src/.+\.rs$")
ACPMUX_SCHEMA_TEXT = re.compile(r"\bJsonSchema\b|\bschemars\b")

# Swift egress quick check.
SWIFT_EGRESS_ROOTS = ("Packages/Shared/CmuxAuthRuntime/", "Packages/macOS/CmuxNext/")
SWIFT_URLSESSION_SHARED = re.compile(r"\bURLSession\.shared\b")

# PR title trap patterns that escalate risk-tier or trigger unintended behavior-change holds.
TITLE_TRAP_RULES: tuple[tuple[str, re.Pattern[str], str], ...] = (
    (
        "title-behavior-trap",
        re.compile(r"\b(flips?|switches?\s+default|changes?\s+default|replaces?\s+default|drops?\s+support|breaking)\b", re.I),
        "word can trigger a behavior-change merge hold; reword (e.g. 'updates', 'narrows', 'avoids') if this is a non-breaking refactor/perf fix",
    ),
    (
        "title-risk-trap",
        re.compile(r"\b(subscriptions?|billing|checkout|payments?|oauth|credentials?|keychain)\b", re.I),
        "word can escalate risk-tier/review gates; use 'selectors', 'listeners', or 'observers' unless actually touching billing/auth",
    ),
)

FILE_LINE_RE = re.compile(r"([A-Za-z0-9_./-]+\.(?:tsx?|mjs|cjs|jsx?|rs|swift|py|sh|json|yml|yaml)):(\d+)")


@dataclass
class Finding:
    file: str
    line: int
    rule: str
    message: str
    hint: str = ""


@dataclass
class CheckResult:
    id: str
    status: str  # PASS | FAIL | WARN | SKIP
    elapsed_ms: int
    summary: str
    findings: list[Finding] = field(default_factory=list)
    command: str = ""


def run_git(repo: Path, args: list[str], timeout: float = 10.0) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def resolve_base(repo: Path, explicit: str | None) -> str | None:
    if explicit:
        proc = run_git(repo, ["rev-parse", "--verify", f"{explicit}^{{commit}}"])
        return proc.stdout.strip() if proc.returncode == 0 else None
    for ref in DEFAULT_BASES:
        proc = run_git(repo, ["merge-base", ref, "HEAD"])
        if proc.returncode == 0 and proc.stdout.strip():
            return proc.stdout.strip()
    proc = run_git(repo, ["rev-parse", "--verify", "HEAD~1^{commit}"])
    return proc.stdout.strip() if proc.returncode == 0 else None


def discover_changed_files(repo: Path, base: str | None) -> list[str]:
    files: set[str] = set()
    if base:
        proc = run_git(repo, ["diff", "--name-only", "--diff-filter=ACMRT", f"{base}...HEAD"])
        if proc.returncode == 0:
            files.update(p.strip() for p in proc.stdout.splitlines() if p.strip())
    for extra in (
        ["diff", "--cached", "--name-only", "--diff-filter=ACMRT"],
        ["diff", "--name-only", "--diff-filter=ACMRT"],
        ["ls-files", "--others", "--exclude-standard"],
    ):
        proc = run_git(repo, extra)
        if proc.returncode == 0:
            files.update(p.strip() for p in proc.stdout.splitlines() if p.strip())
    return sorted(files)


def parse_added_lines(patch: str) -> list[tuple[int, str]]:
    added: list[tuple[int, str]] = []
    line_no = 0
    for raw in patch.splitlines():
        if raw.startswith("@@ "):
            m = re.search(r"\+(\d+)", raw)
            if m:
                line_no = int(m.group(1)) - 1
        elif raw.startswith("+") and not raw.startswith("+++"):
            line_no += 1
            added.append((line_no, raw[1:]))
    return added


def added_lines_for_file(repo: Path, base: str | None, rel: str) -> list[tuple[int, str]]:
    """Return (1-based line_no, text) for added lines in rel vs base, or all lines if untracked/new."""
    full = repo / rel
    if not full.is_file():
        return []
    if base:
        proc = run_git(repo, ["diff", "-U0", "--no-color", base, "--", rel])
        if proc.returncode == 0 and proc.stdout.strip():
            return parse_added_lines(proc.stdout)
        # Check if file existed at base (if it did and diff is empty, nothing added).
        existed = run_git(repo, ["cat-file", "-e", f"{base}:{rel}"]).returncode == 0
        if existed:
            return []
    # New or untracked file: every line is added.
    try:
        text = full.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    return list(enumerate(text.splitlines(), 1))


def batch_added_lines(repo: Path, base: str | None, changed: list[str]):
    """Share ordinary text patches within one invocation. Keep the per-file path for everything else."""
    paths = [p for p in changed if not p.startswith("tests/") and not p.endswith(".md")
             and re.fullmatch(r"[A-Za-z0-9_./-]+", p) and (repo / p).is_file() and not (repo / p).is_symlink()]
    if not base or len(paths) < 2:
        return added_lines_for_file

    patches = {}
    for start in range(0, len(paths), 128):
        batch = paths[start:start + 128]
        try:
            proc = run_git(repo, ["diff", "--no-renames", "--src-prefix=a/", "--dst-prefix=b/",
                                  "-U0", "--no-color", base, "--", *batch])
        except (OSError, UnicodeError, subprocess.TimeoutExpired):
            continue
        if proc.returncode:
            continue
        # With renames disabled a moved destination gets the same full patch as a single-path diff.
        for part in re.split(r"(?m)^diff --git ", proc.stdout)[1:]:
            header, _, patch = part.partition("\n")
            match = re.fullmatch(r"a/(\S+) b/\1", header)
            if match and match[1] in batch and "\n@@ " in patch:
                patches[match[1]] = parse_added_lines(patch)

    def read(root: Path, ref: str | None, rel: str) -> list[tuple[int, str]]:
        if root == repo and ref == base and rel in patches:
            return patches[rel]
        return added_lines_for_file(root, ref, rel)

    return read


def strip_c_like_comments_and_strings(line: str, keep_strings: bool = False) -> str:
    """Fast single-line stripper for // comments (and optionally string literals)."""
    out: list[str] = []
    i = 0
    n = len(line)
    in_str: str | None = None
    while i < n:
        ch = line[i]
        if in_str is not None:
            if ch == "\\" and i + 1 < n:
                if keep_strings:
                    out.append(line[i : i + 2])
                i += 2
                continue
            if ch == in_str:
                in_str = None
                if keep_strings:
                    out.append(ch)
            elif keep_strings:
                out.append(ch)
            i += 1
            continue
        if ch == "/" and i + 1 < n and line[i + 1] == "/":
            break
        if ch in ('"', "'", "`"):
            in_str = ch
            if keep_strings:
                out.append(ch)
            i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def rust_cfg_test_lines(text: str) -> set[int]:
    """Return 1-based line numbers inside `#[cfg(test)]` modules/items (brace-tracked)."""
    test_lines: set[int] = set()
    lines = text.splitlines()
    armed = False
    depth = 0
    in_block = False
    for lineno, raw in enumerate(lines, 1):
        stripped = raw.strip()
        if not in_block:
            if re.search(r"#\[\s*cfg\s*\(\s*test\s*\)\s*\]", stripped):
                armed = True
                test_lines.add(lineno)
                continue
            if armed:
                test_lines.add(lineno)
                code = strip_c_like_comments_and_strings(raw)
                opens = code.count("{")
                closes = code.count("}")
                if opens > 0:
                    depth = opens - closes
                    if depth > 0:
                        in_block = True
                    armed = False
                elif ";" in code:
                    armed = False
        else:
            test_lines.add(lineno)
            code = strip_c_like_comments_and_strings(raw)
            depth += code.count("{") - code.count("}")
            if depth <= 0:
                in_block = False
                depth = 0
    return test_lines


def is_rust_production_file(rel: str) -> bool:
    norm = rel.replace("\\", "/")
    if not norm.endswith(".rs"):
        return False
    parts = norm.split("/")
    if len(parts) < 4 or parts[0] != "cmux-tui" or parts[1] not in ("crates", "bindings"):
        return False
    if parts[2] in RUST_FROZEN_CRATES:
        return False
    if parts[3] != "src":
        return False
    if parts[-1] == "build.rs" or parts[-1].endswith("_test.rs") or "tests" in parts[3:-1]:
        return False
    return True


def check_rust_panic_ratchet(repo: Path, base: str | None, rust_files: list[str],
                             read_added=added_lines_for_file) -> CheckResult:
    t0 = time.monotonic()
    findings: list[Finding] = []
    prod_files = [f for f in rust_files if is_rust_production_file(f)]
    if not prod_files:
        return CheckResult(
            id="rust:panic-ratchet",
            status="SKIP",
            elapsed_ms=int((time.monotonic() - t0) * 1000),
            summary="no production Rust files changed",
        )
    for rel in prod_files:
        full = repo / rel
        if not full.is_file():
            continue
        text = full.read_text(encoding="utf-8", errors="replace")
        all_lines = text.splitlines()
        test_lines = rust_cfg_test_lines(text)
        added = read_added(repo, base, rel)
        for lineno, raw in added:
            if lineno in test_lines:
                continue
            # Check allow/expect attributes targeting panic ratchet lints.
            for m in RUST_ALLOW_ATTR.finditer(raw):
                kind, body = m.group(1), m.group(2)
                lints = [lm.group(1) for lm in RUST_CLIPPY_LINT.finditer(body) if lm.group(1) in RUST_PANIC_LINT_SET]
                if not lints:
                    continue
                if kind == "expect":
                    findings.append(Finding(
                        file=rel,
                        line=lineno,
                        rule="panic-allow-kind",
                        message=f"use `#[allow(clippy::{lints[0]}, reason = \"...\")]`, not `#[expect(...)]`",
                        hint="rust_panic_ratchet.py requires `allow` with `reason = \"...\"`",
                    ))
                elif not RUST_REASON.search(body):
                    findings.append(Finding(
                        file=rel,
                        line=lineno,
                        rule="panic-allow-reason",
                        message=f"`#[allow(clippy::{lints[0]})]` is missing `reason = \"...\"`",
                        hint=f"add `reason = \"why it cannot panic\"` to `#[allow(clippy::{lints[0]}, reason = \"...\")]`",
                    ))
            if "crash-allow:" in raw:
                continue
            # Skip lines immediately preceded by a reasoned #[allow(clippy::..., reason = "...")] attribute.
            prev_window = "\n".join(all_lines[max(0, lineno - 4) : lineno - 1])
            code = strip_c_like_comments_and_strings(raw)
            for rule, rx, hint in RUST_PANIC_PATTERNS:
                if rx.search(code):
                    short_lint = rule.split("::", 1)[1]
                    if short_lint in prev_window and RUST_REASON.search(prev_window):
                        continue
                    findings.append(Finding(
                        file=rel,
                        line=lineno,
                        rule=rule,
                        message=f"new `{rule}` hit in production Rust: {raw.strip()[:100]}",
                        hint=hint,
                    ))
    elapsed = int((time.monotonic() - t0) * 1000)
    if findings:
        return CheckResult(
            id="rust:panic-ratchet",
            status="FAIL",
            elapsed_ms=elapsed,
            summary=f"{len(findings)} new production Rust panic hit(s) in {len(prod_files)} file(s)",
            findings=findings,
            command="scripts/cmux-next/rust_panic_ratchet.py",
        )
    return CheckResult(
        id="rust:panic-ratchet",
        status="PASS",
        elapsed_ms=elapsed,
        summary=f"0 new panic hits across {len(prod_files)} production Rust file(s)",
    )


def check_acpmux_protocol_ir(repo: Path, base: str | None, changed: list[str]) -> CheckResult:
    t0 = time.monotonic()
    ir_inputs: list[str] = []
    for rel in changed:
        norm = rel.replace("\\", "/")
        if norm.startswith(ACPMUX_PROTOCOL_DIR):
            ir_inputs.append(norm)
        elif ACPMUX_SCHEMA_CRATES.match(norm):
            full = repo / norm
            head_txt = full.read_text(encoding="utf-8", errors="replace") if full.is_file() else ""
            base_txt = ""
            if base:
                p = run_git(repo, ["show", f"{base}:{norm}"])
                if p.returncode == 0:
                    base_txt = p.stdout
            if ACPMUX_SCHEMA_TEXT.search(head_txt) or ACPMUX_SCHEMA_TEXT.search(base_txt):
                ir_inputs.append(norm)
    if not ir_inputs:
        return CheckResult(
            id="acpmux:protocol-ir",
            status="SKIP",
            elapsed_ms=int((time.monotonic() - t0) * 1000),
            summary="no acpmux protocol/schema inputs changed",
        )
    changed_set = {p.replace("\\", "/") for p in changed}
    findings: list[Finding] = []
    if ACPMUX_PROTOCOL_JSON not in changed_set:
        findings.append(Finding(
            file=ir_inputs[0],
            line=1,
            rule="acpmux-protocol-ir",
            message=f"protocol/schema input(s) changed ({', '.join(ir_inputs[:3])}) without updating {ACPMUX_PROTOCOL_JSON}",
            hint="regenerate IR: `cargo run --manifest-path cmux-tui/Cargo.toml --bin acpmux-protocol-ir > cmux-tui/crates/acpmux/spec/acpmux-protocol.json` (or verify zero IR diff via `python3 scripts/ci/acpmux_protocol_ir_gate.py`)",
        ))
    elapsed = int((time.monotonic() - t0) * 1000)
    if findings:
        return CheckResult(
            id="acpmux:protocol-ir",
            status="FAIL",
            elapsed_ms=elapsed,
            summary=f"{ACPMUX_PROTOCOL_JSON} not updated alongside {len(ir_inputs)} protocol/schema file(s)",
            findings=findings,
            command="python3 scripts/ci/acpmux_protocol_ir_gate.py",
        )
    return CheckResult(
        id="acpmux:protocol-ir",
        status="PASS",
        elapsed_ms=elapsed,
        summary=f"{ACPMUX_PROTOCOL_JSON} updated alongside {len(ir_inputs)} protocol/schema file(s)",
    )


def check_webviews_diff_fast(repo: Path, base: str | None, web_files: list[str],
                             read_added=added_lines_for_file) -> list[CheckResult]:
    """Ultra-fast (<50ms) diff-scoped webviews checks covering design-tokens, refresh-exports, surface-bypass, fixed-waits."""
    dt_findings: list[Finding] = []
    re_findings: list[Finding] = []
    sb_findings: list[Finding] = []
    fw_findings: list[Finding] = []
    t0 = time.monotonic()

    elapsed_scale = _wml.load_scale(repo)
    seen_dt_lines: set[tuple[str, int]] = set()
    for rel in web_files:
        norm = rel.replace("\\", "/")
        if not norm.startswith("webviews/") or norm.startswith("webviews/scripts/"):
            continue
        is_code = norm.endswith((".ts", ".tsx", ".js", ".jsx", ".css"))
        if not is_code:
            continue
        is_test = bool(re.search(r"(?:^|/)(?:__tests__|tests?)/|\.(?:test|spec)\.[jt]sx?$", norm))
        is_tsx = norm.endswith(".tsx")
        added = read_added(repo, base, norm)
        for lineno, raw in added:
            stripped = raw.strip()
            if stripped.startswith(("//", "/*", "*")):
                continue
            # 1. design-tokens: hardcoded duration literals (e.g. "120ms" even in tests, #84287) or hex colors.
            if not norm.endswith(".json") and "tokens" not in Path(norm).name.lower():
                if WEB_DURATION_LITERAL.search(raw) and "var(--" not in raw:
                    seen_dt_lines.add((norm, lineno))
                    dt_findings.append(Finding(
                        file=norm,
                        line=lineno,
                        rule="check:design-tokens",
                        message=f"hardcoded duration literal: {stripped[:100]}",
                        hint="use a motion token (e.g. `var(--motion-...)` or token constant) instead of raw `ms` literals",
                    ))
                elif not is_test and WEB_HEX_COLOR.search(raw) and "var(--" not in raw:
                    dt_findings.append(Finding(
                        file=norm,
                        line=lineno,
                        rule="check:design-tokens",
                        message=f"hardcoded hex color literal: {stripped[:100]}",
                        hint="use a semantic CSS color token (`var(--...)`) instead of raw `#hex`",
                    ))
        # 1b. design-tokens motion-literal parity (numeric `cachedLagMs = 120`, `{ atMs: 120 }`, `expect(x.durationMs).toBe(180)`, scale strings).
        if _wml.is_scannable_webviews_script(norm):
            full_path = repo / norm
            if full_path.is_file():
                head_src = full_path.read_text(encoding="utf-8", errors="replace")
                base_src: str | None = None
                if base:
                    try:
                        base_proc = subprocess.run(
                            ["git", "-C", str(repo), "show", f"{base}:{norm}"],
                            capture_output=True,
                            text=True,
                            encoding="utf-8",
                            errors="replace",
                            timeout=10,
                        )
                        if base_proc.returncode == 0:
                            base_src = base_proc.stdout
                    except subprocess.TimeoutExpired:
                        base_src = None
                for hit in _wml.diff_script_motion_literals(norm, head_src, base_src, elapsed_scale):
                    if (norm, hit.line) in seen_dt_lines:
                        continue
                    seen_dt_lines.add((norm, hit.line))
                    dt_findings.append(Finding(
                        file=norm,
                        line=hit.line,
                        rule="check:design-tokens",
                        message=f"hand-typed motion-scale literal ({hit.property} `{hit.value}`)",
                        hint="import from `webviews/src/motion/scale.generated.ts` (`MOTION_MS.*`) or add `// motion-allow: <reason>`",
                    ))
        for lineno, raw in added:
            stripped = raw.strip()
            if stripped.startswith(("//", "/*", "*")):
                continue
            # 2. refresh-exports: non-component value exports in non-test .tsx files (#84301, #84191).
            if is_tsx and not is_test:
                m_exp = WEB_REFRESH_BAD_EXPORT.match(raw)
                if m_exp:
                    sym = m_exp.group(1)
                    re_findings.append(Finding(
                        file=norm,
                        line=lineno,
                        rule="check:refresh-exports",
                        message=f"non-component export `{sym}` in .tsx file breaks Fast Refresh",
                        hint=f"move `{sym}` to a sibling `.ts` module and re-import it here",
                    ))
            # 3. surface-bypass: native `title=` attribute or window.alert/confirm/prompt (#84191).
            if not is_test:
                if is_tsx and WEB_SURFACE_TITLE_ATTR.search(raw):
                    sb_findings.append(Finding(
                        file=norm,
                        line=lineno,
                        rule="check:surface-bypass",
                        message=f"native `title=` attribute bypasses custom tooltip surface: {stripped[:100]}",
                        hint="use `<Tooltip>` instead of a native `title=` attribute",
                    ))
                elif WEB_SURFACE_NATIVE_DIALOG.search(raw):
                    sb_findings.append(Finding(
                        file=norm,
                        line=lineno,
                        rule="check:surface-bypass",
                        message=f"native browser dialog bypasses app surface: {stripped[:100]}",
                        hint="use the design-system dialog/confirm component instead of `window.alert/confirm/prompt`",
                    ))
            # 4. fixed-waits: setTimeout / waitForTimeout with non-zero ms delay (#84191).
            if WEB_FIXED_WAIT_TIMEOUT.search(raw):
                fw_findings.append(Finding(
                    file=norm,
                    line=lineno,
                    rule="check:fixed-waits",
                    message=f"fixed time wait detected: {stripped[:100]}",
                    hint="wait on an explicit condition/DOM/event signal instead of a fixed timeout",
                ))

    elapsed = int((time.monotonic() - t0) * 1000)

    def pack(cid: str, found: list[Finding], cmd: str) -> CheckResult:
        if found:
            return CheckResult(id=cid, status="FAIL", elapsed_ms=elapsed, summary=f"{len(found)} violation(s)", findings=found, command=cmd)
        return CheckResult(id=cid, status="PASS", elapsed_ms=elapsed, summary=f"0 violations across {len(web_files)} webview file(s)", command=cmd)

    return [
        pack("webviews:design-tokens", dt_findings, "cd webviews && bun run check:design-tokens"),
        pack("webviews:refresh-exports", re_findings, "cd webviews && bun run check:refresh-exports"),
        pack("webviews:surface-bypass", sb_findings, "cd webviews && bun run check:surface-bypass"),
        pack("webviews:fixed-waits", fw_findings, "cd webviews && bun run check:fixed-waits"),
    ]


def check_title_and_body(title: str | None, body: str | None, changed: list[str]) -> CheckResult:
    t0 = time.monotonic()
    if not title and not body:
        return CheckResult(
            id="pr:title-lint",
            status="SKIP",
            elapsed_ms=0,
            summary="pass --title / --body-file to lint PR metadata",
        )
    findings: list[Finding] = []
    if title:
        for rule, rx, hint in TITLE_TRAP_RULES:
            for m in rx.finditer(title):
                findings.append(Finding(
                    file="<pr-title>",
                    line=1,
                    rule=rule,
                    message=f"PR title contains trap word `{m.group(0)}`: {title}",
                    hint=hint,
                ))
    if body is not None:
        touches_ui = any(
            p.startswith(("webviews/", "Packages/macOS/CmuxNext/Sources/")) and not p.endswith((".json", ".md"))
            for p in changed
        )
        if not touches_ui and "Visual:" not in body:
            findings.append(Finding(
                file="<pr-body>",
                line=1,
                rule="body-visual-none",
                message="non-UI PR body is missing `Visual: none`",
                hint="add `Visual: none` to skip unnecessary visual-proof review prompts",
            ))
        if title and re.match(r"^perf(?:\([^)]+\))?:", title) and "## Performance" not in body and "No perf numbers:" not in body:
            findings.append(Finding(
                file="<pr-body>",
                line=1,
                rule="body-perf-section",
                message="`perf:` PR body lacks `## Performance` table (or `No perf numbers: <why>`)",
                hint="include before/after timings in a `## Performance` section",
            ))
    elapsed = int((time.monotonic() - t0) * 1000)
    if findings:
        return CheckResult(
            id="pr:title-lint",
            status="WARN",
            elapsed_ms=elapsed,
            summary=f"{len(findings)} PR title/body trap warning(s)",
            findings=findings,
        )
    return CheckResult(id="pr:title-lint", status="PASS", elapsed_ms=elapsed, summary="PR title/body clean")


def check_swift_egress_fast(repo: Path, base: str | None, swift_files: list[str],
                            read_added=added_lines_for_file) -> CheckResult:
    t0 = time.monotonic()
    scoped = [f for f in swift_files if f.endswith(".swift") and f.startswith(SWIFT_EGRESS_ROOTS)]
    if not scoped:
        return CheckResult(id="swift:egress-quick", status="SKIP", elapsed_ms=0, summary="no Swift auth/app files changed")
    findings: list[Finding] = []
    for rel in scoped:
        for lineno, raw in read_added(repo, base, rel):
            code = strip_c_like_comments_and_strings(raw)
            if SWIFT_URLSESSION_SHARED.search(code):
                findings.append(Finding(
                    file=rel,
                    line=lineno,
                    rule="swift:egress-gate",
                    message=f"direct `URLSession.shared` bypasses EgressGate: {raw.strip()[:100]}",
                    hint="route network requests through the injected EgressGate / session client",
                ))
    elapsed = int((time.monotonic() - t0) * 1000)
    if findings:
        return CheckResult(
            id="swift:egress-quick",
            status="FAIL",
            elapsed_ms=elapsed,
            summary=f"{len(findings)} direct URLSession.shared site(s)",
            findings=findings,
            command="python3 -I scripts/ci/egress_new_sites.py",
        )
    return CheckResult(id="swift:egress-quick", status="PASS", elapsed_ms=elapsed, summary=f"0 ungated URLSession.shared sites in {len(scoped)} Swift file(s)")


def parse_subprocess_findings(output: str, rule: str, hint: str) -> list[Finding]:
    findings: list[Finding] = []
    seen: set[tuple[str, int, str]] = set()
    for raw in output.splitlines():
        line = raw.strip()
        if not line:
            continue
        m = FILE_LINE_RE.search(line)
        if m:
            f, ln = m.group(1), int(m.group(2))
            key = (f, ln, line[:80])
            if key not in seen:
                seen.add(key)
                findings.append(Finding(file=f, line=ln, rule=rule, message=line[:160], hint=hint))
        if len(findings) >= 12:
            break
    if not findings and output.strip():
        first = next((l.strip() for l in output.splitlines() if l.strip()), "check failed")
        findings.append(Finding(file="<check>", line=1, rule=rule, message=first[:160], hint=hint))
    return findings


def run_subprocess_check(
    cid: str,
    argv: list[str],
    cwd: Path,
    hint: str,
    timeout: float,
    env: dict[str, str] | None = None,
) -> CheckResult:
    t0 = time.monotonic()
    cmd_str = " ".join(argv)
    try:
        proc = subprocess.run(argv, cwd=str(cwd), capture_output=True, text=True, timeout=timeout, env=env)
    except FileNotFoundError:
        return CheckResult(id=cid, status="SKIP", elapsed_ms=int((time.monotonic() - t0) * 1000), summary=f"tool not found: {argv[0]}", command=cmd_str)
    except subprocess.TimeoutExpired:
        return CheckResult(
            id=cid,
            status="FAIL",
            elapsed_ms=int((time.monotonic() - t0) * 1000),
            summary=f"timed out after {timeout:.1f}s",
            findings=[Finding(file="<timeout>", line=1, rule=cid, message=f"exceeded {timeout:.1f}s", hint=hint)],
            command=cmd_str,
        )
    elapsed = int((time.monotonic() - t0) * 1000)
    combined = "\n".join(x for x in (proc.stdout, proc.stderr) if x)
    if proc.returncode == 0:
        return CheckResult(id=cid, status="PASS", elapsed_ms=elapsed, summary="ok", command=cmd_str)
    findings = parse_subprocess_findings(combined, cid, hint)
    return CheckResult(
        id=cid,
        status="FAIL",
        elapsed_ms=elapsed,
        summary=f"exit {proc.returncode} ({len(findings)} finding(s))",
        findings=findings,
        command=cmd_str,
    )


def check_private_names(
    repo: Path,
    base: str | None,
    changed: list[str],
    checker_path: str | None,
    timeout: float,
    read_added=added_lines_for_file,
) -> CheckResult:
    t0 = time.monotonic()
    if checker_path and Path(checker_path).is_file():
        local_script = repo / "scripts/ci/private_names_local.py"
        if local_script.is_file():
            head_sha = run_git(repo, ["rev-parse", "HEAD"]).stdout.strip()
            if head_sha:
                return run_subprocess_check(
                    "repo:private-names",
                    [sys.executable, str(local_script), checker_path, str(repo), head_sha, "manaflow-ai/cmux", "0"],
                    repo,
                    "remove private infrastructure/host names before pushing to the public repo",
                    timeout,
                )
    # Lightweight built-in hygiene check for hardcoded local developer home paths in added code.
    home_rx = re.compile(r"(?:/Users/[a-zA-Z0-9._-]+/|/home/[a-zA-Z0-9._-]+/)")
    findings: list[Finding] = []
    for rel in changed:
        if rel.startswith("tests/") or rel.endswith(".md"):
            continue
        for lineno, raw in read_added(repo, base, rel):
            if home_rx.search(raw) and "example" not in raw.lower():
                findings.append(Finding(
                    file=rel,
                    line=lineno,
                    rule="private-local-path",
                    message=f"hardcoded local home path in added line: {raw.strip()[:100]}",
                    hint="use `Path.home()` / `$HOME` / relative paths instead of a hardcoded user home directory",
                ))
    elapsed = int((time.monotonic() - t0) * 1000)
    if findings:
        return CheckResult(
            id="repo:private-names",
            status="WARN",
            elapsed_ms=elapsed,
            summary=f"{len(findings)} hardcoded local path warning(s)",
            findings=findings,
        )
    return CheckResult(id="repo:private-names", status="PASS", elapsed_ms=elapsed, summary=f"0 local-path hits across {len(changed)} file(s)")


def plan_checks(
    repo: Path,
    base: str | None,
    changed: list[str],
    title: str | None,
    body: str | None,
    checker_path: str | None,
    run_subprocesses: bool,
    timeout: float,
    read_added=added_lines_for_file,
) -> list[tuple[str, Callable[[], list[CheckResult]]]]:
    tasks: list[tuple[str, Callable[[], list[CheckResult]]]] = []
    web_files = [p for p in changed if p.startswith("webviews/")]
    rust_files = [p for p in changed if p.startswith("cmux-tui/") and p.endswith(".rs")]
    swift_files = [p for p in changed if p.startswith(("Packages/macOS/CmuxNext/", "Packages/Shared/")) and p.endswith(".swift")]
    acpmux_touched = any(
        p.startswith((ACPMUX_PROTOCOL_DIR, ACPMUX_SPEC_DIR)) or bool(ACPMUX_SCHEMA_CRATES.match(p))
        for p in changed
    )

    if title or body is not None:
        tasks.append(("pr:title-lint", lambda: [check_title_and_body(title, body, changed)]))

    tasks.append(("repo:private-names", lambda: [check_private_names(repo, base, changed, checker_path, timeout, read_added)]))

    def _run_scoped_webviews_check(
        cid: str,
        argv: list[str],
        wv_dir: Path,
        hint: str,
        files_for_env: list[str],
    ) -> list[CheckResult]:
        list_path: str | None = None
        try:
            with tempfile.NamedTemporaryFile(
                mode="w", suffix=".txt", prefix="preflight-wv-", delete=False, encoding="utf-8"
            ) as tf:
                list_path = tf.name
                tf.write("\n".join(files_for_env) + "\n")
            env = {**os.environ, "CMUX_WEB_LINT_CHANGED_FILES": list_path}
            return [run_subprocess_check(cid, argv, wv_dir, hint, timeout, env=env)]
        finally:
            if list_path:
                try:
                    os.unlink(list_path)
                except OSError:
                    pass

    if run_subprocesses:
        deleted_web: set[str] = set()
        if base:
            try:
                proc = run_git(
                    repo,
                    [
                        "diff",
                        "--name-only",
                        "--no-renames",
                        "--diff-filter=D",
                        base,
                        "--",
                        "webviews/",
                        _wml.SCALE_JSON_REL,
                    ],
                )
                if proc.returncode == 0:
                    deleted_web = {p.strip() for p in proc.stdout.splitlines() if p.strip()}
            except subprocess.TimeoutExpired:
                pass
        web_changed = sorted(set(web_files) | {p for p in deleted_web if p.startswith("webviews/")})
        dt_changed = sorted(
            {p for p in changed if p.startswith("webviews/") or p == _wml.SCALE_JSON_REL} | deleted_web
        )
    else:
        web_changed = []
        dt_changed = []

    if dt_changed and run_subprocesses:
        wv_dir = repo / "webviews"
        if (wv_dir / "scripts/check-design-tokens.ts").is_file() and shutil.which("bun"):
            tasks.append((
                "webviews:check:design-tokens",
                lambda wv_dir=wv_dir, files_for_env=dt_changed: _run_scoped_webviews_check(
                    "webviews:check:design-tokens",
                    ["bun", "scripts/check-design-tokens.ts"],
                    wv_dir,
                    "replace raw durations/colors with design tokens (run `cd webviews && bun run check:design-tokens`)",
                    files_for_env,
                ),
            ))

    if web_files:
        tasks.append(("webviews:diff-fast", lambda: check_webviews_diff_fast(repo, base, web_files, read_added)))

    if web_changed and run_subprocesses:
        wv_dir = repo / "webviews"
        if (wv_dir / "scripts/check-refresh-exports.mjs").is_file() and shutil.which("node"):
            tasks.append((
                "webviews:check:refresh-exports",
                lambda wv_dir=wv_dir, files_for_env=web_changed: _run_scoped_webviews_check(
                    "webviews:check:refresh-exports",
                    ["node", "scripts/check-refresh-exports.mjs"],
                    wv_dir,
                    "move non-component exports out of `.tsx` into a sibling `.ts` file",
                    files_for_env,
                ),
            ))
        if (wv_dir / "scripts/check-surface-bypass.ts").is_file() and shutil.which("bun"):
            tasks.append((
                "webviews:check:surface-bypass",
                lambda wv_dir=wv_dir, files_for_env=web_changed: _run_scoped_webviews_check(
                    "webviews:check:surface-bypass",
                    ["bun", "scripts/check-surface-bypass.ts"],
                    wv_dir,
                    "use `<Tooltip>` / design-system surfaces instead of native `title=` or browser dialogs",
                    files_for_env,
                ),
            ))
        if (wv_dir / "scripts/check-fixed-waits.ts").is_file() and shutil.which("bun"):
            tasks.append((
                "webviews:check:fixed-waits",
                lambda wv_dir=wv_dir, files_for_env=web_changed: _run_scoped_webviews_check(
                    "webviews:check:fixed-waits",
                    ["bun", "scripts/check-fixed-waits.ts"],
                    wv_dir,
                    "replace fixed setTimeout/sleep waits with condition-based waits",
                    files_for_env,
                ),
            ))

    if web_files and run_subprocesses:
        motion = repo / "scripts/cmux-next/gen-motion-scale.py"
        if motion.is_file() and any("motion" in p.lower() or "token" in p.lower() for p in web_files):
            tasks.append((
                "webviews:motion-scale",
                lambda: [run_subprocess_check(
                    "webviews:motion-scale",
                    [sys.executable, "-I", str(motion), "--check"],
                    repo,
                    "regenerate motion tokens: `python3 scripts/cmux-next/gen-motion-scale.py`",
                    timeout,
                )],
            ))

    if rust_files:
        tasks.append(("rust:panic-ratchet", lambda: [check_rust_panic_ratchet(repo, base, rust_files, read_added)]))
        godfiles = repo / "scripts/cmux-next/check-no-godfiles.sh"
        if run_subprocesses and godfiles.is_file() and base:
            args = ["bash", str(godfiles), "--only", "rust", "--base", base]
            for rf in rust_files:
                args.extend(["--file", rf])
            tasks.append((
                "rust:godfiles",
                lambda a=args: [run_subprocess_check(
                    "rust:godfiles",
                    a,
                    repo,
                    "split oversized Rust file before pushing (`scripts/cmux-next/check-no-godfiles.sh --only rust`)",
                    timeout,
                )],
            ))

    if acpmux_touched:
        tasks.append(("acpmux:protocol-ir", lambda: [check_acpmux_protocol_ir(repo, base, changed)]))
        swift_proto = repo / "scripts/ci/check-swift-acpmux-protocol.py"
        if run_subprocesses and swift_proto.is_file():
            tasks.append((
                "acpmux:swift-protocol",
                lambda: [run_subprocess_check(
                    "acpmux:swift-protocol",
                    [sys.executable, "-I", str(swift_proto), "--root", str(repo)],
                    repo,
                    "align Swift acpmux protocol bindings with Rust protocol types",
                    timeout,
                )],
            ))

    if swift_files:
        tasks.append(("swift:egress-quick", lambda: [check_swift_egress_fast(repo, base, swift_files, read_added)]))
        if run_subprocesses and base:
            swift_delta = repo / "scripts/cmux-next/swift-logic-delta.py"
            if swift_delta.is_file():
                tasks.append((
                    "swift:logic-delta",
                    lambda: [run_subprocess_check(
                        "swift:logic-delta",
                        [sys.executable, "-I", str(swift_delta), "--repo", str(repo), "--base", base, "--head", "HEAD", "--json"],
                        repo,
                        "keep new logic in Rust rather than growing Swift logic lines",
                        timeout,
                    )],
                ))
            arch = repo / "scripts/cmux-next/arch-ratchet.py"
            if arch.is_file():
                tasks.append((
                    "swift:arch-ratchet",
                    lambda: [run_subprocess_check(
                        "swift:arch-ratchet",
                        [sys.executable, "-I", str(arch), "--repo", str(repo), "--base", base, "--head", "HEAD"],
                        repo,
                        "fix architecture ratchet violation before pushing",
                        timeout,
                    )],
                ))
            godfiles = repo / "scripts/cmux-next/check-no-godfiles.sh"
            if godfiles.is_file():
                args = ["bash", str(godfiles), "--only", "swift", "--base", base]
                for sf in swift_files:
                    args.extend(["--file", sf])
                tasks.append((
                    "swift:godfiles",
                    lambda a=args: [run_subprocess_check(
                        "swift:godfiles",
                        a,
                        repo,
                        "split oversized Swift file/type before pushing",
                        timeout,
                    )],
                ))
            egress = repo / "scripts/ci/egress_new_sites.py"
            if egress.is_file():
                tasks.append((
                    "swift:egress-sites",
                    lambda: [run_subprocess_check(
                        "swift:egress-sites",
                        [sys.executable, "-I", str(egress), "--repo", str(repo), "--base", base, "--head", "HEAD"],
                        repo,
                        "route new network egress through EgressGate",
                        timeout,
                    )],
                ))

    return tasks


def run_preflight(
    repo: Path,
    base: str | None = None,
    files: list[str] | None = None,
    title: str | None = None,
    body: str | None = None,
    checker_path: str | None = None,
    run_subprocesses: bool = True,
    max_workers: int = 8,
    timeout: float = 15.0,
) -> dict:
    t0 = time.monotonic()
    resolved_base = resolve_base(repo, base)
    changed = sorted(set(files)) if files is not None else discover_changed_files(repo, resolved_base)
    tasks = plan_checks(
        read_added=batch_added_lines(repo, resolved_base, changed),
        repo=repo,
        base=resolved_base,
        changed=changed,
        title=title,
        body=body,
        checker_path=checker_path,
        run_subprocesses=run_subprocesses,
        timeout=timeout,
    )

    results: list[CheckResult] = []
    if tasks:
        workers = max(1, min(max_workers, len(tasks)))
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            futures = [(name, pool.submit(fn)) for name, fn in tasks]
            for _, fut in futures:
                results.extend(fut.result())

    total_ms = int((time.monotonic() - t0) * 1000)
    failed = [r for r in results if r.status == "FAIL"]
    warned = [r for r in results if r.status == "WARN"]
    return {
        "ok": len(failed) == 0,
        "elapsed_ms": total_ms,
        "base": resolved_base,
        "changed_files": changed,
        "failed_count": len(failed),
        "warn_count": len(warned),
        "checks": [asdict(r) for r in results],
    }


def format_human(report: dict) -> str:
    lines: list[str] = []
    status = "PASS" if report["ok"] else "FAIL"
    lines.append(
        f"cmux-preflight {status} ({report['elapsed_ms']} ms, {len(report['changed_files'])} changed file(s), "
        f"{report['failed_count']} failed, {report['warn_count']} warn)"
    )
    for chk in report["checks"]:
        lines.append(f"  [{chk['status']:4s}] {chk['id']:<30s} {chk['elapsed_ms']:4d} ms  {chk['summary']}")
        for f in chk["findings"]:
            hint = f"  -> {f['hint']}" if f.get("hint") else ""
            lines.append(f"         {f['file']}:{f['line']} [{f['rule']}] {f['message']}{hint}")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo", type=Path, default=ROOT_DEFAULT, help="repository root")
    ap.add_argument("--base", default=None, help="base commit/ref (default: merge-base with origin/feat-cmux-next)")
    ap.add_argument("--files", nargs="*", default=None, help="explicit changed files (relative to repo)")
    ap.add_argument("--title", default=None, help="PR title to lint for merge/risk trap words")
    ap.add_argument("--body", default=None, help="PR body text to lint")
    ap.add_argument("--body-file", type=Path, default=None, help="PR body markdown file to lint")
    ap.add_argument("--private-names-checker", default=os.environ.get("CMUX_PRIVATE_NAMES_CHECKER"), help="optional external private-names checker script")
    ap.add_argument("--no-subprocesses", action="store_true", help="run only built-in fast diff-scoped scanners")
    ap.add_argument("--list", action="store_true", help="print planned checks and exit 0")
    ap.add_argument("--jobs", type=int, default=8, help="max parallel worker threads (default: 8)")
    ap.add_argument("--timeout", type=float, default=15.0, help="per-check subprocess timeout in seconds")
    ap.add_argument("--json", action="store_true", help="emit machine-readable JSON")
    args = ap.parse_args(argv)

    repo = args.repo.resolve()
    body = args.body
    if args.body_file is not None:
        body = args.body_file.read_text(encoding="utf-8")

    if args.list:
        resolved_base = resolve_base(repo, args.base)
        changed = sorted(set(args.files)) if args.files is not None else discover_changed_files(repo, resolved_base)
        tasks = plan_checks(repo, resolved_base, changed, args.title, body, args.private_names_checker, not args.no_subprocesses, args.timeout)
        if args.json:
            print(json.dumps({"base": resolved_base, "changed_files": changed, "planned": [t[0] for t in tasks]}, indent=2))
        else:
            for name, _ in tasks:
                print(name)
        return 0

    report = run_preflight(
        repo=repo,
        base=args.base,
        files=args.files,
        title=args.title,
        body=body,
        checker_path=args.private_names_checker,
        run_subprocesses=not args.no_subprocesses,
        max_workers=args.jobs,
        timeout=args.timeout,
    )
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(format_human(report))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
