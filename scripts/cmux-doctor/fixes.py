"""cmux-doctor --fix: the rewrites that are safe to apply without a person (RFD 0023 section 4: a mechanical finding is
fixed where it is found; only what cannot be rewritten blocks).

Per blocking rule, whether a safe rewrite exists:

- whole-store-subscribe: yes, for the two shapes that read named fields of the store and nothing else.
  `useSettingsState().field` becomes `useSettingsSelector((s) => s.field)`, and
  `const { a, b } = useSettingsState();` becomes one `useSettingsSelector` line per field. The component reads the
  same values (useSettingsSelector returns `select(snapshot)`, compared with Object.is) and renders only when those
  fields change. `const state = useSettingsState()` (the whole object passed on) is not rewritten: which fields it
  needs is not in the line, so it still blocks.
- json-stringify-equality: no. The repo's structural helper, sameJson (webviews/src/agent-session/acpmux/sameJson.ts),
  ignores key order, sees two Dates (no own keys) as equal, never calls toJSON, and tells `[undefined]` from `[null]`;
  `JSON.stringify(a) === JSON.stringify(b)` does the opposite in each case. Which one a call site means is not in the
  line, so a rewrite could change behaviour; it blocks with its one-line fix.
- swift-tracking-area-invisiblerect: no. Adding the area once means moving it out of updateTrackingAreas() into the
  view's setup, whose shape differs per view (stored property, `trackingAreas` loop, a guard before it); it blocks.
"""
from __future__ import annotations

import pathlib
import re

FIXABLE = frozenset({"whole-store-subscribe"})

_IDENT = r"[A-Za-z_$][A-Za-z0-9_$]*"
_MEMBER_RE = re.compile(r"\buseSettingsState\(\s*\)\s*\.\s*(" + _IDENT + r")\b")
_DESTRUCTURE_RE = re.compile(
    r"^([ \t]*)const\s*\{\s*(" + _IDENT + r"(?:\s*,\s*" + _IDENT + r")*)\s*,?\s*\}\s*=\s*useSettingsState\(\s*\)\s*;[ \t]*$",
    re.MULTILINE,
)
_IMPORT_RE = re.compile(r"import\s*\{([^}]*)\}\s*from\s*([\"'][^\"']*[\"'])\s*;?")


def _rewrite_imports(text: str) -> str:
    """Add useSettingsSelector beside useSettingsState's import; drop useSettingsState when nothing calls it now."""
    still_used = re.search(r"\buseSettingsState\s*\(", text) is not None

    def fix(match: re.Match[str]) -> str:
        names = [n.strip() for n in match.group(1).split(",") if n.strip()]
        if "useSettingsState" not in names:
            return match.group(0)
        if "useSettingsSelector" not in names:
            names.insert(names.index("useSettingsState") + 1, "useSettingsSelector")
        if not still_used:
            names.remove("useSettingsState")
        end = ";" if match.group(0).rstrip().endswith(";") else ""
        return f"import {{ {', '.join(names)} }} from {match.group(2)}{end}"

    return _IMPORT_RE.sub(fix, text)


def fix_whole_store(text: str) -> tuple[str, int]:
    """TEXT with the safe whole-store-subscribe rewrites applied, and how many it made."""
    if not re.search(r"import\s*\{[^}]*\buseSettingsState\b[^}]*\}", text):
        return text, 0  # the hook comes from somewhere this rewrite does not know: leave it
    count = 0

    def destructure(match: re.Match[str]) -> str:
        nonlocal count
        count += 1
        indent = match.group(1)
        fields = [f.strip() for f in match.group(2).split(",") if f.strip()]
        return "\n".join(f"{indent}const {f} = useSettingsSelector((s) => s.{f});" for f in fields)

    def member(match: re.Match[str]) -> str:
        nonlocal count
        count += 1
        return f"useSettingsSelector((s) => s.{match.group(1)})"

    out = _DESTRUCTURE_RE.sub(destructure, text)
    out = _MEMBER_RE.sub(member, out)
    if count:
        out = _rewrite_imports(out)
    return out, count


def apply_fixes(root: pathlib.Path, findings) -> list[tuple[str, int]]:
    """Rewrite every file with a finding of a FIXABLE rule; returns (file, rewrites) for each file changed."""
    files = sorted({f.file for f in findings if f.rule_id in FIXABLE})
    changed: list[tuple[str, int]] = []
    for rel in files:
        path = root / rel
        try:
            text = path.read_text(encoding="utf-8")
        except OSError:
            continue
        new, count = fix_whole_store(text)
        if count and new != text:
            path.write_text(new, encoding="utf-8")
            changed.append((rel, count))
    return changed
