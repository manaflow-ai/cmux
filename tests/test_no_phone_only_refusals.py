#!/usr/bin/env python3
"""No phone-only refusal comes back: an approved phone has the Mac app's rights (T45).

test-category: guard why=phone-only refusals kept reappearing after each one was removed ("Switch it to a mode
that asks on the Mac to use it from your iPhone", Allow once only, asking-mode pickers, folder and browser limits)

Aziz (owner of the iPhone app), 2026-12-06: "remove every single thing that blocks the phone from doing something
on the mac. Everything should be allowed by default." and "except for the act of approving a phone to be a remote
control to the mac ofc". A phone signed in to the same account and approved on the Mac can do what the person at the
Mac can do (cmux-next-ios/SECURITY.md, "An approved phone has the Mac app's rights").

This reads the shipped Rust and Swift sources of the phone, its Mac host, the Mac app and acpmux/the daemon, and fails
on a refusal written for a phone: its copy in a string literal ("not available to a phone", "can't open from your
iPhone") or a policy name in code (`PHONE_MODES`, `phoneOptions`, `SENSITIVE_HOME_TREES`, a forced `"policy": "ask"`).
Comments are not read: a comment refuses nothing. Test sources are not read either (`tests/`, `Tests/`, `UITests/`,
`*_tests.rs`, `*Tests.swift`, `#[cfg(test)]` items, benches and examples): a test may assert that a client other than
the phone is still refused, and it ships nothing.

What stays is in EXCEPTIONS, each with its reason: the identity and approval steps, the person's own switches on the
Mac (a phone's Full access turned off), MDM, the phone-to-Cloud-VM path, and acpmux's Web rules, which still bind the
shared dashboard token, browsers, read-only machines, Cloud teammates and peers' web clients (the owner's phone is
exempted from them by its own credential, not by deleting the rule).
"""
from __future__ import annotations

import fnmatch
import functools
import json
import multiprocessing
import os
import re
import subprocess
import sys
import threading
import unittest
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Every tree that holds code a phone's request reaches or that draws the phone's choices.
ROOTS = (
    "cmux-next-ios/",
    "Packages/iOS/",
    "Packages/macOS/CmuxNext/",
    "cmux-tui/crates/acpmux/",
    "cmux-tui/crates/cmux-tui-core/",
)
# The per-change test plan selects this test for a change under ROOTS through these rules: the trees are too big
# for scripts/ci/focused_tests.py to see the reads itself.
EXTRA = ROOT / "scripts/ci/focused-tests-extra.json"
THIS = "tests/test_no_phone_only_refusals.py"
SECURITY = "cmux-next-ios/SECURITY.md"

# The phone app's own code (copy that tells the person to go to the Mac lives here).
PHONE_APP = ("cmux-next-ios/CmuxMobileKit/", "cmux-next-ios/App/", "cmux-next-ios/NotificationContent/",
             "cmux-next-ios/NotificationService/", "Packages/iOS/")
# The Mac's host for the phone link (hostd) and its API contract.
HOSTD = ("cmux-next-ios/rust/crates/",)


@dataclass(frozen=True)
class Pattern:
    name: str
    regex: re.Pattern[str]
    # "text": string literals only (refusal copy); "code": code and string literals (policy names, wire codes).
    reads: str
    why: str
    # Words one of which every match contains (lowercased for "text"): a file with none of them is not lexed.
    hints: tuple[str, ...]
    # A line this pattern must catch, in a file of its scope (the self-test runs each one).
    example: str
    scope: tuple[str, ...] = ROOTS

    def may_match(self, source: str, lowered: str) -> bool:
        return any(h in (lowered if self.reads == "text" else source) for h in self.hints)


def text(name: str, regex: str, why: str, hints: tuple[str, ...], example: str,
         scope: tuple[str, ...] = ROOTS) -> Pattern:
    return Pattern(name, re.compile(regex), "text", why, hints, example, scope)


def code(name: str, regex: str, why: str, example: str, scope: tuple[str, ...] = ROOTS) -> Pattern:
    """A pattern over names: its hints are the regex's own literal names."""
    names = tuple(re.findall(r"[A-Za-z_][A-Za-z0-9_:.]{3,}", regex.replace("\\b", " ").replace("\\.", ".")))
    return Pattern(name, re.compile(regex), "code", why, names, example, scope)


PATTERNS: tuple[Pattern, ...] = (
    # Refusal copy.
    text("mode-that-asks-banner", r"(?i)switch (it|this chat) to a mode that asks|on the Mac to use it",
         "the banner that sent the person to the Mac to change a chat's mode (PR 1 of T45 removed it)",
         ("a mode that asks", "on the mac to use it"),
         '"Switch it to a mode that asks on the Mac to use it from your iPhone."'),
    text("not-available-to-phone", r"(?i)\bnot available (to|from|on) (a|the|this|your) (phone|iPhone)\b",
         "a command or operation refused because a phone sent it", ("not available",),
         'format!("{command} is not available to a phone")'),
    text("not-available-from-here", r"(?i)\bnot available from here\b",
         "an agent or option the phone may not start or pick", ("not available from here",),
         '"Not available from here: this agent has no mode that asks before each change"'),
    text("phone-may-not",
         r"(?i)\b(a|the|this|your) (phone|iPhone) (may not|may only|is not allowed to|isn't allowed to)\b(?! reach)",
         "a rule stated as what a phone may (not) do", ("phone",), '"a phone may only unpin a pinned workspace"'),
    text("phones-may-only", r"(?i)\b(phones|iPhones) (may|can) (only|not)\b|\bphones open only\b",
         "a rule stated as what phones may (not) do", ("phones",), '"phones open only http and https pages"'),
    text("cant-from-phone",
         r"(?i)\b(can't|cannot|can not|won't|doesn't allow|didn't allow|does not allow|isn't allowed|not allowed"
         r"|never)\b"
         r"[^\"\n]{0,60}\bfrom (your|an|this|the|a) (iPhone|phone)\b",
         "something that works on the Mac but is refused from the phone", ("phone",),
         '"Browser settings and internal pages can\'t open from your iPhone."'),
    text("only-from-phone", r"(?i)\bonly\b[^\"\n]{0,60}\bfrom (your|an|this|a) (iPhone|phone)\b",
         "a narrowed choice from the phone (only web pages, only once)", ("phone",),
         '"Only web pages can open in a new tab from your iPhone."'),
    text("phone-can-only", r"(?i)\bfrom an? (iPhone|phone),? you can\b|\ballow once or deny\b",
         "a lasting grant or other answer offered on the Mac but not on the phone", ("you can", "allow once or deny"),
         '"From an iPhone you can allow once or deny. Allow for this chat on the Mac."'),
    text("does-not-let-phone",
         r"(?i)\b(doesn't|does not|won't|didn't|did not) (let|allow) (this|a|the|your) (phone|iPhone)\b",
         "the Mac refusing the phone an action the person could take at the Mac", ("phone",),
         '"This Mac does not let a phone change Chief."'),
    text("never-on-iphone", r"(?i)\bnever (shows?|opens?)\b[^\"\n]{0,40}\bon (iPhone|the phone|a phone|your iPhone)\b",
         "a folder or file the Mac's own app opens but the phone never may (.ssh, Library)",
         ("never show", "never open"), '"cmux never shows this folder on iPhone"'),
    text("stays-on-the-mac", r"(?i)\b(stay|stays) on the Mac\b",
         "a file or answer held back from the phone (hidden files)", ("on the mac",),
         '"hidden files stay on the Mac"'),
    text("do-it-on-the-mac", r"(?i)\b(allow|approve|trust|answer|run|try)\b[^\"\n]{0,50}\bon (the|your) Mac\b",
         "copy that sends the person to the Mac for something the phone could do", ("on the mac", "on your mac"),
         '"Answer the folder trust question on the Mac first."', PHONE_APP),
    text("local-app-only", r"(?i)\baccepted only from (the local app|this machine's app)\b",
         "a request refused because it did not come from the Mac app", ("accepted only from",),
         '"resuming agent pairs is accepted only from this machine\'s app"'),
    # Policy names and wire codes.
    code("phone-mode-filter", r"\b(PHONE_MODES|phoneModeIDs|phoneChoices|phone_modes|mode_refusal)\b",
         "a phone-only table or filter of the chat modes a phone may pick",
         'pub const PHONE_MODES: &[&str] = &["default", "plan"];'),
    code("phone-answer-filter", r"\bphoneOptions\b",
         "approval options cut down to Allow once / Deny on the phone", "ForEach(request.phoneOptions) { option in"),
    code("asking-only-pickers", r"\b(askingModes|refusedFamilies|refusedReason|remoteSettable|startsAsking)\b",
         "pickers that list only the modes that ask, or hide agents and options, on the phone",
         'public static let refusedFamilies: Set<String> = ["codex", "opencode"]', PHONE_APP),
    code("full-access-marking", r"\brequireFullAccess\b",
         "a request hostd marked so that acpmux runs it only with Full access (PR 1 of T45 removed the marking)",
         'meta.insert("requireFullAccess".into(), Value::Bool(true));'),
    code("phone-allowlists",
         r"\b(ALLOWED_COMMANDS|ALLOWED_RESOURCE_OPERATIONS|REMOTE_RESOURCE_OPERATIONS|PERSONAL_WORKSPACE_FIELDS"
         r"|APP_TAB_START_FIELDS|COMMAND_PARAMS|NOTIFICATION_REPLY_MAX_BYTES|creation_fields|allowedCommands"
         r"|allowedResourceOperations|creationFields|DaemonLanePolicy)\b",
         "default-deny lists of daemon commands, resource operations and fields a phone may send",
         "if !ALLOWED_COMMANDS.contains(command) {"),
    code("phone-policy-reason", r"\bphone_policy\b", "the reason code of a refusal made because a phone sent it",
         'json!({"reason": "phone_policy"})'),
    code("phone-file-limits", r"\b(SENSITIVE_HOME_TREES|no_person_action)\b|Closed::Private",
         "files, folders and site data the Mac app reads but the phone may not (.ssh, Library, home, hidden)",
         "for tree in SENSITIVE_HOME_TREES {"),
    code("phone-folder-grant", r"\"not_granted\"",
         "a Mac-side refusal of folder browsing until the phone sends its own grant",
         'Refusal::new("not_granted", why)',
         ("cmux-next-ios/rust/crates/cmux-mobile-host/src/folders.rs",)),
    code("phone-folder-refusals", r"\b(chatFolderRefusal|isHomeOrAbove|isProjectFolder)\b",
         "the phone refusing a folder (home, not open on the Mac) the Mac app starts in",
         "guard !Self.isHomeOrAbove(cwd) else {", PHONE_APP),
    code("forced-ask-policy", r"\"policy\"\s*:\s*(\.string\()?\"ask\"",
         "every chat the phone starts forced into the asking policy", '"policy": .string("ask"),', PHONE_APP + HOSTD),
    code("web-reason-codes",
         r"\bremote\.(mode_refused|policy_refused|mode_not_asking|cwd_outside_roots|adopt_refused|harness_grant"
         r"|policy_not_asking|mode_left_asking_table|lasting_grant_refused|local_claude_session|unsandboxed_agent"
         r"|full_access_device)\b|\b(trust|tools|transcriptRead|mediaRead|workflows|btw|filePut)\.remote\b"
         r"|\b(lasting_grant_refused|web_cannot_answer|REFUSED_FAMILIES|BRIDGE_ASKING_MODES|FREE_CONFIG_IDS)\b",
         "acpmux's Web rules; outside acpmux they are a phone mirroring or explaining a refusal it no longer gets",
         'case "remote.lasting_grant_refused": return copy'),
)


@dataclass(frozen=True)
class Exempt:
    path: str  # an fnmatch glob over the repo path
    patterns: tuple[str, ...]  # pattern names, or ("*",)
    reason: str
    line: str = ""  # when set, the line must contain this text


# Each exception names what it keeps and why. A new one is an owner's decision: record it in cmux-next-ios/SECURITY.md
# ("An approved phone has the Mac app's rights") beside its entry here.
EXCEPTIONS: tuple[Exempt, ...] = (
    # acpmux's Web rules: kept for every other remote client.
    Exempt("cmux-tui/crates/acpmux/src/*", ("web-reason-codes", "local-app-only", "full-access-marking"),
               "acpmux's Web rules still bind the dashboard token, browsers, read-only machines, Cloud teammates and "
               "peers' web clients; the owner's phone is let through by its own credential (remote_guard.rs), and a "
               "phone whose Full access the person turned off on the Mac keeps them. Open T45 work: history, "
               "worktrees, routes, the forum, run_elsewhere and a hand-off's device still apply them to the phone"),
    Exempt("cmux-tui/crates/acpmux/src/hub/web_control.rs", ("phone-can-only",),
               "the lasting-grant Web rule's message, kept for paired devices other than the owner's phone with Full "
               "access", "can allow once or deny only"),
    # Machine peers: another of the person's Macs or a Linux machine paired with the Control grant keeps the rules
    # a phone had before T45. T45 covers the phone; widening what a machine may do is a trust change of its own.
    Exempt("cmux-next-ios/rust/crates/cmux-mobile-host/src/machine_policy.rs", ("*",),
               "hostd's daemon filter for a machine peer, the pre-T45 allowlist (SECURITY.md \"Other clients\")"),
    Exempt("cmux-next-ios/rust/crates/cmux-mobile-host/src/chief_policy/machine.rs", ("*",),
               "hostd's chief filter for a machine peer, the pre-T45 allowlist (SECURITY.md `chief`)"),
    Exempt("cmux-next-ios/rust/crates/cmux-mobile-host/src/browser_policy.rs", ("cant-from-phone",),
               "the refusal sentences of a machine peer's browser tab (Blocked); a phone's tab loads any address",
               "from your iPhone"),
    Exempt("cmux-next-ios/rust/crates/cmux-mobile-host/src/browser_guard.rs", ("phone-may-not",),
               "the take-back log of a machine peer's browser tab (PageGuard with open off); a phone's tab is open",
               "somewhere the phone may not load"),
    Exempt("cmux-next-ios/rust/crates/cmux-mobile-host/src/services.rs", ("phone-file-limits",),
               "credential trees never shared as workspace folders with a machine peer; a phone reads them (T45)",
               "SENSITIVE_HOME_TREES"),
    # Other cmux installs (peers), not the phone.
    Exempt("cmux-tui/crates/cmux-tui-core/src/server/remote_relay/*", ("phone-allowlists",),
               "the cmux-link relay gate for other cmux installs (peers), not for a phone"),
    Exempt("cmux-tui/crates/cmux-tui-core/src/server/agent_transfer*", ("phone-allowlists",),
               "agent transfer between machines refuses command-bearing params from peers, not from a phone"),
    # The phone-to-Cloud-VM path: out of T45's scope. (hostd's cloud_acp.rs, the relay to it, has no hit today.)
    Exempt("cmux-tui/crates/cmux-tui-core/src/server/phone_carrier.rs", ("*",),
               "the Cloud carrier's phone channel on a Cloud VM, out of T45's scope"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/LiveCloudChats.swift", ("forced-ask-policy",),
               "a chat the phone starts on a Cloud machine (the Cloud VM path), out of T45's scope"),
    # Identity and the approval step: kept exactly ("except for the act of approving a phone").
    Exempt("cmux-next-ios/rust/crates/cmux-mobile-host/src/policy.rs", ("phone-may-not",),
               "a cmux.protocol/2 envelope from the phone carries no origin or credential claim (identity)",
               "a phone may not send"),
    Exempt("cmux-next-ios/rust/crates/cmux-mobile-host/src/policy.rs", ("phone-policy-reason",),
               "the reason code of hostd's identity refusals (IDENTITY_COMMANDS, IDENTITY_OPERATIONS, envelope claims)"),
    Exempt("cmux-next-ios/rust/crates/cmux-mobile-host/src/chief_policy.rs", ("phone-policy-reason",),
               "the reason code of chief's identity refusals (agent token, bind, client-hello, agent op fields)"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileDesign/ConnectMac.swift",
               ("does-not-let-phone", "do-it-on-the-mac"),
               "the Mac's Allow prompt for pairing: the approval step itself"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileTransport/MacLink.swift",
               ("does-not-let-phone", "do-it-on-the-mac"),
               "the Mac's Allow prompt for pairing: the approval step itself", "didn't allow this iPhone"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/LinkPairing.swift", ("do-it-on-the-mac",),
               "the Mac's Allow prompt for pairing timed out: the approval step itself"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/AcpmuxConnection.swift", ("do-it-on-the-mac",),
               "permission.person_required: an allow needs the phone's signed approver decision (identity)",
               "Allow this iPhone in the Mac's Settings"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/AcpmuxHub.swift", ("do-it-on-the-mac",),
               "an acpmux too old to check the phone's approval signature (identity)",
               "update cmux on the Mac to approve from this iPhone"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileShell/ShellModel.swift", ("does-not-let-phone",),
               "the Mac denied this device's pairing: the approval step itself", r'did not allow this \(CmuxMobileDevice.name)"'),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/MacWorkspacesRefusal.swift", ("do-it-on-the-mac",),
               "the Mac hasn't approved this iPhone (needsPairing): pairing again is the approval step itself",
               "Pair again, then click Allow on the Mac"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/MacStarts.swift",
               ("does-not-let-phone", "do-it-on-the-mac"),
               "not_paired: the Mac no longer has this phone paired (identity)", "pair again"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/*", ("only-from-phone",),
               "same-account admission: only the Mac's owner answers its asks", "Only the owner of"),
    # Rules that bind the Mac app too.
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/AcpmuxHub.swift", ("phone-can-only",),
               "a peer machine's prompt: the Mac's own signer may also only allow it once (signPeerAllow .onceOnly)",
               "allow this other machine's request once"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileChief/CloudMachines.swift", ("do-it-on-the-mac",),
               "a Cloud account approval that waits in the Feed on the Mac as well (not phone-only)",
               "Approve it in cmux on your Mac to finish"),
    # Consent the phone shows for itself.
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileChief/ChiefAIConsent.swift", ("do-it-on-the-mac",),
               "Chief's AI consent names where the models run (the Mac); consent, not a refusal",
               "that run it on your Mac"),
    # Older Macs and other clients: the phone reads their refusal to say what happened.
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/HostSizePolicyChannel.swift", ("not-available-to-phone",),
               "matches an older Mac's refusal text to tell the person to update it; not a refusal of its own",
               "not available to a phone"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/LiveAgentChats.swift", ("web-reason-codes",),
               "handles acpmux's refusal from a Mac before T45, or for a phone whose Full access is off",
               "remote.adopt_refused"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/LiveWorkspaceCreation.swift", ("web-reason-codes",),
               "reads acpmux's start refused outside the Web roots, for a phone whose Full access is off, as the "
               "Mac's words for a folder a chat can't start in: the Web's own refusal (acpmux remote_guard.rs "
               "outside_roots -> remote.cwd_outside_roots; Web test remote_new_hints.rs "
               "each_remote_new_refusal_names_its_reason_and_a_peer_hears_the_allowed_roots)",
               '"remote.cwd_outside_roots"'),
    # Not a permission.
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/TaskComposer.swift", ("phone-folder-refusals",),
               "the folder a new task picks by default; the person may still pick any folder, home included",
               "isProjectFolder"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/WorkspaceCreation.swift", ("phone-folder-refusals",),
               "the folder a plain New Workspace tap picks by default; any folder, home included, can be chosen",
               "isProjectFolder"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileTerminal/Session/MockOutput.swift", ("stays-on-the-mac",),
               "mock terminal output describing where scrollback lives, not a refusal",
               "Scrollback stays on the Mac"),
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileAgentChat/CardViews.swift", ("do-it-on-the-mac",),
               "a Try step whose command runs in a Mac terminal: the chat card has no action yet that opens one "
               "there, so the phone copies it (open T45 work, not a rule)",
               "Copy to try on your Mac"),
    Exempt("Packages/macOS/CmuxNext/Sources/CmuxNextMobileHost/IPhoneHostStrings.swift", ("cant-from-phone",),
               "a dev build without the standby helper cannot be started at all (a capability, not a permission)",
               "This copy of cmux can't be started from a phone"),
    # Out of T45's scope: Mac screen sharing (hidden in Release).
    Exempt("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileScreenSharing/*", ("does-not-let-phone", "do-it-on-the-mac"),
               "Mac screen sharing access levels, out of T45's scope (Mac screen streaming input)"),
)


@dataclass(frozen=True)
class Hit:
    path: str
    line: int
    pattern: str
    text: str

    def __str__(self) -> str:
        return f"{self.path}:{self.line}: [{self.pattern}] {self.text.strip()[:200]}"


# --- Reading a source as the compiler does: comments out, string literals apart. ---

TEST_DIRS = {"tests", "Tests", "UITests", "benches", "examples", "fuzz"}


def is_test_source(path: str) -> bool:
    parts = path.split("/")
    name = parts[-1]
    return (any(p in TEST_DIRS for p in parts[:-1]) or name in ("tests.rs", "test.rs")
            or name.endswith(("_tests.rs", "_test.rs", "Tests.swift", "Test.swift")))


def split_source(source: str, rust: bool) -> list[tuple[str, str, str]]:
    """Per line: (code without comments or string contents, code with string literals, string contents)."""
    out: list[tuple[str, str, str]] = []
    bare, full, strings = [], [], []
    state = "code"  # code | block | str | raw | multi
    depth = 0  # nested /* */ depth
    hashes = ""  # a raw string's closing hashes
    i, n = 0, len(source)

    def newline() -> None:
        out.append(("".join(bare), "".join(full), " | ".join(s for s in "".join(strings).split("\0") if s)))
        bare.clear()
        full.clear()
        strings.clear()

    while i < n:
        c = source[i]
        if c == "\n":
            if state == "str" and not rust:
                state = "code"  # a Swift single-line string cannot span lines; recover from a misread
            if state in ("str", "raw", "multi"):
                strings.append("\0")
            newline()
            i += 1
            continue
        if state == "block":
            if source.startswith("*/", i):
                depth -= 1
                i += 2
                if depth == 0:
                    state = "code"
            elif source.startswith("/*", i):
                depth += 1
                i += 2
            else:
                i += 1
            continue
        if state in ("str", "multi"):
            end = '"""' if state == "multi" else '"'
            if c == "\\" and i + 1 < n:
                if not rust and source[i + 1] == "(":
                    # Swift interpolation: its expression reads as part of the text.
                    j, level = i + 2, 1
                    while j < n and level and source[j] != "\n":
                        level += {"(": 1, ")": -1}.get(source[j], 0)
                        j += 1
                    full.append(source[i:j])
                    strings.append(source[i:j])
                    i = j
                    continue
                full.append(source[i:i + 2])
                strings.append(source[i:i + 2])
                i += 2
                continue
            if source.startswith(end + hashes, i):
                full.append(end + hashes)
                strings.append("\0")
                i += len(end + hashes)
                state, hashes = "code", ""
                continue
            full.append(c)
            strings.append(c)
            i += 1
            continue
        if state == "raw":
            if source.startswith('"' + hashes, i):
                full.append('"' + hashes)
                strings.append("\0")
                i += 1 + len(hashes)
                state, hashes = "code", ""
                continue
            full.append(c)
            strings.append(c)
            i += 1
            continue
        # Code.
        if source.startswith("//", i):
            j = source.find("\n", i)
            i = n if j < 0 else j
            continue
        if source.startswith("/*", i):
            state, depth = "block", 1
            i += 2
            continue
        if rust:
            raw = re.match(r'b?r(#*)"', source[i:i + 12])
            if raw and (i == 0 or not (source[i - 1].isalnum() or source[i - 1] == "_")):
                hashes = raw.group(1)
                full.append(raw.group(0))
                bare.append(raw.group(0) + '"' + hashes)
                i += len(raw.group(0))
                state = "raw"
                continue
            if c == "'":
                char = re.match(r"'(\\.[^']{0,8}|[^\\'])'", source[i:i + 12])
                if char:
                    full.append(char.group(0))
                    bare.append("''")
                    i += len(char.group(0))
                    continue
        else:
            opener = re.match(r'(#*)("""|")', source[i:i + 12])
            if opener and (opener.group(1) or c == '"'):
                hashes = opener.group(1)
                state = "multi" if opener.group(2) == '"""' else "str"
                full.append(opener.group(0))
                bare.append(opener.group(0) + opener.group(2) + hashes)
                i += len(opener.group(0))
                continue
        if c == '"':
            state, hashes = "str", ""
            full.append(c)
            bare.append('""')
            i += 1
            continue
        bare.append(c)
        full.append(c)
        i += 1
    newline()
    return out


CFG_TEST = re.compile(r"#\[cfg\(\s*(test\s*\)|all\(\s*test\b)")


def without_rust_test_items(lines: list[tuple[str, str, str]]) -> list[tuple[str, str, str] | None]:
    """The lines with every `#[cfg(test)]` item (a test module, a helper) replaced by None."""
    kept: list[tuple[str, str, str] | None] = []
    skipping, level, opened = False, 0, False
    for line in lines:
        bare = line[0]
        if not skipping:
            found = CFG_TEST.search(bare)
            if not found:
                kept.append(line)
                continue
            skipping, level, opened = True, 0, False
            bare = bare[found.end():]
        kept.append(None)
        for ch in bare:
            if ch == "{":
                level, opened = level + 1, True
            elif ch == "}":
                level -= 1
            elif ch == ";" and not opened and level == 0:
                skipping = False
                break
        if skipping and opened and level <= 0:
            skipping = False
    return kept


def matches(path: str, source: str) -> list[tuple[Hit, Pattern]]:
    """Every line of one source file a pattern finds, before EXCEPTIONS (a pure function of its path and text)."""
    if not path.endswith((".rs", ".swift")) or not path.startswith(ROOTS) or is_test_source(path):
        return []
    # Device-specific copy still reads "iPhone" on a phone. Check that rendering
    # with the same rules, keeping the source line for diagnostics and exceptions.
    original = source
    if path.endswith(".swift"):
        source = source.replace(r"\(CmuxMobileDevice.name)", "iPhone")
    lowered = source.lower()
    # Lexing only takes matches away, so a file whose raw text no pattern matches has none.
    patterns = [p for p in PATTERNS
                if path.startswith(p.scope) and p.may_match(source, lowered) and p.regex.search(source)]
    if not patterns:
        return []
    rust = path.endswith(".rs")
    lines: list[tuple[str, str, str] | None] = list(split_source(source, rust))
    if rust:
        lines = without_rust_test_items(lines)  # type: ignore[arg-type]
    raw_lines = original.split("\n")
    found: list[tuple[Hit, Pattern]] = []
    for number, line in enumerate(lines, 1):
        if line is None:
            continue
        _, full, strings = line
        raw = raw_lines[number - 1] if number <= len(raw_lines) else ""
        for pattern in patterns:
            if pattern.regex.search(strings if pattern.reads == "text" else full):
                found.append((Hit(path, number, pattern.name, raw), pattern))
    return found


def scan(path: str, source: str) -> list[Hit]:
    """Every phone-only refusal in one source file: what a pattern finds and no exception keeps."""
    return [hit for hit, pattern in matches(path, source) if not excepted(path, pattern, hit.text)]


def keeps(exception: Exempt, path: str, pattern: Pattern, raw: str) -> bool:
    return (fnmatch.fnmatchcase(path, exception.path)
            and ("*" in exception.patterns or pattern.name in exception.patterns)
            and exception.line in raw)


def excepted(path: str, pattern: Pattern, raw: str) -> bool:
    return any(keeps(e, path, pattern, raw) for e in EXCEPTIONS)


@functools.lru_cache(maxsize=1)
def _cached_sources() -> tuple[str, ...]:
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--", *ROOTS],
                         check=True, capture_output=True, text=True, timeout=60).stdout
    return tuple(sorted(p for p in out.split("\0") if p.endswith((".rs", ".swift")) and not is_test_source(p)))


def sources() -> list[str]:
    return list(_cached_sources())


_SCAN_TREE_PATHS: tuple[str, ...] | None = None


def _scan_tree_slice(args: tuple[int, int]) -> list[tuple[int, list[Hit]]]:
    assert _SCAN_TREE_PATHS is not None
    start, stride = args
    paths = _SCAN_TREE_PATHS
    out: list[tuple[int, list[Hit]]] = []
    for pos in range(start, len(paths), stride):
        path = paths[pos]
        file = ROOT / path
        if file.is_file():
            file_hits = scan(path, file.read_text(encoding="utf-8", errors="replace"))
            if file_hits:
                out.append((pos, file_hits))
    return out


def scan_tree() -> list[Hit]:
    paths = _cached_sources()
    global _SCAN_TREE_PATHS
    prev_paths = _SCAN_TREE_PATHS
    _SCAN_TREE_PATHS = paths
    try:
        try:
            cpus = len(os.sched_getaffinity(0))
        except (AttributeError, OSError):
            cpus = os.cpu_count() or 1
        workers = min(cpus, 8)
        if (
            len(paths) >= 64
            and workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_tree_slice", None) is _scan_tree_slice
        ):
            slices = [(w, workers) for w in range(workers)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    parts = pool.map(_scan_tree_slice, slices)
                    pool.close()
                    pool.join()
            except (OSError, ValueError):
                parts = [_scan_tree_slice((0, 1))]
        else:
            parts = [_scan_tree_slice((0, 1))]
    finally:
        _SCAN_TREE_PATHS = prev_paths
    ordered = [entry for part in parts for entry in part]
    ordered.sort(key=lambda entry: entry[0])
    return [hit for _, file_hits in ordered for hit in file_hits]


RULE = f"""\
Each line above refuses a phone, or explains a refusal to it, in a way the person at the Mac is not refused.

T45 (2026-12-06), Aziz: "remove every single thing that blocks the phone from doing something on the mac.
Everything should be allowed by default." and "except for the act of approving a phone to be a remote control
to the mac ofc". A phone signed in to the same account and approved on the Mac has the Mac app's rights
({SECURITY}, "An approved phone has the Mac app's rights"): no phone-only refusals, no "do it on the Mac", no
phone-only allowlists, read-only views or confirmations.

Fix: let the phone do it the way the Mac app does. If the limit is one the person at the Mac also has, word it
without the phone. If it must stay (identity, the approval step, a switch the person turned off on the Mac, MDM,
the Cloud VM path), add an entry to EXCEPTIONS in {THIS} with its one-line reason and record the owner's
decision in {SECURITY}."""


class NoPhoneOnlyRefusals(unittest.TestCase):
    def test_no_phone_only_refusal_in_shipped_code(self) -> None:
        hits = scan_tree()
        for hit in hits:
            print(hit)
        by_file: dict[str, int] = {}
        for hit in hits:
            by_file[hit.path] = by_file.get(hit.path, 0) + 1
        if hits:
            print(f"\n{len(hits)} phone-only refusal lines in {len(by_file)} files:")
            for path, count in sorted(by_file.items(), key=lambda item: (-item[1], item[0])):
                print(f"  {count:4d}  {path}")
        self.assertEqual(hits, [], "\n" + "\n".join(map(str, hits)) + "\n\n" + RULE)

    def test_every_pattern_catches_its_example(self) -> None:
        for pattern in PATTERNS:
            with self.subTest(pattern=pattern.name):
                where = pattern.scope[0]
                path = where if where.endswith((".rs", ".swift")) else f"{where}Sources/Example/Example.swift"
                self.assertTrue(pattern.may_match(pattern.example, pattern.example.lower()), "a hint misses it")
                self.assertIn(pattern.name, [h.pattern for h in scan(path, pattern.example + "\n")])

    def test_the_scanner_catches_a_refusal_and_keeps_an_exception(self) -> None:
        swift = 'let banner = "Switch it to a mode that asks on the Mac to use it from your iPhone."\n'
        caught = scan("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/X.swift", swift)
        self.assertEqual([h.pattern for h in caught], ["mode-that-asks-banner"])
        rust = "pub const PHONE_MODES: &[&str] = &[\"default\", \"plan\"];\n"
        self.assertEqual([h.pattern for h in scan("cmux-next-ios/rust/crates/cmux-mobile-host/src/x.rs", rust)],
                         ["phone-mode-filter"])
        refusal = 'return refuse("forbidden", format!("{command} is not available to a phone"));\n'
        self.assertEqual([h.pattern for h in scan("cmux-next-ios/rust/crates/cmux-mobile-host/src/policy.rs", refusal)],
                         ["not-available-to-phone"])
        forced = 'let meta: JSON = ["policy": .string("ask")]\n'
        live = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/Y.swift"
        self.assertEqual([h.pattern for h in scan(live, forced)],
                         ["forced-ask-policy"])
        # Kept: the Cloud VM path, the pairing prompt, acpmux's Web rules for other clients.
        self.assertEqual(scan("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/LiveCloudChats.swift", forced), [])
        pairing = 'case .refused: "\\(approval.name) didn\'t allow this iPhone"\n'
        self.assertEqual(scan("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileDesign/ConnectMac.swift", pairing), [])
        self.assertEqual(len(scan("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileDesign/Other.swift", pairing)), 1)
        shell = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileShell/ShellModel.swift"
        denied = r'case .denied(let mac)?: .failed("\(mac) did not allow this \(CmuxMobileDevice.name)", identity: identity)'
        self.assertEqual(scan(shell, denied), [])
        blocked = denied.replace('name)"', 'name) to open a tab"')
        self.assertEqual([(h.pattern, h.text) for h in scan(shell, blocked)], [("does-not-let-phone", blocked)])
        self.assertEqual([h.pattern for h in scan(live, denied)], ["does-not-let-phone"])
        # The unapproved-iPhone copy is kept only as itself: another Mac-bound line in its file is still caught.
        refusal_file = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/MacWorkspacesRefusal.swift"
        unapproved = 'defaultValue: "\\(name) hasn\'t approved this iPhone. Pair again, then click Allow on the Mac."\n'
        self.assertEqual(scan(refusal_file, unapproved), [])
        other = 'defaultValue: "Answer the folder trust question on the Mac first."\n'
        self.assertEqual([h.pattern for h in scan(refusal_file, other)], ["do-it-on-the-mac"])
        web = 'Err(refused("remote.mode_not_asking"))\n'
        self.assertEqual(scan("cmux-tui/crates/acpmux/src/server/remote_guard.rs", web), [])
        self.assertEqual(len(scan("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/AcpmuxConnection.swift", web)), 1)

    def test_comments_tests_and_scope_are_not_read(self) -> None:
        path = "cmux-next-ios/rust/crates/cmux-mobile-host/src/x.rs"
        self.assertEqual(scan(path, "// PHONE_MODES was here (T45)\n/* phoneOptions */ let a = 1;\n"), [])
        self.assertEqual(scan(path, "fn f() {}\n#[cfg(test)]\nmod tests {\n    const PHONE_MODES: u8 = 0;\n}\n"), [])
        self.assertEqual([h.line for h in scan(path, "#[cfg(test)]\nmod tests;\nconst PHONE_MODES: u8 = 0;\n")], [3])
        self.assertEqual([h.line for h in scan(path, "#[cfg(not(test))]\nconst PHONE_MODES: u8 = 0;\n")], [2])
        self.assertEqual(scan("cmux-next-ios/rust/crates/cmux-mobile-host/tests/x.rs", "const PHONE_MODES: u8 = 0;\n"),
                         [])
        self.assertEqual(scan("cmux-next-ios/CmuxMobileKit/Tests/XTests/A.swift", "let phoneOptions = 1\n"), [])
        self.assertEqual(scan("webviews/src/x.ts", "const PHONE_MODES = 1\n"), [])
        # Prose counts only inside a string; a policy name counts in code and strings, never in a comment.
        self.assertEqual(scan(path, "let not_available_to_a_phone = 1; // not available to a phone\n"), [])
        swift = "let x = 1 // a phone may not\nlet y = \"\"\"\n  a phone may not send this\n  \"\"\"\n"
        self.assertEqual([h.line for h in scan("cmux-next-ios/CmuxMobileKit/Sources/A/B.swift", swift)], [3])
        interpolated = 'show("\\(macName) doesn\'t let this phone change its tabs.")\n'
        self.assertEqual(len(scan("cmux-next-ios/CmuxMobileKit/Sources/A/B.swift", interpolated)), 1)
        raw = 'let s = r#"phones may only use "this""#; let c = \'"\';\n'
        self.assertEqual([h.pattern for h in scan(path, raw)], ["phones-may-only"])
        # A scoped pattern reads only its own trees.
        self.assertEqual(scan("Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentHome.swift",
                              "static func isHomeOrAbove(_ p: String) -> Bool { false }\n"), [])

    def test_every_exception_still_keeps_something(self) -> None:
        # Separate from the scan above, so a stale allow shows by itself: an exception that keeps no line of the
        # tree any more widens the guard for nothing. Delete it.
        used: set[int] = set()
        for path in sources():
            if not any(fnmatch.fnmatchcase(path, e.path) for e in EXCEPTIONS) or not (ROOT / path).is_file():
                continue
            for hit, pattern in matches(path, (ROOT / path).read_text(encoding="utf-8", errors="replace")):
                used.update(i for i, e in enumerate(EXCEPTIONS) if keeps(e, path, pattern, hit.text))
        stale = [f"{e.path} {e.patterns} {e.line!r}" for i, e in enumerate(EXCEPTIONS) if i not in used]
        self.assertEqual(stale, [], "these EXCEPTIONS keep nothing in the tree any more; remove them")

    def test_every_change_under_its_roots_runs_it(self) -> None:
        rules = json.loads(EXTRA.read_text(encoding="utf-8"))["rules"]
        selected = {r["prefix"] for r in rules if THIS in r.get("python", [])}
        for root in ROOTS:
            with self.subTest(root=root):
                self.assertTrue(any(root.startswith(prefix) for prefix in selected),
                                f"{EXTRA.relative_to(ROOT)} selects {THIS} for no prefix of {root}")


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False, verbosity=2).result.wasSuccessful() else 1)
