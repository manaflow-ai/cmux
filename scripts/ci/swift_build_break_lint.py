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
import os
import re
import sys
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


def strip_comments_and_strings(src: str) -> str:
    """Blank out comments and string literals, keeping offsets and newlines."""
    out = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif src.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if src.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif src.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            out.append(re.sub(r"[^\n]", " ", src[i:j]))
            i = j
        elif c == '"' or (c == "#" and re.match(r'#+"', src[i:])):
            m = re.match(r'(#*)("""|")', src[i:])
            hashes, quote = m.group(1), m.group(2)
            end = quote + hashes
            j = i + len(hashes) + len(quote)
            while j < n:
                if src[j] == "\\" and not hashes:
                    j += 2
                    continue
                if src.startswith(end, j):
                    j += len(end)
                    break
                if quote == '"' and src[j] == "\n":
                    break
                j += 1
            out.append('"' + re.sub(r"[^\n]", " ", src[i + 1:j - 1]) + '"' if j - i >= 2 else src[i:j])
            i = j
        else:
            out.append(c)
            i += 1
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


def package_root(path: str, root: str) -> str | None:
    d = os.path.dirname(os.path.abspath(path))
    root = os.path.abspath(root)
    while d.startswith(root):
        if os.path.exists(os.path.join(d, "Package.swift")):
            return d
        parent = os.path.dirname(d)
        if parent == d:
            break
        d = parent
    return None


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


def load(path: str, root: str, full: bool = True) -> SwiftFile:
    with open(path, encoding="utf-8", errors="replace") as f:
        raw = f.read()
    # Index-only files skip the exact scanner: dropping line comments is enough for type names.
    text = strip_comments_and_strings(raw) if full else LINE_COMMENT_RE.sub("", raw)
    sf = SwiftFile(path=path, module=module_of(path), text=text)
    for m in IMPORT_RE.finditer(text):
        access = m.group(1) or "default"
        mod = m.group(2).split(".")[0]
        prev = sf.imports.get(mod)
        if prev in ("public", "package"):
            continue
        sf.imports[mod] = access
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


def scopes(text: str) -> list[tuple[int, int, bool]]:
    """(open, close, public_ish) for every brace scope opened by a type or extension decl."""
    res = []
    stack: list[tuple[int, bool | None]] = []
    decl_re = re.compile(
        r"(?:^|[\s;{}])((?:(?:public|open|package|internal|fileprivate|private|final|"
        r"indirect|nonisolated|isolated|nonmutating|@\w+(?:\([^)]*\))?)\s+)*)(struct|class|enum|protocol|actor|extension)\s+"
        r"[A-Za-z_][\w.]*[^{;]*$"
    )
    for i, c in enumerate(text):
        if c == "{":
            # look back to the previous statement boundary
            start = max(text.rfind(";", 0, i), text.rfind("}", 0, i), text.rfind("{", 0, i))
            head = text[start + 1:i]
            m = decl_re.search(head)
            kind = None
            if m and m.group(2):
                mods = m.group(1) or ""
                if m.group(2) == "extension":
                    kind = not re.search(r"\b(private|fileprivate|internal|package)\b", mods)
                else:
                    kind = bool(re.search(r"\b(public|open)\b", mods))
            stack.append((i, kind))
        elif c == "}" and stack:
            o, kind = stack.pop()
            if kind is not None:
                res.append((o, i, kind))
    return res


def enclosing_public(pos: int, sc: list[tuple[int, int, bool]]) -> bool:
    for o, c, pub in sc:
        if o < pos < c and not pub:
            return False
    return True


def signature_at(text: str, start: int, kind: str) -> str:
    """The part of a declaration whose types must be public: up to the body brace."""
    stack: list[str] = []
    i = start
    n = len(text)
    while i < n:
        ch = text[i]
        depth = len(stack)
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
        elif depth == 0:
            if ch == "{":
                break
            if ch == "\n" and kind in ("var", "let", "case", "typealias"):
                break
            if ch == "=" and kind in ("var", "let") and text[i + 1:i + 2] != "=":
                break
        i += 1
    return text[start:i]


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


def build_index(files: list[SwiftFile]):
    module_types: dict[str, set[str]] = {}
    public_types: dict[str, set[str]] = {}
    reexports: dict[str, set[str]] = {}
    classes: dict[str, tuple[str, str | None, bool, bool]] = {}  # name -> (path, super, mainactor, nonisolated deinit)
    for sf in files:
        if not sf.module:
            continue
        mt = module_types.setdefault(sf.module, set())
        pt = public_types.setdefault(sf.module, set())
        for m in TYPE_DECL_RE.finditer(sf.text):
            mt.add(m.group(3))
            if m.group(1) in ("public", "open"):
                pt.add(m.group(3))
        for m in re.finditer(r"@_exported\s+(?:public\s+)?import\s+(\w+)", sf.text):
            reexports.setdefault(sf.module, set()).add(m.group(1))
    for sf in files:
        for m in re.finditer(
            r"((?:@\w+(?:\([^)]*\))?\s+)*)(?:(?:public|open|package|internal|fileprivate|private|final)\s+)*"
            r"class\s+([A-Z]\w*)\s*(?:<[^>{]*>)?\s*:\s*([A-Z][\w.]*)",
            sf.text,
        ):
            attrs, name, sup = m.group(1), m.group(2), m.group(3).split(".")[-1]
            body_start = sf.text.find("{", m.end())
            body = _brace_body(sf.text, body_start) if body_start >= 0 else ""
            classes[name] = (
                sf.path,
                sup,
                "@MainActor" in attrs,
                bool(re.search(r"\bnonisolated\s+deinit\b", _top_level(body))),
                line_of(sf.text, m.start(2)),
            )
    return module_types, public_types, reexports, classes


def _brace_body(text: str, open_pos: int) -> str:
    depth = 0
    for i in range(open_pos, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[open_pos + 1:i]
    return text[open_pos + 1:]


def _top_level(body: str) -> str:
    out, depth = [], 0
    for ch in body:
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
        elif depth == 0:
            out.append(ch)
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


def providers(name: str, public_types: dict[str, set[str]]) -> set[str]:
    p = {m for m, ts in public_types.items() if name in ts}
    p |= {m for m, ts in SDK_TYPES.items() if name in ts}
    if not p and re.match(r"NS[A-Z]", name):
        p = {"AppKit"}
    return p


GENERIC_DECL_RE = re.compile(r"\b(?:class|struct|enum|actor|func|init|typealias|subscript)\s*[A-Za-z_]*\w*\s*<([^<>{}()]*(?:<[^<>]*>[^<>{}()]*)*)>")


def generic_names(text: str) -> set[str]:
    names = set()
    for m in GENERIC_DECL_RE.finditer(text):
        for part in m.group(1).split(","):
            nm = re.match(r"\s*(?:each\s+)?([A-Z]\w*)", part)
            if nm:
                names.add(nm.group(1))
    # associatedtype names
    names |= set(re.findall(r"\bassociatedtype\s+([A-Z]\w*)", text))
    return names


def rule_public_uses_internal_import(sf: SwiftFile, module_types, public_types, reexports) -> list[Finding]:
    if not sf.internal_by_default or not sf.module:
        return []
    own = module_types.get(sf.module, set())
    visible_public: set[str] = set()
    for mod, access in sf.imports.items():
        if is_public_import(access, sf.internal_by_default):
            visible_public |= public_closure(mod, reexports)
    imported = {}
    for mod, access in sf.imports.items():
        for m in public_closure(mod, reexports):
            imported.setdefault(m, mod)
    sc = scopes(sf.text)
    generics = generic_names(sf.text)
    unknown_public = [m for m in visible_public if m != sf.module and m not in public_types
                      and m not in SDK_TYPES and m not in SDK_REEXPORTS]
    findings: list[Finding] = []
    seen = set()
    for m in DECL_START_RE.finditer(sf.text):
        if not enclosing_public(m.start(), sc):
            continue
        kind = m.group(2)
        sig = signature_at(sf.text, m.end(), kind)
        if kind in ("struct", "class", "enum", "protocol", "actor"):
            # only the inheritance clause and generic constraints
            nm = re.match(r"\s*[A-Za-z_]\w*", sig)
            sig = sig[nm.end():] if nm else sig
            # `@Observable` (the macro) adds a public `Observable` conformance (#74919).
            lead = re.search(r"((?:@\w+(?:\([^)]*\))?\s+)+)$", sf.text[max(0, m.start() - 300):m.start()])
            if lead and re.search(r"@Observable\b", lead.group(1)):
                sig += " : Observable"
        for im in IDENT_RE.finditer(sig):
            name = im.group(1)
            if name in KEYWORDS or name in own or name in generics:
                continue
            # nested type of a generic parameter or member access like Foo.Bar: check Foo only
            prov = providers(name, public_types)
            prov &= set(imported)  # only modules this file actually reaches
            if not prov:
                continue
            # A publicly imported module we did not index may provide it too: stay quiet.
            if unknown_public:
                continue
            if prov & visible_public:
                continue
            key = (name, line_of(sf.text, m.start()))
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


def rule_deinit_isolation(sf: SwiftFile, classes) -> list[Finding]:
    findings = []
    for name, (path, sup, _ma, nonisolated_deinit, line) in classes.items():
        if path != sf.path or not nonisolated_deinit or not sup:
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


def rule_async_overload(sf: SwiftFile) -> list[Finding]:
    findings = []
    text = sf.text
    for fm in ASYNC_FUNC_RE.finditer(text):
        body_open = fm.end() - 1
        body = _brace_body(text, body_open)
        for call, label in ASYNC_OVERLOAD_CALLS.items():
            for cm in re.finditer(rf"(?<!await )\b{call}\s*(\(|\{{)", body):
                # completion argument present? look at the call's text up to its end
                seg = body[cm.start():cm.start() + 4000]
                if cm.group(1) == "(" and re.search(rf"\b{label}\s*:", _call_args(seg)):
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


def swift_files(root: str) -> list[str]:
    out = []
    for dp, dn, fn in os.walk(root):
        dn[:] = [d for d in dn if d not in (".git", ".build", "node_modules", "DerivedData", "Tests", "build")]
        for f in fn:
            if f.endswith(".swift") and f != "Package.swift":
                out.append(os.path.join(dp, f))
    return out


def run(root: str, changed: list[str] | None, index_root: str | None = None) -> list[Finding]:
    """Lint `changed` (default: every Swift file under root) against an index of index_root."""
    index_root = index_root or root
    want = None if changed is None else {os.path.abspath(p) for p in changed if p.endswith(".swift")}
    files = []
    for p in swift_files(index_root):
        full = (want is None and os.path.abspath(p).startswith(os.path.abspath(root) + os.sep)) or (
            want is not None and os.path.abspath(p) in want)
        files.append(load(p, index_root, full))
    files_by_path = {os.path.abspath(f.path): f for f in files}
    module_types, public_types, reexports, classes = build_index(files)
    if want is None:
        targets = [f for f in files if os.path.abspath(f.path).startswith(os.path.abspath(root) + os.sep)]
    else:
        targets = [files_by_path[p] for p in sorted(want) if p in files_by_path]
    findings: list[Finding] = []
    for sf in targets:
        findings += rule_public_uses_internal_import(sf, module_types, public_types, reexports)
        findings += rule_async_overload(sf)
    # deinit isolation reads only the class index, and a change to a base class (dropping its
    # `nonisolated deinit`) breaks unchanged subclasses: check every indexed class.
    for sf in files:
        findings += rule_deinit_isolation(sf, classes)
    return findings


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--root", default="Packages/macOS/CmuxNext", help="files to lint when --changed is absent")
    ap.add_argument("--index-root", default="Packages", help="every Swift module indexed for types")
    ap.add_argument("--changed", nargs="*")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    fs = run(a.root, a.changed, a.index_root)
    if a.json:
        print(json.dumps([f.__dict__ for f in fs], indent=1))
    else:
        for f in fs:
            print(f.render())
        print(f"swift_build_break_lint: {len(fs)} finding(s)", file=sys.stderr)
    return 1 if fs else 0


if __name__ == "__main__":
    sys.exit(main())
