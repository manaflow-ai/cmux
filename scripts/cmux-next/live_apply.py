#!/usr/bin/env python3
"""What a running cmux NEXT app could take from a change without a new build (try-pr.sh).

    live_apply.py [--repo DIR] [--json] BASE HEAD
    live_apply.py --paths-from FILE     (`-` for stdin; prints JSON)

`--paths-from` classifies `STATUS<TAB>PATH` lines (git diff --name-status) by path alone, with no
Swift diff, so a Swift file never reads as live there. nightly.yml uses it on the GitHub compare
file list to skip a nightly-next rebuild whose changes are all `no-app` or `web-live`.

Reads `git diff BASE HEAD` (no GitHub API) and prints the verdict of the heaviest change in it:

  no-app      docs, CI, tests, scripts, website and backend only: nothing in the app changes
  web-live    plus the app's web bundles (webviews/, and the TypeScript outside it they import:
              clients/ts, config/vite-plus): hot-swapped into the running app
  strings     plus string catalogs (.xcstrings): a copy of the NIGHTLY shows the change's web pages
              (gen-strings.mjs reads the catalogs) and Swift's source strings; Swift's translations
              wait for the next build
  daemon      plus Rust (cmux-tui, acpmux): a daemon or CLI restart with the change's binary
  swift-live  plus app Swift changed only inside function bodies and computed properties, or new
              Swift files (the patch carries them: Prototypes/ViewShell/inject.sh), in a module the
              live code build patches (LIVE_MODULE)
  rebuild     a new binary: a stored property, a changed signature, a new type, conformance or
              enum case in an existing file, a new entry point (`@main`), a resource, manifest,
              plist or entitlement, or Swift in a module live code does not patch
  ios-only    iOS only: the Mac app does not change

The rules are regular expressions over the diff lines, checked by hand on 20 merged PRs (19 right):
leo-workspace research/2026-11-04-try-pr-live-apply.md. A miss in either direction is about 3
points, so a `swift-live` verdict is a hint for a person, never a license to load a patch blind.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import tempfile

# The path rules live in docs/benches/relevance-map.toml's [[live_rule]] table, the same map `cmux-bench for-paths`
# reads (one table, two consumers); the block below is generated from it and a test fails when they differ.
# ---- generated from docs/benches/relevance-map.toml [[live_rule]] by `cmux-bench for-paths --write` ----
# Packages/Shared/CmuxMobileFFI is the iPhone app's pinned FFI package (ios/CmuxiOS/Package.swift is its only user; no Mac
# app target, Packages/macOS or project file names it), so its re-pin (mobile-ffi-pin.json, Package.swift) needs no Mac rebuild. Packages/Shared/CMUXMobileCore
# is likewise iOS-only (no Mac app target, Packages/macOS/CmuxNext/Package.swift or project file names it).
IOS = re.compile(r"^(ios|cmux-next-ios|Packages/iOS|Packages/Shared/CmuxMobileFFI|Packages/Shared/CMUXMobileCore)/")
# Folders and files that never ship in the app, checked before everything but IOS. images/ is the Cloud
# machine image (its bot's image rolls); ci-target-graph.json is CI's test-target map. Root examples/ holds
# sample extensions only a lint reads; cmux-tui/bindings/examples/ is built into the app, so the rule is anchored.
# A *-gallery.html page is a design gallery. The root .gitattributes only sets merge drivers and Linguist
# labels; evals/ (cueval's computer-use tasks) and Native/*/evals/ (the Chief's eval cases, which only its tests,
# examples and backend/scripts read: no include_str! in src/, nothing in build.rs) are eval inputs; dogfood/ held
# scenario files whose runner is gone. design/ holds the sources generators read (design/icons, design/agent-icons:
# their outputs are committed where the app reads them, cmux-icons.json, AgentBrandCatalog+Generated.swift, brand.rs)
# and design pages. vault/ is the cmux-vault Go service (its own go.mod; the app's Rust uses cmux-vault-egress);
# capture-scratch/ holds screenshot replay output. cloud-ts/ is Cloud v2 (a Bun workspace: control plane, machine agent, clients and the
# cmux bridge a harness profile runs from the checkout). No Xcode phase, Package.swift resource or build script copies any of them.
# Prototypes/UiLayerHost is the debug UI-shell host: it consumes CmuxNext's CmuxNextUi* library products (Packages/macOS/CmuxNext/Package.swift),
# nothing in the app depends on it, so its Package.swift, Package.resolved and Resources/ are not the app's. The root .node-version* files are
# the Node pin setup-node and scripts/ci read; no app target reads them.
# CmuxNext's app-ffi-pin.json is the release the NEXT app build links its Rust FFI from (the repin bot, after a publish). The library
# itself rides the commit that changed the FFI sources (hot_apply_ffi.py swaps it in from that release, not from this pin), so the repin
# commit changes nothing a running app loads: with its checksum comment line in Package.swift (live_apply.py PIN_LINE) it needs no build.
# Test sources never ship: a Go `*_test.go` file only `go test` compiles, and cmuxTests/ and cmuxUITests/ are the app's XCTest bundles
# (test targets in the Xcode project, linked into no app target), so a landing that changes only them needs no new app.
# The root matrix.json is the iOS/network reliability case list (id, axis, suite, test, asserts, gate, status): the tests and CI read
# it; no Xcode phase, Package.swift resource, build script or include_str! does, so a change to it ships in no app.
# agent-chat/ is a standalone TypeScript workspace (excluded from Mac builds in scripts/ci/cmux_next_route.py) and .claude/ holds local agent settings; neither ships in the Mac app.
NOAPP_PATH = re.compile(r"^Packages/macOS/CmuxNext/app-ffi-pin\.json$|^Prototypes/UiLayerHost/|^\.node-version[^/]*$|(^|/)(docs?|plans|research|\.github|\.claude|tests?|Tests|UITests|scripts|skills|release-notes|schemas|fixtures|bench|benchmarks|tools|build-fleet)(/|$)|^(web|backend|workers|services|images|examples|cmux-tui/relays|evals|dogfood|design|vault|capture-scratch|cloud-ts|agent-chat)/|^Native/.+/evals/|^\.gitattributes$|(^|/)ci-target-graph\.json$|-gallery\.html$|(^|/)CHANGELOG|LICENSE|\.gitignore$|\.test\.(ts|tsx)$|_test\.go$|^(cmuxTests|cmuxUITests)/|^matrix\.json$|\.gallery\.(ts|tsx|css)$|/gallery/")
# clients/ts and config/vite-plus hold TypeScript that only the web bundles import (the Cloud page's wire types,
# clients/ts/cloud/src/generated.ts) or lint with: nothing native reads them (cmux_next_route.py BUNDLE_INPUTS).
WEB = re.compile(r"^(webviews|cmux-tui/frontends/web|clients/ts|config/vite-plus)/")
# String catalogs: gen-strings.mjs builds the web pages' strings from them, and a Swift string shows its source
# text without the compiled table, so trying the change needs no build; only the translations do.
STRINGS = re.compile(r"\.xcstrings$")
# C, Objective-C and Zig sources need a new app, except under cmux-tui/: the cmux-tui tree build compiles those (a
# companion's shim, the Zig binding), so they are daemon, as hot-apply.py applies them; its linked_rust still leaves
# an app FFI crate's to the ffi part (hot-apply-more-kinds.md in cmuxterm-hq docs/design).
REBUILD_FILE = re.compile(r"\.(strings|xcassets|plist|entitlements|pbxproj|xcconfig|storyboard|xib|metal|png|pdf|car|icns)$|(^|/)Package\.(swift|resolved)$|Contents\.json$|\.xcodeproj/|/Resources/|^ghostty|^(?!cmux-tui/).*\.(c|h|m|mm|zig)$")
RUST = re.compile(r"\.rs$|(^|/)Cargo\.toml$|^cmux-tui/|^acpmux/")
# Extensions that change nothing in the app, checked after the web, resource and Rust rules, so a
# Cargo.lock, a bundled Resources/x.sh or webviews' vite.config.mjs still counts.
NOAPP_EXT = re.compile(r"\.(md|txt|yml|yaml|toml|lock|sh|py|mjs)$")
# (regex, class, rebuild reason), checked in this order; the first match decides a path's class.
PATH_RULES = [
    (IOS, "ios-only", None),
    (NOAPP_PATH, "no-app", None),
    (WEB, "web-live", None),
    (STRINGS, "strings", None),
    (REBUILD_FILE, "rebuild", "resource or manifest"),
    (RUST, "daemon", None),
    (NOAPP_EXT, "no-app", None),
]
# ---- end of generated live rules ----
# The CCmuxAppFFI repin (scripts/cmux-next/repin-app-ffi.sh) rewrites app-ffi-pin.json and exactly one comment line of this
# manifest, the pin's checksum, so SwiftPM re-reads the manifest. The pin json is a no-app path (relevance-map.toml
# NOAPP_PATH); a manifest diff of only that line is too. Any other line in the manifest still rebuilds.
FFI_MANIFEST = "Packages/macOS/CmuxNext/Package.swift"
PIN_LINE = re.compile(r"^\s*//\s*app-ffi-pin-checksum:\s*[0-9a-f]{64}\s*$")
# The Swift diff-line rules and the verdict order live in live-apply-rules.json beside this file, one copy: the
# cmux-tui daemon's save router (`cmux live auto`, cmux-tui-core src/live_auto/rules.rs) reads the same file, and
# the path rules above from the same [[live_rule]] table.
RULES_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "live-apply-rules.json")
with open(RULES_FILE) as _rules_file:
    RULES = json.load(_rules_file)
COMMENT = re.compile(RULES["comment"])
STORED = re.compile(RULES["stored"])
FUNC = re.compile(RULES["func"])
TYPE_DECL = re.compile(RULES["type_decl"])
# A constant with an initializer that belongs to no instance: `static let x = ...` (any access, `nonisolated(unsafe)`
# and the like) or a file-level `let x = ...` (indent 0). It changes no type's size, so a patch can carry it: the patch
# defines the variable and its addressor, the app repoints the addressor, and every caller (patched or not) reaches the
# patch's copy. Only `let`: a `static var` is state a patch would reset, and an instance property changes the layout.
STATIC_LET = re.compile(RULES["static_let"])
FILE_LET = re.compile(RULES["file_let"])
ENTRY = re.compile(RULES["entry"])
# The modules a patch can replace code in: the app's live code build makes every CmuxNext module's
# symbols interposable (live_code_targets in scripts/live-code/lib/xcodebuild-args.sh: the
# CmuxNext targets of Packages/macOS/CmuxNext/Package.swift, and MessagesLabHome, the Home transcript
# CmuxNextHome links from Packages/Shared/CmuxMessagesLab), and the view shell's inject.sh patches
# its own module. Third-party modules are linked into the app as they were built.
LIVE_MODULE = re.compile(RULES["live_module"])
LIVE_PACKAGE = re.compile(RULES["live_package"])
SWIFT_MODULE = re.compile(RULES["swift_module"])
CASE = re.compile(RULES["case"])

# Heaviest first: a change takes the verdict of its heaviest file.
ORDER = list(RULES["order"])


# The keyword and name of a type declaration (TYPE_DECL's line): `struct Reply`, `extension CloudWait.State`.
TYPE_NAME = re.compile(r"^(?:@[\w.]+(?:\([^)]*\))?\s+)*(?:(?:public|private|fileprivate|internal|package|open|final|"
                       r"indirect|nonisolated|sealed|@\w+)(?:\(set\))?\s+)*"
                       r"(struct|class|enum|actor|protocol|extension)\s+([A-Za-z_][\w.]*)")
# A head line that only continues the one above it (`where T: P`, `) -> X`, `: Equatable`).
CONTINUES = re.compile(r"^(where\b|[:,&)>]|->|throws\b|async\b|rethrows\b)")
NOT_TYPE_NAMES = {"func", "var", "let", "subscript", "init", "override", "final", "private", "fileprivate", "public",
                  "internal", "package", "open", "static", "nonisolated", "required", "convenience"}


def _scope_of(head):
    """The scope a `{` opens, from the code since the last `{`, `}` or `;`: ("type", kind, name) for a type's or
    extension's body, else ("code", head line): a function, initializer, computed property, accessor or closure."""
    lines = [line.strip() for line in head.split("\n") if line.strip()]
    while len(lines) > 1 and CONTINUES.match(lines[-1]):
        lines.pop()
    last = lines[-1] if lines else ""
    named = TYPE_NAME.search(last)
    if named and named.group(2) not in NOT_TYPE_NAMES:
        return ("type", named.group(1), named.group(2), ":" in last[named.end():] or " where " in last[named.end():],
                bool(re.search(r"\bfinal\b", last[:named.start(1)])))
    return ("code", " ".join(last.split()))


def swift_scopes(text):
    """For each line of a Swift file (index 0 is line 1): (the scopes open where it starts, the scopes it opens).
    A scope is a `_scope_of` tuple. Braces inside comments and string literals are skipped; a string's
    interpolation is read as part of the string. A sketch of Swift's grammar, not a parser: it only has to tell
    a type's body from code, which a brace and the declaration before it do."""
    starts, opens = [()], [[]]
    stack, head = [], []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "\n":
            head.append(c)
            starts.append(tuple(stack))
            opens.append([])
            i += 1
        elif text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif text.startswith("/*", i):
            depth, i = 1, i + 2
            while i < n and depth:
                if text.startswith("/*", i):
                    depth, i = depth + 1, i + 2
                elif text.startswith("*/", i):
                    depth, i = depth - 1, i + 2
                else:
                    if text[i] == "\n":
                        starts.append(tuple(stack))
                        opens.append([])
                    i += 1
        elif c == '"' or (c == "#" and text.startswith('#"', i)):
            hashes = 0
            while text.startswith("#", i + hashes):
                hashes += 1
            j = i + hashes
            quote = '"""' if text.startswith('"""', j) else '"'
            close = quote + "#" * hashes
            j += len(quote)
            while j < n and not text.startswith(close, j):
                if text[j] == "\\" and not hashes:
                    j += 1
                elif text[j] == "\n":
                    if quote == '"':
                        break  # an unclosed one-line string: stop at its line's end
                    starts.append(tuple(stack))
                    opens.append([])
                j += 1
            head.append("_")
            i = j + (len(close) if text.startswith(close, j) else 0)
        elif c == "{":
            scope = _scope_of("".join(head))
            stack.append(scope)
            opens[-1].append(tuple(stack))
            head = []
            i += 1
        elif c == "}":
            if stack:
                stack.pop()
            head = []
            i += 1
        elif c == ";":
            head = []
            i += 1
        else:
            head.append(c)
            i += 1
    return list(zip(starts, opens))


def _path(stack):
    """A scope stack as a type's place: a type by its name alone (`struct Foo { struct Bar }` and
    `extension Foo { struct Bar }` both hold Foo.Bar), code by its head line (`struct Reply` in `func load()` is
    another type than `struct Reply` in `func save()`)."""
    return tuple(("type", s[2]) if s[0] == "type" else s for s in stack)


def type_paths(text):
    """The places of every type and extension a Swift file declares (see _path)."""
    return {_path(stack[:k + 1]) for start, opened in swift_scopes(text) for stack in [start, *opened]
            for k in range(len(stack)) if stack[k][0] == "type"}


def line_kinds(old_text, new_text, old_types=None):
    """(old kinds, new kinds), one per line, for swift_reasons: "new" (in or opening a type no pre-image has, given
    as `old_types`, every changed file's type_paths before the change; default: this file's), "code" (inside a
    function body, initializer, accessor or closure), "local" (a member of a type declared inside code), or
    "member" (a type's member or a file-level declaration). A removed type is never "new": the build may still
    define it in another file (a type moved into generated code keeps its name and the loader compares it)."""
    old_types = type_paths(old_text) if old_types is None else old_types

    def kinds(scopes, others):
        out = []
        texts = text_lines[0 if others is None else 1]
        for number, (start, opened) in enumerate(scopes):
            fresh = others is not None and any(
                _path(stack[:k + 1]) not in others for stack in [start, *opened]
                for k in range(len(stack)) if stack[k][0] == "type" and stack[k][1] != "extension")
            if fresh:
                out.append("new")
            elif start and start[-1][0] == "code":
                out.append("code")
            elif any(s[0] == "code" for s in start):
                out.append("local")
            elif start and start[-1][0] == "type" and start[-1][1] in ("class", "actor") and not start[-1][4]:
                out.append("class member")  # a method of a class that can be subclassed: its vtable slot is the build's
            elif number and OBJC_ATTRIBUTE.search(texts[number - 1]) and texts[number - 1].strip().startswith("@"):
                out.append("objc member")  # its attribute line above: a selector the running class registered
            else:
                out.append("member")
        return out
    text_lines = (old_text.split("\n"), new_text.split("\n"))
    return kinds(swift_scopes(old_text), None), kinds(swift_scopes(new_text), old_types)


# A function only its own file calls (`private`, `fileprivate`), which the patch compiles whole: its callers come
# with its new signature and the build's copy goes unused. Not one the Objective-C runtime or a subclass reaches by
# name, which the patch does not register again.
FILE_ONLY = re.compile(r"\b(private|fileprivate)\s")
OBJC_ATTRIBUTE = re.compile(r"@(objc|IBAction|IBOutlet|IBInspectable|NSManaged|_dynamicReplacement)\b|\b(dynamic|override)\s")


FUNC_NAME = re.compile(r"\bfunc\s+([A-Za-z_]\w*)")


def func_signatures(lines):
    """The signatures of the functions a diff's pairs add: what `swift_reasons` compares, for the whole change."""
    return {re.sub(r"\s+", " ", re.split(r"\{", text.rstrip().strip(), maxsplit=1)[0].strip())
            for sign, text, *_ in lines if sign == "+" and FUNC.match(text.rstrip()) and not COMMENT.match(text.rstrip())}


def swift_reasons(lines, added_file, confined=None, moved=frozenset()):
    """Why a Swift file's change needs a rebuild; empty when it only changes function bodies.
    `lines` are the diff's ("+" or "-", text) pairs."""
    if added_file:
        # Its types and functions are new symbols that live only in the patch, with the edited
        # files that use them; the running build has nothing of them to replace. An entry point
        # is the one thing a patch cannot add.
        return ["new entry point"] if any(sign == "+" and ENTRY.match(text) for sign, text in lines) else []
    reasons = set()
    removed, added = [], []
    for sign, line, *where in lines:
        kind = where[0] if where else "member"  # see line_kinds; a pair without one is read as before
        body = line.rstrip()
        if not body.strip() or COMMENT.match(body):
            continue
        indent = len(body) - len(body.lstrip(" "))
        if ENTRY.match(body) and sign == "+":
            reasons.add("new entry point")
        elif kind in ("new", "code"):
            continue  # a type only the patch has, or a function's body: the patch carries both
        elif kind == "local":
            # A member of a type declared in a function: only that function (patched whole) uses it, but the loader
            # still compares a type's layout when the build defines it too.
            if STORED.match(body) and not body.endswith("{"):
                reasons.add("stored property")
            elif CASE.match(body.lstrip(" ").rjust(len(body.lstrip(" ")) + 4)):
                reasons.add("enum case")
            elif TYPE_DECL.match(body):
                reasons.add("type or conformance")
        elif TYPE_DECL.match(body):
            reasons.add("type or conformance")
        elif (STATIC_LET.match(body) and indent <= 4) or (FILE_LET.match(body) and indent == 0):
            continue  # a constant of no instance: the patch carries it (see STATIC_LET)
        elif STORED.match(body) and indent <= 4 and not body.endswith("{"):
            reasons.add("stored property")  # member level (one indent) or a global
        elif CASE.match(body) and indent == 4:
            reasons.add("enum case")
        elif FUNC.match(body):
            # A one-line func carries its body after the signature (`func f() -> Bool { x }`): compare only up to the body's brace.
            sig = re.sub(r"\s+", " ", re.split(r"\{", body.strip(), maxsplit=1)[0].strip())
            static = kind == "class member" and re.search(r"\b(static|final)\s", sig.split("(")[0])
            if where and (kind == "member" or static) and not OBJC_ATTRIBUTE.search(sig):
                if FILE_ONLY.search(sig.split("(")[0]):
                    continue  # see FILE_ONLY; read only with line_kinds, which looks at the attribute line above
                name = FUNC_NAME.search(sig)
                if sign == "-" and name and confined and confined(name.group(1)):
                    continue  # every file that names it is in the patch: see classify_range
            (removed if sign == "-" else added).append(sig)
    if set(removed) - set(added) - moved:  # a signature that reappears in another file of the change moved, it did not change
        reasons.add("signature")  # one went away or changed; a new function alone is fine
    return sorted(reasons)


def classify(files, diffs, confined=None):
    """`files`: (status letter, path) pairs, as `git diff --name-status --no-renames`.
    `diffs`: path -> ("+" or "-", text) pairs of that Swift file's `-U0` diff.
    Returns {"verdict", "reasons": {reason: [paths]}, "files": {kind: [paths]}}."""
    kinds, reasons = {}, {}
    moved = set().union(*(func_signatures(d) for d in diffs.values())) if diffs else set()

    def note(kind, path, why=None):
        kinds.setdefault(kind, []).append(path)
        if why:
            reasons.setdefault(why, []).append(path)

    for status, path in files:
        if status == "M" and path == FFI_MANIFEST and diffs.get(path) and all(PIN_LINE.match(d[1]) for d in diffs[path]):
            # The FFI repin's one line in the manifest (see PIN_LINE): nothing a running app loads.
            note("no-app", path)
            continue
        rule = next((r for r in PATH_RULES if r[0].search(path)), None)
        if rule:
            note(rule[1], path, rule[2])
        elif path.endswith(".swift"):
            # A deleted file's code stays in the running binary, and nothing calls it any more.
            why = [] if status == "D" else swift_reasons(diffs.get(path, []), status == "A", confined, moved)
            if status == "A" and os.path.basename(path) == "main.swift":
                why = ["new entry point"]
            module = SWIFT_MODULE.search(path)
            live = module is not None and LIVE_MODULE.match(module.group(1)) and LIVE_PACKAGE.search(path)
            if status != "D" and not why and not live:
                why = [f"outside the live code modules ({module.group(1) if module else path})"]
            for reason in why:
                note("rebuild", path, reason)
            if not why:
                note("swift-live", path)
        elif status == "D":
            # A deleted file of no known kind: the running app keeps what it had, and nothing that ships reads
            # it any more (that reader's own change would be in the diff). A root stray such as OUTPUT or summary.
            note("no-app", path)
        else:
            note("rebuild", path, "other app file")
    verdict = next((v for v in ORDER if v in kinds), "no-app")
    return {"verdict": verdict, "reasons": {k: sorted(set(v)) for k, v in reasons.items()},
            "files": {k: sorted(set(v)) for k, v in kinds.items()}}


def parse_name_status(text):
    files = []
    for line in text.splitlines():
        parts = line.split("\t")
        if len(parts) >= 2 and parts[0]:
            files.append((parts[0][0], parts[-1]))
    return files


HUNK = re.compile(r"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@")


def parse_diff(text, numbered=False):
    """path -> ("+" or "-", text) pairs, from a unified diff; with `numbered`, (sign, text, line number in that
    side) triples."""
    diffs, current, numbers = {}, None, {"-": 0, "+": 0}
    for line in text.splitlines():
        if line.startswith("+++ "):
            current = line[6:] if line.startswith("+++ b/") else None
            if current:
                diffs.setdefault(current, [])
        elif line.startswith("--- "):
            continue
        elif current and (hunk := HUNK.match(line)):
            numbers = {"-": int(hunk.group(1)), "+": int(hunk.group(2))}
        elif current and line[:1] in ("+", "-"):
            sign = line[0]
            diffs[current].append((sign, line[1:], numbers[sign]) if numbered else (sign, line[1:]))
            numbers[sign] += 1
        elif current and line[:1] == " ":
            numbers["-"] += 1
            numbers["+"] += 1
    return diffs


HOT_APPLY_KINDS = {"no-app", "web-live"}


def classify_paths(files):
    """Path-only verdict: Swift reads as `rebuild` (no diff to prove it live). `hot_apply_only` is true
    when every change is no-app or web-live: the signed web update pointer delivers it with no new build."""
    files = list(files)
    result = classify(files, {})
    for path in result["files"].pop("swift-live", []):
        result["files"].setdefault("rebuild", []).append(path)
        result["reasons"].setdefault("Swift without a diff", []).append(path)
    result["verdict"] = next((v for v in ORDER if v in result["files"]), "no-app")
    result["hot_apply_only"] = bool(files) and set(result["files"]) <= HOT_APPLY_KINDS
    return result


# The caller grep's bound: hot-verify's plan step has 120 s, and a full clone's grep takes a few seconds.
GREP_SECONDS = 90


def _file_input(text):
    """`text` as a child's stdin from an unlinked temp file, not a pipe. With `input=`, Python feeds a pipe while it
    drains the child's stdout; under load on macOS (2026-12-08: load 35, review.sh's build_select.py) its stdin write
    blocked while `git cat-file --batch` blocked writing a blob it was not reading yet, and both waited 70 min."""
    f = tempfile.TemporaryFile()
    f.write(text.encode())
    f.seek(0)
    return f


def blobs(repo, specs):
    """`REV:PATH` -> its text (None when missing), read with one `git cat-file --batch`."""
    if not specs:
        return {}
    out = subprocess.run(["git", "-C", repo, "cat-file", "--batch"], stdin=_file_input("\n".join(specs) + "\n"),
                         check=True, capture_output=True).stdout
    texts, at = {}, 0
    for spec in specs:
        end = out.index(b"\n", at)
        header = out[at:end].split()
        at = end + 1
        if len(header) != 3 or header[1] == b"missing":
            texts[spec] = None
            continue
        size = int(header[2])
        texts[spec] = out[at:at + size].decode("utf-8", "replace")
        at += size + 1
    return texts


def promisor_remote(repo):
    """The remote a partial clone fetches its missing objects from, or None for a full clone."""
    out = subprocess.run(["git", "-C", repo, "config", "--get-regexp", r"^remote\..*\.promisor$"],
                         capture_output=True, text=True).stdout
    for line in out.splitlines():
        key, _, value = line.partition(" ")
        if value.strip().lower() in ("true", "1", "yes", "on"):
            return key[len("remote."):-len(".promisor")]
    return None


def prefetch_swift_blobs(repo, head, timeout=240):
    """In a partial clone, fetch the Swift blobs at `head` that `git grep` is about to read, all in one fetch.

    `git grep REV` reads a missing blob with a lazy fetch of its own, one round trip per blob: on the hot-verify
    plan job's blob:none checkout that is about 20,000 fetches, and cmux#77485's plan ran out its 600 s with no
    output (run 48878995249, 2026-12-12; the same plan takes 26 s in a full clone). Best effort: a failed or slow
    fetch leaves grep to fetch lazily, as before. Returns how many blobs it asked for."""
    remote = promisor_remote(repo)
    if not remote:
        return 0
    tree = subprocess.run(["git", "-C", repo, "ls-tree", "-r", "-z", head], capture_output=True)
    swift = set()
    for entry in tree.stdout.split(b"\0"):
        meta, _, path = entry.partition(b"\t")
        fields = meta.split()
        if len(fields) == 3 and fields[1] == b"blob" and path.endswith(b".swift"):
            swift.add(fields[2].decode())
    if not swift:
        return 0
    listed = subprocess.run(["git", "-C", repo, "rev-list", "--objects", "--no-walk", "--missing=print", head],
                            capture_output=True, text=True)
    missing = sorted({line[1:].split()[0] for line in listed.stdout.splitlines() if line.startswith("?")} & swift)
    if not missing:
        return 0
    try:
        subprocess.run(["git", "-C", repo, "-c", "fetch.negotiationAlgorithm=noop", "fetch", "-q", "--no-tags",
                        "--no-write-fetch-head", "--recurse-submodules=no", "--filter=blob:none", "--stdin", remote],
                       stdin=_file_input("\n".join(missing) + "\n"), capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        pass
    return len(missing)


def classify_range(repo, base, head):
    def git(*args):
        return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True, text=True,
                              errors="replace").stdout
    files = parse_name_status(git("diff", "--name-status", "--no-renames", base, head))
    # Path rules already decide iOS, test and resource Swift files; a deletion alone
    # needs no diff either. Avoid hydrating their blobs in partial clones unless a
    # Swift body or the FFI manifest checksum line actually needs inspection.
    if not any(path.endswith(".swift") and status != "D" and (
        (status == "M" and path == FFI_MANIFEST) or not any(rule[0].search(path) for rule in PATH_RULES)
    ) for status, path in files):
        return classify(files, {})
    swift = [p for s, p in files if p.endswith(".swift") and s != "D"]
    diffs = parse_diff(git("diff", "-U0", "--no-renames", base, head, "--", *swift), numbered=True) if swift else {}
    changed = {p for s, p in files if s == "M" and p in diffs}
    olds = [p for s, p in files if p.endswith(".swift") and s in ("M", "D")]
    # Every file side in one `git cat-file --batch`, not a `git show` each: a range far behind its base has
    # hundreds of Swift files.
    texts = blobs(repo, [f"{base}:{p}" for p in olds] + [f"{head}:{p}" for p in sorted(changed)])
    before, old_types = {}, set()
    for path in olds:
        if texts.get(f"{base}:{path}") is None:
            continue
        before[path] = texts[f"{base}:{path}"]
        old_types |= type_paths(before[path])
    for path, lines in diffs.items():
        kinds = None
        after = texts.get(f"{head}:{path}")
        if path in changed and path in before and after is not None:
            kinds = line_kinds(before[path], after, old_types)
        diffs[path] = with_kinds(lines, kinds)

    # One word-match grep for every name `confined` is asked about, not one per name: a range far behind its base
    # asks hundreds, about 1 s each, and hot-verify's plan step has 120 s. A dry classify collects them (it asks
    # every candidate whatever the answers are), then the real one reads the answers.
    names = []
    classify(files, diffs, lambda name: names.append(name) and False)
    users = {name: set() for name in names}
    grep_complete = True
    if users:
        prefetch_swift_blobs(repo, head)
        # Bounded, and never a lazy fetch per blob: when the prefetch above gave up (a congested line), the grep fetched
        # every Swift blob it lacked one round trip at a time, 50 minutes at a core on an agent host (2026-12-14). A
        # blob it cannot read, or a search past GREP_SECONDS, is an incomplete search: no confinement, a rebuild.
        with _file_input("\n".join(users)) as patterns:
            try:
                result = subprocess.run(["git", "-C", repo, "grep", "-z", "-o", "-w", "-F", "-f", "-", head, "--",
                                         "*.swift"], stdin=patterns, capture_output=True, text=True, errors="replace",
                                        env={**os.environ, "GIT_NO_LAZY_FETCH": "1"}, timeout=GREP_SECONDS)
            except subprocess.TimeoutExpired:
                result = None
        # Git exits 1 for a complete search with no matches. A failed search
        # (e.g. an unavailable blob in a partial clone) proves no confinement.
        grep_complete = result is not None and result.returncode in (0, 1)
        if grep_complete:
            for hit in result.stdout.splitlines():
                where, _, word = hit.partition("\0")
                if word in users:
                    users[word].add(where.split(":", 1)[1])

    def confined(name):
        """Whether every Swift file that names `name` at `head` (a word match, app code and packages, tests aside)
        is one this change patches (modified): then every caller of its old signature is replaced too."""
        paths = users.get(name, set())
        return grep_complete and all(p in changed or "/Tests/" in p or p.startswith("Tests/") for p in paths)
    return classify(files, diffs, confined)


def with_kinds(lines, kinds):
    """parse_diff(numbered=True)'s triples as swift_reasons reads them: (sign, text, line_kinds' kind of that line in
    its side), or pairs when the files could not be read."""
    if kinds is None:
        return [(sign, text) for sign, text, _ in lines]
    old, new = kinds
    side = {"-": old, "+": new}
    return [(sign, text, side[sign][number - 1] if 0 < number <= len(side[sign]) else "member")
            for sign, text, number in lines]


def ffi_closure(repo):
    """The app FFI archive's inputs and the folders under them Cargo never builds into it."""
    from pathlib import Path  # noqa: PLC0415
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "ci"))
    import cmux_next_route  # noqa: PLC0415 - scripts/ci
    root = Path(repo).resolve()
    return {"inputs": list(cmux_next_route.app_ffi_inputs(root)),
            "excluded": list(cmux_next_route.app_ffi_excluded(root))}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--repo", default=os.getcwd())
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--ffi-closure", action="store_true",
                        help="print {inputs, excluded}: the paths the app FFI archive is built from "
                             "(cmux_next_route.app_ffi_inputs, app_ffi_excluded), for the daemon's save router")
    parser.add_argument("--paths-from", help="classify STATUS<TAB>PATH lines by path alone; prints JSON")
    parser.add_argument("base", nargs="?")
    parser.add_argument("head", nargs="?")
    args = parser.parse_args(argv)
    if args.ffi_closure:
        print(json.dumps(ffi_closure(args.repo)))
        return 0
    if args.paths_from:
        text = sys.stdin.read() if args.paths_from == "-" else open(args.paths_from).read()
        print(json.dumps(classify_paths(parse_name_status(text))))
        return 0
    if not (args.base and args.head):
        parser.error("BASE and HEAD are required without --paths-from or --ffi-closure")
    result = classify_range(args.repo, args.base, args.head)
    if args.json:
        print(json.dumps(result, indent=2))
        return 0
    print(result["verdict"])
    for reason, paths in sorted(result["reasons"].items()):
        print(f"  {reason}: {', '.join(paths[:5])}{' …' if len(paths) > 5 else ''}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
