"""WebViews performance & reliability pack for cmux-doctor."""
from __future__ import annotations

import re

from engine import (
    DoctorPack,
    Finding,
    RuleSpec,
    find_matching_delimiter,
    line_number_at,
    mask_c_style_comments_and_strings,
)

RULES = (
    RuleSpec(
        id="whole-store-subscribe",
        pack="webviews",
        severity="warn",
        title="Un-narrowed whole-store hook subscription",
        hint="Subscribe with a narrow selector (e.g. useSettingsSelector(s => s.field)) instead of reading the whole store object.",
    ),
    RuleSpec(
        id="scroll-hot-layout-or-flush",
        pack="webviews",
        severity="error",
        title="Synchronous layout read or flushSync inside scroll/wheel handler",
        hint="Never flushSync in a scroll/wheel handler, and never read layout after writing the DOM in one (a forced reflow): do the reads first, or move the writes into requestAnimationFrame. A read with no write before it is not flagged: layout is clean when the scroll event runs (p50 0.015 ms in Chromium), and only a read at the event is exact for an at-bottom test (cmux#84305).",
    ),
    RuleSpec(
        id="per-item-resize-observer",
        pack="webviews",
        severity="warn",
        title="Per-component ResizeObserver allocation",
        hint="Reuse a shared per-window ResizeObserver registry instead of allocating a new ResizeObserver per mounted component.",
    ),
    RuleSpec(
        id="unbounded-module-map",
        pack="webviews",
        severity="warn",
        title="Unbounded module-level Map/Set mutated without eviction",
        hint="Bound module-level caches with .delete()/.clear() or an explicit size cap, or switch to WeakMap/WeakSet.",
    ),
    RuleSpec(
        id="json-stringify-equality",
        pack="webviews",
        severity="warn",
        title="JSON.stringify equality comparison on hot path",
        hint="Replace JSON.stringify(...) === JSON.stringify(...) with a lightweight structural equality helper.",
    ),
)
RULE_BY_ID = {r.id: r for r in RULES}

WHOLE_STORE_ALLOWLIST = frozenset({
    "webviews/src/pages/settings/context.ts",
    "webviews/src/pages/settings/store.ts",
})
WHOLE_STORE_CALL_RE = re.compile(r"\b(useSettingsState)\s*\(\s*\)")

SCROLL_LISTENER_RE = re.compile(
    r"""addEventListener\s*\(\s*["'](?:scroll|wheel)["']\s*,\s*"""
)
JSX_SCROLL_PROP_RE = re.compile(r"\b(?:onScroll|onWheel)\s*=\s*\{")
HOT_LAYOUT_OR_FLUSH_RE = re.compile(
    r"\b(?:flushSync\s*\(|getBoundingClientRect\s*\(|getClientRects\s*\(|getComputedStyle\s*\()"
    r"|\.(?:offsetTop|offsetLeft|offsetWidth|offsetHeight|scrollHeight|scrollWidth|clientHeight|clientWidth)\b"
)
RAF_CALL_RE = re.compile(r"\brequestAnimationFrame\s*\(")
FLUSH_SYNC_RE = re.compile(r"\bflushSync\s*\(")
# A DOM write that dirties style or layout, so that a later layout read in the same handler forces a reflow.
DOM_WRITE_RE = re.compile(
    r"\.style\b\s*[.\[=](?!=)|\.(?:scrollTop|scrollLeft|textContent|innerHTML|innerText|className|hidden)\s*=(?!=)"
    r"|\.dataset\.[A-Za-z_$][\w$]*\s*=(?!=)|\.classList\.(?:add|remove|toggle|replace)\s*\("
    r"|\.(?:setAttribute|removeAttribute|toggleAttribute|appendChild|insertBefore|replaceChildren|append|prepend"
    r"|before|after|remove|scrollTo|scrollBy|scrollIntoView)\s*\("
)


def _hot_hit(sync_body: str):
    """The match to report in a handler body that runs synchronously: a flushSync, or a layout read after a DOM write."""
    flush = FLUSH_SYNC_RE.search(sync_body)
    write = DOM_WRITE_RE.search(sync_body)
    read = None
    if write:
        read = next((m for m in HOT_LAYOUT_OR_FLUSH_RE.finditer(sync_body, write.end())
                     if not m.group(0).startswith("flushSync")), None)
    hits = [m for m in (flush, read) if m]
    return min(hits, key=lambda m: m.start()) if hits else None

RESIZE_OBSERVER_NEW_RE = re.compile(r"\bnew\s+(?:[A-Za-z_$][\w$]*\.)*ResizeObserver\s*\(")
SHARED_RO_ALLOW_FRAGMENTS = (
    "scrollers.ts",
    "moreBelow.ts",
    "glass-host/",
    "mountChromePage.tsx",
    "sharedResizeObserver",
    "resizeObserver",
)

MODULE_MAP_SET_RE = re.compile(
    r"^(?:export\s+)?const\s+([A-Za-z_$][\w$]*)(?:\s*:\s*[^=\n]+)?\s*=\s*new\s+(Map|Set)(?:<[^>\n]+>)?\s*\(",
    re.MULTILINE,
)

JSON_EQ_RE = re.compile(
    r"\bJSON\.stringify\s*\([^;\n]*\)\s*(?:===|!==|==|!=)\s*JSON\.stringify\s*\("
)


def _strip_raf_blocks(body: str) -> str:
    chars = list(body)
    for m in RAF_CALL_RE.finditer(body):
        open_paren = body.find("(", m.start())
        if open_paren == -1:
            continue
        close_paren = find_matching_delimiter(body, open_paren, "(", ")")
        if close_paren == -1:
            continue
        for i in range(open_paren, close_paren + 1):
            if chars[i] != "\n":
                chars[i] = " "
    return "".join(chars)


def _scan_scroll_hot(rel: str, raw: str, masked: str) -> list[Finding]:
    findings: list[Finding] = []
    seen_lines: set[int] = set()

    if "addEventListener" in masked:
        keep_str = mask_c_style_comments_and_strings(raw, keep_strings=True)
        for m in SCROLL_LISTENER_RE.finditer(keep_str):
            search_from = m.end()
            head = masked[search_from : search_from + 120]
            brace_rel = head.find("{")
            if brace_rel == -1:
                continue
            prefix = head[:brace_rel]
            if ";" in prefix:
                continue
            brace_idx = search_from + brace_rel
            end_idx = find_matching_delimiter(masked, brace_idx, "{", "}")
            if end_idx == -1:
                continue
            body = masked[brace_idx : end_idx + 1]
            sync_body = _strip_raf_blocks(body)
            hit = _hot_hit(sync_body)
            if hit:
                ln = line_number_at(masked, brace_idx + hit.start())
                if ln not in seen_lines:
                    seen_lines.add(ln)
                    spec = RULE_BY_ID["scroll-hot-layout-or-flush"]
                    tok = hit.group(0).strip().rstrip("(")
                    findings.append(Finding(
                        rule_id=spec.id,
                        pack=spec.pack,
                        severity=spec.severity,
                        file=rel,
                        line=ln,
                        message=f"`{tok}` inside a scroll/wheel listener" + ("" if tok == "flushSync" else ", after a DOM write: a forced reflow"),
                        hint=spec.hint,
                    ))

    if "onScroll" in masked or "onWheel" in masked:
        for m in JSX_SCROLL_PROP_RE.finditer(masked):
            outer_open = m.end() - 1
            outer_close = find_matching_delimiter(masked, outer_open, "{", "}")
            if outer_close == -1:
                continue
            prop_body = masked[outer_open : outer_close + 1]
            if "=>" not in prop_body and "function" not in prop_body:
                continue
            sync_body = _strip_raf_blocks(prop_body)
            hit = _hot_hit(sync_body)
            if hit:
                ln = line_number_at(masked, outer_open + hit.start())
                if ln not in seen_lines:
                    seen_lines.add(ln)
                    spec = RULE_BY_ID["scroll-hot-layout-or-flush"]
                    tok = hit.group(0).strip().rstrip("(")
                    findings.append(Finding(
                        rule_id=spec.id,
                        pack=spec.pack,
                        severity=spec.severity,
                        file=rel,
                        line=ln,
                        message=f"`{tok}` inside an inline JSX onScroll/onWheel handler" + ("" if tok == "flushSync" else ", after a DOM write: a forced reflow"),
                        hint=spec.hint,
                    ))

    return findings

def _scan_unbounded_module_maps(rel: str, masked: str) -> list[Finding]:
    findings: list[Finding] = []
    spec = RULE_BY_ID["unbounded-module-map"]
    for m in MODULE_MAP_SET_RE.finditer(masked):
        name = m.group(1)
        kind = m.group(2)
        mutate_pat = r"\b" + re.escape(name) + (r"\.set\s*\(" if kind == "Map" else r"\.add\s*\(")
        if not re.search(mutate_pat, masked):
            continue
        evict_pat = (
            r"\b" + re.escape(name) + r"\.(?:delete|clear)\s*\("
            r"|\b" + re.escape(name) + r"\.size\s*(?:>=|>)"
        )
        if re.search(evict_pat, masked):
            continue
        ln = line_number_at(masked, m.start())
        method = "set" if kind == "Map" else "add"
        findings.append(Finding(
            rule_id=spec.id,
            pack=spec.pack,
            severity=spec.severity,
            file=rel,
            line=ln,
            message=f"Module-level `{name} = new {kind}(...)` is mutated with .{method}() but never evicted or bounded",
            hint=spec.hint,
        ))
    return findings


def scan_file(rel: str, raw: str, masked: str) -> list[Finding]:
    findings: list[Finding] = []

    if rel not in WHOLE_STORE_ALLOWLIST:
        spec = RULE_BY_ID["whole-store-subscribe"]
        for m in WHOLE_STORE_CALL_RE.finditer(masked):
            before = masked[max(0, m.start() - 20) : m.start()]
            if re.search(r"\bfunction\s+$", before):
                continue
            ln = line_number_at(masked, m.start())
            findings.append(Finding(
                rule_id=spec.id,
                pack=spec.pack,
                severity=spec.severity,
                file=rel,
                line=ln,
                message=f"Whole-store `{m.group(1)}()` subscription re-renders on unrelated store updates",
                hint=spec.hint,
            ))

    findings.extend(_scan_scroll_hot(rel, raw, masked))

    if rel.endswith(".tsx") and not any(frag in rel for frag in SHARED_RO_ALLOW_FRAGMENTS):
        spec = RULE_BY_ID["per-item-resize-observer"]
        for m in RESIZE_OBSERVER_NEW_RE.finditer(masked):
            ln = line_number_at(masked, m.start())
            findings.append(Finding(
                rule_id=spec.id,
                pack=spec.pack,
                severity=spec.severity,
                file=rel,
                line=ln,
                message="Component allocates its own ResizeObserver instance instead of sharing one per window",
                hint=spec.hint,
            ))

    findings.extend(_scan_unbounded_module_maps(rel, masked))

    spec = RULE_BY_ID["json-stringify-equality"]
    for m in JSON_EQ_RE.finditer(masked):
        ln = line_number_at(masked, m.start())
        findings.append(Finding(
            rule_id=spec.id,
            pack=spec.pack,
            severity=spec.severity,
            file=rel,
            line=ln,
            message="Comparing values with JSON.stringify(...) === JSON.stringify(...) allocates on every call",
            hint=spec.hint,
        ))

    return findings


PACK = DoctorPack(
    name="webviews",
    description="React / TypeScript WebViews render, scroll, observer, and memory rules",
    roots=("webviews/src",),
    extensions=(".ts", ".tsx"),
    rules=RULES,
    scan_file=scan_file,
    prefilter_pattern=r"""useSettingsState|addEventListener[ \t]*\([ \t]*['"](scroll|wheel)['"]|on(Scroll|Wheel)[ \t]*=[ \t]*\{[^}]*(=>|function)|ResizeObserver|^(export )?const .*new (Map|Set)|JSON\.stringify.*JSON\.stringify""",
)
