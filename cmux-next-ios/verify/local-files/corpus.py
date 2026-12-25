#!/usr/bin/env python3
"""Measure what Mac-local HTML pages need in order to open on the iPhone.

Walks a root, parses every .html/.htm (read-only), extracts every subresource
reference (HTML attributes, CSS in <style>/style=/linked .css recursively, and
string-literal heuristics in inline and linked JS), classifies each one, and
evaluates two MODELS of the iPhone viewer:

  before  loadHTMLString(html, baseURL: nil). The page loads iff it is valid
          UTF-8 and <= 24 MiB. Only absolute http(s) (not localhost: that is the
          phone's own loopback), data: and blob: refs load. Relative,
          root-absolute, protocol-relative and file:// refs fail.
  after   cmux-mac-file://<mac>/<abs path> through a WKURLSchemeHandler with
          Range support. The page loads iff it exists and is readable. Local refs
          (relative, ../, subfolder, root-absolute, file:// rewritten by the
          document-start script) load iff the target exists, is a readable
          regular file and is not under a TCC-protected folder. Remote http(s)
          loads. http://localhost:PORT / 127.0.0.1 loads iff something listens on
          that port on this Mac right now (TCP probe of 127.0.0.1). data:/blob:
          load. Protocol-relative //host resolves against cmux-mac-file: and
          fails.

These are models computed from the files on disk, not measurements in a
WKWebView; empirical runs are separate.

Stdlib only. Run with:  python3 -I corpus.py ROOT [--json out.json] [--summary out.txt]
Never writes under ROOT.
"""

from __future__ import annotations

import argparse
import html.parser
import json
import mimetypes
import os
import re
import socket
import stat
import sys
import time
from collections import Counter, defaultdict
from urllib.parse import quote, unquote, urljoin, urlsplit

MAX_BEFORE_BYTES = 24 * 1024 * 1024
HTML_EXTS = (".html", ".htm")
HOME = os.path.expanduser("~")

# Folders macOS TCC guards for a process without Full Disk Access (or the
# specific Files & Folders grant). The Mac-side reader is modelled as having
# neither.
TCC_PREFIXES = [
    os.path.join(HOME, p)
    for p in (
        "Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music",
        "Library/Mobile Documents", "Library/Mail", "Library/Messages",
        "Library/Safari", "Library/Containers", "Library/Group Containers",
        "Library/Application Support/AddressBook", "Library/Calendars",
        "Library/Reminders", "Library/Photos", "Library/Cookies",
        "Library/HomeKit", "Library/Suggestions", "Library/Metadata",
        "Library/IdentityServices", "Library/Application Support/com.apple.TCC",
        "Library/CloudStorage",
    )
] + ["/Volumes"]

LOCAL_FORMS = {"relative", "subfolder", "dotdot", "root-absolute", "file"}
FORMS = [
    "relative", "subfolder", "dotdot", "root-absolute", "file", "https-remote",
    "http-remote", "localhost", "data", "blob", "protocol-relative",
    "bare-specifier", "other-scheme",
]
KINDS = ["image", "video", "audio", "css", "font", "script", "module", "json",
         "iframe", "other"]

IMAGE_EXTS = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".avif", ".svg", ".ico",
              ".bmp", ".tif", ".tiff", ".heic", ".apng", ".jxl"}
VIDEO_EXTS = {".mp4", ".m4v", ".mov", ".webm", ".ogv", ".mkv", ".m3u8", ".ts"}
AUDIO_EXTS = {".mp3", ".m4a", ".aac", ".wav", ".ogg", ".oga", ".flac", ".opus", ".caf"}
FONT_EXTS = {".woff", ".woff2", ".ttf", ".otf", ".eot"}
SCRIPT_EXTS = {".js", ".cjs"}
MODULE_EXTS = {".mjs"}
JSON_EXTS = {".json", ".jsonl", ".geojson", ".webmanifest"}
HTMLDOC_EXTS = {".html", ".htm", ".xhtml"}

_MIME = mimetypes.MimeTypes()  # built-in table only, no system files
for _t, _e in (("font/woff2", ".woff2"), ("font/woff", ".woff"), ("font/ttf", ".ttf"),
               ("font/otf", ".otf"), ("image/webp", ".webp"), ("image/avif", ".avif"),
               ("text/javascript", ".mjs"), ("audio/mp4", ".m4a"), ("image/heic", ".heic"),
               ("application/manifest+json", ".webmanifest"), ("application/x-ndjson", ".jsonl"),
               ("application/vnd.apple.mpegurl", ".m3u8"), ("video/quicktime", ".mov"),
               ("audio/x-caf", ".caf"), ("image/jxl", ".jxl"), ("audio/flac", ".flac")):
    _MIME.add_type(_t, _e)


def ext_of(path: str) -> str:
    return os.path.splitext(path)[1].lower()


def mime_of(path: str) -> str | None:
    return _MIME.guess_type("x" + ext_of(path))[0] if ext_of(path) else None


def kind_from_ext(path: str, default: str = "other") -> str:
    e = ext_of(path)
    for kind, exts in (("image", IMAGE_EXTS), ("video", VIDEO_EXTS), ("audio", AUDIO_EXTS),
                       ("font", FONT_EXTS), ("css", {".css"}), ("script", SCRIPT_EXTS),
                       ("module", MODULE_EXTS), ("json", JSON_EXTS), ("iframe", HTMLDOC_EXTS)):
        if e in exts:
            return kind
    return default


# ---------------------------------------------------------------- URL forms

LOCALHOST_HOSTS = {"localhost", "127.0.0.1", "[::1]", "::1", "0.0.0.0"}
SCHEME_RE = re.compile(r"^([a-zA-Z][a-zA-Z0-9+.\-]*):")


def url_form(raw: str, module_specifier: bool = False) -> str:
    s = raw.strip()
    low = s.lower()
    if low.startswith("data:"):
        return "data"
    if low.startswith("blob:"):
        return "blob"
    if low.startswith("file:"):
        return "file"
    if low.startswith("//"):
        return "protocol-relative"
    if low.startswith(("http://", "https://")):
        host = (urlsplit(s).hostname or "").lower()
        if host in LOCALHOST_HOSTS or f"[{host}]" in LOCALHOST_HOSTS or host.endswith(".localhost"):
            return "localhost"
        return "https-remote" if low.startswith("https:") else "http-remote"
    m = SCHEME_RE.match(s)
    if m and len(m.group(1)) > 1:  # single letter would be a Windows drive
        return "other-scheme"
    if s.startswith("/"):
        return "root-absolute"
    if module_specifier and not s.startswith(("./", "../")):
        return "bare-specifier"
    if s.startswith("../") or "/../" in s:
        return "dotdot"
    path = s.split("?", 1)[0].split("#", 1)[0]
    if path.startswith("./"):
        path = path[2:]
    return "subfolder" if "/" in path else "relative"


def file_url_for(path: str) -> str:
    return "file://" + quote(path)


def resolve_local(raw: str, base_file: str, base_href: str | None) -> str | None:
    """Filesystem path a local-form ref points at, relative to base_file."""
    base = file_url_for(base_file)
    if base_href and not base_href.lower().startswith(("http:", "https:")):
        base = urljoin(base, base_href)
    elif base_href:
        return None  # page-level <base> to the web: not local any more
    u = urljoin(base, raw.strip())
    sp = urlsplit(u)
    if sp.scheme != "file":
        return None
    if sp.netloc not in ("", "localhost"):
        return None
    return unquote(sp.path)


def page_scope(rel: str) -> str:
    """authored: a report page; bundled: a page shipped inside an .app/.bundle or
    node_modules (served by its own app, often .deflate'd); hidden: under a dot folder
    (evidence copies, venvs)."""
    parts = rel.split(os.sep)
    if any(p.endswith((".app", ".bundle", ".framework")) or p == "node_modules" for p in parts[:-1]):
        return "bundled"
    if any(p.startswith(".") for p in parts[:-1]):
        return "hidden"
    return "authored"


def tcc_protected(path: str) -> bool:
    for p in TCC_PREFIXES:
        if path == p or path.startswith(p + "/"):
            return True
    return False


SYSTEM_LINKS = {"/tmp", "/var", "/etc"}  # macOS firmlinks to /private/...


def symlinked_component(path: str) -> bool:
    """True if the file or any folder on its path (below the system links) is a symlink."""
    p = os.path.normpath(os.path.abspath(path))
    while p not in ("/", ""):
        if p not in SYSTEM_LINKS and os.path.islink(p):
            return True
        p = os.path.dirname(p)
    return False


def under(path: str, folder: str) -> bool:
    return path == folder or path.startswith(folder.rstrip("/") + "/")


# ---------------------------------------------------------------- srcset / CSS / JS

def parse_srcset(value: str) -> list[str]:
    """Candidate URLs of a srcset, comma-safe for data: URLs."""
    out, i, n = [], 0, len(value)
    while i < n:
        while i < n and (value[i].isspace() or value[i] == ","):
            i += 1
        if i >= n:
            break
        j = i
        while j < n and not value[j].isspace():
            j += 1
        url = value[i:j]
        trailing_commas = url.endswith(",")
        url = url.rstrip(",")
        if url:
            out.append(url)
        i = j
        if trailing_commas:
            continue
        depth = 0
        while i < n:  # skip descriptors
            c = value[i]
            if c == "(":
                depth += 1
            elif c == ")":
                depth = max(0, depth - 1)
            elif c == "," and depth == 0:
                break
            i += 1
    return out


CSS_COMMENT_RE = re.compile(r"/\*.*?\*/", re.S)
CSS_IMPORT_RE = re.compile(
    r"""@import\s+(?:url\(\s*(?:"([^"]*)"|'([^']*)'|([^)\s]*))\s*\)|"([^"]*)"|'([^']*)')[^;]*;?""",
    re.I)
CSS_URL_RE = re.compile(r"""url\(\s*(?:"([^"]*)"|'([^']*)'|([^)\s'"]*))\s*\)""", re.I)
CSS_FONTFACE_RE = re.compile(r"@font-face\s*\{[^}]*\}", re.I | re.S)
CSS_IMAGESET_STR_RE = re.compile(r"""image-set\(([^)]*)\)""", re.I)


def css_refs(text: str) -> list[tuple[str, str]]:
    """[(url, kind_hint)] from CSS text. kind_hint: css (for @import), font, or ''."""
    text = CSS_COMMENT_RE.sub("", text)
    out = []
    for m in CSS_IMPORT_RE.finditer(text):
        url = next(g for g in m.groups() if g is not None)
        out.append((url, "css"))
    text = CSS_IMPORT_RE.sub("", text)
    font_spans = [(m.start(), m.end()) for m in CSS_FONTFACE_RE.finditer(text)]
    for m in CSS_URL_RE.finditer(text):
        url = next((g for g in m.groups() if g is not None), "")
        in_font = any(a <= m.start() < b for a, b in font_spans)
        out.append((url, "font" if in_font else ""))
    for m in CSS_IMAGESET_STR_RE.finditer(text):  # image-set("a.png" 1x) bare strings
        for s in re.findall(r"""(?<!url\()["']([^"']+)["']""", m.group(1)):
            out.append((s, "image"))
    return out


JS_STR = r"""(?:"([^"\\\n]*)"|'([^'\\\n]*)'|`([^`\\$]*)`)"""
JS_FETCH_RE = re.compile(r"\bfetch\(\s*" + JS_STR)
JS_XHR_RE = re.compile(r"\.open\(\s*['\"](?:GET|POST|HEAD|PUT)['\"]\s*,\s*" + JS_STR, re.I)
JS_DYN_IMPORT_RE = re.compile(r"\bimport\(\s*" + JS_STR + r"\s*\)")
JS_NEW_URL_RE = re.compile(r"\bnew\s+URL\(\s*" + JS_STR + r"\s*,\s*import\.meta\.url")
JS_WORKER_RE = re.compile(r"\bnew\s+(?:Shared)?Worker\(\s*" + JS_STR)
JS_STATIC_IMPORT_RE = re.compile(
    r"""(?:^|[;\n}])\s*(?:import|export)\s+(?:[\w$*{}\s,]+?\s+from\s+)?["']([^"'\n]+)["']""")


def _g(m):
    return next((g for g in m.groups() if g is not None), None)


def js_refs(text: str, is_module: bool) -> list[tuple[str, str, str]]:
    """[(url, kind, via)]; via=document (resolves against the page) or module (the script)."""
    out = []
    for m in JS_FETCH_RE.finditer(text):
        u = _g(m)
        out.append((u, kind_from_ext(u.split("?")[0], "json"), "document", "fetch"))
    for m in JS_XHR_RE.finditer(text):
        u = _g(m)
        out.append((u, kind_from_ext(u.split("?")[0], "json"), "document", "xhr"))
    for m in JS_DYN_IMPORT_RE.finditer(text):
        out.append((_g(m), "module", "module", "import()"))
    for m in JS_NEW_URL_RE.finditer(text):
        u = _g(m)
        out.append((u, kind_from_ext(u.split("?")[0]), "module", "new URL(import.meta.url)"))
    for m in JS_WORKER_RE.finditer(text):
        out.append((_g(m), "script", "document", "Worker"))
    if is_module:
        for m in JS_STATIC_IMPORT_RE.finditer(text):
            out.append((m.group(1), "module", "module", "static import"))
    return [r for r in out if r[0] and "${" not in r[0]]


# ---------------------------------------------------------------- HTML parser

CHARSET_RE = re.compile(rb"""<meta[^>]+charset\s*=\s*["']?\s*([A-Za-z0-9_\-:.]+)""", re.I)


class PageParser(html.parser.HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.raw = []  # (raw, kind, origin, extra)
        self.nav = []
        self.styles = []  # css text from <style> and style=
        self.scripts = []  # (text, is_module)
        self.stack = []
        self.base_href = None
        self.lazy = Counter()
        self.media_parent = []  # video/audio/picture nesting
        self._in = None
        self._buf = []
        self._script_module = False
        self.srcdoc_iframes = 0

    def add(self, raw, kind, origin, **extra):
        if raw is None:
            return
        raw = raw.strip()
        if not raw or raw.startswith("#"):
            return
        self.raw.append((raw, kind, origin, extra))

    def handle_starttag(self, tag, attrs):
        a = {}
        for k, v in attrs:
            a.setdefault(k.lower(), v if v is not None else "")
        if a.get("loading", "").lower() == "lazy":
            self.lazy["loading=lazy"] += 1
        for k in ("data-src", "data-srcset", "data-lazy-src"):
            if k in a:
                self.lazy[k] += 1
        if "style" in a and a["style"]:
            self.styles.append(("attr", a["style"]))
        if "background" in a:
            self.add(a["background"], "image", f"<{tag} background>")
        parent_media = self.media_parent[-1] if self.media_parent else None
        if tag == "base" and "href" in a and self.base_href is None:
            self.base_href = a["href"]
        elif tag == "img" or (tag == "input" and a.get("type", "").lower() == "image"):
            self.add(a.get("src"), "image", f"<{tag} src>", lazy=a.get("loading") == "lazy")
            for u in parse_srcset(a.get("srcset", "")):
                self.add(u, "image", f"<{tag} srcset>", lazy=a.get("loading") == "lazy")
        elif tag in ("video", "audio"):
            self.media_parent.append(tag)
            self.add(a.get("src"), tag, f"<{tag} src>", preload=a.get("preload"))
            if tag == "video":
                self.add(a.get("poster"), "image", "<video poster>")
        elif tag == "picture":
            self.media_parent.append("picture")
        elif tag == "source":
            kind = {"video": "video", "audio": "audio", "picture": "image"}.get(parent_media)
            if kind is None:
                kind = kind_from_ext((a.get("src") or a.get("srcset") or "").split("?")[0])
            self.add(a.get("src"), kind, f"<source src> in <{parent_media}>")
            for u in parse_srcset(a.get("srcset", "")):
                self.add(u, kind, f"<source srcset> in <{parent_media}>")
        elif tag == "track":
            self.add(a.get("src"), "other", "<track src>")
        elif tag == "link":
            rels = set(a.get("rel", "").lower().split())
            href = a.get("href")
            if "stylesheet" in rels:
                self.add(href, "css", "<link stylesheet>")
            elif rels & {"icon", "apple-touch-icon", "mask-icon"}:
                self.add(href, "image", "<link icon>")
            elif "modulepreload" in rels:
                self.add(href, "module", "<link modulepreload>")
            elif "preload" in rels or "prefetch" in rels:
                as_ = a.get("as", "").lower()
                kind = {"image": "image", "font": "font", "style": "css", "script": "script",
                        "fetch": "json", "video": "video", "audio": "audio"}.get(as_)
                self.add(href, kind or kind_from_ext((href or "").split("?")[0]),
                         f"<link {'preload' if 'preload' in rels else 'prefetch'} as={as_}>")
                if a.get("imagesrcset"):
                    for u in parse_srcset(a["imagesrcset"]):
                        self.add(u, "image", "<link preload imagesrcset>")
            elif "manifest" in rels:
                self.add(href, "json", "<link manifest>")
        elif tag == "script":
            t = a.get("type", "").lower()
            self._script_module = t == "module"
            if "src" in a:
                self.add(a["src"], "module" if t == "module" else "script",
                         "<script type=module src>" if t == "module" else "<script src>")
            if t in ("", "module", "text/javascript", "application/javascript", "text/babel"):
                self._in, self._buf = "script", []
        elif tag == "style":
            self._in, self._buf = "style", []
        elif tag in ("iframe", "frame"):
            if "srcdoc" in a:
                self.srcdoc_iframes += 1
            self.add(a.get("src"), "iframe", f"<{tag} src>", lazy=a.get("loading") == "lazy")
        elif tag == "embed":
            src = a.get("src")
            self.add(src, kind_from_ext((src or "").split("?")[0], "iframe"), "<embed src>")
        elif tag == "object":
            d = a.get("data")
            self.add(d, kind_from_ext((d or "").split("?")[0], "iframe"), "<object data>")
        elif tag in ("image", "feimage"):  # inline SVG
            self.add(a.get("href") or a.get("xlink:href"), "image", f"<svg {tag} href>")
        elif tag == "use":
            h = a.get("href") or a.get("xlink:href") or ""
            if not h.startswith("#"):
                self.add(h, "image", "<svg use href>")
        elif tag == "a" or tag == "area":
            h = a.get("href")
            if h and not h.startswith(("#", "javascript:", "mailto:")):
                self.nav.append(h)

    def handle_startendtag(self, tag, attrs):
        self.handle_starttag(tag, attrs)
        if tag in ("video", "audio", "picture") and self.media_parent:
            self.media_parent.pop()

    def handle_endtag(self, tag):
        if tag in ("video", "audio", "picture") and self.media_parent:
            self.media_parent.pop()
        if self._in == tag:
            text = "".join(self._buf)
            if tag == "style":
                self.styles.append(("block", text))
            else:
                self.scripts.append((text, self._script_module))
            self._in, self._buf = None, []

    def handle_data(self, data):
        if self._in:
            self._buf.append(data)


# ---------------------------------------------------------------- analysis

def probe_port(port: int, cache: dict) -> bool:
    if port not in cache:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(0.3)
        try:
            cache[port] = s.connect_ex(("127.0.0.1", port)) == 0
        except OSError:
            cache[port] = False
        finally:
            s.close()
    return cache[port]


def read_text(path: str, limit: int = 64 * 1024 * 1024) -> str | None:
    try:
        with open(path, "rb") as f:
            data = f.read(limit)
    except OSError:
        return None
    return data.decode("utf-8", errors="replace")


class Analyzer:
    def __init__(self, root: str):
        self.root = os.path.realpath(root)
        self.port_cache: dict[int, bool] = {}
        self.parse_notes = Counter()

    def target_info(self, path: str, page_dir_real: str) -> dict:
        info = {"path": path, "exists": False}
        try:
            lst = os.lstat(path)
        except OSError as e:
            info["error"] = type(e).__name__
            # a dangling symlink still lstat()s; plain missing doesn't
            return info
        info["is_symlink"] = stat.S_ISLNK(lst.st_mode)
        real = os.path.realpath(path)
        info["symlink_in_path"] = symlinked_component(path)
        info["symlink_escapes_page_dir"] = info["symlink_in_path"] and not under(real, page_dir_real)
        info["symlink_escapes_root"] = info["symlink_in_path"] and not under(real, self.root)
        try:
            st = os.stat(path)
        except OSError as e:
            info["error"] = "dangling symlink" if info["is_symlink"] else type(e).__name__
            return info
        info["exists"] = True
        info["is_dir"] = stat.S_ISDIR(st.st_mode)
        info["size"] = st.st_size
        info["readable"] = os.access(path, os.R_OK)
        info["tcc"] = tcc_protected(os.path.abspath(path)) or tcc_protected(real)
        info["realpath"] = real
        return info

    def name_flags(self, raw: str, path: str | None) -> dict:
        name_part = raw.split("?", 1)[0].split("#", 1)[0]
        decoded = path or unquote(name_part)
        return {
            "has_query": "?" in raw and not raw.lower().startswith("data:"),
            "has_fragment": "#" in raw and not raw.lower().startswith("data:"),
            "percent_encoded": bool(re.search(r"%[0-9A-Fa-f]{2}", name_part)),
            "unicode": any(ord(c) > 127 for c in decoded),
            "space": " " in decoded,
        }

    def evaluate(self, ref: dict) -> None:
        form = ref["form"]
        before_ok, before_why = False, None
        after_ok, after_why = False, None
        if form in ("data", "blob"):
            before_ok = after_ok = True
        elif form in ("https-remote", "http-remote"):
            before_ok = after_ok = True
            if form == "http-remote":
                ref["ats_caveat"] = True
        elif form == "localhost":
            before_why = "localhost resolves to the iPhone's own loopback"
            sp = urlsplit(ref["raw"])
            try:
                port = sp.port or (443 if sp.scheme == "https" else 80)
            except ValueError:
                port = None
            ref["port"] = port
            listening = port is not None and probe_port(port, self.port_cache)
            ref["port_listening_now"] = listening
            after_ok = listening
            if not listening:
                after_why = f"nothing listening on 127.0.0.1:{port} now"
        elif form == "protocol-relative":
            before_why = "//host against about:blank does not resolve"
            after_why = "//host resolves to cmux-mac-file://host, not the web"
        elif form == "bare-specifier":
            before_why = after_why = "bare module specifier without an import map"
        elif form == "other-scheme":
            low = ref["raw"].lower()
            if low.startswith("about:"):
                before_ok = after_ok = True
            else:
                before_why = after_why = f"scheme {low.split(':', 1)[0]}: is not loadable"
        else:  # local
            before_why = {"file": "file:// is blocked from an about:blank document",
                          "root-absolute": "root-absolute against about:blank",
                          }.get(form, "relative against about:blank")
            t = ref.get("target") or {}
            if ref.get("resolved") is None:
                after_why = "does not resolve to a local path (<base> or host)"
            elif not t.get("exists"):
                after_why = "missing on disk" if t.get("error") != "dangling symlink" else "dangling symlink"
            elif t.get("is_dir"):
                after_why = "is a directory"
            elif not t.get("readable"):
                after_why = "not readable"
            elif t.get("tcc"):
                after_why = "TCC-protected folder (403)"
            else:
                after_ok = True
        ref["own_before"], ref["own_after"] = before_ok, after_ok
        ref["before_reason"], ref["after_reason"] = before_why, after_why

    def page(self, path: str) -> dict:
        rel = os.path.relpath(path, self.root)
        page_dir = os.path.dirname(path)
        page_dir_real = os.path.realpath(page_dir)
        st = os.stat(path)
        rec = {"page": rel, "size": st.st_size, "readable": os.access(path, os.R_OK),
               "scope": page_scope(rel)}
        with open(path, "rb") as f:
            data = f.read()
        try:
            text = data.decode("utf-8")
            rec["utf8"] = True
        except UnicodeDecodeError:
            rec["utf8"] = False
            text = None
        m = CHARSET_RE.search(data[:4096])
        rec["declared_charset"] = m.group(1).decode("ascii", "replace").lower() if m else None
        if text is None:
            try:
                text = data.decode(rec["declared_charset"] or "latin-1")
            except (LookupError, UnicodeDecodeError):
                text = data.decode("latin-1")
        rec["page_before"] = rec["utf8"] and st.st_size <= MAX_BEFORE_BYTES
        rec["page_before_reason"] = None if rec["page_before"] else (
            "not valid UTF-8" if not rec["utf8"] else "larger than 24 MiB")
        rec["page_after"] = rec["readable"] and not tcc_protected(os.path.realpath(path))
        p = PageParser()
        try:
            p.feed(text)
            p.close()
        except Exception as e:  # html.parser is lenient; keep going on anything odd
            rec["parse_error"] = repr(e)
            self.parse_notes["parse_error"] += 1
        rec["base_href"] = p.base_href
        rec["lazy"] = dict(p.lazy)
        rec["srcdoc_iframes"] = p.srcdoc_iframes

        refs: dict[str, dict] = {}
        seen_css: set[str] = set()
        seen_js: set[str] = set()

        def add_ref(raw, kind, origin, base_file, parent=None, module_spec=False, base_href=None, **extra):
            raw = raw.strip()
            if not raw or raw.startswith("#") or "{{" in raw or "${" in raw:
                return None
            form = url_form(raw, module_spec)
            resolved = None
            if form in LOCAL_FORMS:
                resolved = resolve_local(raw, base_file, base_href)
                key = "local:" + (resolved or raw)
            elif form in ("data",):
                key = "data:" + str(hash(raw))
            else:
                key = form + ":" + raw
            if key in refs:
                refs[key]["occurrences"] += 1
                return refs[key]
            if form in LOCAL_FORMS and kind in ("other", "iframe") and resolved:
                kind = kind_from_ext(resolved, kind)
            ref = {"raw": raw if form != "data" else raw[:48] + ("…" if len(raw) > 48 else ""),
                   "kind": kind, "origin": origin, "form": form, "occurrences": 1,
                   "parent": parent, "resolved": resolved}
            if form == "data":
                ref["data_bytes"] = len(raw)
            ref.update(extra)
            ref.update(self.name_flags(raw if form != "data" else "", resolved))
            if resolved:
                t = self.target_info(resolved, page_dir_real)
                ref["target"] = t
                ref["mime"] = mime_of(resolved)
            elif form not in ("data", "blob"):
                ref["mime"] = mime_of(urlsplit(raw).path) if "://" in raw else None
            self.evaluate(ref)
            refs[key] = ref
            return ref

        def chain(ref):
            return ref["raw"] if ref else None

        def walk_css(text, base_file, parent_ref, depth=0):
            for u, hint in css_refs(text):
                if hint == "css":
                    r = add_ref(u, "css", "CSS @import", base_file, chain(parent_ref),
                                base_href=p.base_href if parent_ref is None else None)
                    if r and r.get("resolved") and r.get("own_after") and depth < 8:
                        cp = r["resolved"]
                        if cp not in seen_css:
                            seen_css.add(cp)
                            ct = read_text(cp)
                            if ct is not None:
                                walk_css(ct, cp, r, depth + 1)
                else:
                    k = "font" if hint == "font" else kind_from_ext(u.split("?")[0].split("#")[0], "image")
                    if u.lower().startswith("data:"):
                        k = "font" if hint == "font" else ("image" if u[5:11].lower() == "image/" else k)
                    add_ref(u, k, "CSS url()" + (" @font-face" if hint == "font" else ""),
                            base_file, chain(parent_ref),
                            base_href=p.base_href if parent_ref is None else None)

        def walk_js(text, is_module, script_file, parent_ref, depth=0):
            for u, kind, via, how in js_refs(text, is_module):
                base_file = path if via == "document" else script_file
                r = add_ref(u, kind, f"JS {how}", base_file, chain(parent_ref),
                            module_spec=(how in ("static import", "import()")),
                            base_href=p.base_href if base_file == path else None, heuristic=True)
                if r and kind == "module" and r.get("resolved") and r.get("own_after") and depth < 12:
                    sp = r["resolved"]
                    if sp not in seen_js:
                        seen_js.add(sp)
                        st_ = read_text(sp, 16 * 1024 * 1024)
                        if st_ is not None:
                            walk_js(st_, True, sp, r, depth + 1)

        # HTML attribute refs
        for raw, kind, origin, extra in p.raw:
            r = add_ref(raw, kind, origin, path, base_href=p.base_href, **extra)
            if not r or not r.get("resolved") or not r.get("own_after"):
                continue
            if kind == "css" and r["resolved"] not in seen_css:
                seen_css.add(r["resolved"])
                ct = read_text(r["resolved"])
                if ct is not None:
                    walk_css(ct, r["resolved"], r)
            elif kind in ("script", "module") and r["resolved"] not in seen_js:
                seen_js.add(r["resolved"])
                jt = read_text(r["resolved"], 16 * 1024 * 1024)
                if jt is not None:
                    walk_js(jt, kind == "module", r["resolved"], r)
        for where, css in p.styles:
            walk_css(css, path, None)
        for js, is_module in p.scripts:
            walk_js(js, is_module, path, None)

        # parent chaining: a ref nested in a CSS/JS file loads only if that file loads
        by_raw = {}
        for r in refs.values():
            by_raw.setdefault(r["raw"], r)

        def chain_ok(r, which, guard=0):
            ok = r[f"own_{which}"]
            par = r.get("parent")
            if ok and par and guard < 20 and par in by_raw:
                return chain_ok(by_raw[par], which, guard + 1)
            return ok

        out = []
        for r in refs.values():
            r["before"] = bool(rec["page_before"] and chain_ok(r, "before"))
            r["after"] = bool(rec["page_after"] and chain_ok(r, "after"))
            if not r["before"] and r["before_reason"] is None:
                r["before_reason"] = rec["page_before_reason"] or "parent stylesheet/script fails"
            if not r["after"] and r["after_reason"] is None:
                r["after_reason"] = "parent stylesheet/script fails" if rec["page_after"] else "page unreadable"
            out.append(r)
        rec["refs"] = out
        rec["ref_count"] = len(out)
        rec["self_contained"] = all(r["form"] in ("data", "blob") for r in out)
        rec["has_local_refs"] = any(r["form"] in LOCAL_FORMS for r in out)
        rec["all_refs_before"] = rec["page_before"] and all(r["before"] for r in out)
        rec["all_refs_after"] = rec["page_after"] and all(r["after"] for r in out)

        nav = Counter()
        for h in p.nav:
            f = url_form(h)
            if f in LOCAL_FORMS:
                rp = resolve_local(h, path, p.base_href)
                ok = bool(rp and os.path.exists(rp))
                nav["local-" + ("exists" if ok else "missing")] += 1
            else:
                nav[f] += 1
        rec["navigation_links"] = dict(nav)
        return rec

    def run(self) -> list[dict]:
        pages = []
        for dirpath, dirnames, filenames in os.walk(self.root):
            dirnames.sort()
            for fn in sorted(filenames):
                if fn.lower().endswith(HTML_EXTS):
                    full = os.path.join(dirpath, fn)
                    if os.path.islink(full) and not os.path.isfile(full):
                        continue
                    try:
                        pages.append(self.page(full))
                    except OSError as e:
                        pages.append({"page": os.path.relpath(full, self.root), "error": repr(e),
                                      "page_before": False, "page_after": False, "refs": []})
        return pages


# ---------------------------------------------------------------- reporting

def pct(a, b):
    return f"{100.0 * a / b:5.1f}%" if b else "    -"


def summarize(pages: list[dict], analyzer: Analyzer, root: str, elapsed: float) -> tuple[str, dict]:
    L = []
    L.append("MODEL, not measurement: before/after are computed from files on disk under the rules")
    L.append("in corpus.py's docstring; empirical WKWebView runs are separate.")
    L.append(f"root: {root}   scanned in {elapsed:.1f}s")
    scopes = Counter(p.get("scope", "authored") for p in pages)
    L.append("page scopes: " + ", ".join(f"{k}={v}" for k, v in scopes.most_common())
             + "  (authored = report pages; bundled = inside .app/.bundle/node_modules;"
             " hidden = under a dot folder)")
    L.append("")
    blocks = [("ALL PAGES", pages)]
    authored = [p for p in pages if p.get("scope", "authored") == "authored"]
    if len(authored) != len(pages):
        blocks.append(("AUTHORED PAGES ONLY", authored))
    summary = {"scopes": dict(scopes)}
    for title, subset in blocks:
        L.append("=" * 100)
        L.append(title)
        L.append("=" * 100)
        text, sm = summarize_block(subset, analyzer)
        L.append(text)
        summary["all" if title == "ALL PAGES" else "authored"] = sm
    L.append("Parsing limits: html.parser + regex. JS refs are string-literal heuristics only (fetch, XHR open,")
    L.append("import(), static import in modules, new URL(x, import.meta.url), Worker); computed URLs are missed.")
    L.append("Remote CSS/JS is not fetched, so its nested refs are not counted. srcdoc iframes, <a> navigations")
    L.append("and iframe'd local pages' own refs are not followed (iframe'd pages are scanned as pages if under root).")
    L.append("Refs deduplicated per page by resolved target. Full per-ref detail is in the JSON.")
    return "\n".join(L) + "\n", summary


def summarize_block(pages: list[dict], analyzer: Analyzer) -> tuple[str, dict]:
    L = []
    all_refs = [r for p in pages for r in p["refs"]]
    n = len(pages)
    pb = sum(p["page_before"] for p in pages)
    pa = sum(p["page_after"] for p in pages)
    L.append(f"pages: {n}")
    L.append(f"  page loads   before {pb:5d} ({pct(pb, n)})   after {pa:5d} ({pct(pa, n)})")
    fails_b = Counter(p.get("page_before_reason") for p in pages if not p["page_before"])
    for k, v in fails_b.items():
        L.append(f"    before fails: {k}: {v}")
    full_b = sum(p.get("all_refs_before", False) for p in pages)
    full_a = sum(p.get("all_refs_after", False) for p in pages)
    L.append(f"  page loads with EVERY subresource   before {full_b} ({pct(full_b, n)})   after {full_a} ({pct(full_a, n)})")
    sc = sum(p.get("self_contained", False) for p in pages)
    nr = sum(1 for p in pages if not p["refs"])
    L.append(f"  self-contained (only data:/blob: or no refs): {sc}  (of which no refs at all: {nr})")
    L.append(f"  with local refs: {sum(p.get('has_local_refs', False) for p in pages)}")
    L.append(f"  not valid UTF-8: {sum(1 for p in pages if not p.get('utf8', True))}   "
             f"> 24 MiB: {sum(1 for p in pages if p.get('size', 0) > MAX_BEFORE_BYTES)}   "
             f"declared non-utf8 charset: {sum(1 for p in pages if (p.get('declared_charset') or 'utf-8') not in ('utf-8', 'utf8'))}")
    lazy = Counter()
    for p in pages:
        lazy.update(p.get("lazy", {}))
    L.append(f"  lazy-loading attrs: {dict(lazy)}   pages using them: {sum(1 for p in pages if p.get('lazy'))}")
    nav = Counter()
    for p in pages:
        nav.update(p.get("navigation_links", {}))
    L.append("  <a>/<area> navigation links (not subresources, not counted below): "
             + (", ".join(f"{k}={v}" for k, v in nav.most_common()) or "none"))
    L.append(f"  <base href> pages: {sum(1 for p in pages if p.get('base_href'))}   srcdoc iframes (not followed): {sum(p.get('srcdoc_iframes', 0) for p in pages)}")
    sizes = sorted(p.get("size", 0) for p in pages)
    if sizes:
        L.append(f"  page size: median {sizes[len(sizes)//2]/1024:.0f} KiB, max {sizes[-1]/1048576:.1f} MiB, total {sum(sizes)/1048576:.1f} MiB")
    L.append("")
    t = len(all_refs)
    sb = sum(r["before"] for r in all_refs)
    sa = sum(r["after"] for r in all_refs)
    L.append(f"subresources (unique per page; occurrences {sum(r['occurrences'] for r in all_refs)}): {t}")
    L.append(f"  load   before {sb:6d} ({pct(sb, t)})   after {sa:6d} ({pct(sa, t)})")
    L.append(f"  JS string-literal heuristic refs: {sum(1 for r in all_refs if r.get('heuristic'))}   "
             f"nested in linked CSS/JS: {sum(1 for r in all_refs if r.get('parent'))}")
    L.append("")

    def table(title, key, order):
        L.append(f"by {title}:")
        L.append(f"  {'':18s} {'total':>7s} {'before':>8s} {'':6s} {'after':>8s} {'':6s}")
        groups = defaultdict(list)
        for r in all_refs:
            groups[r[key]].append(r)
        for k in order + sorted(set(groups) - set(order)):
            g = groups.get(k)
            if not g:
                continue
            b = sum(r["before"] for r in g)
            a = sum(r["after"] for r in g)
            L.append(f"  {k:18s} {len(g):7d} {b:8d} {pct(b, len(g))} {a:8d} {pct(a, len(g))}")
        L.append("")

    table("kind", "kind", KINDS)
    table("URL form", "form", FORMS)

    flags = Counter()
    for r in all_refs:
        for f in ("has_query", "has_fragment", "percent_encoded", "unicode", "space", "ats_caveat"):
            if r.get(f):
                flags[f] += 1
        t_ = r.get("target") or {}
        if t_.get("symlink_in_path"):
            flags["symlink (file or folder on path)"] += 1
        if t_.get("symlink_escapes_page_dir"):
            flags["symlink target outside page folder"] += 1
        if t_.get("symlink_escapes_root"):
            flags["symlink target outside scanned root"] += 1
        if t_.get("tcc"):
            flags["under TCC-protected folder"] += 1
    L.append("ref name/URL traits: " + ", ".join(f"{k}={v}" for k, v in sorted(flags.items())))
    if analyzer.port_cache:
        L.append("localhost ports probed now on 127.0.0.1: " + ", ".join(
            f"{p}={'listening' if ok else 'closed'}" for p, ok in sorted(analyzer.port_cache.items())))
    L.append("")

    # bytes of referenced local files (unique realpaths)
    uniq = {}
    for p in pages:
        for r in p["refs"]:
            t_ = r.get("target") or {}
            if t_.get("exists") and not t_.get("is_dir"):
                uniq.setdefault(t_["realpath"], (t_.get("size", 0), r["kind"], p["page"], r["raw"]))
    tot = sum(v[0] for v in uniq.values())
    page_bytes = sum(p.get("size", 0) for p in pages)
    L.append(f"referenced local files: {len(uniq)} unique, {tot/1048576:.1f} MiB "
             f"({tot/1073741824:.2f} GiB); plus pages {page_bytes/1048576:.1f} MiB "
             f"=> subset to copy {(tot + page_bytes)/1073741824:.2f} GiB")
    byk = Counter()
    for s, k, *_ in uniq.values():
        byk[k] += s
    L.append("  by kind: " + ", ".join(f"{k} {v/1048576:.1f} MiB" for k, v in byk.most_common()))
    media = sorted(((s, k, pg, raw) for rp, (s, k, pg, raw) in uniq.items() if k in ("image", "video", "audio")),
                   reverse=True)[:15]
    L.append("  15 largest referenced media files:")
    for s, k, pg, raw in media:
        L.append(f"    {s/1048576:8.1f} MiB  {k:5s}  {raw}   (from {pg})")
    L.append("")

    failing = [(p["page"], r) for p in pages for r in p["refs"] if not r["after"]]
    reasons = Counter(r["after_reason"] for _, r in failing)
    L.append(f"refs failing even AFTER: {len(failing)}")
    for k, v in reasons.most_common():
        L.append(f"  {v:6d}  {k}")
    L.append("")
    by_page = defaultdict(list)
    for pg, r in failing:
        by_page[pg].append(r)
    L.append(f"refs failing even AFTER, by page ({len(by_page)} pages; up to 4 examples each):")
    for pg, rs in sorted(by_page.items(), key=lambda kv: -len(kv[1])):
        L.append(f"  {len(rs):5d}  {pg}")
        for r in rs[:4]:
            L.append(f"           {r['kind']} {r['form']} {r['raw']} -> {r['after_reason']}"
                     + (f" [via {r['parent']}]" if r.get("parent") else ""))
    L.append("")
    summary = {
        "pages": n, "page_before": pb, "page_after": pa,
        "page_all_refs_before": full_b, "page_all_refs_after": full_a,
        "subresources": t, "sub_before": sb, "sub_after": sa,
        "referenced_local_unique": len(uniq), "referenced_local_bytes": tot,
        "page_bytes": page_bytes, "localhost_ports": analyzer.port_cache,
        "after_fail_reasons": dict(reasons), "traits": dict(flags),
        "largest_media": [{"bytes": s, "kind": k, "page": pg, "raw": raw} for s, k, pg, raw in media],
    }
    return "\n".join(L), summary


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("root")
    ap.add_argument("--json", help="write full per-page/per-ref results here")
    ap.add_argument("--summary", help="write the summary table here (also printed)")
    args = ap.parse_args(argv)
    root = os.path.realpath(os.path.expanduser(args.root))
    for out in (args.json, args.summary):
        if out and under(os.path.realpath(out), root):
            ap.error(f"refusing to write inside the scanned root: {out}")
    t0 = time.time()
    an = Analyzer(root)
    pages = an.run()
    text, summary = summarize(pages, an, root, time.time() - t0)
    if args.summary:
        with open(args.summary, "w") as f:
            f.write(text)
    if args.json:
        with open(args.json, "w") as f:
            json.dump({"note": "MODEL results (before/after rules in corpus.py), not empirical WKWebView runs",
                       "root": root, "summary": summary, "pages": pages}, f, indent=1, default=str)
    try:
        sys.stdout.write(text)
    except BrokenPipeError:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
