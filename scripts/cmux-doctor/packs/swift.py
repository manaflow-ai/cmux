"""Swift macOS host pack for cmux-doctor."""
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
        id="swift-tracking-area-invisiblerect",
        pack="swift",
        severity="warn",
        title="Raw NSTrackingArea(.inVisibleRect) churn in updateTrackingAreas()",
        hint="Keep an existing .inVisibleRect NSTrackingArea alive across updateTrackingAreas() (or use a shared helper) instead of removing and recreating it.",
    ),
    RuleSpec(
        id="swift-task-sleep-in-chunk-or-loop",
        pack="swift",
        severity="warn",
        title="Unbounded Task { Task.sleep(...) } spawned in loop or hot event path",
        hint="Store and cancel/replace a single Task handle (or use DemandTimer) instead of spawning an unbounded sleeping Task per loop/chunk/event.",
    ),
)
RULE_BY_ID = {r.id: r for r in RULES}

UPDATE_TRACKING_RE = re.compile(r"\bfunc\s+updateTrackingAreas\s*\(\s*\)\s*\{")
TRACKING_AREA_INIT_RE = re.compile(r"\bNSTrackingArea\s*\(")

TASK_SPAWN_RE = re.compile(r"\bTask(?:\.detached)?\s*(?:\([^)]*\))?\s*\{")
TASK_SLEEP_RE = re.compile(r"\bTask\.sleep\s*\(")
LOOP_HEADER_RE = re.compile(r"\b(?:for|while)\b[^{;\n]*\{")
HOT_FUNC_RE = re.compile(
    r"\bfunc\s+("
    r"(?:update|handle|process|append|ingest|receive|stream|scroll|on|didReceive|didChange|didUpdate)[A-Z0-9_]\w*"
    r"|[A-Za-z_]\w*(?:Chunk|Chunks|Frame|Scroll|Output|Data|Event|Packet|Batch|Line|Row)[A-Za-z0-9_]*"
    r")\s*\("
)
WAKEUP_ANNOTATION_RE = re.compile(r"\b(?:wakeup-allow|task-owner)\s*:")


_ASSIGN_EQ_RE = re.compile(r"=\s*$")
_GUARD_EXISTING_RE = re.compile(r"==\s*nil|!=\s*nil|trackingAreas\.contains")


def _should_scan_raw(rel: str, raw: str) -> bool:
    if "updateTrackingAreas" in raw and "NSTrackingArea" in raw and ".inVisibleRect" in raw:
        return True
    return "Task.sleep" in raw


def _scan_tracking_areas(rel: str, masked: str) -> list[Finding]:
    if "updateTrackingAreas" not in masked or "NSTrackingArea" not in masked or ".inVisibleRect" not in masked:
        return []
    findings: list[Finding] = []
    spec = RULE_BY_ID["swift-tracking-area-invisiblerect"]

    for m in UPDATE_TRACKING_RE.finditer(masked):
        open_brace = m.end() - 1
        close_brace = find_matching_delimiter(masked, open_brace, "{", "}")
        if close_brace == -1:
            continue
        body = masked[open_brace : close_brace + 1]
        if "keepVisibleRectTrackingArea" in body:
            continue
        for tm in TRACKING_AREA_INIT_RE.finditer(body):
            open_paren = tm.end() - 1
            close_paren = find_matching_delimiter(body, open_paren, "(", ")")
            if close_paren == -1:
                continue
            args = body[open_paren : close_paren + 1]
            if ".inVisibleRect" not in args:
                continue
            removes = "removeTrackingArea" in body
            guards_existing = bool(_GUARD_EXISTING_RE.search(body, 0, tm.start()))
            if not removes and guards_existing:
                continue
            ln = line_number_at(masked, open_brace + tm.start())
            reason = (
                "tears down and recreates an .inVisibleRect NSTrackingArea inside updateTrackingAreas()"
                if removes
                else "allocates a raw .inVisibleRect NSTrackingArea inside updateTrackingAreas() without reusing existing area"
            )
            findings.append(Finding(
                rule_id=spec.id,
                pack=spec.pack,
                severity=spec.severity,
                file=rel,
                line=ln,
                message=f"`updateTrackingAreas()` {reason}",
                hint=spec.hint,
            ))
    return findings


def _is_managed_task(masked: str, raw: str, task_start: int, task_end: int, enclosing_start: int) -> bool:
    # Respect explicit repo-standard wakeup/task-owner annotations
    raw_window = raw[max(0, task_start - 200) : min(len(raw), task_end + 1)]
    if WAKEUP_ANNOTATION_RE.search(raw_window):
        return True
    # Assigned to a stored handle AND cancelled somewhere in the enclosing scope
    prefix = masked[enclosing_start:task_start]
    assigned = bool(_ASSIGN_EQ_RE.search(prefix[-120:]))
    cancels = ".cancel()" in prefix or "?.cancel()" in prefix
    return assigned and cancels


def _scan_task_sleep(rel: str, raw: str, masked: str) -> list[Finding]:
    if "Task.sleep" not in masked:
        return []
    sleeping_tasks: list[tuple[int, int]] = []
    for tm in TASK_SPAWN_RE.finditer(masked):
        ob = tm.end() - 1
        cb = find_matching_delimiter(masked, ob, "{", "}")
        if cb == -1:
            continue
        if TASK_SLEEP_RE.search(masked, ob, cb + 1):
            sleeping_tasks.append((tm.start(), cb))
    if not sleeping_tasks:
        return []

    findings: list[Finding] = []
    spec = RULE_BY_ID["swift-task-sleep-in-chunk-or-loop"]
    seen_lines: set[int] = set()

    hot_spans: list[tuple[int, int, str]] = []
    for m in LOOP_HEADER_RE.finditer(masked):
        ob = m.end() - 1
        cb = find_matching_delimiter(masked, ob, "{", "}")
        if cb != -1:
            hot_spans.append((ob, cb, "loop"))
    for m in HOT_FUNC_RE.finditer(masked):
        fn_name = m.group(1)
        open_paren = m.end() - 1
        close_paren = find_matching_delimiter(masked, open_paren, "(", ")")
        if close_paren == -1:
            continue
        ob = masked.find("{", close_paren)
        if ob == -1 or ob - close_paren > 120:
            continue
        cb = find_matching_delimiter(masked, ob, "{", "}")
        if cb != -1:
            hot_spans.append((ob, cb, f"func `{fn_name}`"))

    if not hot_spans:
        return findings

    for task_start, cb in sleeping_tasks:
        containing = [(s, e, label) for (s, e, label) in hot_spans if s < task_start < e]
        if not containing:
            continue
        enclosing_start = min(s for (s, _, _) in containing)
        if _is_managed_task(masked, raw, task_start, cb, enclosing_start):
            continue
        ln = line_number_at(masked, task_start)
        if ln in seen_lines:
            continue
        seen_lines.add(ln)
        findings.append(Finding(
            rule_id=spec.id,
            pack=spec.pack,
            severity=spec.severity,
            file=rel,
            line=ln,
            message=f"Unbounded `Task {{ ... Task.sleep(...) }}` spawned inside {containing[0][2]} without cancelling a stored task handle",
            hint=spec.hint,
        ))
    return findings


def scan_file(rel: str, raw: str, masked: str) -> list[Finding]:
    findings = _scan_tracking_areas(rel, masked)
    findings.extend(_scan_task_sleep(rel, raw, masked))
    return findings


PACK = DoctorPack(
    name="swift",
    description="macOS Swift host AppKit and Swift Concurrency rules",
    roots=("Packages/macOS/CmuxNext/Sources",),
    extensions=(".swift",),
    rules=RULES,
    scan_file=scan_file,
    prefilter_pattern=r"updateTrackingAreas|Task\.sleep",
    should_scan_raw=_should_scan_raw,
)
