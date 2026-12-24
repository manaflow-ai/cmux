#!/usr/bin/env python3
"""Render the iOS local-files HTML report.

Inputs:
  --corpus FILE        JSON from corpus.py (a MODEL of before/after over a reports root)
  --kit-log FILE       xcodebuild/test log with LOCALFILES-CORPUS lines (MEASURED in a
                       WKWebView on a simulator) and Swift Testing / XCTest result lines
  --media DIR          optional before/ and after/ screenshots (.png ...) and recordings (.mp4 ...)
  --causes FILE        optional "- " lines for Root causes
  --not-verified FILE  optional "- " lines for Not verified
  --out FILE           the HTML; media is copied to <out stem>-media/ beside it

Stdlib only:  python3 -I report.py --corpus C.json --kit-log test.log --media DIR --out report.html
"""

from __future__ import annotations

import argparse
import html
import json
import os
import re
import shutil
import sys
from collections import Counter, defaultdict
from urllib.parse import quote

KINDS = ["image", "video", "audio", "css", "font", "script", "module", "json", "iframe", "other"]
FORMS = ["relative", "subfolder", "dotdot", "root-absolute", "file", "https-remote", "http-remote",
         "localhost", "data", "blob", "protocol-relative", "bare-specifier", "other-scheme"]
SCOPES = ["authored", "bundled", "hidden"]
SCOPE_NOTE = {
    "authored": "report pages",
    "bundled": "pages shipped inside .app/.bundle/.framework or node_modules",
    "hidden": "pages under a dot folder (evidence copies, venvs)",
}
WATCHED_SUITES = ["MacFile*", "BrowserPagePlacementTests", "NativeBrowserTabTests",
                  "BrowserOpenDefaultEveryTabTests"]
IMAGE_EXTS = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic"}
VIDEO_EXTS = {".mp4", ".mov", ".m4v", ".webm"}
METRICS = [("opened", None, "opened"), ("images", "imagesOK", "images"), ("media", "mediaOK", "media"),
           ("checks", "checksExpected", "checks"), ("files", "filesExpected", "files")]

e = html.escape


# ---------------------------------------------------------------- inputs

def load_corpus(path: str | None) -> dict | None:
    if not path or not os.path.isfile(path):
        return None
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def parse_kit_log(path: str | None) -> dict:
    out = {"present": bool(path and os.path.isfile(path)), "fixtures": [], "summary": None,
           "suites": {}, "tests": [], "runs": [], "bad_lines": 0}
    if not out["present"]:
        return out
    with open(path, encoding="utf-8", errors="replace") as f:
        lines = f.read().splitlines()
    current_suite = None
    for line in lines:
        i = line.find("LOCALFILES-CORPUS-SUMMARY")
        if i >= 0:
            out["summary"] = dict(re.findall(r"(\w+)=(\S+)", line[i:]))
            continue
        i = line.find("LOCALFILES-CORPUS ")
        if i >= 0:
            blob = line[i + len("LOCALFILES-CORPUS "):].strip()
            try:
                rec = json.loads(blob[: blob.rfind("}") + 1])
                if isinstance(rec, dict):
                    out["fixtures"].append(rec)
                    continue
            except ValueError:
                pass
            out["bad_lines"] += 1
            continue
        # Swift Testing
        m = re.search(r"\bSuite\s+\"?([\w.]+)\"?\s+(started|passed|failed)", line)
        if m:
            name, state = m.group(1).split(".")[-1], m.group(2)
            if state == "started":
                current_suite = name
                out["suites"].setdefault(name, {"state": "started", "passed": 0, "failed": 0})
            else:
                out["suites"].setdefault(name, {"passed": 0, "failed": 0})["state"] = state
            continue
        m = re.search(r"\bTest run with (\d+) tests?.*?\b(passed|failed)\b", line)
        if m:
            out["runs"].append({"line": line.strip(), "count": int(m.group(1)), "state": m.group(2)})
            continue
        m = re.search(r"\bTest\s+(.+?)\s+(passed|failed)\b", line)
        if m and ("✔" in line or "✘" in line or re.search(r"\b(passed|failed) after\b", line)):
            name, state = m.group(1).strip('"'), m.group(2)
            suite = None
            sm = re.match(r"([\w]+)[/.]", name)
            if sm and (sm.group(1).endswith("Tests") or sm.group(1).startswith("MacFile")):
                suite = sm.group(1)
            suite = suite or current_suite
            out["tests"].append({"name": name, "state": state, "suite": suite})
            if suite:
                s = out["suites"].setdefault(suite, {"state": "seen", "passed": 0, "failed": 0})
                s[state] += 1
            continue
        # XCTest
        m = re.search(r"Test Suite '([\w.]+)' (started|passed|failed)", line)
        if m:
            name, state = m.group(1).split(".")[-1], m.group(2)
            current_suite = name if state == "started" else current_suite
            out["suites"].setdefault(name, {"passed": 0, "failed": 0})["state"] = state
            continue
        m = re.search(r"Test Case '-\[[\w.]*?(\w+) (\w+)\]' (passed|failed)", line)
        if m:
            suite, name, state = m.group(1), m.group(2), m.group(3)
            out["tests"].append({"name": f"{suite}/{name}", "state": state, "suite": suite})
            out["suites"].setdefault(suite, {"state": "seen", "passed": 0, "failed": 0})[state] += 1
    return out


def read_bullets(path: str | None) -> list[tuple[str, str]] | None:
    """[(kind, text)] with kind 'li' or 'p'; None if absent."""
    if not path or not os.path.isfile(path):
        return None
    out = []
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            s = line.rstrip()
            if not s.strip():
                continue
            if s.lstrip().startswith("- "):
                out.append(("li", s.lstrip()[2:].strip()))
            elif out and out[-1][0] == "li" and line[:1].isspace():
                out[-1] = ("li", out[-1][1] + " " + s.strip())  # wrapped continuation
            else:
                out.append(("p", s.strip().lstrip("#").strip()))
    return out


def copy_media(src: str | None, dest: str) -> dict:
    """{'before': [(relsrc, kind, name)], 'after': [...]} or {} if no media dir."""
    if not src or not os.path.isdir(src):
        return {}
    out = {}
    for side in ("before", "after"):
        d = os.path.join(src, side)
        items = []
        if os.path.isdir(d):
            for fn in sorted(os.listdir(d)):
                ext = os.path.splitext(fn)[1].lower()
                kind = "image" if ext in IMAGE_EXTS else "video" if ext in VIDEO_EXTS else None
                full = os.path.join(d, fn)
                if not kind or fn.startswith(".") or not os.path.isfile(full):
                    continue
                os.makedirs(os.path.join(dest, side), exist_ok=True)
                shutil.copy2(full, os.path.join(dest, side, fn))
                items.append((f"{os.path.basename(dest)}/{side}/{quote(fn)}", kind, fn))
        out[side] = items
    return out


# ---------------------------------------------------------------- corpus stats

def scope_stats(pages: list[dict]) -> dict:
    refs = [r for p in pages for r in p.get("refs", [])]
    return {
        "pages": len(pages),
        "page_before": sum(bool(p.get("page_before")) for p in pages),
        "page_after": sum(bool(p.get("page_after")) for p in pages),
        "all_before": sum(bool(p.get("all_refs_before")) for p in pages),
        "all_after": sum(bool(p.get("all_refs_after")) for p in pages),
        "refs": len(refs),
        "ref_before": sum(bool(r.get("before")) for r in refs),
        "ref_after": sum(bool(r.get("after")) for r in refs),
    }


def group_stats(pages: list[dict], key: str, order: list[str]) -> list[tuple[str, int, int, int]]:
    g = defaultdict(lambda: [0, 0, 0])
    for p in pages:
        for r in p.get("refs", []):
            row = g[r.get(key) or "?"]
            row[0] += 1
            row[1] += bool(r.get("before"))
            row[2] += bool(r.get("after"))
    keys = [k for k in order if k in g] + sorted(set(g) - set(order))
    return [(k, *g[k]) for k in keys]


def largest_media(pages: list[dict], n: int = 15) -> list[dict]:
    uniq = {}
    for p in pages:
        for r in p.get("refs", []):
            t = r.get("target") or {}
            if r.get("kind") in ("image", "video", "audio") and t.get("exists") and not t.get("is_dir"):
                uniq.setdefault(t.get("realpath") or t.get("path"),
                                {"bytes": t.get("size", 0), "kind": r["kind"], "page": p["page"],
                                 "raw": r["raw"], "after": r.get("after")})
    return sorted(uniq.values(), key=lambda x: -x["bytes"])[:n]


# ---------------------------------------------------------------- html helpers

def pct(a: int, b: int) -> str:
    if not b:
        return "-"
    s = f"{100.0 * a / b:.1f}%"
    if a != b and s in ("100.0%", "0.0%"):  # never round a partial to all or none
        return ">99.9%" if a > 0 and s == "100.0%" else "<0.1%"
    return s


def tone(a: int, b: int) -> str:
    if not b:
        return ""
    return "ok" if a == b else ("bad" if a == 0 else "part")


def num(v, cls: str = "") -> str:
    return f'<td class="n {cls}">{e(str(v))}</td>'


def frac(a: int, b: int) -> str:
    return f'<td class="n {tone(a, b)}">{a:,} <span class="sub">{e(pct(a, b))}</span></td>'


def table(head: list[str], rows: list[str], cls: str = "") -> str:
    th = "".join(f'<th class="{"n" if h.startswith("#") else ""}">{e(h.lstrip("#"))}</th>' for h in head)
    body = "".join(f"<tr>{r}</tr>" for r in rows) or f'<tr><td colspan="{len(head)}" class="muted">none</td></tr>'
    return f'<div class="tw {cls}"><table><thead><tr>{th}</tr></thead><tbody>{body}</tbody></table></div>'


def inline(text: str) -> str:
    """Escape, then render `x` as a monospaced path."""
    return re.sub(r"`([^`]+)`", lambda m: f"<code>{m.group(1)}</code>", e(text))


def bullets(items, placeholder: list[str]) -> str:
    if items is None:
        return "<ul class=\"placeholder\">" + "".join(f"<li>{e(x)}</li>" for x in placeholder) + "</ul>"
    out, ul = [], []
    for kind, text in items:
        if kind == "li":
            ul.append(f"<li>{inline(text)}</li>")
            continue
        if ul:
            out.append("<ul>" + "".join(ul) + "</ul>")
            ul = []
        out.append(f"<p>{inline(text)}</p>")
    if ul:
        out.append("<ul>" + "".join(ul) + "</ul>")
    return "".join(out) or '<p class="muted">(empty)</p>'


def mib(b: int) -> str:
    return f"{b / 1048576:,.1f}"


class PageLinks:
    def __init__(self, root: str | None, out_dir: str):
        self.root, self.out_dir = root, out_dir

    def __call__(self, page: str) -> str:
        if not self.root:
            return f'<span class="path">{e(page)}</span>'
        href = os.path.relpath(os.path.join(self.root, page), self.out_dir)
        return f'<a class="path" href="{e(quote(href))}">{e(page)}</a>'


# ---------------------------------------------------------------- sections

def fixture_cell(side: dict, metric: str, ok_key: str | None) -> str:
    if metric == "opened":
        v = side.get("opened")
        if v is None:
            return '<td class="n muted">-</td>'
        return f'<td class="c {"ok" if v else "bad"}">{"yes" if v else "no"}</td>'
    if metric in ("images", "media"):
        total, ok = side.get(metric), side.get(ok_key)
    else:
        ok, total = side.get(metric), side.get(ok_key)
    if total is None and ok is None:
        return '<td class="n muted">-</td>'
    ok, total = int(ok or 0), int(total or 0)
    if total == 0:
        return '<td class="n muted">0</td>'
    return f'<td class="n {tone(ok, total)}">{ok}/{total}</td>'


def fixture_totals(fixtures: list[dict], which: str) -> dict:
    t = Counter()
    for f in fixtures:
        s = f.get(which) or {}
        t["opened"] += bool(s.get("opened"))
        for metric, ok_key, _ in METRICS[1:]:
            if metric in ("images", "media"):
                t[metric] += int(s.get(metric) or 0)
                t[metric + "_ok"] += int(s.get(ok_key) or 0)
            else:
                t[metric + "_ok"] += int(s.get(metric) or 0)
                t[metric] += int(s.get(ok_key) or 0)
    return t


def section_fixtures(kit: dict, link) -> str:
    fx = kit["fixtures"]
    if not fx:
        why = "no kit log given" if not kit["present"] else "the kit log has no LOCALFILES-CORPUS lines"
        return f'<p class="pending">Not run yet ({e(why)}).</p>'
    head = ["Page", "Category"] + [f"#{w} {m}" for w in ("Before", "After") for m, _, _ in METRICS]
    rows = []
    for f in sorted(fx, key=lambda f: (str(f.get("category", "")), str(f.get("page", "")))):
        cells = [f'<td><span class="path">{e(str(f.get("page", "?")))}</span></td>',
                 f'<td>{e(str(f.get("category", "")))}</td>']
        for which in ("before", "after"):
            side = f.get(which) or {}
            cells += [fixture_cell(side, m, k) for m, k, _ in METRICS]
        rows.append("".join(cells))
    tb, ta = fixture_totals(fx, "before"), fixture_totals(fx, "after")
    tot = ['<td><b>Total</b></td>', f'<td class="muted">{len(fx)} pages</td>']
    for t in (tb, ta):
        tot.append(f'<td class="n {tone(t["opened"], len(fx))}">{t["opened"]}/{len(fx)}</td>')
        for m, _, _ in METRICS[1:]:
            tot.append(f'<td class="n {tone(t[m + "_ok"], t[m])}">{t[m + "_ok"]}/{t[m]}</td>'
                       if t[m] else '<td class="n muted">0</td>')
    rows.append("".join(tot))
    out = table(head, rows, "fixtures")
    if kit["bad_lines"]:
        out += f'<p class="muted">{kit["bad_lines"]} LOCALFILES-CORPUS line(s) did not parse as JSON.</p>'
    return out


def section_summary(kit: dict, corpus: dict | None, by_scope: dict) -> str:
    items = []
    fx = kit["fixtures"]
    if fx:
        n = len(fx)
        s = kit["summary"] or {}
        tb, ta = fixture_totals(fx, "before"), fixture_totals(fx, "after")
        ob = s.get("opened_before", tb["opened"])
        oa = s.get("opened_after", ta["opened"])
        pages = s.get("pages", n)
        parts = [f"opened <b>{e(str(ob))}</b> → <b>{e(str(oa))}</b> of {e(str(pages))} fixture pages"]
        for m, label in (("images", "images"), ("media", "media"), ("checks", "checks"), ("files", "files")):
            if ta[m] or tb[m]:
                parts.append(f"{label} {tb[m + '_ok']}/{tb[m]} → {ta[m + '_ok']}/{ta[m]}")
        items.append('<div class="card"><div class="tag measured">Measured</div>'
                     '<p>WKWebView on an iOS simulator, synthetic fixtures: ' + "; ".join(parts) + ".</p></div>")
    else:
        items.append('<div class="card"><div class="tag measured">Measured</div>'
                     '<p class="pending">Fixture run not in the kit log yet.</p></div>')
    if corpus:
        a = by_scope.get("authored")
        b = by_scope.get("bundled")
        lines = []
        if a:
            lines.append(
                f"<b>{a['pages']}</b> authored report pages: page loads {a['page_before']} → <b>{a['page_after']}</b>; "
                f"every subresource loads {a['all_before']} → <b>{a['all_after']}</b> pages; "
                f"subresources {a['ref_before']:,} → <b>{a['ref_after']:,}</b> of {a['refs']:,}.")
        if b:
            lines.append(
                f"Separately, {b['pages']} bundled pages (inside apps and node_modules): every subresource loads "
                f"{b['all_before']} → {b['all_after']} pages; subresources {b['ref_before']:,} → {b['ref_after']:,} "
                f"of {b['refs']:,}.")
        items.append('<div class="card"><div class="tag model">Model</div><p>Computed from the files on disk under '
                     f'<span class="path">{e(str(corpus.get("root", "")))}</span>, not loaded in a browser.</p>'
                     + "".join(f"<p>{x}</p>" for x in lines) + "</div>")
    else:
        items.append('<div class="card"><div class="tag model">Model</div><p class="pending">No corpus JSON.</p></div>')
    return '<div class="cards">' + "".join(items) + "</div>"


def section_model(corpus: dict | None, by_scope_pages: dict, by_scope: dict, link) -> str:
    if not corpus:
        return '<p class="pending">No corpus JSON given.</p>'
    out = ['<p class="note"><span class="tag model">Model</span> Before: the page string loaded with no base URL. '
           "After: the page and its files served from the Mac by path. Each subresource is counted once per page. "
           "Rules: <span class=\"path\">corpus.py</span>.</p>"]
    # overall
    rows = []
    allp = [p for s in SCOPES for p in by_scope_pages.get(s, [])] + by_scope_pages.get("?", [])
    for name, st in [(s, by_scope[s]) for s in SCOPES if s in by_scope] + [("all", scope_stats(allp))]:
        label = f"<b>{e(name)}</b>" if name == "authored" else e(name)
        note = SCOPE_NOTE.get(name, "")
        rows.append(f'<td>{label}<div class="sub">{e(note)}</div></td>' + num(f"{st['pages']:,}")
                    + frac(st["page_before"], st["pages"]) + frac(st["page_after"], st["pages"])
                    + frac(st["all_before"], st["pages"]) + frac(st["all_after"], st["pages"])
                    + num(f"{st['refs']:,}") + frac(st["ref_before"], st["refs"]) + frac(st["ref_after"], st["refs"]))
    out.append("<h3>Overall</h3>")
    out.append(table(["Pages", "#Count", "#Load before", "#Load after", "#Every ref before",
                      "#Every ref after", "#Subresources", "#Before", "#After"], rows))

    def grouped(title, key, order):
        out.append(f"<h3>{e(title)}</h3>")
        for scope in ("authored", "bundled"):
            pages = by_scope_pages.get(scope)
            if not pages:
                continue
            rows = [f"<td>{e(k)}</td>" + num(f"{t:,}") + frac(b, t) + frac(a, t)
                    for k, t, b, a in group_stats(pages, key, order)]
            tbl = table([title.split(" ", 1)[1].capitalize(), "#Refs", "#Before", "#After"], rows, "narrow")
            if scope == "authored":
                out.append(f'<div class="sc">Authored</div>{tbl}')
            else:
                out.append(f"<details><summary>Bundled ({len(pages)} pages)</summary>{tbl}</details>")

    grouped("By kind", "kind", KINDS)
    grouped("By URL form", "form", FORMS)

    refused = sorted((p for p in allp if not p.get("page_before")),
                     key=lambda p: (SCOPES.index(p.get("scope")) if p.get("scope") in SCOPES else 9, p["page"]))
    out.append(f"<h3>Pages refused before ({len(refused)})</h3>")
    out.append(table(["Page", "Scope", "#Size MiB", "Before", "After"], [
        f"<td>{link(p['page'])}</td><td>{e(str(p.get('scope', '')))}</td>" + num(mib(p.get("size", 0)))
        + f'<td class="bad">{e(str(p.get("page_before_reason") or p.get("error") or "refused"))}</td>'
        + (f'<td class="ok">loads</td>' if p.get("page_after") else '<td class="bad">refused</td>')
        for p in refused]))

    out.append("<h3>Refs that still fail after</h3>")
    for scope in ("authored", "bundled", "hidden"):
        pages = by_scope_pages.get(scope)
        if not pages:
            continue
        failing = [(p["page"], r) for p in pages for r in p.get("refs", []) if not r.get("after")]
        reasons = Counter(r.get("after_reason") or "?" for _, r in failing)
        head = f"{scope.capitalize()}: {len(failing):,} of {sum(len(p.get('refs', [])) for p in pages):,} refs"
        if reasons:
            head += " (" + ", ".join(f"{e(k)}: {v:,}" for k, v in reasons.most_common()) + ")"
        if scope == "authored":
            rows = [f"<td>{link(pg)}</td><td>{e(r.get('kind', ''))}</td><td>{e(r.get('form', ''))}</td>"
                    f'<td><span class="path">{e(r.get("raw", ""))}</span></td>'
                    f'<td class="bad">{e(r.get("after_reason") or "?")}</td>' for pg, r in failing]
            out.append(f'<div class="sc">{head}</div>')
            out.append(table(["Page", "Kind", "Form", "Ref", "Why"], rows))
        elif failing:
            by_page = defaultdict(list)
            for pg, r in failing:
                by_page[pg].append(r)
            rows = []
            for pg, rs in sorted(by_page.items(), key=lambda kv: (-len(kv[1]), kv[0]))[:40]:
                ex = "<br>".join(f'<span class="path">{e(r.get("raw", ""))}</span>' for r in rs[:3])
                rows.append(f"<td>{link(pg)}</td>" + num(len(rs)) + f"<td>{ex}</td>"
                            f"<td>{e(', '.join(sorted({r.get('after_reason') or '?' for r in rs})))}</td>")
            more = f" (top 40 of {len(by_page)} pages)" if len(by_page) > 40 else f" ({len(by_page)} pages)"
            out.append(f"<details><summary>{head}{e(more)}</summary>"
                       + table(["Page", "#Refs", "Examples", "Why"], rows) + "</details>")
        else:
            out.append(f'<div class="sc">{head}</div>')

    media = largest_media(by_scope_pages.get("authored", []))
    out.append("<h3>Largest media on authored pages</h3>")
    out.append(table(["#MiB", "Kind", "Ref", "Page", "After"], [
        num(mib(m["bytes"])) + f"<td>{e(m['kind'])}</td>"
        + f'<td><span class="path">{e(m["raw"])}</span></td><td>{link(m["page"])}</td>'
        + (f'<td class="ok">loads</td>' if m.get("after") else '<td class="bad">fails</td>')
        for m in media]))
    return "".join(out)


def section_media(media: dict | None, src_given: bool) -> str:
    if not media or not any(media.values()):
        why = "no media folder yet" if not src_given or media is None or media == {} else "the media folder is empty"
        return f'<p class="pending">Pending: {e(why)}. Screenshots and screen recordings from the phone go here.</p>'
    out = []
    for side in ("before", "after"):
        items = media.get(side) or []
        out.append(f"<h3>{side.capitalize()}</h3>")
        if not items:
            out.append('<p class="pending">Pending.</p>')
            continue
        vids = [x for x in items if x[1] == "video"]
        imgs = [x for x in items if x[1] == "image"]
        cells = []
        for src, _, name in vids:
            cells.append(f'<figure class="vid"><video controls playsinline muted preload="metadata" src="{e(src)}">'
                         f'</video><figcaption>{e(name)}</figcaption></figure>')
        for src, _, name in imgs:
            cells.append(f'<figure><a href="{e(src)}"><img loading="lazy" src="{e(src)}" alt="{e(name)}"></a>'
                         f'<figcaption>{e(name)}</figcaption></figure>')
        out.append('<div class="grid">' + "".join(cells) + "</div>")
    return "".join(out)


def suite_match(pattern: str, name: str) -> bool:
    return name.startswith(pattern[:-1]) if pattern.endswith("*") else name == pattern


def section_tests(kit: dict) -> str:
    if not kit["present"]:
        return '<p class="pending">Not run yet (no kit log).</p>'
    rows = []
    for pat in WATCHED_SUITES:
        names = sorted(n for n in kit["suites"] if suite_match(pat, n))
        if not names:
            rows.append(f'<td><span class="path">{e(pat)}</span></td><td class="muted">not run yet</td>'
                        '<td class="n muted">-</td><td class="n muted">-</td>')
            continue
        for n in names:
            s = kit["suites"][n]
            state = s.get("state", "seen")
            if state not in ("passed", "failed"):
                state = "failed" if s["failed"] else ("passed" if s["passed"] else "no result")
            cls = {"passed": "ok", "failed": "bad"}.get(state, "part")
            rows.append(f'<td><span class="path">{e(n)}</span></td><td class="{cls}">{e(state)}</td>'
                        + num(s["passed"] or "-") + num(s["failed"] or "-", "bad" if s["failed"] else ""))
    out = [table(["Suite", "Result", "#Tests passed", "#Tests failed"], rows, "narrow")]
    if kit["runs"]:
        out.append("<ul>" + "".join(
            f'<li class="{"okt" if r["state"] == "passed" else "badt"}">{e(r["line"])}</li>' for r in kit["runs"])
            + "</ul>")
    else:
        out.append('<p class="muted">No "Test run with N tests" line in the log.</p>')
    failed = [t for t in kit["tests"] if t["state"] == "failed"]
    if failed:
        out.append("<h3>Failed tests</h3><ul>" + "".join(
            f'<li><span class="path">{e(t["name"])}</span>'
            + (f' <span class="muted">({e(t["suite"])})</span>' if t["suite"] else "") + "</li>" for t in failed)
            + "</ul>")
    return "".join(out)


CSS = """
:root{--bg:#fff;--fg:#0d0d0d;--muted:#6b6b6b;--line:#e5e5e5;--soft:#f7f7f8;--head:#fafafa;--link:#0b65d8;
--ok:rgba(52,168,83,.15);--part:rgba(242,153,0,.18);--bad:rgba(234,67,53,.15);
--okfg:#137333;--badfg:#b3261e;--model:rgba(120,90,220,.14);--measured:rgba(30,140,200,.14)}
@media (prefers-color-scheme:dark){:root{--bg:#212121;--fg:#ececec;--muted:#a0a0a0;--line:#3a3a3a;
--soft:#2a2a2a;--head:#262626;--link:#7ab7ff;--ok:rgba(70,200,110,.17);--part:rgba(255,180,40,.17);
--bad:rgba(255,95,80,.18);--okfg:#7fd99a;--badfg:#ff8a80;--model:rgba(160,130,255,.2);--measured:rgba(80,180,240,.2)}}
*{box-sizing:border-box}
html{-webkit-text-size-adjust:100%}
body{margin:0;background:var(--bg);color:var(--fg);
font:14px/1.5 -apple-system,BlinkMacSystemFont,"SF Pro Text","Helvetica Neue",Arial,sans-serif}
main{max-width:1100px;margin:0 auto;padding:28px 20px 64px}
h1{font-size:26px;font-weight:650;letter-spacing:-.01em;margin:0 0 6px}
h2{font-size:18px;font-weight:620;margin:36px 0 10px;padding-top:14px;border-top:1px solid var(--line)}
h3{font-size:14px;font-weight:620;margin:22px 0 8px}
p{margin:6px 0}
a{color:var(--link);text-decoration:none}a:hover{text-decoration:underline}
.meta,.muted,.sub{color:var(--muted)}.sub{font-size:12px}
.path,code{font-family:ui-monospace,"SF Mono",Menlo,monospace;font-size:12.5px;word-break:break-all}
.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(300px,1fr));gap:12px;margin-top:16px}
.card{background:var(--soft);border:1px solid var(--line);border-radius:12px;padding:12px 14px}
.tag{display:inline-block;font-size:11px;font-weight:650;text-transform:uppercase;letter-spacing:.04em;
padding:1px 8px;border-radius:999px;margin-bottom:4px}
.tag.model{background:var(--model)}.tag.measured{background:var(--measured)}
.note{color:var(--muted)}.note .tag{margin:0 6px 0 0;color:var(--fg)}
.pending{color:var(--muted);font-style:normal;background:var(--soft);border:1px dashed var(--line);
border-radius:10px;padding:10px 12px}
ul{margin:6px 0;padding-left:22px}li{margin:3px 0}
ul.placeholder{color:var(--muted)}
.tw{overflow:auto;max-height:75vh;border:1px solid var(--line);border-radius:10px;margin:8px 0 4px;
-webkit-overflow-scrolling:touch}
.tw.narrow{max-width:720px}
table{border-collapse:separate;border-spacing:0;width:100%;font-size:13px}
th,td{padding:6px 10px;border-bottom:1px solid var(--line);text-align:left;vertical-align:top}
tbody tr:last-child td{border-bottom:0}
th{position:sticky;top:0;z-index:1;background:var(--head);font-weight:600;white-space:nowrap;font-size:12px;
color:var(--muted)}
td.n,th.n{text-align:right;white-space:nowrap;font-variant-numeric:tabular-nums}
td.c{text-align:center}
td.ok{background:var(--ok)}td.part{background:var(--part)}td.bad{background:var(--bad)}
.fixtures td:nth-child(7),.fixtures th:nth-child(7){border-right:1px solid var(--line)}
.sc{font-weight:600;margin:12px 0 2px;font-size:13px}
details{margin:8px 0}summary{cursor:pointer;color:var(--muted);font-size:13px}
.okt{color:var(--okfg)}.badt{color:var(--badfg)}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(220px,1fr));gap:12px}
.grid figure{margin:0;background:var(--soft);border:1px solid var(--line);border-radius:10px;padding:8px}
.grid img,.grid video{display:block;width:100%;height:auto;border-radius:6px;background:#000}
.grid figcaption{font-family:ui-monospace,"SF Mono",Menlo,monospace;font-size:11.5px;color:var(--muted);
margin-top:6px;word-break:break-all}
@media (max-width:640px){main{padding:18px 12px 48px}h1{font-size:22px}.grid{grid-template-columns:1fr 1fr}}
"""

CAUSE_PLACEHOLDER = ["Root causes pending (pass --causes FILE)."]
NOT_VERIFIED_PLACEHOLDER = ["Pending (pass --not-verified FILE)."]


def render(args) -> str:
    corpus = load_corpus(args.corpus)
    kit = parse_kit_log(args.kit_log)
    out_dir = os.path.dirname(os.path.abspath(args.out))
    stem = os.path.splitext(os.path.basename(args.out))[0]
    media = copy_media(args.media, os.path.join(out_dir, stem + "-media"))
    by_scope_pages = defaultdict(list)
    for p in (corpus or {}).get("pages", []):
        by_scope_pages[p.get("scope") if p.get("scope") in SCOPES else "?"].append(p)
    by_scope = {s: scope_stats(by_scope_pages[s]) for s in SCOPES if by_scope_pages.get(s)}
    link = PageLinks((corpus or {}).get("root"), out_dir)

    title = "iOS: Mac files open whole on the iPhone"
    srcs = []
    if args.kit_log:
        srcs.append(f'kit log <span class="path">{e(args.kit_log)}</span>')
    if args.corpus:
        srcs.append(f'corpus <span class="path">{e(args.corpus)}</span>')
    body = [
        f"<h1>{e(title)}</h1>",
        '<p class="meta">' + " · ".join(srcs) + "</p>",
        section_summary(kit, corpus, by_scope),
        "<h2>Root causes</h2>", bullets(read_bullets(args.causes), CAUSE_PLACEHOLDER),
        "<h2>Measured: every fixture case</h2>",
        '<p class="note"><span class="tag measured">Measured</span>Each synthetic fixture page loaded in a WKWebView '
        "on an iOS simulator, before and after. Cells show loaded/expected.</p>",
        section_fixtures(kit, link),
        "<h2>Model: real corpus</h2>", section_model(corpus, by_scope_pages, by_scope, link),
        "<h2>On the phone</h2>", section_media(media, bool(args.media)),
        "<h2>Tests</h2>", section_tests(kit),
        "<h2>Not verified</h2>", bullets(read_bullets(args.not_verified), NOT_VERIFIED_PLACEHOLDER),
    ]
    return ("<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">"
            "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
            "<meta name=\"color-scheme\" content=\"light dark\">"
            f"<title>{e(title)}</title><style>{CSS}</style></head><body><main>"
            + "\n".join(body) + "</main></body></html>\n")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--corpus")
    ap.add_argument("--kit-log")
    ap.add_argument("--media")
    ap.add_argument("--causes")
    ap.add_argument("--not-verified")
    ap.add_argument("--out", required=True)
    args = ap.parse_args(argv)
    args.out = os.path.expanduser(args.out)
    for k in ("corpus", "kit_log", "media", "causes", "not_verified"):
        if getattr(args, k):
            setattr(args, k, os.path.expanduser(getattr(args, k)))
    text = render(args)
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    tmp = args.out + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
    os.replace(tmp, args.out)
    print(args.out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
