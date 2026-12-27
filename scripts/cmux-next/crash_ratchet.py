#!/usr/bin/env python3
"""Crash-class ratchet for cmux-next (plans/cmux-next/crash-elimination.md).

Counts the code patterns that can end the app or the daemon, per class and
per Swift module or Rust crate (so code can move between files), and compares
them with crash-safety-baseline.json next to this script. A module or crate
may never gain a hit of a class; fixing hits is free (run
--update-baseline to lower the baseline in the same commit). A hit on a line with
a reviewed `// crash-allow: <reason>` (Swift) or `// crash-allow: <reason>`
(Rust), on the line or the comment line above, is a waived hit: it is counted
apart, per class and module, in the baseline's "waived" section, and a module may
never gain a waived hit either (`swift <module>: <class>.waived N -> M`). So a
waiver is a counted, reviewed baseline change in the diff: a waiver added while
code moves to another module (B1, ba5e6df99f9) shows as the old module's count
going down and the new module's waived count going up, not as a reduction.

The baseline only goes down. --update-baseline lowers every row to the tree's
count and never raises one: a row the tree is over stays where it is, is printed,
and the run exits 1 (so recording your own fix or waiver never records another
change's regression). Two raises are allowed, each on purpose:
  --record-waivers  also raises the waived rows to the tree's count (a new reviewed
                    crash-allow); counted rows still only go down.
  --base REF        a hit that moved to another module carries its row: a row may
                    rise by the hits whose exact line left another module since
                    REF (proven by scanning REF's tree), as far as that module's
                    row in REF's baseline covers them; the old row goes down by as
                    much. A hit REF was already red on never moves into a row.
--baseline-against BASE_TREE judges a change's baseline against the base's (the CI
job and safe-push run it): a counted row above the base's row (after proven moves)
fails, a waived row above it is printed as a recorded waiver. A row no higher than
the base's row plus the hits the old cut hid in the base tree (behind a mid-file
test module) is recorded debt, not a raise.

  Swift (Packages/macOS/CmuxNext/Sources and the Sources of every package in its
  `.package(path:)` closure, so code the app links is in scope, except third-party
  packages under vendor/; a module is keyed by its directory under Sources):
    force_unwrap      `x!` (a nil value traps)
    as_bang           `as!` (a failed cast traps)
    fatal_error       fatalError( outside a required init(coder:) or init(rootView:)
    precondition      precondition( / preconditionFailure( (trap in Release too)
    assume_isolated   MainActor.assumeIsolated (traps off the main actor); a hit with a
                      `// main-proof: <why the caller is on main>` comment does not count
    unowned           unowned references (trap after the owner is gone)
    iuo               implicitly unwrapped declarations (`var x: T!`)
    unchecked         nonisolated(unsafe) and @unchecked Sendable (data races)
    objc_selector     a non-override @objc func with a labeled parameter and no explicit
                      @objc(selector:) (Swift infers `mouseEnteredWith:` for
                      `mouseEntered(with:)`, and AppKit raised "unrecognized selector")
    render_font       in the background-render modules (RENDER_MODULES): an AppKit or Core
                      Text font made in place (NSFont/UIFont factories, NSFont(name:/descriptor:),
                      CTFontCreate*) outside a `static let`. Factories annotated nonnull return
                      nil when threads make and drop the last instance at once (cx-qpqs); fonts
                      come from a process-wide cache (HomeFonts) instead
    index_subscript   in the background, render and decoder modules (INDEX_MODULES): a
                      subscript with a computed index (`rows[i]`, `bytes[n - 1]`, a range), not
                      followed by `?`/`??` and not an optional binding; an out-of-range index
                      traps. Use a checked accessor (`rows[checked: i]` does not count).
                      A dictionary subscript cannot trap: a subscript on a name the module
                      declares as a dictionary (`var m: [K: V]`, `= [K: V]()`, `Dictionary<`)
                      and never otherwise (the file's own declarations decide when it has
                      any; else the module's), or with a `default:` argument, does not count.
                      Also a dictionary: `= Dictionary(...)`, `.reduce(into: [:])`,
                      `.reduce(into: [K: V]())`, `.mapValues`, `Dictionary(grouping:...)`.
                      An assignment through a subscript (`x[k] = v`, `x[k] = nil`) counts only
                      when the name is known to be indexable (an array type or literal,
                      `Data()`, `Array(...)`, `ContiguousArray`): one whose type is inferred
                      from another value (`var applied = memo.applied`) may be a dictionary,
                      where it cannot trap. A read (`x[i]` used as a value) still counts
    int_conversion    in INDEX_MODULES: `Int(x)`, `UInt8(x)`, ... that trap when the value does
                      not fit; use `exactly:` (optional), `clamping:` or `truncatingIfNeeded:`.
                      `UInt8(ascii:)`, a pure integer literal (`UInt8(0)`, checked by the
                      compiler) and a string parse with `radix:` (`Int(text, radix: 10)`
                      returns nil instead of trapping) do not count
    objc_observer     a selector-based NotificationCenter registration `addObserver(<target>, selector:`
                      (the call may span lines). The target method is @objc; when it is also
                      @MainActor, a post off the main thread traps in Swift's dynamic isolation
                      check (PointerHover's KeyWindowObserver trapped CmuxNextAppTests on a
                      willClose posted from a detached thread). Use the block form with
                      `queue: .main` and keep the token
    async_closure_default_arg  a parameter whose default value is an async closure literal
                      (`sleep: @Sendable (Duration) async throws -> Void = { ... }`). Swift 6.3.3
                      emits the default in every calling module under one weak symbol with
                      different async context sizes; the linker can pair a small context with a
                      large body: a heap overrun abort (cx-bsue). Use a named static function
                      or an overload without the parameter
    dynamic_dispatch  NSSelectorFromString, Selector("..."), KVC value/setValue by key
                      (an unknown selector or key raises an Objective-C exception)
    env_write         setenv( / unsetenv( / putenv( / an assignment to environ, in Sources
                      and in the app package's Tests. Not in
                      the baseline and not waived by crash-allow: only the call sites in
                      env-write-allowlist.json (path, call, count, reason) pass. libghostty
                      keeps a slice of environ from ghostty_init, so a write after launch
                      left it reading a NULL or freed entry (SIGSEGV, cx-9dh7). Children
                      get their variables through their spawn environment. At run time,
                      ProcessEnvironmentGuard.write refuses an allowed write after its freeze.
  Rust (cmux-tui/crates/*/src, code outside inline #[cfg(test)] module blocks, no tests/ folders):
    unwrap            .unwrap()
    expect            .expect(
    panic_macro       panic!, unreachable!, todo!, unimplemented!
    exit              process::exit / process::abort

BAN mode (crash-allowlist.json next to this script): a class named in "banned"
("swift.<class>", or "swift.<class>@<Module>" for one module; Rust classes are not bannable yet) is not in the baseline. Every hit fails, an inline
crash-allow does not waive it; only an "allow" entry {path, class, count, reason,
reviewer} passes that many hits in that file. Flip a class to banned in the commit
that brings it to zero (moving its reviewed crash-allow lines into the allowlist).

Usage: crash_ratchet.py [--repo ROOT] [--exported-tree] [--changed-range BASE..TIP]
                        [--update-baseline [--record-waivers] [--base REF] | --baseline-against BASE_TREE]
--changed-range BASE..TIP scans only the Swift modules and Rust crates holding a file that
`git diff BASE TIP` names (and checks env writes in those files only), so a pull request's gate
reads the modules it changes, not the whole tree; every count is a sum per module, so a scanned
module's verdict is the full run's. A change to this script, its baseline or allowlists, or a
Package.swift (which moves module roots) scans the whole tree.
Exit 1 when a module or crate gained a hit or a waived hit; with --update-baseline, when
a row stays above the baseline; with --baseline-against, when a counted row rose.
"""
import argparse
import functools
import subprocess
import json
import multiprocessing
import os
import re
import sys
import tempfile
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
BASELINE = os.path.join(HERE, "crash-safety-baseline.json")
# The baseline's section of waived hits ({lang: {class: {module: hits}}}), beside the counted ones.
WAIVED = "waived"
# The section of a baseline row (section, lang, class, module) that is not waived.
COUNTED = "counted"
# What a tree export needs for a scan (the swift package closure, the crates, this folder).
TREE_PATHS = ("Packages", "cmux-tui/crates", "scripts/cmux-next")
ALLOW = re.compile(r"//\s*crash-allow:\s*\S")

SWIFT = {
    "force_unwrap": re.compile(r"(?<![!=<>])[\w\)\]]!(?!=)(?=[\s\.\),\]\[;:]|$)"),
    "as_bang": re.compile(r"\bas!\s"),
    "fatal_error": re.compile(r"\bfatalError\("),
    "precondition": re.compile(r"\bprecondition(Failure)?\("),
    "assume_isolated": re.compile(r"\bassumeIsolated\b"),
    # Not an enum case or member named `unowned` (`case unowned = 0`, `.unowned`).
    "unowned": re.compile(r"(?<!\.)(?<!case )\bunowned\b"),
    # Declarations, parameters (`navigation: WKNavigation!`) and return types.
    "iuo": re.compile(r"(?:\b(?:var|let)\s+\w+|[(,]\s*(?:\w+\s+)?\w+)\s*:\s*[A-Z][\w\.]*(?:<[^>]*>)?!"
                      r"|->\s*[A-Z][\w\.]*(?:<[^>]*>)?!"),
    "unchecked": re.compile(r"nonisolated\(unsafe\)|@unchecked\s+Sendable"),
    "dynamic_dispatch": re.compile(
        r"\bNSSelectorFromString\(|\bSelector\(\"|\b(?:setValue|value)\((?:[^()]|\([^()]*\))*\bforKey(?:Path)?:"),
}
ASYNC_DEFAULT = re.compile(
    r"\w+\s*:\s*(?:@\w+(?:\([^)]*\))?\s+)*\((?:[^()]|\([^()]*\))*\)\s*async\b"
    # The async type's own tail (`throws -> (Int32, Data)`, `-> Result<A, B>`), never past a
    # bare comma: the next parameter's sync default is not this one's.
    r"(?:->|[^=,()<>]|\((?:[^()]|\([^()]*\))*\)|<[^<>]*>)*?=\s*\{")
STORED_DECL = re.compile(r"\b(?:var|let)\s+\w+\s*:")
# Counted by objc_selector_hits (needs the declaration, which may span two lines).
SWIFT_KINDS = list(SWIFT) + ["async_closure_default_arg", "objc_selector", "objc_observer", "render_font", "index_subscript", "int_conversion"]
# Modules whose drawing runs on background threads (RowBitmaps, tile and measure queues,
# the sidebar's concurrentPerform), and their font caches (allowlisted when banned).
RENDER_MODULES = {"MessagesLabHome", "MessagesLabSidebar", "CmuxHomeRender"}
RENDER_FONT = re.compile(
    r"\b(?:UIFont|NSFont)\s*\.\s*(?:systemFont|boldSystemFont|monospacedSystemFont|monospacedDigitSystemFont|userFont|userFixedPitchFont)\("
    r"|\b(?:UIFont|NSFont)\((?:name|descriptor):|\bCTFontCreate\w*\("
    r"|(?<![\w.])\.(?:systemFont|boldSystemFont|monospacedSystemFont|monospacedDigitSystemFont)\(ofSize")
STATIC_LET = re.compile(r"\bstatic\s+let\b")
# Modules that decode external input or draw on background threads (Lawrence, 2026-10-09).
INDEX_MODULES = {"MessagesLabHome", "MessagesLabSidebar", "CmuxHomeRender", "CMUXMobileCore",
                 "CmuxNextDaemon", "CmuxNextControl", "CmuxNextMobile", "CmuxTerminalSizing"}
INDEX_SUBSCRIPT = re.compile(r"(?<![\w.])(?:[a-z_]\w*|self)(?:\.\w+)*(?:\(\))?\[([^\[\]]+)\]")
OPTIONAL_BINDING = re.compile(r"\b(?:if|guard|while)\s+(?:let|var)\b|,\s*let\s+\w+\s*=")
INT_CONVERSION = re.compile(
    r"(?<![\w.])U?Int(?:8|16|32|64)?\((?!\s*(?:truncatingIfNeeded|clamping|exactly|bitPattern|littleEndian|bigEndian|ascii)\s*:)"
    r"(?!\s*\))(?!\s*(?:0x[0-9A-Fa-f_]+|0b[01_]+|0o[0-7_]+|\d[\d_]*)\s*\))")
# Declarations that name a dictionary or an array (for index_subscript; no types here).
DECLARED_TYPE = re.compile(r"\b(?:var|let)\s+(\w+)\s*(?::\s*(\S.*)|=\s*(\S.*))")
# Parameters (`func f(m: [K: V])`, `init(_ m: [K: V])`): only on func/init lines, so call
# labels (`reduce(into: [:])`) are not read as declarations.
# The type is read from the match end, so a later parameter on the same line is found too.
PARAMETER_TYPE = re.compile(r"[(,]\s*(?:\w+\s+)?(\w+)\s*:\s*(?:inout\s+)?(?=\[|(?:Dictionary|Array)\s*<)")
FUNC_OR_INIT = re.compile(r"\bfunc\s+\w+\s*(?:<[^>]*>)?\s*\(|(?<![.\w])init\??\s*(?:<[^>]*>)?\s*\(")


BOUND_BEFORE = re.compile(r"(?:\b(?:if|guard|while)\s+|,\s*)(?:let|var)\s+\w+(?:\s*:\s*[^=,]+)?\s*=\s*$")
BOUND_AFTER = re.compile(r"^\s*(?:,|\{|else\b|$)")


def is_bound_value(code, start, end):
    """True when CODE[start:end] is the whole value of an optional binding
    (`if let x = map[k] {`, `guard let n = Int(s), ...`): the binding unwraps it, so
    it cannot trap. A subscript or conversion elsewhere on a binding line still counts
    (`guard let c = CGContext(width: Int(w * scale), ...)` traps on NaN)."""
    return bool(BOUND_BEFORE.search(code[:start]) and BOUND_AFTER.match(code[end:]))


RADIX_ARGUMENT = re.compile(r",\s*radix\s*:")


def top_level(arguments):
    """ARGUMENTS with every nested (...) or [...] group removed, so a label inside a
    nested call (`UInt8(String(v, radix: 2).count)`) is not read as the outer one's."""
    out, depth = [], 0
    for ch in arguments:
        if ch in "([":
            depth += 1
        elif ch in ")]":
            depth -= 1
        elif depth == 0:
            out.append(ch)
    return "".join(out)


def int_conversion_hits(code):
    """Integer conversions in CODE that can trap. `Int(someString)` returns an optional:
    a conversion followed by `?`/`??` or inside an optional binding is not counted."""
    hits = 0
    binding = OPTIONAL_BINDING.search(code)
    for match in INT_CONVERSION.finditer(code):
        depth, end = 1, None
        for pos in range(match.end(), len(code)):
            if code[pos] == "(":
                depth += 1
            elif code[pos] == ")":
                depth -= 1
                if depth == 0:
                    end = pos + 1
                    break
        after = code[end:].lstrip() if end else ""
        if after.startswith("?") or (binding and end and is_bound_value(code, match.start(), end)):
            continue
        if end and RADIX_ARGUMENT.search(top_level(code[match.end():end - 1])):
            continue  # `Int(text, radix: 10)`: the failable string parse, never a trap
        hits += 1
    return hits


# Initializers and calls whose value is a dictionary or an indexable non-dictionary (for an assignment target).
DICT_VALUE = re.compile(r"\.reduce\(\s*into\s*:\s*\[(?::|[^\[\]]*:[^\[\]]*\]\s*\(\s*\))\s*\]?|\.mapValues\b|\.compactMapValues\b"
                        r"|^Dictionary\b|\bDictionary\s*\(")
INDEXABLE_VALUE = re.compile(r"^(?:Data|ContiguousArray|ArraySlice|\[UInt8\])\b|^Array\b")


def bracket_kind(text):
    """"dict" or "array" for a type or literal that starts with "[" (a top-level ":"
    makes a dictionary, `[:]` included) or with Dictionary/Array/Data, or a value
    built by a dictionary-returning call (`.reduce(into: [:])`, `.mapValues`); else None."""
    if text.startswith("Dictionary") or (not text.startswith("[") and DICT_VALUE.search(text)):
        return "dict"
    if INDEXABLE_VALUE.match(text):
        return "array"
    if not text.startswith("["):
        return None
    depth = 0
    for ch in text:
        if ch in "[(<":
            depth += 1
        elif ch in "])>":
            depth -= 1
            if depth == 0:
                return "array"
        elif ch == "?" and depth == 1:
            return None  # a ternary in an array literal, or an optional element type
        elif ch == ":" and depth == 1:
            return "dict"
    return None


def collection_names(lines):
    """({dictionary names}, {names declared any other way}) in LINES: a name declared
    as an array, or with an inferred or other type (`let rows = text.split(...)`), is
    in the second set, so its subscripts keep counting."""
    dicts, arrays, others = collection_kinds(lines)
    return dicts, arrays | others


def collection_kinds(lines):
    """({dictionary names}, {names declared as an indexable non-dictionary: an array type or
    literal, Data, Array(...)}, {names declared any other way: inferred or another type})."""
    dicts, arrays, others = set(), set(), set()
    signature_depth = 0
    for line in lines:
        if not line or line.lstrip().startswith("//"):
            continue
        if (
            signature_depth == 0
            and "let" not in line
            and "var" not in line
            and "func" not in line
            and "init" not in line
        ):
            continue
        code = swift_code(line)
        found = None
        if "let" in code or "var" in code:
            found = [(m.group(1), (m.group(2) or m.group(3) or "").strip()) for m in DECLARED_TYPE.finditer(code)]
        head = FUNC_OR_INIT.search(code) if ("func" in code or "init" in code) else None
        if head or signature_depth > 0:
            text = code[head.end() - 1:] if head else code
            depth, stop = (0 if head else signature_depth), len(text)
            for pos, ch in enumerate(text):
                if ch == "(":
                    depth += 1
                elif ch == ")":
                    depth -= 1
                    if depth <= 0:
                        stop = pos + 1
                        break
            params = text[:stop] if head else "(" + text[:stop]
            pfound = [(m.group(1), params[m.end():].strip()) for m in PARAMETER_TYPE.finditer(params)]
            if pfound:
                if found is None:
                    found = pfound
                else:
                    found.extend(pfound)
            signature_depth = max(depth, 0) if stop == len(text) else 0
        if found:
            for name, text in found:
                kind = bracket_kind(text)
                (dicts if kind == "dict" else arrays if kind == "array" else others).add(name)
    return dicts, arrays, others


# Every parameter of a func/init list, whatever its type (`func f(_ s: inout State)`); the
# type text starts at the match end.
ANY_PARAMETER = re.compile(r"[(,]\s*(?:\w+\s+)?(\w+)\s*:\s*")
# Closure parameters: `{ state in`, `{ [weak self] a, b in`, `{ (s: State) -> Bool in`.
CLOSURE_PARAMETERS = re.compile(r"\{\s*(?:\[[^\[\]]*\]\s*)?(\([^(){}]*\)|\w+(?:\s*,\s*\w+)*)"
                                r"\s*(?:->\s*[^{}]+?)?\s+in\b")
FOR_IN = re.compile(r"\bfor\s+(?:case\s+(?:let|var)\s+)?(\([^()]*\)|\w+)\s+in\b")
PARAMETER_NAME = re.compile(r"(?:^|[(,])\s*(\w+)")
TYPED_PARAMETER = re.compile(r"(?:^|[(,])\s*(?:\w+\s+)?(\w+)\s*:\s*([^,()]*)")
# A type this file declares (its members are the ones this file's declarations describe).
TYPE_DECL = re.compile(r"\b(?:struct|class|enum|actor)\s+([A-Z]\w*)")
# A lock whose withLock closure parameter is its element: `Mutex(State())`, `Mutex<State>`,
# `OSAllocatedUnfairLock(initialState: State())`.
LOCK_WRAPPERS = frozenset({"Mutex", "OSAllocatedUnfairLock"})
WITH_LOCK_BEFORE = re.compile(r"(?<![\w.)\]?!])((?:\w+\.)*\w+)\.withLock\s*\(?\s*$")
# The head of a type body: its `{` opens the scope that `self.name` resolves in.
TYPE_HEADER = re.compile(r"\b(?:struct|class|enum|actor|extension)\s+[A-Z][^{}()=]*$")
TYPE_NAME = r"[A-Z]\w*(?:\.[A-Z]\w*)*"
ANNOTATED_TYPE = re.compile(r"(?:(?:inout|any|some|borrowing|consuming)\s+|@\w+(?:\([^)]*\))?\s+)*"
                            r"(" + TYPE_NAME + r")(?:\s*<\s*(" + TYPE_NAME + r"))?")
CONSTRUCTED_TYPE = re.compile(r"(" + TYPE_NAME + r")\s*(?:<\s*(" + TYPE_NAME + r")[^>]*>\s*)?"
                              r"(?:\.init\s*)?\(\s*(?:\w+\s*:\s*)?(?:(" + TYPE_NAME + r")\s*(?:\.init\s*)?\()?")


def whole_call(text, open_at, end=None):
    """The call whose "(" is at OPEN_AT in TEXT closes at END (default: the end of TEXT, so
    nothing follows it: no `.member`, no `.method()`, no operator)."""
    depth = 0
    for pos in range(open_at, len(text)):
        if text[pos] in "([":
            depth += 1
        elif text[pos] in ")]":
            depth -= 1
            if depth == 0:
                return (text[pos + 1:].strip() == "") if end is None else pos == end - 1
    return False


def written_type(text, annotated):
    """(type, element) that TEXT gives a value: a named type (dotted names kept whole) from an
    annotation (`: inout State`, `: Mutex<State>`) or a constructor call (`= State()`,
    `= Mutex(State())`); element is a lock's wrapped type. (None, None) when it names no type
    (an inferred value, a call, a literal, a collection or tuple type)."""
    if annotated:
        match = ANNOTATED_TYPE.match(text)
        if not match:
            return None, None
        element = match.group(2)
    else:
        match = CONSTRUCTED_TYPE.match(text)
        if not match or not whole_call(text, text.index("(", match.start(1))):
            return None, None
        element = match.group(2) or match.group(3)
        if match.group(3) and not whole_call(text, text.index("(", match.start(3)), text.rindex(")")):
            element = None  # `Mutex(State().snapshot())`: the element is not a State
    return match.group(1), element


# Pattern bindings DECLARED_TYPE does not see: a tuple `let (a, b) = x`, `case .a(let a)`,
# `case let .a(a)`, `catch let e`, `let a` with no `=` or `:`. Their names have no written
# type, so each hides an outer local of the same name (the module rule applies).
PATTERN_TUPLE = re.compile(r"\b(?:let|var)\s*\(([^()]*)\)")
PATTERN_NAME = re.compile(r"\b(?:let|var)\s+(\w+)")
CASE_LET = re.compile(r"\bcase\s+(?:let|var)\s+[\w.]*\(([^()]*)\)")
IF_BINDING_BEFORE = re.compile(r"\b(?:if|while)\s+(?:case\s+)?$")


class TypeScope(dict):
    """The bindings of a struct, class, enum, actor or extension body (its properties)."""


class FileScopes:
    """The value bindings of one file by brace scope, to say whether a member chain's receiver
    at (line, position) has a type this file declares. A var/let binds in the scope it is
    written in (`if let`/`while let` in the block it opens); func/init parameters, `for` loop
    variables and closure parameters in the body their brace opens. A receiver resolves to the
    innermost visible scope that binds its name (`self.name` to the outermost: the property);
    it is local only when every binding of the name in that scope has a type named in a
    struct, class, enum or actor declared in this file. A withLock closure parameter has the
    lock's element type (`Mutex(State())`: State); a lock itself is not local."""

    def __init__(self, local_types):
        self.local_types = local_types
        self.checkpoints = {}  # line index -> [(position, scope stack)], position ascending

    def at(self, index):
        """A callable (name, position, through_self) -> bool for line INDEX."""
        points = self.checkpoints.get(index, [])
        def local(name, position, through_self=False):
            stack = ()
            for start, scopes in points:
                if start < position:
                    stack = scopes
            return self._local(name, stack, through_self)
        return local

    @staticmethod
    def _scopes(stack, through_self):
        """The scopes NAME may resolve in, innermost first: for `self.name`, only the
        innermost type body (an extension file whose type body declares no such property
        resolves nothing, so a function local named the same is never self.name)."""
        if through_self:
            return [scope for scope in reversed(stack) if isinstance(scope, TypeScope)][:1]
        return list(reversed(stack))

    def _local(self, name, stack, through_self=False):
        for scope in self._scopes(stack, through_self):
            if name in scope:
                resolved = [self._resolve(entry) for entry in scope[name]]
                resolved = [kind for kind in resolved if kind != "lock"]
                return bool(resolved) and all(self._declared_here(kind) for kind in resolved)
        return False

    def _declared_here(self, kind):
        """KIND names a type of this file: every part of a dotted name (`Outer.State`) is a
        type declared here; `Other.State` with Other from elsewhere is not."""
        return bool(kind) and all(part in self.local_types for part in kind.split("."))

    def _resolve(self, entry):
        kind, element = entry[0], entry[1]
        if kind == "lock-of":
            return self._element(element, entry[2], entry[3])
        return "lock" if kind in LOCK_WRAPPERS else kind

    @classmethod
    def _element(cls, lock, stack, through_self=False):
        """The element type of the lock named LOCK as seen from STACK, else None."""
        for scope in cls._scopes(stack, through_self):
            if lock in scope:
                entries = scope[lock]
                elements = {element for kind, element, *_ in entries if kind in LOCK_WRAPPERS}
                if len(elements) == 1 and all(kind in LOCK_WRAPPERS for kind, *_ in entries):
                    return elements.pop()
                return None
        return None


_OPENS_BLOCK_RE = re.compile(r"\b(?:if|guard|while|switch|catch|case)\b")


def declarations(lines):
    """collection_kinds' three sets, and the file's FileScopes (which receivers have a type
    this file declares). A member chain on such a receiver (`state.tasks[id]` with `state` a
    `State` and `struct State` here) reads the member's kind from this file; any other
    receiver uses the module rule, so a same-named array on another file's type still counts."""
    dicts, arrays, others = set(), set(), set()
    local_types = set()
    stack = [{}]
    scopes = FileScopes(local_types)
    pending = []  # bindings for the next `{`: func parameters, for/if-let variables
    type_pending = False  # a type header with its `{` on a later line
    signature_depth = 0  # > 0 while a func/init parameter list continues on later lines
    for index, line in enumerate(lines):
        if not line or line.lstrip().startswith("//"):
            scopes.checkpoints[index] = [(-1, tuple(stack))]
            continue
        code = swift_code(line)
        if not code:
            scopes.checkpoints[index] = [(-1, tuple(stack))]
            continue
        has_type_kw = "struct" in code or "class" in code or "enum" in code or "actor" in code
        if has_type_kw:
            local_types.update(TYPE_DECL.findall(code))
        found = []
        events = []  # (position, order, action, payload)
        if "let" in code or "var" in code:
            decl_matches = list(DECLARED_TYPE.finditer(code))
            declared_at = set()
            for m in decl_matches:
                text_val = (m.group(2) or m.group(3) or "").strip()
                found.append((m.group(1), text_val))
                declared_at.add(m.start())
                entry = written_type(text_val, m.group(2) is not None)
                opens = IF_BINDING_BEFORE.search(code[:m.start()])
                events.append((m.start(), 1, "pend" if opens else "bind", (m.group(1), entry)))
            untyped = [(m.start(), m.group(1)) for m in PATTERN_NAME.finditer(code)
                       if m.start() not in declared_at]
            if "(" in code:
                for m in PATTERN_TUPLE.finditer(code):
                    for name in PARAMETER_NAME.findall(m.group(1)):
                        untyped.append((m.start(), name))
                if "case" in code:
                    for m in CASE_LET.finditer(code):
                        for name in PARAMETER_NAME.findall(m.group(1)):
                            untyped.append((m.start(), name))
            if untyped:
                opens_block = _OPENS_BLOCK_RE.search(code) is not None
                for start, name in untyped:
                    if name != "_":
                        events.append((start, 1, "bind", (name, (None, None))))
                        if opens_block:
                            events.append((start, 1, "pend", (name, (None, None))))
        head = FUNC_OR_INIT.search(code) if ("func" in code or "init" in code) else None
        if head or signature_depth > 0:
            # Only the parameter list: up to the parenthesis that closes it.
            text = code[head.end() - 1:] if head else code
            offset = head.end() - 1 if head else 0
            depth, stop = (0 if head else signature_depth), len(text)
            for pos, ch in enumerate(text):
                if ch == "(":
                    depth += 1
                elif ch == ")":
                    depth -= 1
                    if depth <= 0:
                        stop = pos + 1
                        break
            params = text[:stop] if head else "(" + text[:stop]
            found += [(m.group(1), params[m.end():].strip()) for m in PARAMETER_TYPE.finditer(params)]
            if head:
                events.append((head.start(), 0, "new-signature", None))
            for m in ANY_PARAMETER.finditer(params):
                events.append((offset + stop - 1, 1, "pend", (m.group(1), written_type(params[m.end():], True))))
            signature_depth = max(depth, 0) if stop == len(text) else 0
        closures = {}
        if "{" in code and "in" in code:
            for match in CLOSURE_PARAMETERS.finditer(code):
                group, bound = match.group(1), []
                if group.startswith("("):
                    inner = group[1:-1]
                    for item in inner.split(","):
                        typed = TYPED_PARAMETER.match("," + item)
                        if typed:  # `(_ s: State)`, `(s: State)`: the name after the label
                            bound.append((typed.group(1), written_type(typed.group(2).strip(), True)))
                        else:
                            bound += [(name, (None, None)) for name in PARAMETER_NAME.findall(item)[:1]]
                else:
                    names = PARAMETER_NAME.findall(group)
                    lock = WITH_LOCK_BEFORE.search(code[:match.start()])
                    chain = lock.group(1) if lock else ""
                    through_self = chain.startswith("self.")
                    lock_name = chain[len("self."):] if through_self else chain
                    for name in names:
                        if lock and len(names) == 1 and "." not in lock_name:
                            bound.append((name, ("lock-of", lock_name, tuple(stack), through_self)))
                        else:
                            bound.append((name, (None, None)))
                closures[match.start()] = bound
        if "for" in code and "in" in code:
            for match in FOR_IN.finditer(code):
                for name in PARAMETER_NAME.findall(match.group(1)):
                    events.append((match.start(), 1, "pend", (name, (None, None))))
        if "{" in code or "}" in code:
            for pos, ch in enumerate(code):
                if ch in "{}":
                    events.append((pos, 2, ch, None))
        points = [(-1, tuple(stack))]
        if events:
            has_type_hdr = has_type_kw or "extension" in code
            for pos, _, action, payload in sorted(events, key=lambda e: (e[0], e[1])):
                if action == "new-signature":
                    pending = []
                elif action == "bind":
                    stack[-1].setdefault(payload[0], []).append(payload[1])
                elif action == "pend":
                    pending.append(payload)
                elif action == "{":
                    scope = TypeScope() if (type_pending or (has_type_hdr and TYPE_HEADER.search(code[:pos]))) else {}
                    type_pending = False
                    for name, entry in closures.get(pos, []):
                        if entry[0] == "lock-of":
                            entry = ("lock-of", entry[1], tuple(stack), entry[3])
                        scope.setdefault(name, []).append(entry)
                    for name, entry in pending:
                        scope.setdefault(name, []).append(entry)
                    pending = []
                    stack.append(scope)
                    points.append((pos, tuple(stack)))
                elif action == "}":
                    pending = []
                    if len(stack) > 1:
                        stack.pop()
                    points.append((pos, tuple(stack)))
        scopes.checkpoints[index] = points
        if has_type_kw or "extension" in code:
            th = TYPE_HEADER.search(code)
            if th and "{" not in code[th.start():]:
                type_pending = True  # the header continues; its body brace is on a later line
        for name, text in found:
            kind = bracket_kind(text)
            (dicts if kind == "dict" else arrays if kind == "array" else others).add(name)
    return dicts, arrays, others, scopes


ASSIGNED = re.compile(r"\s*=(?!=)")


def index_hits(code, dictionaries=frozenset()):
    """Computed subscripts in CODE that can trap (see index_subscript). DICTIONARIES:
    names the module declares only as dictionaries, or (file dictionaries, module
    dictionaries[, file indexables, module indexables[, file receivers of a type
    declared in the file]]) from
    file_dictionaries. An assignment target (`x[k] = v`) counts only on a known indexable name."""
    hits = 0
    local_receiver = None  # (name, position, through_self) -> bool, from FileScopes.at
    if isinstance(dictionaries, tuple) and len(dictionaries) == 5:
        local, module, local_arrays, module_arrays, local_receiver = dictionaries
    elif isinstance(dictionaries, tuple) and len(dictionaries) == 4:
        local, module, local_arrays, module_arrays = dictionaries
    else:
        local, module = dictionaries if isinstance(dictionaries, tuple) else (dictionaries, dictionaries)
        local_arrays = module_arrays = None  # unknown: every assignment target counts, as before
    binding = OPTIONAL_BINDING.search(code)
    for match in INDEX_SUBSCRIPT.finditer(code):
        inner = match.group(1).strip()
        if not inner or inner[0] in "\"'" or re.fullmatch(r"\d+", inner):
            continue
        if re.match(r"checked\s*:", inner) or re.search(r",\s*default\s*:", inner):
            continue  # a checked accessor, or a dictionary subscript with a default
        chain = re.sub(r"\(\)$", "", match.group(0)[:match.group(0).index("[")])
        base = chain.split(".")[-1]
        # A file's own declarations decide for a bare name (or self.name), and for a
        # member of a value whose type this file declares (`state.tasks[id]` with `state`
        # typed `State` and `struct State` here, see declarations). A member of any other
        # value (`transport.pending[i]`, `model.rows[i]` on another file's Model) uses the
        # module rule.
        receiver = chain[:-len(base) - 1] if chain != base else ""
        through_self = receiver.startswith("self.")
        receiver = receiver[len("self."):] if through_self else receiver
        qualified = receiver not in ("", "self") and not (
            local_receiver and "." not in receiver and local_receiver(receiver, match.start(), through_self))
        if base in (module if qualified else local):
            continue
        if local_arrays is not None and ASSIGNED.match(code[match.end():]) and \
                base not in (module_arrays if qualified else local_arrays | module_arrays):
            continue  # `x[k] = v` on a name not known to be indexable: a dictionary cannot trap
        if re.fullmatch(r"[A-Z][\w.<>?, ]*(?:\s*:\s*[A-Z][\w.<>?, \[\]]*)?", inner):
            continue  # a type: [String], [Key: Value]
        after = code[match.end():].lstrip()
        if after.startswith("?"):
            continue
        if binding and is_bound_value(code, match.start(), match.end()):
            continue
        if checked_slot(code, match):
            continue
        hits += 1
    return hits


CHECKED_SLOT = re.compile(r"\blet\s+(\w+)\s*=\s*([\w.]+)\.checkedIndex\(")


def checked_slot(code, match):
    """`if let slot = rows.checkedIndex(i) { rows[slot] = v }`: the index came from the
    same collection's checked accessor on this line, so it is in range."""
    base = match.group(0)[:match.group(0).index("[")]
    inner = match.group(1).strip()
    return any(m.group(1) == inner and m.group(2) == base for m in CHECKED_SLOT.finditer(code[:match.start()]))
ADD_OBSERVER = re.compile(r"\baddObserver\(")
SELECTOR_OBSERVER = re.compile(r"addObserver\(\s*[^,()]+?,\s*selector\s*:")
OBJC_ATTR = re.compile(r"@objc(?![\w(])")
OBJC_FUNC = re.compile(r"\bfunc\s+[\w`]+\s*(?:<[^>]*>)?\s*\(")
OTHER_DECL = re.compile(r"\b(protocol|class|struct|enum|extension|var|let|init|subscript|case)\b")
MAIN_PROOF = re.compile(r"//\s*main-proof:\s*\S")
ALLOWLIST = os.path.join(HERE, "crash-allowlist.json")
APP_PACKAGE = "Packages/macOS/CmuxNext"
PACKAGE_PATH = re.compile(r"\.package\(\s*path:\s*\"([^\"]+)\"")
RUST = {
    "unwrap": re.compile(r"\.unwrap\(\)"),
    "expect": re.compile(r"\.expect\("),
    "panic_macro": re.compile(r"\b(panic|unreachable|todo|unimplemented)!\s*[\(\{\[]"),
    "exit": re.compile(r"\bprocess::(exit|abort)\("),
}
ENV_WRITE = re.compile(r"\b(setenv|unsetenv|putenv)\s*\(|\benviron\s*(\[[^\]]*\]\s*)?=(?!=)")
ENV_ALLOWLIST = os.path.join(HERE, "env-write-allowlist.json")
# A test-only cfg: `cfg(test)`, or `cfg(all(...))` with `test` as one of its
# top-level predicates (`cfg(all(test, unix))`). Never `any(test, ...)` or
# `not(test)`: those also compile outside tests.
_CFG_ITEM = r'(?:(?:any|all|not)\([^()]*\)|\w+\s*=\s*"[^"]*"|\w+)'
_TEST_CFG = (r"(?:test|all\(\s*(?:" + _CFG_ITEM + r"\s*,\s*)*test\s*(?:,\s*" + _CFG_ITEM
             + r"\s*)*,?\s*\))")
INLINE_TESTS = re.compile(r"#\[cfg\(" + _TEST_CFG
                          + r"\)\]\s*(#\[[^\]]*\]\s*)*(pub(\([^)]*\))?\s+)?mod\s+\w+\s*\{")
# An out-of-line test-only module: `#[cfg(test)] mod name;` (attributes such as `#[path = "x.rs"]`
# may sit between). Its file, and every file below it, compiles only in tests.
TEST_MOD_DECL = re.compile(r"#\[cfg\(" + _TEST_CFG + r"\)\]\s*(?P<attrs>(?:#\[[^\]]*\]\s*)*)"
                           r"(?:pub(?:\([^)]*\))?\s+)?mod\s+(?P<name>\w+)\s*;")
RUST_PATH_ATTR = re.compile(r'#\[path\s*=\s*"(?P<path>[^"]+)"\s*\]')
UNREACHABLE_INIT = re.compile(r"\binit\??\((coder|rootView)\b")


@functools.lru_cache(maxsize=1 << 18)
def swift_code(line):
    """LINE without its comments and with string literal text blanked (quotes and
    interpolated code kept), so `"Hello! world"` or `// x!` never count and
    `"\\(value!)"` still does. One line at a time: the inside of a multi-line string
    literal is read as code. Cached: several scans strip the same lines (each tree's
    scan_swift, scan_env_writes and the declaration reads)."""
    if '"' not in line:
        # No string literal: only comments to drop, the same as the walk below does.
        if "/" not in line:
            return line
        out, i = [], 0
        while True:
            line_comment, block = line.find("//", i), line.find("/*", i)
            if line_comment < 0 and block < 0:
                out.append(line[i:])
                break
            if block < 0 or 0 <= line_comment < block:
                out.append(line[i:line_comment])
                break
            out.append(line[i:block])
            end = line.find("*/", block + 2)
            if end < 0:
                break
            out.append(" " * (end + 2 - block))
            i = end + 2
        return "".join(out)
    return _swift_code_walk(line)


def _swift_code_walk(line):
    out, i, n = [], 0, len(line)
    in_string, depth = False, 0  # depth > 0: inside \( ... ) of a string
    while i < n:
        ch = line[i]
        if in_string and depth == 0:
            if ch == "\\" and i + 1 < n and line[i + 1] == "(":
                out.append("\\(")
                depth, i = 1, i + 2
                continue
            if ch == "\\":
                out.append("  ")
                i += 2
                continue
            if ch == '"':
                in_string = False
                out.append(ch)
            else:
                out.append(" ")
            i += 1
            continue
        if line.startswith("//", i):
            break
        if line.startswith("/*", i):
            end = line.find("*/", i + 2)
            if end < 0:
                break
            out.append(" " * (end + 2 - i))
            i = end + 2
            continue
        if ch == '"':
            in_string = True
        elif in_string and ch == "(":
            depth += 1
        elif in_string and ch == ")":
            depth -= 1
        out.append(ch)
        i += 1
    return "".join(out)


def allow_lines(lines, index):
    """The 0-based lines whose `// crash-allow:` waives LINES[INDEX]: the line itself and the line directly
    above. guardrails.py reads the same window, so it never passes a line this ratchet counts."""
    return [index, index - 1] if index > 0 else [index]


def allowed(lines, index):
    return any(ALLOW.search(lines[i]) for i in allow_lines(lines, index))


# An exported tree (--exported-tree, git archive of a ref) holds tracked files only, so every
# file under a root counts. safe-push-ratchet.py passes it for the remote tip's export.
SOURCE_SUFFIXES = (".swift", ".rs")


def refuse(message):
    print(f"crash-ratchet: refused: {message}", file=sys.stderr)
    raise SystemExit(2)


# The modules and crates --changed-range scans, or None (the whole tree): {"swift": {...}, "rust": {...},
# "paths": {repo-relative changed paths}}.
SCOPE = None
# A change to one of these scans the whole tree under --changed-range: they move every module's verdict.
WHOLE_TREE_INPUTS = ("scripts/cmux-next/crash_ratchet.py", "scripts/cmux-next/check-crash-safety.sh",
                     "scripts/cmux-next/crash-safety-baseline.json",
                     "scripts/cmux-next/crash-allowlist.json", "scripts/cmux-next/env-write-allowlist.json")


def changed_scope(repo, spec):
    """SCOPE for --changed-range BASE..TIP, or None when the change reaches every module."""
    base, sep, tip = spec.partition("..")
    if not sep or not base or not tip:
        raise SystemExit(f"crash-ratchet: --changed-range wants BASE..TIP, not {spec!r}")
    try:
        out = subprocess.run(["git", "-C", repo, "diff", "--name-only", "--no-renames", "-z", base, tip],
                             check=True, capture_output=True).stdout.decode("utf-8", "replace")
    except (OSError, subprocess.CalledProcessError) as error:
        refuse(f"git diff {base} {tip} failed in {repo} ({error}); the range needs both commits")
    paths = {p for p in out.split("\0") if p}
    if any(p in WHOLE_TREE_INPUTS or (p.startswith("Packages/") and p.endswith("/Package.swift")) for p in paths):
        return None
    swift, rust = set(), set()
    for rel in paths:
        for root in swift_source_roots(repo):
            if rel.startswith(root + "/"):
                swift.add(rel[len(root) + 1:].split("/")[0])
        if rel.startswith("cmux-tui/crates/") and rel.count("/") >= 3:
            rust.add(rel.split("/")[2])
    return {"swift": swift, "rust": rust, "paths": paths}


def in_scope(lang, module):
    return SCOPE is None or module in SCOPE[lang]


def _dir_prefix(base):
    return (base + ("" if base.endswith(os.sep) else os.sep)) if base else ""


def _rel_from(path, base, base_prefix):
    if base_prefix and path.startswith(base_prefix):
        return path[len(base_prefix):]
    return os.path.relpath(path, base)


_DEFAULT_SUBPROCESS_RUN = subprocess.run


def _scandir_all_files(root: str) -> list[str]:
    out: list[str] = []
    stack = [os.fspath(root)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        else:
                            out.append(entry.path)
                    except OSError:
                        pass
        except OSError:
            pass
    out.sort()
    return out


def _has_source_file(root: str) -> bool:
    stack = [os.fspath(root)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        elif entry.name.endswith(SOURCE_SUFFIXES):
                            return True
                    except OSError:
                        pass
        except OSError:
            pass
    return False


def tracked_files(repo, root, exported):
    """Files under ROOT that git tracks (absolute paths, sorted). Ignored and untracked
    files never count: build or sync output in a per-job tree made the ratchet red while
    every tracked file equalled the tip (2026-10-07). Outside a git checkout, or with an
    index that lists none of ROOT's sources (a Testbox sync), the ratchet refuses (exit 2):
    walking every file counted build output and vendored crates and gave a false red on
    2026-10-09. An exported tree (--exported-tree) is walked."""
    rel = _rel_from(root, repo, _dir_prefix(repo))
    if exported:
        return _scandir_all_files(root)
    try:
        out = subprocess.run(["git", "-C", repo, "ls-files", "-z", "--", rel],
                             check=True, capture_output=True, timeout=60).stdout.decode("utf-8", "replace")
    except (OSError, subprocess.CalledProcessError) as error:
        refuse(f"{repo} is not a git checkout ({error}). Run in a checkout, or pass --exported-tree "
               "for a tree that holds only tracked files (git archive).")
    files = sorted(os.path.join(repo, p) for p in out.split("\0") if p)
    if not files and os.path.isdir(root) and _has_source_file(root):
        refuse(f"the git index of {repo} lists no file under {rel}, but the folder has sources "
               "(a sync without a usable index). Run in a real checkout.")
    return files


def _tracked_files_by_roots(repo, rel_roots, exported):
    """Batch tracked_files across REL_ROOTS in one git ls-files -s -z call.
    Returns ({rel_root: [joined_path, ...]}, {symlink_rel_path, ...})."""
    norm_roots = list(dict.fromkeys(r.rstrip("/") for r in rel_roots))
    by_root = {r: [] for r in norm_roots}
    symlinks = set()
    if not norm_roots:
        return by_root, symlinks
    if exported:
        for r in norm_roots:
            full = os.path.join(repo, r)
            if os.path.isdir(full):
                by_root[r] = _scandir_all_files(full)
        return by_root, symlinks
    try:
        out = subprocess.run(
            ["git", "-c", "core.quotePath=false", "-C", repo, "ls-files", "-s", "-z", "--", *norm_roots],
            check=True,
            capture_output=True,
        ).stdout.decode("utf-8", "replace")
    except (OSError, subprocess.CalledProcessError) as error:
        refuse(f"{repo} is not a git checkout ({error}). Run in a checkout, or pass --exported-tree "
               "for a tree that holds only tracked files (git archive).")
    root_prefixes = [(r, r + "/") for r in norm_roots]
    for entry in out.split("\0"):
        if not entry:
            continue
        meta, sep, rel = entry.partition("\t")
        if not sep or not rel:
            continue
        if meta.startswith("120000 "):
            symlinks.add(rel)
        joined = os.path.join(repo, rel)
        for r, pref in root_prefixes:
            if rel.startswith(pref) or rel == r:
                by_root[r].append(joined)
    for r in norm_roots:
        files = by_root[r]
        if files:
            files.sort()
        else:
            full = os.path.join(repo, r)
            if os.path.isdir(full) and _has_source_file(full):
                refuse(f"the git index of {repo} lists no file under {r}, but the folder has sources "
                       "(a sync without a usable index). Run in a real checkout.")
    return by_root, symlinks


def _start_git_grep(repo, needles, rel_roots, word=False):
    """Start a background git grep -alFz over tracked files under existing REL_ROOTS."""
    existing = [r for r in rel_roots if os.path.isdir(os.path.join(repo, r))]
    if not existing:
        return None
    cmd = [
        "git", "-c", "core.quotePath=false", "-c", "grep.ignoreCase=false",
        "-c", "grep.fullName=false", "-C", repo, "grep",
        "--no-color", "--no-recurse-submodules", "-alwFz" if word else "-alFz",
    ]
    for needle in needles:
        cmd.extend(["-e", needle])
    cmd.append("--")
    cmd.extend(existing)
    try:
        return subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError:
        return None


def _abort_proc(proc):
    if proc is None:
        return
    if proc.poll() is None:
        try:
            proc.kill()
        except OSError:
            pass
    try:
        proc.wait()
    except OSError:
        pass
    for pipe in (proc.stdout, proc.stderr):
        if pipe is not None:
            try:
                pipe.close()
            except OSError:
                pass


def _finish_git_grep(proc):
    """Return set of matching repo-relative paths, or None on git grep failure."""
    if proc is None:
        return None
    try:
        out, _ = proc.communicate()
    except OSError:
        return None
    if proc.returncode not in (0, 1):
        return None
    return {p for p in out.decode("utf-8", "replace").split("\0") if p}


def swift_source_roots(repo):
    """Sources/ of the app package and of every package in its `.package(path:)` closure
    (transitively), relative to REPO. Without the app's Package.swift (a partial tree),
    only its Sources/."""
    roots, seen, queue = [], set(), [APP_PACKAGE]
    while queue:
        pkg = os.path.normpath(queue.pop(0))
        # vendor/ is third-party source we do not edit (tracked as its own risk, not here).
        if pkg in seen or pkg.startswith("..") or pkg.split(os.sep)[0] == "vendor":
            continue
        seen.add(pkg)
        if os.path.isdir(os.path.join(repo, pkg, "Sources")):
            roots.append(os.path.join(pkg, "Sources"))
        manifest = os.path.join(repo, pkg, "Package.swift")
        if os.path.isfile(manifest):
            for dep in PACKAGE_PATH.findall(open(manifest, encoding="utf-8").read()):
                queue.append(os.path.join(pkg, dep))
    return roots


def objc_selector_hits(lines, index, code):
    """1 when LINE starts a non-override @objc func that has a labeled parameter and no
    explicit selector. The declaration may continue on the next line."""
    if not OBJC_ATTR.search(code):
        return 0
    decl = code[OBJC_ATTR.search(code).start():]
    if OTHER_DECL.search(decl) and not OBJC_FUNC.search(decl):
        return 0
    follow = index + 1
    while not OBJC_FUNC.search(decl) and not OTHER_DECL.search(decl) and follow < len(lines) and follow <= index + 2:
        decl += " " + swift_code(lines[follow]).strip()
        follow += 1
    match = OBJC_FUNC.search(decl)
    if not match or re.search(r"\boverride\b", decl[:match.start()]) or re.search(r"\boverride\b", code):
        return 0
    depth, start, params = 0, match.end(), None
    for pos in range(start, len(decl)):
        if decl[pos] in "([<":
            depth += 1
        elif decl[pos] in ")]>":
            if depth == 0:
                params = decl[start:pos]
                break
            depth -= 1
    if not params or not params.strip():
        return 0
    parts, depth, current = [], 0, ""
    for ch in params:
        if ch in "([<":
            depth += 1
        elif ch in ")]>":
            depth -= 1
        if ch == "," and depth == 0:
            parts.append(current)
            current = ""
        else:
            current += ch
    parts.append(current)
    for part in parts:
        names = part.split(":", 1)[0].split()
        if names and names[0] != "_":
            return 1
    return 0


def objc_observer_hits(lines, index, code):
    """Selector-based addObserver calls that start in LINE; the arguments may continue
    on the next two lines."""
    starts = [m.start() for m in ADD_OBSERVER.finditer(code)]
    if not starts:
        return 0
    follow = " ".join(swift_code(l).strip() for l in lines[index + 1:index + 3])
    return sum(1 for start in starts if SELECTOR_OBSERVER.match(code[start:] + " " + follow))


_AS_OR_TRY_BANG = re.compile(r"\b(as|try)!")
_SWIFT_FILE_NEEDLES = (
    b"!", b"fatalError(", b"precondition", b"assumeIsolated", b"unowned",
    b"nonisolated(unsafe)", b"@unchecked", b"NSSelectorFromString(", b'Selector("',
    b"forKey", b"async", b"@objc", b"addObserver(",
)


def swift_line_hits(lines, index, module=None, dictionaries=frozenset()):
    """{kind: hits} for one Swift line (comment lines and crash-allow are the caller's)."""
    line = lines[index]
    code = swift_code(line)
    hits = {}
    if "!" in code:
        # A force unwrap is not `as!`, `try!` (own classes) or an IUO type (`: T!`).
        unwrap_code = SWIFT["iuo"].sub(lambda m: " " * len(m.group(0)), _AS_OR_TRY_BANG.sub(r"\1 ", code))
        found = len(SWIFT["force_unwrap"].findall(unwrap_code))
        if found:
            hits["force_unwrap"] = found
        if "as!" in code:
            found = len(SWIFT["as_bang"].findall(code))
            if found:
                hits["as_bang"] = found
        found = len(SWIFT["iuo"].findall(code))
        if found:
            hits["iuo"] = found
    if "fatalError(" in code:
        found = len(SWIFT["fatal_error"].findall(code))
        if found and not UNREACHABLE_INIT.search(" ".join(lines[max(0, index - 2):index + 1])):
            hits["fatal_error"] = found
    if "precondition" in code:
        found = len(SWIFT["precondition"].findall(code))
        if found:
            hits["precondition"] = found
    if "assumeIsolated" in code:
        found = len(SWIFT["assume_isolated"].findall(code))
        if found and not (MAIN_PROOF.search(line) or (index > 0 and MAIN_PROOF.search(lines[index - 1]))):
            hits["assume_isolated"] = found
    if "unowned" in code:
        found = len(SWIFT["unowned"].findall(code))
        if found:
            hits["unowned"] = found
    if "nonisolated(unsafe)" in code or "@unchecked" in code:
        found = len(SWIFT["unchecked"].findall(code))
        if found:
            hits["unchecked"] = found
    if "NSSelectorFromString(" in code or 'Selector("' in code or "forKey" in code:
        found = len(SWIFT["dynamic_dispatch"].findall(code))
        if found:
            hits["dynamic_dispatch"] = found
    if "async" in code and "=" in code and "{" in code:
        match = ASYNC_DEFAULT.search(code)
        if match and not STORED_DECL.search(code[:match.start() + len(match.group(0).split(":")[0]) + 1]):
            hits["async_closure_default_arg"] = 1
    if "@objc" in code and objc_selector_hits(lines, index, code):
        hits["objc_selector"] = 1
    if "addObserver(" in code:
        found = objc_observer_hits(lines, index, code)
        if found:
            hits["objc_observer"] = found
    if module in INDEX_MODULES:
        has_bracket = "[" in code
        has_int = "Int" in code and "(" in code
        if has_bracket:
            if isinstance(dictionaries, tuple) and len(dictionaries) == 5 and isinstance(dictionaries[4], FileScopes):
                dictionaries = dictionaries[:4] + (dictionaries[4].at(index),)
            found = index_hits(code, dictionaries)
            if found:
                hits["index_subscript"] = found
        if has_int:
            found = int_conversion_hits(code)
            if found:
                hits["int_conversion"] = found
    if module in RENDER_MODULES and "Font" in code and not STATIC_LET.search(code):
        found = len(RENDER_FONT.findall(code))
        if found:
            hits["render_font"] = found
    return hits


def _collections_of_file(item):
    module, path = item
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            lines = handle.read().split("\n")
    except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
        return module, (set(), set(), set())
    return module, collection_kinds(lines)


# The scan reads every Swift and Rust source file one after another in pure Python: 54 s on a 4 vCPU
# Blacksmith runner and 108-121 s on a pool VM, the critical path of cmux-next fast gates (p90 3.5 min against its
# 3 min budget, 2026-11-22). Files are independent and every total is a sum, so the per-file work fans out over the
# cores (a fork pool: the workers inherit _CONTEXT) and the parent adds each file's hits in the order of the files,
# so the counts and the lines are the serial scan's, whatever the worker count. CRASH_RATCHET_JOBS=1 scans serially.
_CONTEXT = {}


def _worker_count(items):
    try:
        wanted = int(os.environ.get("CRASH_RATCHET_JOBS") or 0)
    except ValueError:
        wanted = 0
    cores = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1)
    return max(1, min(wanted or cores, 16, items // 8))


def _create_pool(total_items):
    workers = _worker_count(total_items)
    if workers <= 1 or threading.active_count() > 1:
        return None, 1
    try:
        return multiprocessing.get_context("fork").Pool(workers), workers
    except Exception:  # noqa: BLE001 - fall back to serial scan if fork pool cannot start
        return None, 1


def _close_pool(pool, terminate=False):
    if pool is None:
        return
    if terminate:
        pool.terminate()
        pool.join()
        return
    try:
        pool.close()
        pool.join()
    except BaseException:
        pool.terminate()
        pool.join()
        raise


def _pool_map(pool, workers, fn, items):
    items = list(items)
    if not items:
        return []
    if pool is not None and len(items) >= 8:
        try:
            return pool.map(fn, items, chunksize=max(8, len(items) // (workers * 4)))
        except Exception:  # noqa: BLE001 - unpicklable module or pool failure: serial fallback matches parallel_map
            pass
    return [fn(item) for item in items]


def parallel_map(fn, items):
    """[fn(item) for item in items], in order, over a fork pool when there are cores and files enough."""
    items = list(items)
    workers = _worker_count(len(items))
    if workers > 1:
        pool = None
        try:
            pool = multiprocessing.get_context("fork").Pool(workers)
            result = pool.map(fn, items, chunksize=max(8, len(items) // (workers * 4)))
            pool.close()
            pool.join()
            return result
        except Exception:  # noqa: BLE001 - a pool that cannot start: the serial scan below answers, or raises the same
            if pool is not None:
                pool.terminate()
                pool.join()
    return [fn(item) for item in items]


def module_dictionaries(repo, exported):
    """{index module: names it declares as dictionaries and never as arrays}."""
    return {module: d for module, (d, _) in module_collections(repo, exported).items()}


def _merge_collections(pairs):
    declared = {}
    for module, (dicts, arrays, others) in pairs:
        entry = declared.setdefault(module, (set(), set(), set()))
        entry[0].update(dicts)
        entry[1].update(arrays)
        entry[2].update(others)
    return {module: (frozenset(d - a - o), frozenset(a)) for module, (d, a, o) in declared.items()}


def module_collections(repo, exported, swift_items=None):
    """{index module: (names it declares as dictionaries and never otherwise, names it declares
    as an indexable non-dictionary anywhere)}."""
    if swift_items is not None:
        items = [(module, path) for path, module in swift_items if module in INDEX_MODULES]
    else:
        items = []
        roots = swift_source_roots(repo)
        by_root, _ = _tracked_files_by_roots(repo, roots, exported)
        for root in roots:
            sources = os.path.join(repo, root)
            src_prefix = _dir_prefix(sources)
            for path in by_root.get(root.rstrip("/"), ()):
                if not path.endswith(".swift"):
                    continue
                module = _rel_from(path, sources, src_prefix).split(os.sep, 1)[0]
                if module not in INDEX_MODULES or not in_scope("swift", module):
                    continue
                items.append((module, path))
    return _merge_collections(parallel_map(_collections_of_file, items))


def file_dictionaries(lines, module_dicts, module_arrays=None):
    """Names that LINES (one file) subscript as dictionaries: a name the file declares
    only as a dictionary, or one it does not declare at all that its module declares only
    as a dictionary (a property from the type's main file used in an extension file). A
    same-named array or inferred local in another file of the module no longer hides a
    dictionary declared in this one; one declared any other way in this file still counts."""
    dicts, arrays, others, scopes = declarations(lines)
    others = others | arrays
    declared = dicts | others
    local = frozenset((dicts - others) | {name for name in module_dicts if name not in declared})
    if module_arrays is None:
        return local, frozenset(module_dicts)
    return local, frozenset(module_dicts), frozenset(arrays), frozenset(module_arrays), scopes


class Scan:
    """One tree's hits: counted and waived ({lang: {class: {module: hits}}}), banned hits per
    file {(class, repo-relative path): hits}, and every counted or waived hit by its line
    {(section, lang, class, module, stripped line): hits}, which proves a move between modules."""

    def __init__(self):
        self.counts = {"swift": {}, "rust": {}}
        self.waived = {"swift": {}, "rust": {}}
        self.banned_files = {}
        self.lines = {}

    def add(self, waived, lang, kind, module, line, hits):
        section = self.waived if waived else self.counts
        section[lang].setdefault(kind, {}).setdefault(module, 0)
        section[lang][kind][module] += hits
        key = (WAIVED if waived else COUNTED, lang, kind, module, line.strip())
        self.lines[key] = self.lines.get(key, 0) + hits


_RUST_GREP_NEEDLES = (
    "cfg(", ".unwrap()", ".expect(", "panic!", "unreachable!",
    "todo!", "unimplemented!", "process::exit(", "process::abort(",
)
_ENV_GREP_NEEDLES = ("setenv", "unsetenv", "putenv", "environ")


def _collect_swift_items(repo, roots, by_root):
    items = []
    for root in roots:
        sources = os.path.join(repo, root)
        src_prefix = _dir_prefix(sources)
        for path in by_root.get(root.rstrip("/"), ()):
            if not path.endswith(".swift"):
                continue
            module = _rel_from(path, sources, src_prefix).split(os.sep, 1)[0]
            if not in_scope("swift", module):
                continue
            items.append((path, module))  # the path, the Swift module
    return items


def scan_tree(repo, exported, _tracked=None):
    """The Swift and Rust hits of the tree at REPO (a checkout, or an exported tree)."""
    scan = Scan()
    roots = swift_source_roots(repo)
    if _tracked is None:
        by_root, symlinks = _tracked_files_by_roots(repo, [*roots, "cmux-tui/crates"], exported)
    else:
        by_root, symlinks = _tracked
    swift_items = _collect_swift_items(repo, roots, by_root)
    rust_paths = _filter_rust_scope(repo, by_root.get("cmux-tui/crates", ()))

    # Overlap Rust git grep with Swift scanning when scanning the whole checkout.
    rust_grep_proc = None
    if not exported and SCOPE is None and rust_paths:
        rust_grep_proc = _start_git_grep(repo, _RUST_GREP_NEEDLES, ("cmux-tui/crates",))

    _CONTEXT.update(
        repo=repo,
        repo_prefix=_dir_prefix(repo),
        banned=banned_kinds("swift"),
        banned_modules=banned_in("swift"),
        collections={},
    )
    pool, workers = _create_pool(len(swift_items) + len(rust_paths))
    ok = False
    try:
        _scan_swift_items(scan, swift_items, pool, workers)
        rust_grep_hits = _finish_git_grep(rust_grep_proc)
        rust_grep_proc = None
        _scan_rust_paths(repo, scan, rust_paths, pool, workers, rust_grep_hits, symlinks)
        ok = True
    finally:
        _abort_proc(rust_grep_proc)
        _close_pool(pool, terminate=not ok)
    return scan


def _scan_swift_items(scan, items, pool, workers):
    if not items:
        return
    idx_positions = []
    idx_coll_items = []
    non_idx_positions = []
    non_idx_items = []
    for pos, (path, module) in enumerate(items):
        if module in INDEX_MODULES:
            idx_positions.append(pos)
            idx_coll_items.append((module, path))
        else:
            non_idx_positions.append(pos)
            non_idx_items.append((path, module))

    results = [None] * len(items)
    ran_parallel = False
    if pool is not None and workers > 1:
        try:
            coll_async = (
                pool.map_async(_collections_of_file, idx_coll_items, chunksize=max(8, len(idx_coll_items) // (workers * 4)))
                if idx_coll_items else None
            )
            non_idx_async = (
                pool.map_async(_swift_file_events, non_idx_items, chunksize=max(8, len(non_idx_items) // (workers * 4)))
                if non_idx_items else None
            )
            if coll_async is not None:
                collections = _merge_collections(coll_async.get())
                idx_scan_items = [
                    (items[pos][0], items[pos][1], collections.get(items[pos][1], (frozenset(), frozenset())))
                    for pos in idx_positions
                ]
                idx_events = _pool_map(pool, workers, _swift_file_events, idx_scan_items)
                for pos, ev in zip(idx_positions, idx_events):
                    results[pos] = ev
            if non_idx_async is not None:
                for pos, ev in zip(non_idx_positions, non_idx_async.get()):
                    results[pos] = ev
            ran_parallel = True
        except Exception:  # noqa: BLE001 - unpicklable module or pool failure: serial fallback
            results = [None] * len(items)
    if not ran_parallel:
        collections = _merge_collections([_collections_of_file(it) for it in idx_coll_items]) if idx_coll_items else {}
        for pos in non_idx_positions:
            results[pos] = _swift_file_events(items[pos])
        for pos in idx_positions:
            path, module = items[pos]
            results[pos] = _swift_file_events((path, module, collections.get(module, (frozenset(), frozenset()))))

    for events in results:
        if events:
            replay(scan, events)


def scan_swift(repo, scan, exported):
    """Ratchet hits per module into SCAN (counted, or waived by a crash-allow); hits of banned
    classes per file (crash-allow ignored) into its banned_files."""
    roots = swift_source_roots(repo)
    by_root, _ = _tracked_files_by_roots(repo, roots, exported)
    items = _collect_swift_items(repo, roots, by_root)
    _CONTEXT.update(
        repo=repo,
        repo_prefix=_dir_prefix(repo),
        banned=banned_kinds("swift"),
        banned_modules=banned_in("swift"),
        collections={},
    )
    pool, workers = _create_pool(len(items))
    ok = False
    try:
        _scan_swift_items(scan, items, pool, workers)
        ok = True
    finally:
        _close_pool(pool, terminate=not ok)


def replay(scan, events):
    """Add one file's hits (from _swift_file_events or _rust_file_events) to SCAN."""
    for event in events:
        if event[0] == "banned":
            scan.banned_files[event[1]] = scan.banned_files.get(event[1], 0) + event[2]
        else:
            scan.add(*event[1:])


def _swift_file_events(item):
    """One Swift file's hits: ("banned", (kind, repo-relative path), hits) or ("add", waived, "swift", kind, module,
    line, hits), in the file's order."""
    path, rel = item[0], item[1]
    try:
        with open(path, "rb") as handle:
            raw = handle.read()
    except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
        return []
    in_index = rel in INDEX_MODULES
    in_render = rel in RENDER_MODULES
    if not in_index and not (in_render and b"Font" in raw) and not any(n in raw for n in _SWIFT_FILE_NEEDLES):
        return []
    text = raw.decode("utf-8", errors="replace")
    if "\r" in text:
        text = text.replace("\r\n", "\n").replace("\r", "\n")
    banned, banned_modules = _CONTEXT["banned"], _CONTEXT["banned_modules"]
    events = []
    lines = text.split("\n")
    if in_index and ("[" in text or ("Int" in text and "(" in text)):
        if len(item) > 2:
            module_dicts, module_arrays = item[2]
        else:
            module_dicts, module_arrays = _CONTEXT["collections"].get(rel, (frozenset(), frozenset()))
        file_dicts = file_dictionaries(lines, module_dicts, module_arrays)
    else:
        file_dicts = frozenset()
    has_bang = "!" in text
    has_fatal = "fatalError(" in text
    has_precond = "precondition" in text
    has_assume = "assumeIsolated" in text
    has_unowned = "unowned" in text
    has_unchecked = "nonisolated(unsafe)" in text or "@unchecked" in text
    has_dyn = "NSSelectorFromString(" in text or 'Selector("' in text or "forKey" in text
    has_async = "async" in text
    has_objc = "@objc" in text
    has_obs = "addObserver(" in text
    has_idx_br = in_index and "[" in text
    has_idx_int = in_index and "Int" in text and "(" in text
    has_font = in_render and "Font" in text
    for index, line in enumerate(lines):
        if not line or line.lstrip().startswith("//"):
            continue
        if not (
            (has_bang and "!" in line)
            or (has_idx_br and "[" in line)
            or (has_idx_int and "Int" in line and "(" in line)
            or (has_font and "Font" in line)
            or (has_fatal and "fatalError(" in line)
            or (has_precond and "precondition" in line)
            or (has_assume and "assumeIsolated" in line)
            or (has_unowned and "unowned" in line)
            or (has_unchecked and ("nonisolated(unsafe)" in line or "@unchecked" in line))
            or (has_dyn and ("NSSelectorFromString(" in line or 'Selector("' in line or "forKey" in line))
            or (has_async and "async" in line and "=" in line and "{" in line)
            or (has_objc and "@objc" in line)
            or (has_obs and "addObserver(" in line)
        ):
            continue
        line_hits = swift_line_hits(lines, index, rel, file_dicts)
        if not line_hits:
            continue
        is_allowed = allowed(lines, index)
        for kind, hits in line_hits.items():
            if kind in banned or (kind, rel) in banned_modules:
                events.append(("banned", (kind, _rel_from(path, _CONTEXT["repo"], _CONTEXT.get("repo_prefix", ""))), hits))
                continue
            events.append(("add", is_allowed, "swift", kind, rel, line, hits))
    return events


def load_allowlist():
    if not os.path.exists(ALLOWLIST):
        return {"banned": [], "allow": []}
    with open(ALLOWLIST, encoding="utf-8") as handle:
        data = json.load(handle)
    data.setdefault("banned", [])
    data.setdefault("allow", [])
    return data


def banned_kinds(lang):
    """Classes banned everywhere ("swift.<class>"); a "swift.<class>@<Module>" entry bans
    the class in that module only (see banned_in)."""
    return {entry.split(".", 1)[1] for entry in load_allowlist()["banned"]
            if entry.startswith(lang + ".") and "@" not in entry}


def banned_in(lang):
    """{(class, module)} of per-module bans: a module that reached zero keeps zero while
    the class stays a ratchet elsewhere."""
    return {tuple(entry.split(".", 1)[1].split("@", 1)) for entry in load_allowlist()["banned"]
            if entry.startswith(lang + ".") and "@" in entry}


def module_of(path):
    parts = path.split(os.sep)
    return parts[parts.index("Sources") + 1] if "Sources" in parts else path


def check_banned(banned_files):
    """Lines "swift <module>: <kind> <allowed> -> <hits>" for files over their allowlist
    entry, plus notes for entries that allow more than the file has."""
    allow = {}
    for entry in load_allowlist()["allow"]:
        lang, kind = entry["class"].split(".", 1)
        for field in ("path", "count", "reason", "reviewer"):
            if not entry.get(field):
                raise SystemExit(f"crash-ratchet: allowlist entry without {field}: {entry}")
        allow[(kind, entry["path"])] = allow.get((kind, entry["path"]), 0) + int(entry["count"])
    over, notes = {}, []
    for (kind, path), hits in sorted(banned_files.items()):
        allowed_hits = allow.get((kind, path), 0)
        if hits > allowed_hits:
            key = (module_of(path), kind)
            a, h = over.get(key, (0, 0))
            over[key] = (a + allowed_hits, h + hits)
            print(f"crash-ratchet: banned {kind} in {path}: {hits} hit(s), {allowed_hits} allowed by crash-allowlist.json")
    for (kind, path), allowed_hits in sorted(allow.items()):
        if banned_files.get((kind, path), 0) < allowed_hits:
            notes.append(f"crash-allowlist.json allows {allowed_hits} {kind} in {path} but it has "
                         f"{banned_files.get((kind, path), 0)}: lower the entry")
    return [f"swift {m}: {k} {a} -> {h}" for (m, k), (a, h) in sorted(over.items())], notes


ENV_WRITE_ROOTS = ("Packages/macOS/CmuxNext/Sources", "Packages/macOS/CmuxNext/Tests")


def _env_write_file_hits(item):
    path, rel = item
    try:
        with open(path, "rb") as handle:
            raw = handle.read()
    except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
        return ()
    if b"setenv" not in raw and b"unsetenv" not in raw and b"putenv" not in raw and b"environ" not in raw:
        return ()
    text = raw.decode("utf-8")
    if "\r" in text:
        text = text.replace("\r\n", "\n").replace("\r", "\n")
    hits = []
    for line in text.split("\n"):
        if line.lstrip().startswith("//"):
            continue
        if "env" not in line and "environ" not in line:
            continue
        for match in ENV_WRITE.finditer(swift_code(line)):
            call = match.group(1) or "environ="
            hits.append((rel, call))
    return hits


def scan_env_writes(repo, exported, _tracked=None, _grep_hits=None):
    """Process environment writes in Swift sources and tests beyond env-write-allowlist.json:
    {"<swift module>": ["<path>: <call> <allowed> -> <found>", ...]}. A crash-allow comment
    does not waive one; only the allowlist (with its reason) does. Tests count too: a test
    that writes the environment after GhosttyRuntime.shared ran ghostty_init frees the environ
    copy libghostty reads, and the suite's process crashes (GhosttyImageStorageLimitTests,
    signal 11 in ghostty_config_finalize, 2026-10-29). A test passes the value as an argument
    instead (GhosttyRuntime.loadConfig(configFile:))."""
    if os.path.exists(ENV_ALLOWLIST):
        with open(ENV_ALLOWLIST, encoding="utf-8") as handle:
            allow = json.load(handle)
    else:
        allow = {}
    found = {}
    existing_roots = [r for r in ENV_WRITE_ROOTS if os.path.isdir(os.path.join(repo, r))]
    if not existing_roots:
        return {}
    if _tracked is None:
        by_root, symlinks = _tracked_files_by_roots(repo, existing_roots, exported)
    else:
        by_root, symlinks = _tracked
    repo_prefix = _dir_prefix(repo)

    grep_hits = _grep_hits
    if grep_hits is None and not exported and SCOPE is None:
        grep_hits = _finish_git_grep(_start_git_grep(repo, _ENV_GREP_NEEDLES, existing_roots, word=True))

    items = []
    if grep_hits is not None:
        env_prefixes = tuple(r.rstrip("/") + "/" for r in existing_roots)
        cand_rels = set()
        for rel in grep_hits:
            if rel.endswith(".swift") and rel.startswith(env_prefixes):
                cand_rels.add(rel)
        for rel in symlinks:
            if rel.endswith(".swift") and rel.startswith(env_prefixes):
                cand_rels.add(rel)
        for rel in sorted(cand_rels):
            items.append((os.path.join(repo, rel), rel))
    else:
        for root in existing_roots:
            for path in by_root.get(root.rstrip("/"), ()):
                if not path.endswith(".swift"):
                    continue
                rel = _rel_from(path, repo, repo_prefix)
                if SCOPE is not None and rel not in SCOPE["paths"]:
                    continue  # counted and allowed per file: an unchanged file keeps the base's verdict
                items.append((path, rel))

    per_file = parallel_map(_env_write_file_hits, items) if len(items) >= 64 else [_env_write_file_hits(it) for it in items]
    for file_hits in per_file:
        for rel, call in file_hits:
            found[(rel, call)] = found.get((rel, call), 0) + 1
    over = {}
    pkg_prefix = "Packages/macOS/CmuxNext/"
    for (rel, call), hits in sorted(found.items()):
        allowed_hits = allow.get(rel, {}).get(call, 0)
        if hits > allowed_hits:
            sub = rel[len(pkg_prefix):] if rel.startswith(pkg_prefix) else os.path.relpath(rel, "Packages/macOS/CmuxNext")
            parts = sub.split(os.sep)
            module = parts[1] if parts[0] == "Sources" else "/".join(parts[:2])
            over.setdefault(module, []).append(f"{rel}: {call} {allowed_hits} -> {hits}")
    return over


def _rust_test_decls_from_text(path, text):
    files, folders = [], []
    here, name = os.path.split(os.path.normpath(path))
    # A mod.rs, lib.rs or main.rs owns its folder; any other file foo.rs owns foo/.
    owner = here if name in ("mod.rs", "lib.rs", "main.rs") else os.path.join(here, name[:-3])
    for decl in TEST_MOD_DECL.finditer(text):
        attr = RUST_PATH_ATTR.search(decl.group("attrs") or "")
        if attr:
            target = os.path.normpath(os.path.join(here, attr.group("path")))
            files.append(target)
            folders.append(os.path.dirname(target) if os.path.basename(target) == "mod.rs" else target[:-3])
            continue
        module = os.path.join(owner, decl.group("name"))
        files.append(module + ".rs")
        files.append(os.path.join(module, "mod.rs"))
        folders.append(module)
    return files, folders


def _rust_test_decls_of_file(path):
    if not path.endswith(".rs"):
        return (), ()
    try:
        with open(path, "rb") as handle:
            raw = handle.read()
    except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
        return (), ()
    if b"mod " not in raw or b"cfg(" not in raw:
        return (), ()
    text = raw.decode("utf-8", errors="replace")
    if "\r" in text:
        text = text.replace("\r\n", "\n").replace("\r", "\n")
    return _rust_test_decls_from_text(path, text)


def rust_test_modules(paths):
    """(files, folders) that hold only test code: the targets of `#[cfg(test)] mod name;` declarations
    (`name.rs` or `name/mod.rs`, or a `#[path]`) in PATHS, and the folder of each such module, which holds its
    own submodules. 2026-10-24: shell_integration's `#[cfg(all(test, unix))] mod test_pty;` and `mod fork_watch;`
    counted 22 test unwraps and expects as cmux-tui-core's own, because only `tests.rs`, `*_tests.rs`,
    `*_test.rs` and inline `mod x { }` blocks were cut."""
    rs_paths = [p for p in paths if p.endswith(".rs")]
    files, folders = set(), set()
    for f_list, d_list in parallel_map(_rust_test_decls_of_file, rs_paths):
        files.update(f_list)
        folders.update(d_list)
    return files, folders


def _under_any_folder(norm, folders):
    if not folders:
        return False
    parent = os.path.dirname(norm)
    while parent:
        if parent in folders:
            return True
        up = os.path.dirname(parent)
        if up == parent:
            return False
        parent = up
    return False


_RUST_SKIPPED_DIRS = frozenset({"target", "tests", "benches", "examples", "node_modules", "fixtures"})


def _filter_rust_scope(repo, all_paths):
    if SCOPE is None:
        return list(all_paths)
    crates = os.path.join(repo, "cmux-tui/crates")
    crates_prefix = _dir_prefix(crates)
    paths = []
    for p in all_paths:
        rel_c = _rel_from(p, crates, crates_prefix)
        if in_scope("rust", rel_c.split(os.sep, 1)[0]):
            paths.append(p)
    return paths


def _rust_events_from_text(rel, text):
    events = []
    # Inline test modules (`#[cfg(test)] mod x { ... }`) are blanked, each its own block only; a
    # `#[cfg(test)] mod x;` declaration is not code.
    product = rust_product_text(text) if "cfg(" in text else text
    active_rust = [(kind, pattern) for kind, pattern in RUST.items() if pattern.search(product)]
    if not active_rust:
        return events
    lines = product.split("\n")
    for index, line in enumerate(lines):
        if not line or line.lstrip().startswith("//"):
            continue
        code = line.split("//", 1)[0] if '"' not in line else line
        line_hits = []
        for kind, pattern in active_rust:
            hits = len(pattern.findall(code))
            if hits:
                line_hits.append((kind, hits))
        if line_hits:
            is_allowed = allowed(lines, index)
            for kind, hits in line_hits:
                events.append(("add", is_allowed, "rust", kind, rel, line, hits))
    return events


def _rust_file_combined(item):
    """Single-pass Rust file reader: extracts out-of-line test module decls and product hits from one read."""
    path, crate, norm = item
    try:
        with open(path, "rb") as handle:
            raw = handle.read()
    except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
        return norm, (), (), ()
    want_decls = b"mod " in raw and b"cfg(" in raw
    want_events = crate is not None and any(n in raw for n in _RUST_NEEDLES)
    if not want_decls and not want_events:
        return norm, (), (), ()
    text = raw.decode("utf-8", errors="replace")
    if "\r" in text:
        text = text.replace("\r\n", "\n").replace("\r", "\n")
    tfiles, tfolders = _rust_test_decls_from_text(path, text) if want_decls else ((), ())
    events = _rust_events_from_text(crate, text) if want_events else ()
    return norm, tfiles, tfolders, events


def _scan_rust_paths(repo, scan, paths, pool, workers, grep_hits=None, symlinks=()):
    if not paths:
        return
    crates = os.path.join(repo, "cmux-tui/crates")
    crates_prefix = _dir_prefix(crates)
    repo_prefix = _dir_prefix(repo)
    combined_items = []
    for path in paths:
        if not path.endswith(".rs"):
            continue
        if grep_hits is not None:
            rel_repo = _rel_from(path, repo, repo_prefix)
            if rel_repo not in grep_hits and rel_repo not in symlinks:
                continue
        dirpath, name = os.path.split(path)
        rel_dir = _rel_from(dirpath, crates, crates_prefix)
        parts = rel_dir.split(os.sep)
        is_product = (
            not _RUST_SKIPPED_DIRS.intersection(parts)
            and os.sep + "src" in dirpath
            and name != "tests.rs"
            and not name.endswith("_tests.rs")
            and not name.endswith("_test.rs")
        )
        # rust_test_modules normalises its targets, so compare the normalised path: with a relative
        # `--repo .` the scanned paths start with `./` and a `#[path]` test module never matched.
        norm = os.path.normpath(path)
        combined_items.append((path, parts[0] if is_product else None, norm))

    results = _pool_map(pool, workers, _rust_file_combined, combined_items)
    test_files, test_folders = set(), set()
    for _, tfiles, tfolders, _ in results:
        if tfiles:
            test_files.update(tfiles)
        if tfolders:
            test_folders.update(tfolders)
    for norm, _, _, events in results:
        if events and norm not in test_files and not _under_any_folder(norm, test_folders):
            replay(scan, events)


def scan_rust(repo, scan, exported):
    by_root, symlinks = _tracked_files_by_roots(repo, ("cmux-tui/crates",), exported)
    paths = _filter_rust_scope(repo, by_root.get("cmux-tui/crates", ()))
    grep_hits = None
    if not exported and SCOPE is None and paths:
        grep_hits = _finish_git_grep(_start_git_grep(repo, _RUST_GREP_NEEDLES, ("cmux-tui/crates",)))
    pool, workers = _create_pool(len(paths))
    ok = False
    try:
        _scan_rust_paths(repo, scan, paths, pool, workers, grep_hits, symlinks)
        ok = True
    finally:
        _close_pool(pool, terminate=not ok)


# Set to 1 to read with the old cut (everything after the first inline test module dropped): hidden_debt's second
# scan. An environment variable, so parallel_map's worker processes see it whatever their start method.
OLD_CUT_ENV = "CRASH_RATCHET_OLD_CUT"


def hidden_debt(tree, exported):
    """{row: hits} the old cut hid in TREE: this reader's count over the old cut's, where it is higher. Only the
    reader's change, never a hit the tree was red on."""
    new = scan_rows(scan_tree(tree, exported))
    previous = os.environ.get(OLD_CUT_ENV)
    os.environ[OLD_CUT_ENV] = "1"
    try:
        old = scan_rows(scan_tree(tree, exported))
    finally:
        if previous is None:
            os.environ.pop(OLD_CUT_ENV, None)
        else:
            os.environ[OLD_CUT_ENV] = previous
    return {row: n - old.get(row, 0) for row, n in new.items() if n > old.get(row, 0)}


@functools.lru_cache(maxsize=1)
def _test_module_blocks():
    """rust_test_modules.py beside this file (its brace matcher), or None in a folder without it."""
    import importlib.util
    path = os.path.join(HERE, "rust_test_modules.py")
    if not os.path.isfile(path):
        return None
    spec = importlib.util.spec_from_file_location("cmux_crash_rust_test_modules", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module if hasattr(module, "_block_end") else None


def rust_product_text(text):
    """TEXT with each inline test module's own `{ ... }` block blanked (newlines kept, so line numbers hold).
    Product code after a mid-file test module still counts: the old cut at the first one hid it, and a sweep that
    moved such a module out then read as adding hits that were already there (lane/inline-tests-sweep-8,
    2026-11-27: cmux-tui-core expect.waived 4 -> 5). Without rust_test_modules.py beside this file, the old cut."""
    blocks = None if os.environ.get(OLD_CUT_ENV) == "1" else _test_module_blocks()
    if blocks is None:
        inline = INLINE_TESTS.search(text)
        return text if not inline else text[:inline.start()]
    out, pos = [], 0
    while True:
        match = INLINE_TESTS.search(text, pos)
        if not match:
            out.append(text[pos:])
            return "".join(out)
        end = blocks._block_end(text, match.end() - 1)
        out.append(text[pos:match.start()])
        if end is None:
            out.append("\n" * text.count("\n", match.start()))
            return "".join(out)
        out.append("\n" * text.count("\n", match.start(), end))
        pos = end


_RUST_NEEDLES = (
    b".unwrap()", b".expect(", b"panic!", b"unreachable!", b"todo!",
    b"unimplemented!", b"process::exit(", b"process::abort(",
)


def _rust_file_events(item):
    """One Rust file's hits, as _swift_file_events's ("add", ...) events."""
    path, rel = item
    try:
        with open(path, "rb") as handle:
            raw = handle.read()
    except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
        return []
    if not any(n in raw for n in _RUST_NEEDLES):
        return []
    text = raw.decode("utf-8", errors="replace")
    if "\r" in text:
        text = text.replace("\r\n", "\n").replace("\r", "\n")
    return _rust_events_from_text(rel, text)


# The baseline's path in a tree (a checkout, or a git archive export of a ref).
BASELINE_REL = "scripts/cmux-next/crash-safety-baseline.json"


def load_baseline(path):
    """The baseline file's data, or None when the file does not exist."""
    if not os.path.exists(path):
        return None
    with open(path) as f:
        return json.load(f)


def baseline_rows(data):
    """{(section, lang, class, module): hits} of baseline DATA, counted and waived rows."""
    rows = {}
    counted = {lang: kinds for lang, kinds in data.items() if lang != WAIVED}
    for section, langs in ((COUNTED, counted), (WAIVED, data.get(WAIVED, {}))):
        for lang, kinds in langs.items():
            for kind, modules in kinds.items():
                for module, hits in modules.items():
                    if hits:
                        rows[(section, lang, kind, module)] = hits
    return rows


def scan_rows(scan):
    return baseline_rows({**scan.counts, WAIVED: scan.waived})


def baseline_data(rows):
    """Baseline file data for ROWS (the inverse of baseline_rows)."""
    data = {"swift": {}, "rust": {}, WAIVED: {"swift": {}, "rust": {}}}
    for (section, lang, kind, module), hits in sorted(rows.items()):
        if hits:
            target = data[WAIVED] if section == WAIVED else data
            target.setdefault(lang, {}).setdefault(kind, {})[module] = hits
    return data


def row_label(row):
    section, lang, kind, module = row
    return f"{lang} {module}: {kind}{'.waived' if section == WAIVED else ''}"


def proven_moves(old, new):
    """{(section, lang, class, from module, to module): hits}: hits whose exact (stripped) line
    left one module between the scans OLD and NEW and is in another module in NEW. Only the
    same line in the same section and class moves: an edited, newly waived or new hit does not."""
    by_line = {}
    for which, scan in ((0, old), (1, new)):
        for (section, lang, kind, module, line), hits in scan.lines.items():
            by_line.setdefault((section, lang, kind, line), ({}, {}))[which][module] = hits
    moves = {}
    for (section, lang, kind, _), (before, after) in sorted(by_line.items()):
        left = [[m, n - after.get(m, 0)] for m, n in sorted(before.items()) if n > after.get(m, 0)]
        came = [[m, n - before.get(m, 0)] for m, n in sorted(after.items()) if n > before.get(m, 0)]
        for target in came:
            for source in left:
                hits = min(target[1], source[1])
                if hits:
                    key = (section, lang, kind, source[0], target[0])
                    moves[key] = moves.get(key, 0) + hits
                    target[1] -= hits
                    source[1] -= hits
    return moves


def carry_moves(base_rows, risen, moves):
    """(allowance, carried): each row's allowed count, BASE_ROWS with proven MOVES carried into
    the RISEN rows ({row: its new count}) as far as they rose. A move carries no more than the
    source module's base row holds, so a hit the base was already red on does not move; the
    source row's allowance goes down by what it carries. carried: [(from row, to row, hits)]."""
    allowance = dict(base_rows)
    carried = []
    for row in sorted(risen):
        section, lang, kind, _ = row
        need = risen[row] - allowance.get(row, 0)
        for (s, l, k, source, target), hits in sorted(moves.items()):
            if need <= 0:
                break
            if (s, l, k, target) != row:
                continue
            source_row = (s, l, k, source)
            hits = min(need, hits, allowance.get(source_row, 0))
            if hits:
                allowance[source_row] -= hits
                allowance[row] = allowance.get(row, 0) + hits
                need -= hits
                carried.append((source_row, row, hits))
    return allowance, carried


def print_moves(carried):
    for (section, lang, kind, source), (_, _, _, target), hits in carried:
        suffix = ".waived" if section == WAIVED else ""
        print(f"crash-ratchet: moved: {lang} {source} -> {target}: {kind}{suffix} {hits} (the same lines)")


def export_ref(repo, ref, into):
    """git archive of REF's scanned paths (TREE_PATHS) from the checkout REPO into INTO."""
    try:
        subprocess.run(["git", "-C", repo, "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}"],
                       check=True, capture_output=True)
    except (OSError, subprocess.CalledProcessError):
        refuse(f"--base {ref} is not a commit in {repo}")
    if subprocess.run is _DEFAULT_SUBPROCESS_RUN and TREE_PATHS:
        probe = subprocess.run(
            ["git", "-C", repo, "cat-file", "--batch-check"],
            input="".join(f"{ref}:{p}\n" for p in TREE_PATHS).encode("utf-8"),
            capture_output=True, timeout=30,
        )
        if probe.returncode == 0:
            lines = probe.stdout.decode("utf-8", "replace").splitlines()
            paths = [p for p, line in zip(TREE_PATHS, lines) if not line.endswith(" missing")]
        else:
            paths = [p for p in TREE_PATHS if subprocess.run(
                ["git", "-C", repo, "cat-file", "-e", f"{ref}:{p}"], capture_output=True, timeout=30).returncode == 0]
    else:
        paths = [p for p in TREE_PATHS if subprocess.run(
            ["git", "-C", repo, "cat-file", "-e", f"{ref}:{p}"], capture_output=True, timeout=30).returncode == 0]
    if paths:
        archive = subprocess.run(["git", "-C", repo, "archive", "--format=tar", ref, *paths],
                                 check=True, capture_output=True).stdout
        subprocess.run(["tar", "-x", "-C", into], input=archive, check=True)


def update_baseline(repo, scan, base_ref, record_waivers):
    """Writes the baseline: every row lowered to SCAN's count, never raised, except waived rows
    with RECORD_WAIVERS and rows a proven move from BASE_REF carries. Exit 1 when a row stays
    above the baseline (it is printed; the rest is written)."""
    current = scan_rows(scan)
    moves = {}
    if base_ref:
        with tempfile.TemporaryDirectory(prefix="crash-ratchet-base-") as tree:
            export_ref(repo, base_ref, tree)
            base = load_baseline(os.path.join(tree, BASELINE_REL))
            if base is None:
                refuse(f"--base {base_ref} has no {BASELINE_REL} to carry rows from")
            base_rows = baseline_rows(base)
            if any(n > base_rows.get(row, 0) for row, n in current.items()):
                moves = proven_moves(scan_tree(tree, True), scan)
    else:
        existing = load_baseline(BASELINE)
        if existing is None:
            # The first baseline records the tree as it is; after that it only goes down.
            base_rows = dict(current)
        else:
            base_rows = baseline_rows(existing)
    risen = {row: n for row, n in current.items()
             if n > base_rows.get(row, 0) and not (record_waivers and row[0] == WAIVED)}
    allowance, carried = carry_moves(base_rows, risen, moves)
    written, held = {}, []
    for row, n in sorted(current.items()):
        limit = allowance.get(row, 0)
        if record_waivers and row[0] == WAIVED:
            if n > base_rows.get(row, 0):
                print(f"crash-ratchet: waiver recorded: {row_label(row)} {base_rows.get(row, 0)} -> {n}")
            written[row] = n
        elif n > limit:
            written[row] = limit
            held.append(f"{row_label(row)} {limit} -> {n}")
        else:
            written[row] = n
    print_moves(carried)
    with open(BASELINE, "w") as out:
        json.dump(baseline_data(written), out, indent=1, sort_keys=True)
        out.write("\n")
    totals = {}
    for (section, lang, kind, _), hits in written.items():
        key = f"{lang}.{kind}{'.waived' if section == WAIVED else ''}"
        totals[key] = totals.get(key, 0) + hits
    print("crash-ratchet: baseline written: " + ", ".join(f"{k} {v}" for k, v in sorted(totals.items())))
    if not held:
        return 0
    for line in held:
        print(f"crash-ratchet: not raised: {line}")
    print(f"crash-ratchet: {len(held)} row(s) stay above the baseline; --update-baseline never raises a row. "
          "Fix those hits. A reviewed `// crash-allow: <reason>` is recorded with --record-waivers; a hit "
          "that moved from another module carries its row with --base <the base commit, e.g. "
          "origin/feat-cmux-next>.")
    return 1


def baseline_against(repo, exported, base_tree):
    """Judges this baseline against BASE_TREE's (an exported tree): a counted row may only go
    down, or rise by a proven move; a waived row above the base's is a recorded waiver (printed,
    not a failure). Exit 1 when a counted row rose."""
    base = load_baseline(os.path.join(base_tree, BASELINE_REL))
    if base is None:
        print(f"crash-ratchet: baseline ok (the base has no {BASELINE_REL} to compare with)")
        return 0
    head_rows = baseline_rows(load_baseline(BASELINE) or {})
    base_rows = baseline_rows(base)
    if WAIVED not in base:
        # The base predates the waived section: this baseline records it for the first time.
        first = {row: n for row, n in head_rows.items() if row[0] == WAIVED}
        print(f"crash-ratchet: note: the base's baseline has no {WAIVED} section; this one records it for the "
              f"first time ({len(first)} rows, {sum(first.values())} waived hits)")
        head_rows = {row: n for row, n in head_rows.items() if row[0] != WAIVED}
    risen = {row: n for row, n in head_rows.items() if n > base_rows.get(row, 0)}
    moves = proven_moves(scan_tree(base_tree, True), scan_tree(repo, exported)) if risen else {}
    allowance, carried = carry_moves(base_rows, risen, moves)
    print_moves(carried)
    # Hits already in the base tree that the old cut hid (product code after a mid-file test module): a row may
    # record them. Recorded, not added; a hit the base was red on is not among them.
    hidden = hidden_debt(base_tree, True) if any(n > allowance.get(r, 0) for r, n in risen.items()) else {}
    for row, n in sorted(risen.items()):
        limit = allowance.get(row, 0)
        if n > limit and hidden.get(row):
            allowance[row] = limit + min(hidden[row], n - limit)
            print(f"crash-ratchet: recorded: {row_label(row)} base row {base_rows.get(row, 0)}, head {n}: "
                  f"{allowance[row] - limit} hit(s) the base tree had behind a mid-file test module")
    raised = 0
    for row, n in sorted(head_rows.items()):
        limit, was = allowance.get(row, 0), base_rows.get(row, 0)
        if n <= limit:
            continue
        after = f" ({limit} after the move)" if limit != was else ""
        text = f"{row_label(row)} base {was}, head {n}{after}"
        if row[0] == WAIVED:
            print(f"crash-ratchet: waiver recorded: {text}")
        else:
            raised += 1
            print(f"crash-ratchet: baseline raised: {text}")
    if raised:
        print(f"crash-ratchet: {raised} counted baseline row(s) rose above the base's; the baseline may only go "
              "down. Fix the hits instead (a hit that moved from another module carries its row: "
              "crash_ratchet.py --update-baseline --base <the base commit>).")
        return 1
    print("crash-ratchet: baseline ok")
    return 0


def main():
    global SCOPE
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", default=os.path.abspath(os.path.join(HERE, "../..")))
    parser.add_argument("--update-baseline", action="store_true",
                        help="lower the baseline to the tree's counts; never raises a row")
    parser.add_argument("--record-waivers", action="store_true",
                        help="--update-baseline, and also raise the waived rows to the tree's count")
    parser.add_argument("--base", metavar="REF",
                        help="with --update-baseline: rows of hits that moved to another module since REF move too")
    parser.add_argument("--baseline-against", metavar="BASE_TREE",
                        help="judge this baseline against BASE_TREE's (an exported tree); no tree check")
    parser.add_argument("--changed-range", metavar="BASE..TIP",
                        help="scan only the modules and crates the files of `git diff BASE TIP` are in")
    parser.add_argument("--exported-tree", action="store_true",
                        help="REPO holds only tracked files (git archive): scan every file, no git needed")
    opts = parser.parse_args()
    updating = opts.update_baseline or opts.record_waivers
    if opts.base and not updating:
        parser.error("--base goes with --update-baseline or --record-waivers")
    if opts.base and opts.exported_tree:
        parser.error("--base reads REF from git: REPO must be a checkout")
    if opts.baseline_against and updating:
        parser.error("--baseline-against judges the baseline; it does not write it")
    if opts.changed_range and (updating or opts.baseline_against or opts.exported_tree):
        parser.error("--changed-range judges a change's modules; it does not write or judge the baseline")
    if opts.baseline_against:
        return baseline_against(opts.repo, opts.exported_tree, opts.baseline_against)
    if opts.changed_range:
        SCOPE = changed_scope(opts.repo, opts.changed_range)
        if SCOPE is None:
            print(f"crash-ratchet: {opts.changed_range} changes the ratchet or a Package.swift: the whole tree")
        else:
            print(f"crash-ratchet: {opts.changed_range}: Swift modules {sorted(SCOPE['swift']) or '-'}, "
                  f"Rust crates {sorted(SCOPE['rust']) or '-'}")
    all_roots = list(dict.fromkeys([
        *swift_source_roots(opts.repo),
        "cmux-tui/crates",
        *(r for r in ENV_WRITE_ROOTS if not updating and os.path.isdir(os.path.join(opts.repo, r))),
    ]))
    tracked_batch = _tracked_files_by_roots(opts.repo, all_roots, opts.exported_tree)
    env_grep_proc = None
    if not updating and not opts.exported_tree and SCOPE is None:
        env_grep_proc = _start_git_grep(opts.repo, _ENV_GREP_NEEDLES, ENV_WRITE_ROOTS, word=True)
    try:
        scan = scan_tree(opts.repo, opts.exported_tree, _tracked=tracked_batch)
        if updating:
            return update_baseline(opts.repo, scan, opts.base, opts.record_waivers)
        counts, waived = scan.counts, scan.waived
        baseline = load_baseline(BASELINE) or {}
        grown, shrunk = [], 0
        for found, known_section, suffix in ((counts, baseline, ""), (waived, baseline.get(WAIVED, {}), ".waived")):
            for lang, kinds in found.items():
                for kind, files in kinds.items():
                    known = known_section.get(lang, {}).get(kind, {})
                    for rel, hits in sorted(files.items()):
                        if hits > known.get(rel, 0):
                            grown.append(f"{lang} {rel}: {kind}{suffix} {known.get(rel, 0)} -> {hits}")
                for kind, files in known_section.get(lang, {}).items():
                    if kind in banned_kinds(lang):
                        continue
                    files = {m: n for m, n in files.items() if (kind, m) not in banned_in(lang)}
                    for rel, hits in files.items():
                        if in_scope(lang, rel) and found[lang].get(kind, {}).get(rel, 0) < hits:
                            shrunk += 1
        banned_over, banned_notes = check_banned(scan.banned_files)
        grown.extend(banned_over)
        for line in banned_notes if SCOPE is None else ():  # an unscanned file reads as 0 hits
            print("crash-ratchet: note: " + line)
        env_grep_hits = _finish_git_grep(env_grep_proc)
        env_grep_proc = None
    finally:
        _abort_proc(env_grep_proc)
    env_over = scan_env_writes(opts.repo, opts.exported_tree, _tracked=tracked_batch, _grep_hits=env_grep_hits)
    for module, details in sorted(env_over.items()):
        hits = sum(int(d.rsplit(" ", 1)[1]) for d in details)
        grown.append(f"swift {module}: env_write 0 -> {hits}")
        for detail in details:
            print("crash-ratchet: env_write " + detail + " (not in scripts/cmux-next/env-write-allowlist.json)")
    for line in grown:
        print("crash-ratchet: " + line)
    if grown:
        print(f"crash-ratchet: {len(grown)} module(s) or crate(s) gained a crash-class hit (plans/cmux-next/crash-elimination.md). "
              "Remove it. A reviewed `// crash-allow: <reason>` still counts, as a waived hit: record it with "
              "--record-waivers (the module's <class>.waived row goes up; CI annotates every recorded waiver). "
              "A hit that moved from another module carries its row with --update-baseline --base <the base "
              "commit>. --update-baseline never raises a row. Banned classes: only a reviewed "
              "scripts/cmux-next/crash-allowlist.json entry; env_write: never, pass the value in the child's "
              "spawn environment instead.")
        return 1
    note = f"; {shrunk} count(s) went down: run scripts/cmux-next/crash_ratchet.py --update-baseline" if shrunk else ""
    print(f"crash-ratchet: ok{note}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
