#!/usr/bin/env python3
"""A CmuxMobileKit module with its own string catalog looks its literals up there, not in the app's.

`String(localized: "Devices")`, `Text("Devices")` and `Button("Done")` resolve in `Bundle.main` unless told otherwise, and the
iPhone app target has no string catalog, so in a package they stay English on every phone however well the
package's own catalog is translated (2026-12-16: Settings, Chief, the Workspaces list and the New Workspace
panel all read English on a German phone). In a module with a catalog, each must pass `bundle: .module`.
"""
from __future__ import annotations

import re
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCES = ROOT / "cmux-next-ios" / "CmuxMobileKit" / "Sources"

# A literal key with nothing after it: `String(localized: "Devices")`, `Text("Devices")`.
BARE = (
    re.compile(r'String\(localized: "(?:[^"\\]|\\.)*"\)'),
    # A Text literal, also with an interpolation that holds quotes of its own (`Text("Turn on \(Text("Settings",
    # bundle: .module).bold()).")`): the plain pattern stops at the inner quote, so Connect your Mac's
    # steps 2 and 3 read English on every phone. Two levels of parentheses inside `\( )`.
    re.compile(r'(?<![A-Za-z.])Text\("(?:[^"\\]|\\\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\)|\\.)*"\)'),
    # A literal title is a LocalizedStringKey, looked up in Bundle.main; these take a String instead
    # (`Button(String(localized: "Done", bundle: .module))`). Section and Menu are left out: modules
    # declare nested types of those names.
    re.compile(r'(?<![A-Za-z.])(?:Button|Toggle|Label|Picker|LabeledContent)\("(?:[^"\\]|\\.)*"(?=[,)])'),
    # The same for the design system's buttons, whose key initializers resolve in Bundle.main too;
    # their String initializers draw text already looked up. A name in backticks is a doc comment.
    re.compile(r'(?<![A-Za-z.`])(?:PrimaryCapsule|SecondaryCapsule|TextCTA)\("(?:[^"\\]|\\.)*"(?=[,)])'),
    # VoiceOver's words: a literal label, hint or value is a LocalizedStringKey looked up in Bundle.main
    # too, so a German phone heard "Jump to bottom" (pass `Text("…", bundle: .module)`).
    re.compile(r'\.accessibility(?:Label|Hint|Value)\("(?:[^"\\]|\\.)*"\)'),
    # An English plural built in code (`\(n == 1 ? "file" : "files")`): no catalog can translate it, and
    # other languages' plural forms are not one/other. Use a plural catalog entry ("%lld files changed").
    re.compile(r'== 1 \? "[A-Za-z ]+" : "[A-Za-z ]+"'),
    # A toast's line (`show("Moved \(tab.title) to \(name).")`): a String shown as it is, so every
    # Workspaces toast read English on a German phone. Pass `String(localized: "…", bundle: .module)`.
    re.compile(r'(?<![A-Za-z.])show\("(?:[^"\\]|\\.)*"'),
    # An error's fallback sentence (`UserFacingError.message(error, fallback: "Couldn't send. Try again.")`): a
    # String shown as it is, so every failure without a sentence of its own read English.
    re.compile(r'\bfallback: "[A-Z](?:[^"\\]|\\.)*"'),
    # A UIKit menu's title (`UIMenu(title: "Options")`, `UIAction(title: "Copy")`, the menus' `action("Rename", …)`
    # helper): a String shown as it is, so the Workspaces row menu read English on every phone.
    re.compile(r'(?<![A-Za-z.])(?:UIMenu\(title: |UIAction\(title: |action\()"[A-Z](?:[^"\\]|\\.)*"'),
)

# Dialog, field, page and empty-state titles: a literal is a LocalizedStringKey looked up in Bundle.main, so a
# German phone read "Rename Workspace" and "Couldn't do that" (pass `String(localized: "…", bundle: .module)`;
# a placeholder that is not words, such as a path, passes `"~/code" as String`). Not checked in a file that
# is DEBUG only (`#if DEBUG` on its first lines: screenshot galleries and mock scripts no person reads).
DIALOG = re.compile(
    r'(?:\.alert|\.confirmationDialog|\.navigationTitle|(?<![A-Za-z.])(?:TextField|SecureField|ContentUnavailableView|Menu|Section))'
    r'\("(?:[^"\\]|\\.)*"(?=[,)])'
)


# UIKit's VoiceOver words: `copy.accessibilityLabel = "Copy code"` is a plain String, never looked up, so a
# German phone heard "Copy code" and "More" on the native chat rows (assign `String(localized: "…", bundle:
# .module)`). Not checked: test hooks a UI test finds by their English label (a view named `probe`, and the
# labels below), which no person hears.
ASSIGNED = re.compile(r'(?<![A-Za-z0-9_])([A-Za-z_][A-Za-z0-9_]*)\.accessibility(?:Label|Hint|Value) = "([A-Z](?:[^"\\]|\\.)*)"')
TEST_HOOK_LABELS = {"Bar trace", "Edge probe"}


# The same two English words handed to a title, button, menu item or VoiceOver modifier
# (`Button(ws.isPinned ? "Unpin Workspace" : "Pin Workspace")`, `title: queueing ? "Turn Off…" : "Turn On…"`):
# a String is never looked up, and a LocalizedStringKey resolves in the app's bundle, which has no catalog.
# A German phone heard "Collapsed" on every "Worked for" fold and read "Pin Workspace".
# Debug-only files, labs and demos, `Text(verbatim:)` and the agents' names are not user copy.
TERNARY = re.compile(r'(?:\bText|\bButton|\bLabel|\baction|navigationTitle|accessibility(?:Label|Hint|Value)|\btitle:)\(?[^\n]*?\? \(?"[A-Z][A-Za-z ]*" : "[A-Z][A-Za-z ]*"')
# A drawn row's VoiceOver labels picked from an English array (`label: ["Copy", "Share", "Retry"][index]`).
ARRAY_LABELS = re.compile(r'\blabel: \["[A-Z][A-Za-z ]*"')
TERNARY_EXEMPT = ("verbatim:", '"Codex" : "Claude"')
# A search field's placeholder (`.searchable(text: $q, prompt: "Search")`): a LocalizedStringKey looked up in
# Bundle.main, so the Workspaces search read "Search" on a German phone (2026-12-17). Pass a String looked up in
# the module's catalog. Not checked in DEBUG-only files, labs and galleries.
SEARCH_PROMPT = re.compile(r'(?<![A-Za-z0-9_])searchable\([^\n]*?\bprompt: "(?:[^"\\]|\\.)*"')


def assigned_labels(text: str) -> list[str]:
    """Every literal String assigned to a UIKit view's accessibilityLabel, test hooks aside."""
    return [
        match.group(0)
        for match in ASSIGNED.finditer(text)
        if match.group(1) != "probe" and match.group(2) not in TEST_HOOK_LABELS
    ]


def debug_only(text: str) -> bool:
    """A file compiled only in DEBUG builds: `#if DEBUG` before any code."""
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("//"):
            continue
        return stripped.startswith("#if DEBUG")
    return False


# A `var title: String` (or `label`, `name`, `displayName`) whose switch returns English (`case .right: "Split Right"`):
# a plain String, never looked up, so a German phone read "Split Right", and the Fork Conversation dialog had a German
# title over English choices ("To the Right", "In a New Tab"). Proper nouns and key caps stay as they are.
TITLE_HEAD = re.compile(r"^(\s*)(?:(?:public|package|static|private|fileprivate) )*var (?:title|label|displayName|name): String \{\s*$")
TITLE_ARM = re.compile(r'^\s*case \.[A-Za-z]+(?:\([^)]*\))?(?:, \.[A-Za-z]+)*: "([A-Z][^"\\]*)"\s*$')
TITLE_ARM_EXEMPT = {
    "Apple", "Google", "GitHub", "Chief", "Claude", "Codex", "Ollama", "Tailscale", "WebRTC", "WireGuard",
    "Esc", "Tab", "Home", "End", "PgUp", "PgDn",
}


def title_arms(text: str) -> list[str]:
    """English literals a `var title: String` switch returns, outside the proper nouns and key caps."""
    lines = text.splitlines()
    out: list[str] = []
    for index, line in enumerate(lines):
        head = TITLE_HEAD.match(line)
        if not head:
            continue
        for arm in lines[index + 1 : index + 60]:
            if arm.startswith(head.group(1) + "}"):
                break
            match = TITLE_ARM.match(arm)
            if match and match.group(1) not in TITLE_ARM_EXEMPT:
                out.append(arm.strip())
    return out


# A member typed `LocalizedStringKey` (`func approvalTitle(_:) -> LocalizedStringKey`, `var label: LocalizedStringKey`) drawn
# with `Text(member)` and no bundle: the key is looked up in the app's bundle, which has no catalog, so Connect your
# Mac's rows ("Allow this iPhone on Studio", "Can't reach Studio") read English in setup even where the module's catalog
# had the key. Draw it with `Text(member, bundle: .module)`. Design's public components take their caller's key and
# are not checked here (their callers pass a String already looked up).
KEY_MEMBER = re.compile(r"(?:var|let|func)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:\([^)]*\))?\s*(?::|->)\s*LocalizedStringKey\b")
KEY_PASS_THROUGH = ("CmuxMobileDesign/States.swift", "CmuxMobileDesign/PagedList/PagedList.swift")


def key_texts(text: str) -> list[str]:
    """`Text(member)` with no bundle, for each `LocalizedStringKey` member declared in `text`."""
    out: list[str] = []
    for name in sorted(set(KEY_MEMBER.findall(text))):
        call = re.compile(r"(?<![A-Za-z.])Text\((?:\$0\.|self\.)?" + re.escape(name) + r"\b(?:\([^()]*(?:\([^()]*\))?[^()]*\))?\s*\)")
        out += [m.group(0) for m in call.finditer(text)]
    return out


# A function that returns a tuple with a `LocalizedStringKey` label (`-> (title: LocalizedStringKey, id: String)?`) whose
# label is then drawn with `Button(x.title)` or `Text(x.title)` and no bundle: both look up in the app's bundle, which
# has no catalog (2026-12-17: Connect your Mac's "Try Again" and "Ask Again" read English on a German phone).
# `Button { } label: { Text(x.title, bundle: .module) }`.
KEY_TUPLE = re.compile(r"->\s*\(([^()]*\bLocalizedStringKey\b[^()]*)\)")


def key_tuple_labels(text: str) -> list[str]:
    """`Button(x.label)` or `Text(x.label)` with no bundle, for a `LocalizedStringKey` label of a returned tuple."""
    labels = {m.group(1) for t in KEY_TUPLE.findall(text) for m in re.finditer(r"(\w+)\s*:\s*LocalizedStringKey\b", t)}
    out: list[str] = []
    for label in sorted(labels):
        call = re.compile(r"(?<![A-Za-z.])(?:Button|Text)\([a-z][A-Za-z0-9_]*\." + re.escape(label) + r"\s*\)")
        out += [m.group(0) for m in call.finditer(text)]
    return out


# A failure state built from an English sentence (`.failed("Couldn't load the team's members.")`): the view draws the
# stored String as it is, so it reads English on every phone (2026-12-17: Settings' sign-in methods and members, the
# agent chats list, terminal sizing). Store `String(localized: "key", defaultValue: "...", bundle: .module)`.
# An English plural by hand (`n == 1 ? "1 tab" : "\\(n) tabs"`): English on every phone, and two forms where Arabic
# needs six (2026-12-17: the Feed's "1 earlier update", the workspace grid's "3 tabs", a saved group's "2 terminals").
# A plural entry in the catalog: `String(localized: "key", defaultValue: "\\(n) tabs", bundle: .module)`.
HAND_PLURAL = re.compile(r'== 1 \? "[^"\n]*" : "\\\([^)\n]+\) [A-Za-z][^"\n]*"')
# A literal title for an action type (`FeedSwipeAction(id: "read", title: "Read", ...)`): the String is drawn as it is
# (2026-12-17: the Feed's swipe actions, Unread, Done, Allow, Deny, read English on a German phone).
ACTION_TITLE = re.compile(r'\b[A-Z][A-Za-z]*Action\((?:id: [^,\n]+, )?title: "[A-Z][^"\n]*"')
# A literal value that joins numbers with an English word (`LabeledContent("Running", value: "\\(a) of \\(b)")`):
# drawn as it is (2026-12-17: Cloud machines' "2 of 5" and "3.5 of 10" machine hours on a German phone).
VALUE_WORDS = re.compile(r'\bvalue: "\\\([^"\n]*\) [a-z]+ \\\(')
FAILED_SENTENCE = re.compile(r"\.failed\((?:message: )?\"[A-Z][^\"\\]* [^\"\\]*\.\"\)")


def bare_lookups(text: str, lab: bool = False) -> list[str]:
    """Every literal lookup in `text` that names no bundle (`lab`: a lab or demo screen's file)."""
    found = [match.group(0) for pattern in BARE for match in pattern.finditer(text)]
    found += assigned_labels(text)
    if not debug_only(text):
        found += [match.group(0) for match in DIALOG.finditer(text)]
        found += [m.group(0) for m in ARRAY_LABELS.finditer(text)]
        if not lab:
            found += title_arms(text)
            found += key_texts(text)
            found += key_tuple_labels(text)
            found += [m.group(0) for m in FAILED_SENTENCE.finditer(text)]
            found += [m.group(0) for m in HAND_PLURAL.finditer(text)]
            found += [m.group(0) for m in ACTION_TITLE.finditer(text)]
            found += [m.group(0) for m in VALUE_WORDS.finditer(text)]
            found += [m.group(0) for m in SEARCH_PROMPT.finditer(text)]
            found += [m.group(0) for m in TERNARY.finditer(text) if not any(x in m.group(0) for x in TERNARY_EXEMPT)]
    return found


def findings(sources: Path) -> list[str]:
    """`path:line: lookup` for each bare lookup in a module that has a catalog."""
    out: list[str] = []
    for module in sorted(p for p in sources.iterdir() if p.is_dir()):
        if not any(module.rglob("*.xcstrings")):
            continue
        for path in sorted(module.rglob("*.swift")):
            text = path.read_text(encoding="utf-8")
            lookups = bare_lookups(text, lab=any(word in path.stem for word in ("Lab", "Demo", "Gallery")))
            if path.as_posix().endswith(KEY_PASS_THROUGH):
                lookups = [x for x in lookups if x not in key_texts(text)]
            for lookup in lookups:
                line = text[: text.index(lookup)].count("\n") + 1
                out.append(f"{path.relative_to(ROOT)}:{line}: {lookup}")
    return out


# A module with no catalog of its own: its `String(localized:)` lookups resolve in the app's bundle, which has no
# catalog either, so each is English on every phone (2026-12-17: every push banner and button, "Allow once" and
# "Deny" too, read English on a German phone). These modules had lookups before the rule; the count only falls.
# Give the module a `Resources/Localizable.xcstrings`, `resources: [.process("Resources")]` and `bundle: .module`.
UNCATALOGED_LOOKUPS = {
    "CmuxMobileRealtime": 8,
    "CmuxMobileScreenSharing": 45,
}
LOOKUP = re.compile(r"String\(localized: ")


def lookup_count(module: Path) -> int:
    """`String(localized:)` calls on the module's code lines (not comments), plus the literal titles and labels
    (`Text("…")`, `Button("…")`, `.accessibilityLabel("…")`, a `searchable` prompt…) that look themselves up.

    Both resolve in the app's bundle when the module has no catalog. Counting only `String(localized:)` let a module
    with none of those and no catalog through: the diff viewer and the Feed read English on every phone
    (2026-12-17: "1 file changed", "Wrap Lines", "Needs you", "Mark All Notifications as Read")."""
    calls = sum(
        len(LOOKUP.findall(line))
        for path in module.rglob("*.swift")
        for line in path.read_text(encoding="utf-8").splitlines()
        if not line.strip().startswith("//")
    )
    literals = sum(
        1
        for path in module.rglob("*.swift")
        for found in bare_lookups(path.read_text(encoding="utf-8"), lab=any(w in path.stem for w in ("Lab", "Demo", "Gallery")))
        if not found.startswith("String(localized:")
    )
    return calls + literals


def uncataloged(sources: Path, allowed: dict[str, int] = UNCATALOGED_LOOKUPS) -> list[str]:
    """A module without a catalog that looks strings up beyond its allowance, or whose allowance is stale."""
    out: list[str] = []
    for module in sorted(p for p in sources.iterdir() if p.is_dir()):
        if any(module.rglob("*.xcstrings")):
            if module.name in allowed:
                out.append(f"{module.name}: has a catalog now; remove its UNCATALOGED_LOOKUPS row")
            continue
        count, limit = lookup_count(module), allowed.get(module.name, 0)
        if count > limit:
            out.append(f"{module.name}: {count} lookups (String(localized:) and literal titles) but no catalog (allowed {limit}); add one")
        elif count < limit:
            out.append(f"{module.name}: {count} lookups, allowance {limit} is stale; lower it to {count}")
    return out


def test_uncataloged(tmp: Path) -> None:
    mod = tmp / "CmuxMobileFake"
    mod.mkdir()
    (mod / "A.swift").write_text('let a = String(localized: "Deny")\n// String(localized: "x")\n')
    assert uncataloged(tmp, {}) == ["CmuxMobileFake: 1 lookups (String(localized:) and literal titles) but no catalog (allowed 0); add one"]
    assert uncataloged(tmp, {"CmuxMobileFake": 1}) == []
    assert "stale" in uncataloged(tmp, {"CmuxMobileFake": 2})[0]
    (mod / "Resources").mkdir()
    (mod / "Resources" / "Localizable.xcstrings").write_text("{}")
    assert uncataloged(tmp, {}) == []
    assert "remove its" in uncataloged(tmp, {"CmuxMobileFake": 1})[0]
    other = tmp / "CmuxMobileOther"
    other.mkdir()
    (other / "B.swift").write_text('Text("No events")\nButton("Done") { }\nText(verbatim: "x")\n')
    assert uncataloged(tmp, {}) == ["CmuxMobileOther: 2 lookups (String(localized:) and literal titles) but no catalog (allowed 0); add one"]


def test_patterns() -> None:
    assert bare_lookups('Text("Devices")') == ['Text("Devices")']
    assert bare_lookups('String(localized: "On \\(name)")') == ['String(localized: "On \\(name)")']
    assert bare_lookups('Text("Devices", bundle: .module)') == []
    assert bare_lookups('String(localized: "a", defaultValue: "A", bundle: .module)') == []
    assert bare_lookups('Text(verbatim: "x")') == []
    assert bare_lookups('label.Text("x")') == []
    assert bare_lookups('Button("Done") { }') == ['Button("Done"']
    assert bare_lookups('Label("Copy", systemImage: "doc")') == ['Label("Copy"']
    assert bare_lookups('Button(String(localized: "Done", bundle: .module)) { }') == []
    assert bare_lookups('UIButton("x")') == []
    assert bare_lookups('PrimaryCapsule("Done") { }') == ['PrimaryCapsule("Done"']
    assert bare_lookups('TextCTA("Not now", action: next)') == ['TextCTA("Not now"']
    assert bare_lookups('PrimaryCapsule(String(localized: "Done", bundle: .module)) { }') == []
    assert bare_lookups('/// `PrimaryCapsule("Continue")` and') == []
    assert bare_lookups('.accessibilityLabel("Jump to top")') == ['.accessibilityLabel("Jump to top")']
    assert bare_lookups('.accessibilityHint("Opens it")') == ['.accessibilityHint("Opens it")']
    assert bare_lookups('.accessibilityLabel(Text("Jump to top", bundle: .module))') == []
    assert bare_lookups('.accessibilityLabel(spoken)') == []
    assert bare_lookups('copy.accessibilityLabel = "Copy code"') == ['copy.accessibilityLabel = "Copy code"']
    assert bare_lookups('self?.copy.accessibilityLabel = "Copied"') == ['copy.accessibilityLabel = "Copied"']
    assert bare_lookups('copy.accessibilityLabel = String(localized: "Copy code", bundle: .module)') == []
    assert bare_lookups('probe.accessibilityLabel = "Dock probe"') == []
    assert bare_lookups('view.accessibilityLabel = "Bar trace"') == []
    assert bare_lookups('mark.accessibilityLabel = "short \\(n)"') == []
    assert bare_lookups('Text("\\(n) \\(n == 1 ? "file" : "files") changed")') != []
    assert bare_lookups('.accessibilityValue(line.empty ? "" : (line.open ? "Expanded" : "Collapsed"))') != []
    assert bare_lookups('.accessibilityValue(ChatSpokenCounts.disclosure(open: line.open))') == []
    assert bare_lookups('Button(ws.isPinned ? "Unpin Workspace" : "Pin Workspace") {') != []
    assert bare_lookups('show("Opened in a new tab.", symbol: ToastSymbol.done)') == ['show("Opened in a new tab."']
    assert bare_lookups('show("Connect to \\(macName) first.")') == ['show("Connect to \\(macName) first."']
    assert bare_lookups('show(String(localized: "a", defaultValue: "A", bundle: .module))') == []
    assert bare_lookups('screen.show("x")') == []
    assert bare_lookups('UserFacingError.message(error, fallback: "Couldn\'t send. Try again.")') != []
    assert bare_lookups('UserFacingError.message(error, fallback: String(localized: "a", defaultValue: "A", bundle: .module))') == []
    assert bare_lookups('UIMenu(title: "Options", image: nil, children: items)') != []
    assert bare_lookups('UIAction(title: "Copy") { _ in }') != []
    assert bare_lookups('manage.append(action("Rename", "pencil") { startRename(ws) })') != []
    assert bare_lookups('UIMenu(title: WorkspaceMenuText.options, children: items)') == []
    assert bare_lookups('UIAction(title: target.title) { _ in }') == []
    assert bare_lookups('let item = action(title, tab.systemImage)') == []
    assert bare_lookups('TabsKitMenuItem(title: tab.isPinned ? "Unpin Tab" : "Pin Tab", systemImage: "pin")') != []
    assert bare_lookups('Image(systemName: ws.isPinned ? "pin.slash" : "pin")') == []
    assert bare_lookups('Text(verbatim: isMock ? "Mock" : "None")') == []
    assert bare_lookups('step(2, Text("Turn on \\(Text("Settings", bundle: .module).fontWeight(.semibold))."))') != []
    assert bare_lookups('step(2, Text("Turn on \\(Text("Settings", bundle: .module).fontWeight(.semibold)).", bundle: .module))') == []
    assert bare_lookups('Text("Its tabs close on \\(mac(id).map(name) ?? "the Mac").")') != []
    assert bare_lookups('element.accessibilityValue = "Collapsed"') != []
    assert bare_lookups('element.accessibilityHint = "Shows details"') != []
    assert bare_lookups('hit: hit, label: ["Copy", "Share", "Retry"][index]))') != []
    assert bare_lookups('title: harness == "codex" ? "Codex" : "Claude"') == []
    assert bare_lookups('Button(on ? "Pause" : "Resume")', lab=True) == []
    assert bare_lookups('Text("\\(n) files changed", bundle: .module)') == []
    assert bare_lookups('.alert("Rename Workspace", isPresented: $x)') == ['.alert("Rename Workspace"']
    assert bare_lookups('.navigationTitle("Panes")') == ['.navigationTitle("Panes"']
    assert bare_lookups('TextField("Name", text: $name)') == ['TextField("Name"']
    assert bare_lookups('Section("Mode") {') == ['Section("Mode"']
    assert bare_lookups('.confirmationDialog("Delete \\(name)?", isPresented: $x)') == ['.confirmationDialog("Delete \\(name)?"']
    assert bare_lookups('.alert(String(localized: "Rename", bundle: .module), isPresented: $x)') == []
    assert bare_lookups('TextField("~/code/project" as String, text: $x)') == []
    assert bare_lookups('UITextField("x")') == []
    assert bare_lookups('#if DEBUG\n.navigationTitle("Gallery")\n#endif') == []
    assert bare_lookups('// A gallery.\n#if DEBUG && os(iOS)\nSection("Connection") {') == []
    assert bare_lookups('#if os(iOS)\n.navigationTitle("Panes")') == ['.navigationTitle("Panes"']
    assert bare_lookups('searchable(text: $q, placement: .automatic, prompt: "Search")') != []
    assert bare_lookups('isSearchable(text: $q, prompt: "Search")') == []
    assert bare_lookups('func t() -> LocalizedStringKey { "Can\'t reach" }\nText(t())') == ['Text(t())']
    assert bare_lookups('var label: LocalizedStringKey { "agent" }\nText(label)') == ['Text(label)']
    assert bare_lookups('var label: LocalizedStringKey { "agent" }\nText(label, bundle: .module)') == []
    assert bare_lookups('var title: LocalizedStringKey { "Auto" }\nForEach(m) { Text($0.title).tag($0) }') == ['Text($0.title)']
    assert bare_lookups('let label: String\nText(label)') == []
    assert bare_lookups('public var title: String {\n    switch self {\n    case .right: "Split Right"\n    }\n}') == ['case .right: "Split Right"']
    assert bare_lookups('var title: String {\n    switch self {\n    case .apple: "Apple"\n    case .tab: "Tab"\n    }\n}') == []
    assert bare_lookups('var title: String {\n    switch self {\n    case .right: String(localized: "k", defaultValue: "Split Right", bundle: .module)\n    }\n}') == []
    assert bare_lookups('var symbol: String {\n    switch self {\n    case .right: "Rectangle"\n    }\n}') == []
    assert bare_lookups('.searchable(text: $q, placement: .automatic, prompt: "Search")') != []
    assert bare_lookups('.searchable(text: $q, prompt: String(localized: "a", defaultValue: "Search", bundle: .module))') == []
    assert bare_lookups('.searchable(text: $q, prompt: "Search chats")', lab=True) == []
    act = 'func act(_ a: A) -> (title: LocalizedStringKey, id: String)? { ("Try Again", "x") }\n'
    assert bare_lookups(act + 'if let action = act(a) { Button(action.title) { go() } }') == ['Button(action.title)']
    assert bare_lookups(act + 'Button { go() } label: { Text(action.title, bundle: .module) }') == []
    assert bare_lookups('func f() -> (title: String, id: String) { ("a", "b") }\nButton(action.title) { }') == []
    assert bare_lookups('members = .failed("Couldn\'t load the team\'s members.")') == ['.failed("Couldn\'t load the team\'s members.")']
    assert bare_lookups('load = .failed(message: "Not connected to this Mac.")') != []
    assert bare_lookups('store.macConnection[id] = .failed("Signed out")') == []
    assert bare_lookups('var title: String { count == 1 ? "1 earlier update" : "\\(count) earlier updates" }') != []
    assert bare_lookups('Text(n == 1 ? "1 tab" : "\\(n) tabs")') != []
    assert bare_lookups('FeedSwipeAction(id: "read", title: "Read", systemImage: "envelope.open")') != []
    assert bare_lookups('FeedSwipeAction(id: "read", title: FeedText.read, systemImage: "envelope.open")') == []
    assert bare_lookups('LabeledContent(t, value: "\\(plan.active) of \\(plan.maxActive)")') != []
    assert bare_lookups('LabeledContent(t, value: String(localized: "k", defaultValue: "\\(a) of \\(b)", bundle: .module))') == []
    assert bare_lookups('let id = i % 3 == 1 ? "\\(root)-b" : "\\(root)-b-c"') == []
    assert bare_lookups('Text(String(localized: "k", defaultValue: "\\(n) tabs", bundle: .module))') == []
    assert bare_lookups('members = .failed(String(localized: "k", defaultValue: "Couldn\'t load.", bundle: .module))') == []


def main() -> int:
    test_patterns()
    with tempfile.TemporaryDirectory() as tmp:
        test_uncataloged(Path(tmp))
    found = findings(SOURCES)
    missing = uncataloged(SOURCES)
    if missing:
        print("FAIL: lookups in a module with no catalog of its own stay English on every phone:")
        for line in missing:
            print(f"  {line}")
        return 1
    if found:
        print("FAIL: literal lookups that skip the module's own catalog (pass bundle: .module):")
        for line in found:
            print(f"  {line}")
        return 1
    print("PASS: every literal lookup in a CmuxMobileKit module with a catalog names its bundle")
    return 0


if __name__ == "__main__":
    sys.exit(main())
