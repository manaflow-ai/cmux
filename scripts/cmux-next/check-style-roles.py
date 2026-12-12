#!/usr/bin/env python3
"""Style-role clash lint (a ratchet): a component takes its role from the shared class or token, not its own.

check:design-tokens proves a value is a token. It cannot see a token of the wrong role: a comment
box with its own pill radius and its own button fill, a badge in a fixed blue, beside a composer that
draws the shared input. This reads webviews/src once and flags, by what a selector is called:

  private-radius   an input-, popover-, badge- or control-like rule whose border-radius is a literal or a
                   private custom property, not --ds-radius-*, --cmux-*radius, --grid-*, --surface-* or a capsule.
  fixed-accent     a literal colour (hex/rgb/hsl/oklch) in a custom property named like an accent
                   (blue, accent, info, brand) or in the colour of such a rule. The theme accent is
                   --ds-color-accent / --cmux-accent / --agent-accent, never a fixed hue.
  private-surface  a popover- or input-like rule filling or shadowing with a literal colour.
  private-control-fill  a control-like rule (button, submit, save) filling with color-mix of the text colour
                   instead of the shared control or accent fill.
  bare-input       a JSX <input> or <textarea> whose tag names no shared input class (ui-input, ui-field, acpmux composer field).

Guide: webviews/STYLE.md. Ratchet: webviews/scripts/style-roles-baseline.json counts per file and rule; they only shrink
(--update-baseline writes today's). A count over its baseline is a ::warning; a file with no baseline row and a finding
is an ::error and exit 1 (new code). A reasoned exception: a `style-role-allow: why` comment inside the rule (CSS) or the tag (TSX).

  python3 scripts/cmux-next/check-style-roles.py [--root DIR] [--baseline FILE] [--update-baseline] [--list]
"""
import json, os, re, sys, time

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
SRC = "webviews/src"
BASELINE = "webviews/scripts/style-roles-baseline.json"
# The shared roles themselves, theme data and galleries are not consumers.
SKIP = ("webviews/src/ui/", "webviews/src/theme/", "webviews/src/gallery/", "webviews/src/pages/shared/", "webviews/src/generated/")
SKIP_SUFFIX = (".gallery.css", ".gallery.tsx", ".test.tsx", ".test.ts")
INPUTS = (SRC + "/**/*.css", SRC + "/**/*.tsx")

KINDS = (
    ("input", re.compile(r"(?:^|[-_.])(?:input|field|textarea)(?:$|[-_\[:.\s>])", re.I)),
    ("popover", re.compile(r"(?:popover|popup|editor|preview|tooltip|hovercard|flyout|toolbar)", re.I)),
    ("badge", re.compile(r"(?:badge|chip|pill|count|marker|bubble|tag)(?:$|[-_\[:.\s>])", re.I)),
    ("control", re.compile(r"(?:submit|save|button|btn)(?:$|[-_\[:.\s>])", re.I)),
)
RULE = re.compile(r"([^{}]+)\{([^{}]*)\}")
COMMENT = re.compile(r"/\*(.*?)\*/", re.S)
DECL = re.compile(r"([-\w]+)\s*:\s*([^;]+);?")
LITERAL = re.compile(r"#[0-9a-fA-F]{3,8}\b|\b(?:rgba?|hsla?|oklch|oklab|lab|lch)\(\s*[\d.]")
SHARED_RADIUS = re.compile(r"var\(\s*--(?:ds-radius-|cmux-[\w-]*radius|grid-|surface-|radius)")
ACCENT_NAME = re.compile(r"blue|accent|info|brand|highlight", re.I)
TAG = re.compile(r"<(input|textarea)\b([^>]*)>", re.S)
SHARED_INPUT = re.compile(r"ui-input|ui-field|<Input|composer|style-role-allow|className=\{")


def kinds_of(selector):
    # The last compound of each selector in the list names the part; the whole text decides popover-ness.
    out = set()
    for part in selector.split(","):
        last = re.split(r"[\s>+~]+", part.strip())[-1] if part.strip() else ""
        for name, rx in KINDS:
            if rx.search(last if name != "popover" else part):
                out.add(name)
    return out


def scan_css(text):
    text = COMMENT.sub(lambda m: " --sra:1; " if "style-role-allow" in m.group(1) else " ", text)
    found = []
    for m in RULE.finditer(text):
        sel, body = m.group(1).strip(), m.group(2)
        if sel.startswith("@") or "--sra:1" in body:
            continue
        kinds = kinds_of(sel)
        for prop, value in DECL.findall(body):
            value = value.strip()
            if prop.startswith("--"):
                if ACCENT_NAME.search(prop) and LITERAL.search(value) and "var(" not in value:
                    found.append("fixed-accent")
                elif prop.endswith("radius") and re.search(r"\d", value) and "var(" not in value and kinds:
                    found.append("private-radius")
                continue
            if not kinds:
                continue
            if prop == "border-radius":
                v = value.replace("!important", "").strip()
                if v in ("0", "inherit", "50%", "999px", "9999px", "100vw") or v.startswith("var(--ds-radius-full"):
                    continue
                if not SHARED_RADIUS.search(v):
                    found.append("private-radius")
            elif prop in ("color", "background", "background-color", "border-color", "fill") and LITERAL.search(value) and "var(" not in value:
                found.append("fixed-accent" if "badge" in kinds or "control" in kinds else "private-surface")
            elif prop in ("background", "background-color", "box-shadow") and kinds & {"popover", "input"} and LITERAL.search(value):
                found.append("private-surface")
            elif prop in ("background", "background-color") and "control" in kinds and re.search(r"color-mix\([^)]*var\(--(?:agent|cmux|ds-color)-(?:text|fg)", value):
                found.append("private-control-fill")
    return found


def scan_tsx(text):
    found = []
    if "<input" not in text and "<textarea" not in text:
        return found
    for m in TAG.finditer(text):
        if not SHARED_INPUT.search(m.group(2)) and 'type="checkbox"' not in m.group(2) and 'type="radio"' not in m.group(2) and 'type="hidden"' not in m.group(2) and 'type="file"' not in m.group(2):
            found.append("bare-input")
    return found


def collect(root):
    counts = {}
    base = os.path.join(root, SRC)
    for dirpath, dirs, files in os.walk(base):
        dirs[:] = [d for d in dirs if d != "node_modules"]
        for name in files:
            if not name.endswith((".css", ".tsx")) or name.endswith(SKIP_SUFFIX):
                continue
            path = os.path.join(dirpath, name)
            rel = os.path.relpath(path, root)
            if rel.startswith(SKIP):
                continue
            with open(path, encoding="utf-8", errors="replace") as f:
                text = f.read()
            for rule in (scan_css(text) if name.endswith(".css") else scan_tsx(text)):
                key = f"{rel}|{rule}"
                counts[key] = counts.get(key, 0) + 1
    return counts


def main(argv):
    root, baseline_path, update, listing = ROOT, None, False, False
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--root": root = os.path.abspath(argv[i + 1]); i += 1
        elif a == "--baseline": baseline_path = argv[i + 1]; i += 1
        elif a == "--update-baseline": update = True
        elif a == "--list": listing = True
        i += 1
    baseline_path = baseline_path or os.path.join(root, BASELINE)
    t0 = time.perf_counter()
    counts = collect(root)
    ms = (time.perf_counter() - t0) * 1000
    if update:
        with open(baseline_path, "w") as f:
            json.dump(dict(sorted(counts.items())), f, indent=1); f.write("\n")
        print(f"check:style-roles baseline written: {sum(counts.values())} findings in {len(counts)} rows")
        return 0
    try:
        with open(baseline_path) as f: baseline = json.load(f)
    except FileNotFoundError:
        baseline = {}
    known = {k.split("|")[0] for k in baseline}
    errors = warnings = 0
    for key, n in sorted(counts.items()):
        if listing: print(f"{n:3d} {key}")
        path, rule = key.split("|")
        if path not in known:
            errors += 1
            print(f"::error file={path}::style-role {rule} x{n} in new code: consume the shared role (webviews/STYLE.md) or add `style-role-allow: why`")
        elif n > baseline.get(key, 0):
            warnings += 1
            print(f"::warning file={path}::style-role {rule}: {n} (baseline {baseline.get(key, 0)}); take the shared role, see webviews/STYLE.md")
    shrunk = sum(1 for k, v in baseline.items() if counts.get(k, 0) < v)
    print(f"check:style-roles: {sum(counts.values())} findings, {errors} new-file errors, {warnings} over baseline, {shrunk} rows shrank (run --update-baseline) in {ms:.0f} ms")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
