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


_NON_NL_RE = re.compile(r"[^\n]")
_SCROLL_LAYOUT_TOKENS = (
    "flushSync",
    "getBoundingClientRect",
    "getClientRects",
    "getComputedStyle",
    ".offsetTop",
    ".offsetLeft",
    ".offsetWidth",
    ".offsetHeight",
    ".scrollHeight",
    ".scrollWidth",
    ".clientHeight",
    ".clientWidth",
)
_FUNC_PREFIX_RE = re.compile(r"\bfunction\s+$")
_NEW_MAP_SET_RE = re.compile(r"new\s+(?:Map|Set)")
_NEW_MAP_SET_CALL_RE = re.compile(r"new\s+(?:Map|Set)(?:<[^>\n]+>)?\s*\(")


def _iter_module_map_sets(masked: str):
    """Yield every MODULE_MAP_SET_RE match anchored on `new Map/Set(` calls."""
    seen_starts: set[int] = set()
    starts_at_zero = masked.startswith(("const", "export"))
    for nm in _NEW_MAP_SET_CALL_RE.finditer(masked):
        pos = nm.start()
        nm_end = nm.end()
        cands: list[int] = []
        if starts_at_zero:
            cands.append(0)
        # Inside MODULE_MAP_SET_RE, `\nconst` / `\nexport` can appear at most 3 times
        # (declaration keyword, identifier name, and single-line type annotation).
        c = pos
        for _ in range(3):
            c = masked.rfind("\nconst", 0, c)
            if c < 0:
                break
            cands.append(c + 1)
        e = pos
        for _ in range(3):
            e = masked.rfind("\nexport", 0, e)
            if e < 0:
                break
            cands.append(e + 1)
        if not cands:
            continue
        cands.sort()
        prev = -1
        for cand in cands:
            if cand == prev or cand in seen_starts:
                continue
            prev = cand
            m = MODULE_MAP_SET_RE.match(masked, cand)
            if m is not None and m.end() == nm_end:
                seen_starts.add(cand)
                yield m
                break


def _iter_resize_observer_news(masked: str):
    """Yield every RESIZE_OBSERVER_NEW_RE match anchored on `ResizeObserver`."""
    pos = 0
    n = len(masked)
    while True:
        idx = masked.find("ResizeObserver", pos)
        if idx < 0:
            return
        pos = idx + 14
        j = pos
        while j < n and masked[j].isspace():
            j += 1
        if j >= n or masked[j] != "(":
            continue
        k = idx
        while k > 0 and not masked[k - 1].isspace():
            k -= 1
        ws_end = k
        while k > 0 and masked[k - 1].isspace():
            k -= 1
        if k == ws_end or k < 3 or masked[k - 3 : k] != "new":
            continue
        m = RESIZE_OBSERVER_NEW_RE.match(masked, k - 3)
        if m is not None and m.end() == j + 1:
            yield m


def _iter_json_eq(masked: str):
    """Yield every JSON_EQ_RE match anchored on `JSON.stringify`."""
    if "==" not in masked and "!=" not in masked:
        return
    pos = 0
    while True:
        idx = masked.find("JSON.stringify", pos)
        if idx < 0:
            return
        m = JSON_EQ_RE.match(masked, idx)
        if m is not None:
            yield m
            pos = m.end()
        else:
            pos = idx + 14


def _has_quoted_scroll_or_wheel(text: str) -> bool:
    return (
        "'scroll" in text
        or '"scroll' in text
        or "'wheel" in text
        or '"wheel' in text
    )


def _may_have_scroll_hot(text: str) -> bool:
    has_handler = (
        ("addEventListener" in text and _has_quoted_scroll_or_wheel(text))
        or "onScroll" in text
        or "onWheel" in text
    )
    return has_handler and any(tok in text for tok in _SCROLL_LAYOUT_TOKENS)


def _should_scan_raw(rel: str, raw: str) -> bool:
    if rel not in WHOLE_STORE_ALLOWLIST and "useSettingsState" in raw:
        return True
    if _may_have_scroll_hot(raw):
        return True
    if rel.endswith(".tsx") and "ResizeObserver" in raw and not any(frag in rel for frag in SHARED_RO_ALLOW_FRAGMENTS):
        return True
    if (
        "const" in raw
        and "new" in raw
        and ("Map" in raw or "Set" in raw)
        and (".set" in raw or ".add" in raw)
        and ("\nconst" in raw or "\nexport" in raw or raw.startswith(("const", "export")))
        and _NEW_MAP_SET_RE.search(raw)
    ):
        return True
    if "==" in raw or "!=" in raw:
        j = raw.find("JSON.stringify")
        if j >= 0 and raw.find("JSON.stringify", j + 14) >= 0:
            return True
    return False


def _blank_span(seg: str) -> str:
    return " " * len(seg) if "\n" not in seg else _NON_NL_RE.sub(" ", seg)


def _strip_raf_blocks(body: str) -> str:
    if "requestAnimationFrame" not in body:
        return body
    spans: list[tuple[int, int]] = []
    for m in RAF_CALL_RE.finditer(body):
        open_paren = body.find("(", m.start())
        if open_paren == -1:
            continue
        close_paren = find_matching_delimiter(body, open_paren, "(", ")")
        if close_paren == -1:
            continue
        spans.append((open_paren, close_paren + 1))
    if not spans:
        return body
    spans.sort()
    out: list[str] = []
    pos = 0
    for s, e in spans:
        if s > pos:
            out.append(body[pos:s])
        if e > pos:
            start = max(pos, s)
            out.append(_blank_span(body[start:e]))
            pos = e
    if pos < len(body):
        out.append(body[pos:])
    return "".join(out)


def _scan_scroll_hot(rel: str, raw: str, masked: str) -> list[Finding]:
    if "addEventListener" not in masked and "onScroll" not in masked and "onWheel" not in masked:
        return []
    if not any(tok in masked for tok in _SCROLL_LAYOUT_TOKENS):
        return []
    findings: list[Finding] = []
    seen_lines: set[int] = set()

    if "addEventListener" in masked and _has_quoted_scroll_or_wheel(raw):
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
    if (
        "const" not in masked
        or "new" not in masked
        or ("Map" not in masked and "Set" not in masked)
        or (".set" not in masked and ".add" not in masked)
    ):
        return []
    findings: list[Finding] = []
    spec = RULE_BY_ID["unbounded-module-map"]
    for m in _iter_module_map_sets(masked):
        name = m.group(1)
        kind = m.group(2)
        method = "set" if kind == "Map" else "add"
        if f"{name}.{method}" not in masked:
            continue
        mutate_pat = r"\b" + re.escape(name) + (r"\.set\s*\(" if kind == "Map" else r"\.add\s*\(")
        if not re.search(mutate_pat, masked):
            continue
        if f"{name}.delete" in masked or f"{name}.clear" in masked or f"{name}.size" in masked:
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

    if rel not in WHOLE_STORE_ALLOWLIST and "useSettingsState" in masked:
        spec = RULE_BY_ID["whole-store-subscribe"]
        for m in WHOLE_STORE_CALL_RE.finditer(masked):
            before = masked[max(0, m.start() - 20) : m.start()]
            if _FUNC_PREFIX_RE.search(before):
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

    if rel.endswith(".tsx") and "ResizeObserver" in masked and "new" in masked and not any(frag in rel for frag in SHARED_RO_ALLOW_FRAGMENTS):
        spec = RULE_BY_ID["per-item-resize-observer"]
        for m in _iter_resize_observer_news(masked):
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

    j = masked.find("JSON.stringify")
    if j >= 0 and masked.find("JSON.stringify", j + 14) >= 0:
        spec = RULE_BY_ID["json-stringify-equality"]
        for m in _iter_json_eq(masked):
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
    should_scan_raw=_should_scan_raw,
)
