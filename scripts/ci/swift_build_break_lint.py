#!/usr/bin/env python3
"""Catch Swift Release-build breaks without compiling (seconds, no toolchain).

The NEXT nightly's Release compile kept failing on changes a PR merged before its
compile verdict. Most of those breaks are visible in the source text alone. Each rule
here is one class of break from that history, replayed against its culprit commit and
its fix in tests/test_swift_build_break_lint.py:

  public-uses-internal-import
      A public/open declaration names a type that comes only from a module the file
      imports without `public` (InternalImportsByDefault). Swift error: "... cannot be
      declared public because its <x> uses an internal type". (#74425, #74112)
  deinit-isolation
      A class declares `nonisolated deinit` while its superclass, declared in this repo,
      is main-actor (an NSView/NSViewController/NSWindow/... subclass or @MainActor)
      and does not declare `nonisolated deinit` itself. Swift error: "nonisolated
      deinitializer 'deinit' has different actor isolation from main actor-isolated
      overridden declaration". (#72807 reverting the base's deinit)
  async-overload-in-async
      A completion-less call to an SDK API that also has an async overload, inside an
      `async` function, resolves to the async overload and fails ("expression is 'async'
      but is not marked with 'await'"). (#74123: NSAnimationContext.runAnimationGroup)

Usage:
  swift_build_break_lint.py [--root DIR] [--changed PATH ...] [--json]
With --changed only those files are reported (the repo is still indexed for types and
superclasses). Exit 1 on any finding.
"""
from __future__ import annotations

import argparse
import json
import multiprocessing
import os
import re
import sys
import threading
from dataclasses import dataclass, field

FEATURE = "InternalImportsByDefault"

# Types an SDK module provides, for modules a file commonly imports internally. A type is
# fine when ANY module providing it is imported publicly (or is re-exported by one that is).
SDK_TYPES: dict[str, set[str]] = {
    "Foundation": set(
        "Date URL Data UUID TimeInterval Decimal Locale TimeZone Calendar DateComponents "
        "DateInterval IndexSet IndexPath CharacterSet Notification NotificationCenter "
        "JSONEncoder JSONDecoder PropertyListEncoder PropertyListDecoder URLRequest "
        "URLResponse HTTPURLResponse URLSession URLComponents URLQueryItem ProcessInfo "
        "FileManager FileHandle Bundle NSRange NSObject NSString NSNumber NSError "
        "NSNotification Measurement Unit UnitDuration DateFormatter NumberFormatter "
        "ISO8601DateFormatter AttributedString NSAttributedString NSMutableAttributedString "
        "Progress Operation OperationQueue Thread RunLoop Timer Pipe Process "
        "UserDefaults NSRegularExpression Scanner CGFloat CGPoint CGSize CGRect CGVector "
        "Morphology PersonNameComponents OutputStream InputStream Host NSLock NSRecursiveLock "
        "NSCondition DispatchQueue DispatchTime DispatchTimeInterval".split()
    ),
    # Every NS-prefixed name not above is treated as AppKit's (see sdk_providers).
    "AppKit": set("NSView NSWindow NSViewController NSWindowController NSColor NSFont NSImage "
                  "NSEvent NSResponder NSApplication NSScreen NSCursor NSMenu NSMenuItem "
                  "NSPasteboard NSTextView NSScrollView NSAppearance NSBezierPath "
                  "NSTrackingArea NSGestureRecognizer NSEdgeInsets NSLayoutConstraint "
                  "NSAnimationContext NSWorkspace NSRunningApplication NSStatusItem".split()),
    "CoreGraphics": set("CGFloat CGPoint CGSize CGRect CGVector CGColor CGImage CGPath "
                        "CGContext CGAffineTransform CGDirectDisplayID".split()),
    "QuartzCore": set("CALayer CAMetalLayer CAShapeLayer CATextLayer CAGradientLayer "
                      "CATransform3D CAMediaTimingFunction CADisplayLink CAAnimation "
                      "CABasicAnimation CATransaction".split()),
    "SwiftUI": set("View Color Font Image Text Binding State Environment EnvironmentValues "
                   "Animation Transaction Edge EdgeInsets Alignment Angle".split()),
    "Combine": set("AnyCancellable Published PassthroughSubject CurrentValueSubject "
                   "AnyPublisher Cancellable".split()),
    "Observation": set("Observable ObservationRegistrar".split()),
    "WebKit": set("WKWebView WKWebViewConfiguration WKNavigation WKNavigationDelegate "
                  "WKUIDelegate WKScriptMessage WKScriptMessageHandler WKUserScript "
                  "WKUserContentController WKWebsiteDataStore WKFrameInfo".split()),
    "Metal": set("MTLDevice MTLCommandQueue MTLTexture MTLBuffer MTLRenderPipelineState".split()),
    "OSLog": set("Logger OSLog OSLogType".split()),
    "os": set("Logger OSLog OSLogType OSAllocatedUnfairLock".split()),
    "Synchronization": set("Mutex Atomic".split()),
    "Dispatch": set("DispatchQueue DispatchTime DispatchTimeInterval DispatchSource "
                    "DispatchSourceTimer DispatchGroup DispatchSemaphore DispatchWorkItem".split()),
}
# Modules that re-export others (Swift overlays): importing the key publicly exposes the values.
SDK_REEXPORTS = {
    "AppKit": {"Foundation", "CoreGraphics", "QuartzCore", "Dispatch", "Observation"},
    "Cocoa": {"AppKit", "Foundation", "CoreGraphics", "QuartzCore", "Dispatch"},
    "UIKit": {"Foundation", "CoreGraphics", "QuartzCore", "Dispatch"},
    "SwiftUI": {"Foundation", "CoreGraphics", "Observation"},
    "Foundation": {"CoreGraphics", "Dispatch", "Observation"},  # 11 tip files rely on it (#75058)
    "QuartzCore": {"CoreGraphics"},
    "WebKit": {"AppKit", "Foundation"},
    "OSLog": {"os"},
}
MAIN_ACTOR_SDK_BASES = {
    "NSView", "NSViewController", "NSWindow", "NSWindowController", "NSResponder",
    "NSControl", "NSButton", "NSTextField", "NSTextView", "NSScrollView", "NSStackView",
    "NSVisualEffectView", "NSApplication", "NSPanel", "NSCollectionView", "NSTableView",
    "NSOutlineView", "NSClipView", "NSImageView", "NSHostingView", "NSSplitView",
    "NSSplitViewController", "WKWebView", "UIView", "UIViewController", "UIWindow",
}
# SDK calls with both a closure-only sync form and an async overload; the sync form needs
# an explicit completion argument inside async code.
ASYNC_OVERLOAD_CALLS = {
    "runAnimationGroup": "completionHandler",
}

KEYWORDS = set(
    "Self Any AnyObject Never Void Bool Int Int8 Int16 Int32 Int64 UInt UInt8 UInt16 UInt32 "
    "UInt64 Double Float String Character Substring Array Dictionary Set Optional Result "
    "Error Sendable Hashable Equatable Codable Encodable Decodable Comparable Identifiable "
    "CustomStringConvertible Sequence Collection AsyncSequence AsyncStream "
    "AsyncThrowingStream Task MainActor CheckedContinuation UnsafeContinuation "
    "Range ClosedRange KeyPath WritableKeyPath ReferenceWritableKeyPath AnyHashable "
    "Duration ContinuousClock SuspendingClock Clock InstantProtocol RawRepresentable "
    "CaseIterable OptionSet ExpressibleByStringLiteral Unicode StaticString Mirror "
    "ObjectIdentifier OpaquePointer UnsafePointer UnsafeMutablePointer UnsafeRawPointer "
    "UnsafeMutableRawPointer UnsafeBufferPointer UnsafeMutableBufferPointer "
    "UnsafeRawBufferPointer UnsafeMutableRawBufferPointer CVarArg Actor GlobalActor "
    "Escapable Copyable BitwiseCopyable".split()
)

IMPORT_RE = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(public|package|internal|fileprivate|private)\s+)?"
    r"import\s+(?:(?:struct|class|enum|protocol|typealias|func|var|let)\s+)?([A-Za-z_][\w.]*)",
    re.M,
)
TYPE_DECL_RE = re.compile(
    r"\b(?:(public|open|package|internal|fileprivate|private)\s+)?(?:final\s+|indirect\s+)*"
    r"(struct|class|enum|protocol|actor|typealias)\s+([A-Z]\w*)"
)
IDENT_RE = re.compile(r"(?<![\w.])([A-Z][A-Za-z0-9_]*)")


_STRIP_TOKEN_RE = re.compile(r'//[^\n]*|/\*|(#+)("""|")|"""|"[^"\\\n]*"|"')
_BLOCK_COMMENT_RE = re.compile(r"/\*|\*/")
_NON_NEWLINE_RE = re.compile(r"[^\n]")
_PLAIN_STR_END_RE = re.compile(r'\\.|\\$|"|\n', re.S)
_TRIPLE_STR_END_RE = re.compile(r'\\.|\\$|"""', re.S)


def _blank_keeping_newlines(seg: str) -> str:
    if "\n" not in seg:
        return " " * len(seg)
    return _NON_NEWLINE_RE.sub(" ", seg)


def strip_comments_and_strings(src: str) -> str:
    """Blank out comments and string literals, keeping offsets and newlines."""
    if "/" not in src and '"' not in src:
        return src
    out: list[str] = []
    pos, n = 0, len(src)
    while pos < n:
        m = _STRIP_TOKEN_RE.search(src, pos)
        if m is None:
            out.append(src[pos:])
            break
        i = m.start()
        if i > pos:
            out.append(src[pos:i])
        tok = m.group(0)
        c0 = tok[0]
        if c0 == "/":
            if tok[1] == "/":
                out.append(" " * (m.end() - i))
                pos = m.end()
            else:
                depth, j = 1, n
                for bm in _BLOCK_COMMENT_RE.finditer(src, i + 2):
                    if bm.group(0) == "/*":
                        depth += 1
                    else:
                        depth -= 1
                        if depth == 0:
                            j = bm.end()
                            break
                out.append(_blank_keeping_newlines(src[i:j]))
                pos = j
        elif c0 == '"' and len(tok) >= 2 and tok != '"""':
            out.append('"' + " " * (len(tok) - 2) + '"')
            pos = m.end()
        else:
            hashes = m.group(1) or ""
            quote = m.group(2) if hashes else tok
            j = m.end()
            if hashes:
                end = quote + hashes
                pos_end = src.find(end, j)
                if quote == '"':
                    pos_nl = src.find("\n", j)
                    if pos_nl >= 0 and (pos_end < 0 or pos_nl < pos_end):
                        j = pos_nl
                    elif pos_end >= 0:
                        j = pos_end + len(end)
                    else:
                        j = n
                else:
                    j = pos_end + len(end) if pos_end >= 0 else n
            else:
                end_re = _PLAIN_STR_END_RE if quote == '"' else _TRIPLE_STR_END_RE
                while j < n:
                    em = end_re.search(src, j)
                    if em is None:
                        j = n
                        break
                    etok = em.group(0)
                    if etok[0] == "\\":
                        j = em.start() + 2
                        if j >= n:
                            break
                        continue
                    if etok == "\n":
                        j = em.start()
                        break
                    j = em.end()
                    break
            out.append('"' + _blank_keeping_newlines(src[i + 1:j - 1]) + '"' if j - i >= 2 else src[i:j])
            pos = j
    return "".join(out)


@dataclass
class SwiftFile:
    path: str
    module: str | None
    text: str  # comments and strings blanked
    imports: dict[str, str] = field(default_factory=dict)  # module -> access
    internal_by_default: bool = False


def module_of(path: str) -> str | None:
    parts = path.replace(os.sep, "/").split("/")
    if "Sources" in parts:
        i = len(parts) - 1 - parts[::-1].index("Sources")
        if i + 1 < len(parts) - 1:
            return parts[i + 1]
    return None


_pkg_root_cache: dict[tuple[str, str], str | None] = {}


def package_root(path: str, root: str) -> str | None:
    d = os.path.dirname(os.path.abspath(path))
    abs_root = os.path.abspath(root)
    key = (d, abs_root)
    if key in _pkg_root_cache:
        return _pkg_root_cache[key]
    cur = d
    found: str | None = None
    while cur.startswith(abs_root):
        if os.path.exists(os.path.join(cur, "Package.swift")):
            found = cur
            break
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    _pkg_root_cache[key] = found
    return found


_pkg_cache: dict[str, bool] = {}


def package_has_feature(pkg: str | None) -> bool:
    if pkg is None:
        return False
    if pkg not in _pkg_cache:
        try:
            with open(os.path.join(pkg, "Package.swift"), encoding="utf-8") as f:
                _pkg_cache[pkg] = FEATURE in f.read()
        except OSError:
            _pkg_cache[pkg] = False
    return _pkg_cache[pkg]


LINE_COMMENT_RE = re.compile(r"//[^\n]*")
_IMPORT_TAIL_RE = re.compile(
    r"\s+(?:(?:struct|class|enum|protocol|typealias|func|var|let)\s+)?([A-Za-z_][\w.]*)"
)
_IMPORT_LINE_PREFIX_RE = re.compile(
    r"[^\S\n]*(?:@\w+(?:\([^)]*\))?[^\S\n]+)*(?:(public|package|internal|fileprivate|private)[^\S\n]+)?"
)
_IMPORT_ACCESS_SUFFIXES = ("public", "package", "internal", "fileprivate", "private")


def _import_block_start(text: str, pos: int) -> int:
    """Walk back over an optional access modifier and any preceding `@attr(...)` block (unbounded)."""
    j = pos
    while j > 0 and text[j - 1].isspace():
        j -= 1
    for kw in _IMPORT_ACCESS_SUFFIXES:
        k = len(kw)
        if j >= k and text[j - k:j] == kw and (j == k or not (text[j - k - 1].isalnum() or text[j - k - 1] == "_")):
            j -= k
            break
    while j > 0:
        while j > 0 and text[j - 1].isspace():
            j -= 1
        if j > 0 and text[j - 1] == ")":
            op = text.rfind("(", 0, j - 1)
            if op < 0:
                break
            j = op
        k = j
        while k > 0 and (text[k - 1].isalnum() or text[k - 1] == "_"):
            k -= 1
        if k > 0 and text[k - 1] == "@":
            j = k - 1
            continue
        break
    return text.rfind("\n", 0, j) + 1


def _extract_imports(text: str) -> dict[str, str]:
    imports: dict[str, str] = {}
    pos = 0
    while True:
        s = text.find("import", pos)
        if s < 0:
            break
        end_kw = s + 6
        if s > 0 and (text[s - 1].isalnum() or text[s - 1] == "_"):
            pos = end_kw
            continue
        tail = _IMPORT_TAIL_RE.match(text, end_kw)
        if tail is None:
            pos = end_kw
            continue
        ls = text.rfind("\n", 0, s) + 1
        pm = _IMPORT_LINE_PREFIX_RE.fullmatch(text, ls, s)
        if pm is not None:
            access = pm.group(1)
            if access is None and ls > 0 and not text[ls:s].strip():
                j = ls
                while j > 0 and text[j - 1].isspace():
                    j -= 1
                if j > 0 and text[max(0, j - 11):j].endswith(_IMPORT_ACCESS_SUFFIXES):
                    win_start = _import_block_start(text, j)
                    for mm in IMPORT_RE.finditer(text, win_start, tail.end()):
                        if mm.end() == tail.end():
                            access = mm.group(1)
            access = access or "default"
        elif ")" in text[ls:s]:
            win_start = _import_block_start(text, s)
            matched = None
            for mm in IMPORT_RE.finditer(text, win_start, tail.end()):
                if mm.end() == tail.end():
                    matched = mm
            if matched is None:
                pos = end_kw
                continue
            access = matched.group(1) or "default"
        else:
            pos = end_kw
            continue
        mod = tail.group(1).split(".")[0]
        prev = imports.get(mod)
        if prev not in ("public", "package"):
            imports[mod] = access
        pos = tail.end()
    return imports


def load(path: str, root: str, full: bool = True) -> SwiftFile:
    with open(path, encoding="utf-8", errors="replace") as f:
        raw = f.read()
    # Index-only files skip the exact scanner: dropping line comments is enough for type names.
    text = strip_comments_and_strings(raw) if full else (LINE_COMMENT_RE.sub("", raw) if "//" in raw else raw)
    sf = SwiftFile(path=path, module=module_of(path), text=text)
    sf.imports = _extract_imports(text)
    sf.internal_by_default = package_has_feature(package_root(path, root))
    return sf


def is_public_import(access: str, internal_by_default: bool) -> bool:
    return access == "public" or (access == "default" and not internal_by_default)


# ---------- signature extraction ----------

DECL_START_RE = re.compile(
    r"(?<![\w.])(public|open)\s+(?:(?:static|class|final|override|required|convenience|"
    r"nonisolated|mutating|nonmutating|dynamic|lazy|indirect|weak|unowned|"
    r"@\w+(?:\([^)]*\))?)\s+)*"
    r"(func|var|let|init|subscript|typealias|struct|class|enum|protocol|actor|extension|case)\b"
)


_BRACE_RE = re.compile(r"[{}]")
_SCOPE_DECL_RE = re.compile(
    r"(?:^|[\s;{}])((?:(?:public|open|package|internal|fileprivate|private|final|"
    r"indirect|nonisolated|isolated|nonmutating|@\w+(?:\([^)]*\))?)\s+)*)(struct|class|enum|protocol|actor|extension)\s+"
    r"[A-Za-z_][\w.]*[^{;]*$"
)
_SCOPE_NONPUBLIC_EXT_RE = re.compile(r"\b(?:private|fileprivate|internal|package)\b")
_SCOPE_PUBLIC_RE = re.compile(r"\b(?:public|open)\b")


def scopes(text: str) -> list[tuple[int, int, bool]]:
    """(open, close, public_ish) for every brace scope opened by a type or extension decl."""
    res = []
    stack: list[tuple[int, bool | None]] = []
    last_brace = -1
    for bm in _BRACE_RE.finditer(text):
        i = bm.start()
        if bm.group(0) == "{":
            # look back to the previous statement boundary
            semi = text.rfind(";", last_brace + 1, i)
            start = semi if semi >= 0 else last_brace
            head = text[start + 1:i]
            kind = None
            if (
                "struct" in head
                or "class" in head
                or "enum" in head
                or "protocol" in head
                or "actor" in head
                or "extension" in head
            ):
                m = _SCOPE_DECL_RE.search(head)
                if m and m.group(2):
                    mods = m.group(1) or ""
                    if m.group(2) == "extension":
                        kind = not _SCOPE_NONPUBLIC_EXT_RE.search(mods)
                    else:
                        kind = bool(_SCOPE_PUBLIC_RE.search(mods))
            stack.append((i, kind))
        elif stack:
            o, kind = stack.pop()
            if kind is not None:
                res.append((o, i, kind))
        last_brace = i
    return res


def enclosing_public(pos: int, sc: list[tuple[int, int, bool]]) -> bool:
    for o, c, pub in sc:
        if o < pos < c and not pub:
            return False
    return True


_SIG_TOKEN_RE = re.compile(r"[()\[\]<>{}\n=]")


def signature_at(text: str, start: int, kind: str) -> str:
    """The part of a declaration whose types must be public: up to the body brace."""
    stack: list[str] = []
    stop_nl = kind in ("var", "let", "case", "typealias")
    stop_eq = kind in ("var", "let")
    for m in _SIG_TOKEN_RE.finditer(text, start):
        i = m.start()
        ch = m.group(0)
        if ch in "([" or (ch == "<" and i > 0 and (text[i - 1].isalnum() or text[i - 1] == "_")
                          and text[i + 1:i + 2] != "<"):
            stack.append(ch)
        elif ch in ")]":
            while stack and stack[-1] == "<":
                stack.pop()
            if stack:
                stack.pop()
        elif ch == ">" and stack and stack[-1] == "<":
            stack.pop()
        elif not stack:
            if ch == "{":
                return text[start:i]
            if ch == "\n" and stop_nl:
                return text[start:i]
            if ch == "=" and stop_eq and text[i + 1:i + 2] != "=":
                return text[start:i]
    return text[start:]


# ---------- rules ----------

@dataclass
class Finding:
    rule: str
    path: str
    line: int
    message: str

    def render(self) -> str:
        return f"{self.path}:{self.line}: [{self.rule}] {self.message}"


def line_of(text: str, pos: int) -> int:
    return text.count("\n", 0, pos) + 1


_EXPORTED_IMPORT_RE = re.compile(r"@_exported\s+(?:public\s+)?import\s+(\w+)")
_TYPE_KW_RE = re.compile(r"(struct|class|enum|protocol|actor|typealias)\s+([A-Z]\w*)")
_CLASS_KW_RE = re.compile(r"class\s+([A-Z]\w*)\s*(?:<[^>{]*>)?\s*:\s*([A-Z][\w.]*)")
_CLASS_PREFIX_END_RE = re.compile(
    r"((?:@\w+(?:\([^)]*\))?\s+)*)(?:(?:public|open|package|internal|fileprivate|private|final)\s+)*$"
)
_NONISOLATED_DEINIT_RE = re.compile(r"\bnonisolated\s+deinit\b")


def _class_prefix_has_main_actor(text: str, class_pos: int) -> bool:
    ma_pos = text.rfind("@MainActor", 0, class_pos)
    if ma_pos < 0:
        return False
    pm = _CLASS_PREFIX_END_RE.fullmatch(text, ma_pos, class_pos)
    if pm and "@MainActor" in pm.group(1):
        return True
    if text.find(")", ma_pos, class_pos) < 0:
        return False
    stop = text.rfind(")", 0, ma_pos)
    op = text.rfind("(", stop + 1, ma_pos)
    while op >= 0:
        k = op
        while k > 0 and (text[k - 1].isalnum() or text[k - 1] == "_"):
            k -= 1
        if k > 0 and text[k - 1] == "@":
            pm = _CLASS_PREFIX_END_RE.fullmatch(text, k - 1, class_pos)
            if pm and "@MainActor" in pm.group(1):
                return True
        op = text.rfind("(", stop + 1, op)
    return False


def _has_public_or_open_type_prefix(text: str, s: int) -> bool:
    j = s
    while True:
        k = j
        while j > 0 and text[j - 1].isspace():
            j -= 1
        if j == k:
            return False
        if j >= 6 and text[j - 6:j] == "public" and (j == 6 or not (text[j - 7].isalnum() or text[j - 7] == "_")):
            return True
        if j >= 4 and text[j - 4:j] == "open" and (j == 4 or not (text[j - 5].isalnum() or text[j - 5] == "_")):
            return True
        if j >= 5 and text[j - 5:j] == "final" and (j == 5 or not (text[j - 6].isalnum() or text[j - 6] == "_")):
            j -= 5
            continue
        if j >= 8 and text[j - 8:j] == "indirect" and (j == 8 or not (text[j - 9].isalnum() or text[j - 9] == "_")):
            j -= 8
            continue
        return False


def _extract_file_index(
    path: str, module: str | None, text: str
) -> tuple[
    str | None,
    list[str],
    list[str],
    list[str],
    list[tuple[str, str, str, bool, bool, int]],
]:
    types: list[str] = []
    pub_types: list[str] = []
    reexp: list[str] = []
    if module:
        has_pub = "public" in text or "open" in text
        for m in _TYPE_KW_RE.finditer(text):
            s_pos = m.start()
            if s_pos > 0 and (text[s_pos - 1].isalnum() or text[s_pos - 1] == "_"):
                continue
            name = m.group(2)
            types.append(name)
            if has_pub and _has_public_or_open_type_prefix(text, s_pos):
                pub_types.append(name)
        if "@_exported" in text:
            for m in _EXPORTED_IMPORT_RE.finditer(text):
                reexp.append(m.group(1))
    file_classes: list[tuple[str, str, str, bool, bool, int]] = []
    if "class" in text and ":" in text:
        has_ma = "@MainActor" in text
        may_have_nd = "nonisolated" in text and "deinit" in text
        for m in _CLASS_KW_RE.finditer(text):
            name, sup = m.group(1), m.group(2).split(".")[-1]
            is_ma = _class_prefix_has_main_actor(text, m.start()) if has_ma else False
            has_nonisolated_deinit = False
            if may_have_nd:
                body_start = text.find("{", m.end())
                body = _brace_body(text, body_start) if body_start >= 0 else ""
                if "nonisolated" in body and "deinit" in body:
                    has_nonisolated_deinit = bool(_NONISOLATED_DEINIT_RE.search(_top_level(body)))
            file_classes.append((
                name,
                path,
                sup,
                is_ma,
                has_nonisolated_deinit,
                line_of(text, m.start(1)),
            ))
    return module, types, pub_types, reexp, file_classes


def build_index(files: list[SwiftFile]):
    module_types: dict[str, set[str]] = {}
    public_types: dict[str, set[str]] = {}
    reexports: dict[str, set[str]] = {}
    classes: dict[str, tuple[str, str | None, bool, bool, int]] = {}  # name -> (path, super, mainactor, nonisolated deinit, line)
    for sf in files:
        mod, types, pub_types, reexp, file_classes = _extract_file_index(sf.path, sf.module, sf.text)
        if mod:
            mt = module_types.setdefault(mod, set())
            pt = public_types.setdefault(mod, set())
            mt.update(types)
            pt.update(pub_types)
            if reexp:
                reexports.setdefault(mod, set()).update(reexp)
        for name, cpath, sup, is_ma, has_nd, lineno in file_classes:
            classes[name] = (cpath, sup, is_ma, has_nd, lineno)
    return module_types, public_types, reexports, classes


def _brace_body(text: str, open_pos: int) -> str:
    depth = 0
    for bm in _BRACE_RE.finditer(text, open_pos):
        if bm.group(0) == "{":
            depth += 1
        else:
            depth -= 1
            if depth == 0:
                return text[open_pos + 1:bm.start()]
    return text[open_pos + 1:]


def _top_level(body: str) -> str:
    if "{" not in body and "}" not in body:
        return body
    out: list[str] = []
    depth, pos = 0, 0
    for bm in _BRACE_RE.finditer(body):
        i = bm.start()
        if depth == 0 and i > pos:
            out.append(body[pos:i])
        if bm.group(0) == "{":
            depth += 1
        else:
            depth -= 1
        pos = i + 1
    if depth == 0 and pos < len(body):
        out.append(body[pos:])
    return "".join(out)


def public_closure(mod: str, reexports: dict[str, set[str]]) -> set[str]:
    seen, todo = set(), [mod]
    while todo:
        m = todo.pop()
        if m in seen:
            continue
        seen.add(m)
        todo.extend(SDK_REEXPORTS.get(m, ()))
        todo.extend(reexports.get(m, ()))
    return seen


_NS_PREFIX_RE = re.compile(r"NS[A-Z]")


def build_type_providers(public_types: dict[str, set[str]]) -> dict[str, set[str]]:
    inv: dict[str, set[str]] = {}
    for mod, types in public_types.items():
        for name in types:
            inv.setdefault(name, set()).add(mod)
    for mod, types in SDK_TYPES.items():
        for name in types:
            inv.setdefault(name, set()).add(mod)
    return inv


def providers(name: str, public_types: dict[str, set[str]],
              type_providers: dict[str, set[str]] | None = None) -> set[str]:
    if type_providers is not None:
        hit = type_providers.get(name)
        if hit is not None:
            return set(hit)
        return {"AppKit"} if _NS_PREFIX_RE.match(name) else set()
    p = {m for m, ts in public_types.items() if name in ts}
    p |= {m for m, ts in SDK_TYPES.items() if name in ts}
    if not p and _NS_PREFIX_RE.match(name):
        p = {"AppKit"}
    return p


GENERIC_DECL_RE = re.compile(r"\b(?:class|struct|enum|actor|func|init|typealias|subscript)\s*[A-Za-z_]*\w*\s*<([^<>{}()]*(?:<[^<>]*>[^<>{}()]*)*)>")
_GENERIC_PARAM_RE = re.compile(r"\s*(?:each\s+)?([A-Z]\w*)")
_ASSOC_TYPE_RE = re.compile(r"\bassociatedtype\s+([A-Z]\w*)")
_NAME_PREFIX_RE = re.compile(r"\s*[A-Za-z_]\w*")
_LEAD_ATTRS_RE = re.compile(r"((?:@\w+(?:\([^)]*\))?\s+)+)$")
_OBSERVABLE_ATTR_RE = re.compile(r"@Observable\b")
_DECL_MODS = (
    r"\s+(?:(?:static|class|final|override|required|convenience|"
    r"nonisolated|mutating|nonmutating|dynamic|lazy|indirect|weak|unowned|"
    r"@\w+(?:\([^)]*\))?)\s+)*"
    r"(func|var|let|init|subscript|typealias|struct|class|enum|protocol|actor|extension|case)\b"
)
_DECL_PUBLIC_RE = re.compile(r"public" + _DECL_MODS)
_DECL_OPEN_RE = re.compile(r"open" + _DECL_MODS)
_DECL_BOTH_RE = re.compile(r"(?:public|open)" + _DECL_MODS)


def generic_names(text: str) -> set[str]:
    names: set[str] = set()
    if "<" in text:
        for m in GENERIC_DECL_RE.finditer(text):
            for part in m.group(1).split(","):
                nm = _GENERIC_PARAM_RE.match(part)
                if nm:
                    names.add(nm.group(1))
    # associatedtype names
    if "associatedtype" in text:
        names.update(_ASSOC_TYPE_RE.findall(text))
    return names


def rule_public_uses_internal_import(
    sf: SwiftFile,
    module_types,
    public_types,
    reexports,
    type_providers: dict[str, set[str]] | None = None,
    closure_cache: dict[str, set[str]] | None = None,
) -> list[Finding]:
    if not sf.internal_by_default or not sf.module or not sf.imports:
        return []
    text = sf.text
    has_public = "public" in text
    has_open = "open" in text
    if not has_public and not has_open:
        return []

    def _closure(mod: str) -> set[str]:
        if closure_cache is None:
            return public_closure(mod, reexports)
        res = closure_cache.get(mod)
        if res is None:
            res = closure_cache[mod] = public_closure(mod, reexports)
        return res

    visible_public: set[str] = set()
    imported: dict[str, str] = {}
    for mod, access in sf.imports.items():
        cl = _closure(mod)
        if is_public_import(access, sf.internal_by_default):
            visible_public |= cl
        for m in cl:
            imported.setdefault(m, mod)
    # A publicly imported module we did not index may provide any identifier: stay quiet.
    for m in visible_public:
        if m != sf.module and m not in public_types and m not in SDK_TYPES and m not in SDK_REEXPORTS:
            return []
    # If every imported module (and its re-exports) is already publicly visible, no internal-import finding is possible.
    imported_set = set(imported)
    if imported_set <= visible_public:
        return []
    decl_re = _DECL_BOTH_RE if (has_public and has_open) else (_DECL_PUBLIC_RE if has_public else _DECL_OPEN_RE)
    decls = [
        m for m in decl_re.finditer(text)
        if m.start() == 0 or not (text[m.start() - 1].isalnum() or text[m.start() - 1] in "_.")
    ]
    if not decls:
        return []
    own = module_types.get(sf.module, set())
    sc = scopes(text)
    generics = generic_names(text)
    findings: list[Finding] = []
    seen = set()
    for m in decls:
        if not enclosing_public(m.start(), sc):
            continue
        kind = m.group(1)
        sig = signature_at(text, m.end(), kind)
        if kind in ("struct", "class", "enum", "protocol", "actor"):
            # only the inheritance clause and generic constraints
            nm = _NAME_PREFIX_RE.match(sig)
            sig = sig[nm.end():] if nm else sig
            # `@Observable` (the macro) adds a public `Observable` conformance (#74919).
            lead = _LEAD_ATTRS_RE.search(text[max(0, m.start() - 300):m.start()])
            if lead and _OBSERVABLE_ATTR_RE.search(lead.group(1)):
                sig += " : Observable"
        for im in IDENT_RE.finditer(sig):
            name = im.group(1)
            if name in KEYWORDS or name in own or name in generics:
                continue
            # nested type of a generic parameter or member access like Foo.Bar: check Foo only
            prov = providers(name, public_types, type_providers)
            prov &= imported_set  # only modules this file actually reaches
            if not prov:
                continue
            if prov & visible_public:
                continue
            key = (name, line_of(text, m.start()))
            if key in seen:
                continue
            seen.add(key)
            via = sorted({imported[p] for p in prov})
            findings.append(Finding(
                "public-uses-internal-import", sf.path, key[1],
                f"public `{kind}` uses `{name}` from {', '.join(via)}, imported internally here; "
                f"write `public import {via[0]}` (Swift: \"cannot be declared public because its "
                f"type uses an internal type\")",
            ))
    return findings


def is_main_actor_class(name: str, classes, depth: int = 0) -> bool:
    if depth > 30:
        return False
    if name in MAIN_ACTOR_SDK_BASES:
        return True
    c = classes.get(name)
    if not c:
        return False
    return c[2] or is_main_actor_class(c[1], classes, depth + 1)


def rule_deinit_isolation(
    sf: SwiftFile,
    classes,
    candidates: list[tuple[str, str | None, int]] | None = None,
) -> list[Finding]:
    findings = []
    if candidates is None:
        items = [
            (name, sup, line)
            for name, (path, sup, _ma, nonisolated_deinit, line) in classes.items()
            if path == sf.path and nonisolated_deinit and sup
        ]
    else:
        items = candidates
    for name, sup, line in items:
        if not sup:
            continue
        base = classes.get(sup)
        if base is None:
            continue  # SDK superclass: NSObject-family deinit is nonisolated
        # walk up to the nearest repo class that declares the deinit isolation
        cur, ok = sup, False
        while cur in classes:
            if classes[cur][3]:
                ok = True
                break
            cur = classes[cur][1]
        if ok or not is_main_actor_class(sup, classes):
            continue
        findings.append(Finding(
            "deinit-isolation", sf.path, line,
            f"`{name}` declares `nonisolated deinit` but its main-actor superclass `{sup}` "
            f"({os.path.relpath(classes[sup][0])}) does not; add `nonisolated deinit {{}}` to "
            f"`{sup}` or drop this one (Swift: \"nonisolated deinitializer 'deinit' has different "
            f"actor isolation from main actor-isolated overridden declaration\")",
        ))
    return findings


ASYNC_FUNC_RE = re.compile(r"\bfunc\s+\w+[^{]*?\)\s*(?:async)\b[^{]*\{|\bTask(?:\.detached)?\s*(?:\([^)]*\))?\s*\{")
_ASYNC_CALL_RES = [
    (call, label, re.compile(rf"(?<!await )\b{re.escape(call)}\s*(\(|\{{)"), re.compile(rf"\b{re.escape(label)}\s*:"))
    for call, label in ASYNC_OVERLOAD_CALLS.items()
]


def rule_async_overload(sf: SwiftFile) -> list[Finding]:
    text = sf.text
    active = [entry for entry in _ASYNC_CALL_RES if entry[0] in text]
    if not active:
        return []
    findings = []
    for fm in ASYNC_FUNC_RE.finditer(text):
        body_open = fm.end() - 1
        body = _brace_body(text, body_open)
        for call, label, call_re, label_re in active:
            if call not in body:
                continue
            for cm in call_re.finditer(body):
                # completion argument present? look at the call's text up to its end
                seg = body[cm.start():cm.start() + 4000]
                if cm.group(1) == "(" and label_re.search(_call_args(seg)):
                    continue
                pos = body_open + 1 + cm.start()
                findings.append(Finding(
                    "async-overload-in-async", sf.path, line_of(text, pos),
                    f"`{call}` with a trailing closure inside async code resolves to its async "
                    f"overload; pass `{label}: nil` (or `await` it)",
                ))
    # dedupe (nested async scopes)
    uniq = {(f.path, f.line): f for f in findings}
    return list(uniq.values())


def _call_args(seg: str) -> str:
    i = seg.find("(")
    if i < 0:
        return ""
    depth = 0
    for j in range(i, len(seg)):
        if seg[j] == "(":
            depth += 1
        elif seg[j] == ")":
            depth -= 1
            if depth == 0:
                return seg[i:j + 1]
    return seg[i:]


_SKIP_DIRS = frozenset((".git", ".build", "node_modules", "DerivedData", "Tests", "build"))


def swift_files(root: str) -> list[str]:
    out: list[str] = []
    stack = [root]
    while stack:
        cur = stack.pop()
        try:
            entries = list(os.scandir(cur))
        except OSError:
            continue
        subdirs: list[str] = []
        for entry in entries:
            name = entry.name
            try:
                is_dir = entry.is_dir(follow_symlinks=True)
            except OSError:
                continue
            if is_dir:
                if name not in _SKIP_DIRS and not entry.is_symlink():
                    subdirs.append(entry.path)
            elif name.endswith(".swift") and name != "Package.swift":
                out.append(entry.path)
        if subdirs:
            subdirs.reverse()
            stack.extend(subdirs)
    return out


def _usable_cpus() -> int:
    try:
        _ci_dir = os.path.dirname(os.path.abspath(__file__))
        if _ci_dir not in sys.path:
            sys.path.insert(0, _ci_dir)
        from ci_process_tree import usable_cpus as _slot_usable_cpus
        cpus = _slot_usable_cpus()
    except ImportError:
        try:
            cpus = len(os.sched_getaffinity(0))
        except (AttributeError, OSError):
            cpus = os.cpu_count() or 1
    raw = (os.environ.get("CMUX_CI_CPU_BUDGET") or "").strip()
    if raw.isdigit() and int(raw) > 0:
        cpus = min(cpus, int(raw))
    return max(1, cpus)


# Fork-pool shared read-only state (set right before fork, cleared in finally).
_POOL_INDEX_ROOT: str = ""
_POOL_MODULE_TYPES: dict[str, set[str]] = {}
_POOL_PUBLIC_TYPES: dict[str, set[str]] = {}
_POOL_REEXPORTS: dict[str, set[str]] = {}
_POOL_TYPE_PROVIDERS: dict[str, set[str]] = {}


def _index_chunk(items: list[tuple[str, bool]]):
    res = []
    index_root = _POOL_INDEX_ROOT
    async_keys = tuple(ASYNC_OVERLOAD_CALLS.keys())
    for path, full in items:
        with open(path, encoding="utf-8", errors="replace") as f:
            raw = f.read()
        text = strip_comments_and_strings(raw) if full else (LINE_COMMENT_RE.sub("", raw) if "//" in raw else raw)
        mod = module_of(path)
        idx = _extract_file_index(path, mod, text)
        needs_rules = False
        if full:
            if any(k in text for k in async_keys):
                needs_rules = True
            elif mod and ("public" in text or "open" in text) and "import" in text:
                if package_has_feature(package_root(path, index_root)):
                    needs_rules = True
        res.append((path, idx, needs_rules))
    return res


def _lint_chunk_per_file(paths: list[str]) -> list[list[Finding]]:
    out: list[list[Finding]] = []
    index_root = _POOL_INDEX_ROOT
    mt = _POOL_MODULE_TYPES
    pt = _POOL_PUBLIC_TYPES
    reexp = _POOL_REEXPORTS
    tp = _POOL_TYPE_PROVIDERS
    closure_cache: dict[str, set[str]] = {}
    for path in paths:
        sf = load(path, index_root, full=True)
        ff = rule_public_uses_internal_import(
            sf, mt, pt, reexp,
            type_providers=tp, closure_cache=closure_cache,
        )
        ff += rule_async_overload(sf)
        out.append(ff)
    return out


def _run_pool_map(fn, chunks: list, workers: int) -> list:
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        batches = pool.map(fn, chunks)
        pool.close()
        pool.join()
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    return batches


def run(root: str, changed: list[str] | None, index_root: str | None = None) -> list[Finding]:
    """Lint `changed` (default: every Swift file under root) against an index of index_root."""
    global _POOL_INDEX_ROOT, _POOL_MODULE_TYPES, _POOL_PUBLIC_TYPES, _POOL_REEXPORTS, _POOL_TYPE_PROVIDERS
    index_root = index_root or root
    abs_root_prefix = os.path.abspath(root) + os.sep
    abs_index_root = os.path.abspath(index_root)
    want = None if changed is None else {os.path.abspath(p) for p in changed if p.endswith(".swift")}
    all_paths = swift_files(index_root)

    items: list[tuple[str, bool]] = []
    abs_to_path: dict[str, str] = {}
    for p in all_paths:
        abs_p = os.path.abspath(p)
        abs_to_path[abs_p] = p
        in_targets = abs_p.startswith(abs_root_prefix) if want is None else (abs_p in want)
        items.append((p, in_targets))

    workers = min(_usable_cpus(), 8)
    can_fork = (
        len(items) >= 256
        and workers >= 2
        and sys.platform != "win32"
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_index_chunk", None) is _index_chunk
    )

    _POOL_INDEX_ROOT = abs_index_root
    try:
        if can_fork:
            chunks = [items[i::workers] for i in range(workers)]
            try:
                batches = _run_pool_map(_index_chunk, chunks, workers)
                indexed = [None] * len(items)
                for wi, batch in enumerate(batches):
                    for bi, entry in enumerate(batch):
                        indexed[wi + bi * workers] = entry
            except (OSError, ValueError):
                indexed = _index_chunk(items)
        else:
            indexed = _index_chunk(items)

        module_types: dict[str, set[str]] = {}
        public_types: dict[str, set[str]] = {}
        reexports: dict[str, set[str]] = {}
        classes: dict[str, tuple[str, str | None, bool, bool, int]] = {}
        candidate_targets: list[str] = []
        ordered_paths: list[str] = []

        for path, (mod, types, pub_types, reexp, file_classes), needs_rules in indexed:
            ordered_paths.append(path)
            if mod:
                mt = module_types.setdefault(mod, set())
                pt = public_types.setdefault(mod, set())
                mt.update(types)
                pt.update(pub_types)
                if reexp:
                    reexports.setdefault(mod, set()).update(reexp)
            for name, cpath, sup, is_ma, has_nd, lineno in file_classes:
                classes[name] = (cpath, sup, is_ma, has_nd, lineno)
            if needs_rules:
                candidate_targets.append(path)

        if want is not None:
            cand_set = set(candidate_targets)
            target_paths = [abs_to_path[p] for p in sorted(want) if p in abs_to_path and abs_to_path[p] in cand_set]
        else:
            target_paths = candidate_targets

        type_providers = build_type_providers(public_types)
        findings: list[Finding] = []
        if target_paths:
            if (
                len(target_paths) >= 128
                and workers >= 2
                and sys.platform != "win32"
                and threading.active_count() == 1
                and getattr(sys.modules.get(__name__), "_lint_chunk_per_file", None) is _lint_chunk_per_file
            ):
                _POOL_MODULE_TYPES = module_types
                _POOL_PUBLIC_TYPES = public_types
                _POOL_REEXPORTS = reexports
                _POOL_TYPE_PROVIDERS = type_providers
                tchunks = [target_paths[i::workers] for i in range(workers)]
                try:
                    tbatches = _run_pool_map(_lint_chunk_per_file, tchunks, workers)
                    ordered_batches: list[list[Finding]] = [[] for _ in range(len(target_paths))]
                    for wi, batch in enumerate(tbatches):
                        for bi, file_findings in enumerate(batch):
                            ordered_batches[wi + bi * workers] = file_findings
                    for file_findings in ordered_batches:
                        findings.extend(file_findings)
                except (OSError, ValueError):
                    for file_findings in _lint_chunk_per_file(target_paths):
                        findings.extend(file_findings)
            else:
                closure_cache: dict[str, set[str]] = {}
                for path in target_paths:
                    sf = load(path, abs_index_root, full=True)
                    findings += rule_public_uses_internal_import(
                        sf, module_types, public_types, reexports,
                        type_providers=type_providers, closure_cache=closure_cache,
                    )
                    findings += rule_async_overload(sf)

        # deinit isolation reads only the class index, and a change to a base class (dropping its
        # `nonisolated deinit`) breaks unchanged subclasses: check every indexed class in file order.
        deinit_by_path: dict[str, list[tuple[str, str | None, int]]] = {}
        for name, (path, sup, _ma, nonisolated_deinit, line) in classes.items():
            if nonisolated_deinit and sup:
                deinit_by_path.setdefault(path, []).append((name, sup, line))
        if deinit_by_path:
            for path in ordered_paths:
                cands = deinit_by_path.get(path)
                if cands:
                    findings += rule_deinit_isolation(SwiftFile(path=path, module=None, text=""), classes, candidates=cands)
        return findings
    finally:
        _POOL_INDEX_ROOT = ""
        _POOL_MODULE_TYPES = {}
        _POOL_PUBLIC_TYPES = {}
        _POOL_REEXPORTS = {}
        _POOL_TYPE_PROVIDERS = {}


def _load_prism_cache():
    try:
        ci_dir = os.path.dirname(os.path.abspath(__file__))
        if ci_dir not in sys.path:
            sys.path.insert(0, ci_dir)
        import swift_build_break_lint_prism_cache as _pc
        return _pc
    except Exception:
        return None


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--root", default="Packages/macOS/CmuxNext", help="files to lint when --changed is absent")
    ap.add_argument("--index-root", default="Packages", help="every Swift module indexed for types")
    ap.add_argument("--changed", nargs="*")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)

    prism_cache = _load_prism_cache()
    probe = None
    if prism_cache is not None:
        from pathlib import Path
        probe = prism_cache.probe_verdict(
            script_path=Path(os.path.abspath(__file__)),
            root=a.root,
            index_root=a.index_root,
            changed=a.changed,
        )
        if probe.get("hit"):
            if a.json:
                print("[]")
            else:
                print("swift_build_break_lint: 0 finding(s)", file=sys.stderr)
            return 0

    fs = run(a.root, a.changed, a.index_root)
    if not fs and prism_cache is not None and probe and probe.get("digest"):
        prism_cache.publish_pass(digest=probe["digest"], mode=probe.get("mode", ""))
    if a.json:
        print(json.dumps([f.__dict__ for f in fs], indent=1))
    else:
        for f in fs:
            print(f.render())
        print(f"swift_build_break_lint: {len(fs)} finding(s)", file=sys.stderr)
    return 1 if fs else 0


if __name__ == "__main__":
    sys.exit(main())

