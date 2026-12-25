#!/usr/bin/env python3
"""A connection state the person can do nothing about stays quiet: no new UI shows one with no action and no bound.

Leo, 2026-11-14: "i also want all our connectivity stuff to be quiet and load faster/percievably load
faster / whatever it takes / desktop gui, ios, remote, cloud, etc". The rule (cmuxterm-hq docs/handbook/
connection-state-with-no-action-or-bound.md): a reconnecting, retrying, handshaking, restoring, "Getting access",
offline or disconnected state says nothing until it has lasted the shared bound, unless the person can act on it.

What it reads, in the cmux NEXT UI (SURFACES): the web pages (webviews/src), the Mac app (Packages/macOS/CmuxNext)
and the iOS app (cmux-next-ios, Packages/iOS). Tests, galleries, fixtures and previews are not read.

A connection state is a string the person can read that says one (CONNECTION_WORDS: connecting, reconnecting,
reattaching (the iOS terminal pill's "Reattaching…"),
retrying, restoring, handshaking, "Getting access", offline, disconnected, not connected, unreachable, can't reach,
link down, waiting for the service): an inline literal that is copy (it starts with a capital: "Reconnecting…",
"Not connected to cmux."), a JSX text node, or a dotted string-table key whose English value says one
("page.disconnected", "terminal.link.connectionLost"). Not read: a lowercase state tag (`phase === "disconnected"`),
an identifier, log, error and assertion lines, an Error/Failure type, and the answer to something the person just
did (a key with a `refusal`, `error`, `failure` or `failed` segment: the person acted; raw-error-text-in-the-ui.md
owns those words).

Each hit belongs to a unit: the top-level declaration it sits in (a TS function or const, a Swift type with its
extensions in the same file). A unit that only holds words for another to draw (a TS helper, label map or strings
map, a Swift `…Strings`/`…Text`/`…Copy` type) passes its hits on to the units that use them (`L.disconnected`,
`RemoteStrings.placeholderReconnecting`, `stateText(…)`), so the check lands where the words are drawn. A unit passes
when it
  bound   names a time gate: the shared bound (CONNECTION_QUIET_MS / useConnectionQuiet on the web,
          NoticeTiming.connectionQuiet on the Mac, QuietStatusGate on iOS; schemas/notice-timing/notice-timing.json,
          each copy checked against it) or an existing hold built on one (TIME_GATES). A gate helper given a literal
          grace under the bound (`useLasting(down, 500)`) does not count: name the shared bound instead;
  action  carries a person action: a button, a click or tap handler, an action closure (PERSON_ACTIONS), or
          draws a component named for its action that carries one (a web `<RetryButton>`, a Swift
          `RetryButton(action: retry)`; drawn_actions, swift_drawn_actions);
  listed  is in the allowlist (scripts/cmux-next/connection-notices-allowlist.tsv: unit, surface, owner, reason).
The allowlist only shrinks: with --base REV a row the list at REV lacks fails (a unit that moved to another file
under the same name keeps its row), and a row whose unit no longer shows an unbounded connection state (fixed,
renamed or deleted, by any file) fails as stale until a change removes it. Every unlisted offender is judged on
every run, with or without --base. Passive inline JSX words move to each component mounting them, including
named imports and aliases; unsupported uses retain a finding in the presenter. The unit is the granularity: a component with
any button passes, so the check catches a new state drawn with nothing to do, not a button that does the wrong thing.

    python3 scripts/cmux-next/check-connection-notices.py                     # the working tree
    python3 scripts/cmux-next/check-connection-notices.py --base HEAD^1       # and the shrink-only ratchet
    python3 scripts/cmux-next/check-connection-notices.py --list              # every hit, gated or not
    python3 scripts/cmux-next/check-connection-notices.py --write-allowlist   # drop the rows that are fixed
    python3 scripts/cmux-next/check-connection-notices.py --input-block       # report input blocked while connecting
"""
from __future__ import annotations

import argparse
import bisect
import json
import multiprocessing
import os
import re
import subprocess
import sys
import threading
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ALLOWLIST = "scripts/cmux-next/connection-notices-allowlist.tsv"
ALLOWLIST_HEADER = (
    "# check-connection-notices.py allowlist: unit<TAB>surface<TAB>owner<TAB>reason. It only shrinks: a PR that fixes\n"
    "# a unit (a bound, or one action) removes its row in the same change; a stale row fails the check.\n"
)

# Where cmux NEXT UI lives, by surface. The first matching prefix names the surface.
SURFACES: tuple[tuple[str, str], ...] = (
    ("webviews/src/", "web"),
    ("Packages/macOS/CmuxNext/Sources/", "mac"),
    ("cmux-next-ios/", "ios"),
    ("Packages/iOS/", "ios"),
)
SOURCE_SUFFIXES = (".ts", ".tsx", ".swift")
STRING_TABLE_SUFFIX = ".xcstrings"
# Not UI a person sees: tests, galleries, previews, fixtures, mocks, experiments, generated tables.
SKIP = re.compile(
    r"(^|/)(test|tests|\w*Tests|__tests__|fixtures|Fixtures|Preview Content|gallery|Gallery|prototypes?|backend|"
    r"scripts|verify)/"
    r"|\.(test|spec|gallery|stories|fixtures?|experiment|bench|generated)\.(ts|tsx|swift)$"
    r"|(Tests?|Previews?|Gallery\w*|Fixtures?|Tunables|Stress\w*|Debug\w*)\.swift$"
    r"|(^|/)(Mock|mock|Debug)\w*\.(ts|tsx|swift)$|[Ff]ixtures?\.(ts|tsx|swift)$|Fixture\w*\.(ts|tsx|swift)$"
    r"|\+Parity\.swift$|GalleryRoot\w*\.swift$"
)

# What says a connection state. Matched against the English text, case-insensitive.
CONNECTION_WORDS = re.compile(
    r"(?i)\b("
    r"re-?connecting|connecting|re-?attaching|retrying|restoring|handshak\w*|getting access"
    r"|offline|disconnected|not connected|no connection|connection (?:lost|closed|dropped|interrupted)"
    r"|lost (?:the )?connection|can'?t reach|cannot reach|couldn'?t reach|unreachable"
    r"|link (?:is )?down|waiting for (?:the )?(?:agent service|daemon|service|connection|network|host|machine|mac|server)"
    r")"
)
# A piece of every CONNECTION_WORDS match, lowercased: a cheap test that skips text that cannot match.
WORD_STEMS = ("connect", "attaching", "retrying", "restoring", "handshak", "getting access", "offline", "reach",
              "link ", "waiting for ")
KEY_TOKEN = re.compile(r"[A-Za-z0-9_.\-]+")


_WORD_STEMS_B = tuple(s.encode("ascii") for s in WORD_STEMS)
_DOTTED_KEY_TOKEN = re.compile(r"[A-Za-z0-9_.\-]*[.\-][A-Za-z0-9_.\-]*")
_OPAQUE_IMPORT_RE = re.compile(r"""(?:\bfrom\s*|\b(?:import|require)\s*\(\s*)["']([^"']+)["']""")
_TIME_GATE_STEMS = (
    "Quiet", "QUIET", "Lasting", "LASTING", "Delay", "DELAY", "Retry", "Notice", "notice",
    "DEADLINE", "host", "stillTrying", "LinkDown", "LINK_DOWN", "Hold", "connectionChip",
)
_TIME_GATE_STEMS_RE = re.compile("|".join(re.escape(s) for s in _TIME_GATE_STEMS))


def may_say_words(text: str) -> bool:
    """False only when CONNECTION_WORDS cannot match: ASCII text holding none of WORD_STEMS."""
    if not text.isascii():
        return True
    low = text.lower()
    return any(s in low for s in WORD_STEMS)


# A string literal that is UI copy, not a state tag, an identifier or a log reason: it starts with a capital (or an
# opening quote or a format) and is either one word ("Offline", "Reconnecting…") or has a space.
TEXT_SHAPE = re.compile(r"^[“\"'(%\\]*[A-Z](?:[a-z’'\-]*[a-z](?:…|\.\.\.|\.)?$|.*\s)")
# A regular expression, not copy: alternation, a group or a word boundary.
REGEX_SHAPE = re.compile(r"\(\?|\\b|\|")
# A key for the answer to something the person just did (a refused verb, a failed load they asked for): the
# person acted, so it is not a state they wait through. raw-error-text-in-the-ui.md and error-with-no-next-step.md
# own its words.
OUTCOME_KEY = re.compile(r"(?i)(^|[.\-_])(refusals?|errors?|failures?|failed)([.\-_]|$)")
# A string-table key: dotted, no spaces.
KEY_SHAPE = re.compile(r"^[A-Za-z0-9_]+(?:[.\-][A-Za-z0-9_]+)+$")

# An error or failure type's text is the outcome of something the person did (raw-error-text-in-the-ui.md owns it).
ERROR_TYPE = re.compile(r"(Error|Failure|Errors|Failures)$")
# The same outcome as a function: the words for a send or a start the person just asked for that did not go
# through (failedSendText, startFailureNotice). Their copy names the cause and its one way out.
OUTCOME_UNIT = re.compile(r"^failed[A-Z]\w*(Text|Line|Notice)$|Failure(Text|Line|Notice)$")

# A time gate: the shared bound, and helpers that hold a state before it shows. Each one names, in its own file, a
# hold of at least the policy bound or the shared constant itself.
TIME_GATES = re.compile(
    r"\b("
    r"CONNECTION_QUIET_MS|useConnectionQuiet|connectionQuiet|NoticeTiming|QuietStatusGate"  # the shared bound
    r"|useLasting|useLastingKeys|useConnectionQuietKeys|LASTING_MS|useAfterDelay|RESUME_NOTE_DELAY_MS"  # web holds
    r"|HOST_ERROR_DEADLINE_MS|hostErrorShows|hostRecoveryLine|useAutoRetry|stillTrying|useLinkDownSaid|LINK_DOWN_SAID_MS"
    r"|revealDelay|NoticePolicy|noticePolicy|RemoteLatencyHold|QuietHold|AutoRetry|connectionChip|connectionLasting"  # native holds
    r")\b"
)
# A gate helper called with a literal grace: `useLasting(x, 500)`, `useAfterDelay(x, 1_000)`.
LITERAL_GRACE = re.compile(r"\b(useLasting|useAfterDelay)\s*\([^()]*,\s*([0-9][0-9_]*)\s*\)")
# The Swift hold with a literal delay: `QuietHold(owner: "x", delay: .seconds(2))`.
SWIFT_LITERAL_GRACE = re.compile(
    r"\bQuietHold\s*\([^()]*\bdelay:\s*\.(seconds|milliseconds)\(\s*([0-9][0-9_]*)\s*\)")
# The policy bound, ms (schemas/notice-timing/notice-timing.json `connectionQuietMs`), and its copies in each
# language: each must say the same bound.
NOTICE_TIMING = "schemas/notice-timing/notice-timing.json"
BOUND_COPIES: tuple[tuple[str, str, int], ...] = (
    ("webviews/src/ui/lasting.ts", r"export const CONNECTION_QUIET_MS = ([0-9_]+);", 1),
    ("Packages/macOS/CmuxNext/Sources/CmuxNextDesignTokens/NoticeTiming.swift",
     r"connectionQuiet: Duration = \.milliseconds\(([0-9_]+)\)", 1),
    ("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileDesign/QuietStatusGate.swift",
     r"threshold: Duration = \.seconds\(([0-9_]+)\)", 1000),
    # How long a conversation read the person waits on (a video to play) retries before it says it failed.
    ("Packages/iOS/CmuxConversation/Sources/CmuxConversationCore/ConversationRetry.swift",
     r"bound: Duration = \.milliseconds\(([0-9_]+)\)", 1),
)

# A person action on the same unit.
PERSON_ACTIONS = re.compile(
    r"(\bonClick\s*=|\bonPress\s*=|<Button\b|<button\b|\bonAction\b|\bprimaryAction\b"  # web
    # A web component the unit draws whose name says it is a button and that it hands a handler
    # (`<ConnectButton onConnect={...} />`). A bare `<MarkButton />` is no action by its name alone: one declared
    # or imported here counts only when it acts itself (drawn_actions).
    r"|<[A-Z]\w*Button\b[^>]*?\bon[A-Z]\w*\s*="
    # A web form the unit draws with its own submit handler: its submit button (Try again in a sign-in form's
    # footer, ChatGPTDeviceForm) is the person's action for the failure drawn above it.
    r"|<form\b[^>]*?\bonSubmit\s*="
    r"|\bButton\s*[({]|\bNSButton\b|\.onTapGesture\b|\baddAction\b|#selector\(|\bUIAction\b|\.swipeActions\b"  # Swift
    r"|\baction:\s*\{|\bactions:\s*\[|\baction:\s*\."
    # A Swift model that names the person's action for its state (`var action: Action?`), drawn by a view.
    # The type may be qualified (`var action: HomeChiefConnection.Action?`, a Rust view's row in Swift, #70307).
    r"|\bvar\s+action\s*:\s*(?:\w+\.)*\w*Action\?"
    # A sidebar section's click handler for its own rows (`func activate(_ id: LayoutItemID) -> Bool`).
    r"|\bfunc\s+activate\s*\(\s*_\s+\w+\s*:\s*LayoutItemID\b"
    # A web list row's click handler (`run: () => goTo("github")`, `run: github.onRetry`): the person picks the row.
    # Not a callback that takes an argument (`run: (agent) => resumes.run(agent)`), which is some other action,
    # and not a type (`timeout(run: () => void, ms)`, a timer or frame scheduler's signature).
    r"|\brun:\s*(?:\(\s*\)\s*=>(?!\s*(?:void|Promise\b|unknown\b))|\w+(?:\.\w+)*\.on[A-Z]\w*\b))"
)
# A literal piece of every PERSON_ACTIONS match: text with none of them skips its (slow, unanchored) search.
PERSON_ACTION_STEMS = ("onClick", "onPress", "onSubmit", "Button", "button", "Action", "action", "#selector(",
                       ".onTapGesture", "activate", "run:")
_PERSON_ACTION_STEMS_RE = re.compile("|".join(re.escape(s) for s in PERSON_ACTION_STEMS))
# Lines that are not UI text: logs, errors, assertions.
NOT_UI_LINE = re.compile(
    r"\b(log(?:ger)?\.\w+|Logger|os_log|NSLog|print|debugPrint|console\.\w+|fatalError|precondition\w*|assert\w*"
    r"|throw|reject\(|signpost|trace\w*\(|breadcrumb|span\()|\w*(?:Error|Exception)\s*\("
)

STRING_LITERAL = re.compile(r'"((?:[^"\\\n]|\\.)*)"|\'((?:[^\'\\\n]|\\.)*)\'|`((?:[^`\\]|\\.)*)`')
JSX_TEXT = re.compile(r">\s*([^<>{}\n]*[A-Za-z][^<>{}\n]*)\s*<")
LINE_COMMENT = re.compile(r"(^|[^:\"'\\])//.*$")
BLOCK_COMMENT = re.compile(r"/\*.*?\*/", re.S)

TS_TOP = re.compile(
    r"^(?:export\s+)?(?:default\s+)?(?:async\s+)?(?:function\*?\s+(\w+)|(?:const|let|var)\s+(\w+)|class\s+(\w+))"
)
TS_TOP_ML = re.compile(
    r"^(?:export[^\S\n]+)?(?:default[^\S\n]+)?(?:async[^\S\n]+)?(?:function\*?[^\S\n]+(\w+)|(?:const|let|var)[^\S\n]+(\w+)|class[^\S\n]+(\w+))",
    re.M,
)
SWIFT_TOP = re.compile(
    r"^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|private|fileprivate|internal|package|open|final|nonisolated|"
    r"indirect)\s+)*(?:struct|class|enum|actor|extension|protocol|func)\s+([\w.]+)"
)
SWIFT_TOP_ML = re.compile(
    r"^(?:@\w+(?:\([^)\n]*\))?[^\S\n]+)*(?:(?:public|private|fileprivate|internal|package|open|final|nonisolated|"
    r"indirect)[^\S\n]+)*(?:struct|class|enum|actor|extension|protocol|func)[^\S\n]+([\w.]+)",
    re.M,
)
# A map property a hit sits on: `disconnected: "page.disconnected",`.
MAP_PROP = re.compile(r"^\s*[\"']?(\w+)[\"']?\s*:")
# The Swift member a hit sits in.
SWIFT_MEMBER = re.compile(r"\b(?:func|var|let|case)\s+(\w+)")
# A Swift type that only holds words for another type to draw.
SWIFT_PROVIDER = re.compile(r"(^Strings|Strings|Text|Copy|Words|Labels?|L10n|Phrases)$")
TS_IMPORT = re.compile(r"import\s*(?:type\s+)?\{([^}]*)\}\s*from\s*[\"']([^\"']+)[\"']")


@dataclass
class Hit:
    line: int
    text: str
    index: int = 0  # the hit's line within its unit's lines
    hops: int = 0  # how many providers it came through
    origin: str = ""  # the file the words are in (the provider's, for a hit passed on)
    table: bool = False  # passed on by a label table or strings member, which keeps its two-hop budget


@dataclass
class Unit:
    path: str
    name: str
    surface: str
    lines: list[str] = field(default_factory=list)
    numbers: list[int] = field(default_factory=list)  # each line's number in the file
    hits: list[Hit] = field(default_factory=list)
    gated: bool = False
    acted: bool = False
    literal_grace: list[str] = field(default_factory=list)

    @property
    def id(self) -> str:
        return f"{self.path}::{self.name}"

    @property
    def ok(self) -> bool:
        return not self.hits or self.acted or (self.gated and not self.literal_grace)


class Tree:
    """The files of the working tree under ROOT."""

    def __init__(self, root: Path):
        self.root = root
        self.unit_ids: set[str] = set()  # filled by scan()
        # Tracked files that are not on disk (a sparse or partial checkout, a review sandbox that leaves out large
        # string tables, a deletion not yet staged): their units, and the strings other units read from them, are
        # unseen, so no verdict on this tree holds (a review read 19 listed rows as stale this way at dec7b89e9efc).
        self.missing: list[str] = []
        self._files_cache: list[str] | None = None
        self._text_cache: dict[str, str] = {}
        self._input_blocks_cache: list[InputBlock] | None = None
        self._scan_cache: list[Unit] | None = None

    def files(self, *, _pool=None) -> list[str]:
        if self._files_cache is not None:
            return self._files_cache
        prefixes = [p for p, _ in SURFACES]
        try:
            out = subprocess.run(
                ["git", "-C", str(self.root), "ls-files", "-z", "--", *prefixes],
                check=True, capture_output=True,
            ).stdout.decode()
            names = [n for n in out.split("\0") if n]
        except (OSError, subprocess.CalledProcessError):
            names = []
            for pre in prefixes:
                base = self.root / pre
                if not base.is_dir():
                    continue
                pre_clean = pre.rstrip("/")
                init_prefix = "" if not pre_clean or pre_clean == "." else f"{pre_clean}/"
                stack = [(os.fspath(base), init_prefix)]
                while stack:
                    cur, rel_prefix = stack.pop()
                    try:
                        with os.scandir(cur) as it:
                            for entry in it:
                                try:
                                    if entry.is_dir(follow_symlinks=False):
                                        stack.append((entry.path, f"{rel_prefix}{entry.name}/"))
                                    elif entry.is_file(follow_symlinks=True):
                                        names.append(f"{rel_prefix}{entry.name}")
                                except OSError:
                                    pass
                    except OSError:
                        pass
        checked = [n for n in names if is_checked_file(n)]
        root_str = str(self.root)
        missing: list[str] = []
        present: list[str] = []
        if _pool is not None and len(checked) >= 256:
            workers = _pool._processes
            chunk_size = max(128, (len(checked) + workers * 4 - 1) // (workers * 4))
            chunks = [(root_str, checked[i:i + chunk_size]) for i in range(0, len(checked), chunk_size)]
            for p_part, m_part in _pool.map(_stat_checked_chunk, chunks):
                present.extend(p_part)
                missing.extend(m_part)
            self.missing = sorted(missing)
            self._files_cache = sorted(present)
            return self._files_cache
        if (
            len(checked) >= 1024
            and type(self) is Tree
            and sys.modules.get(__name__) is not None
            and len(threading.enumerate()) == 1
        ):
            workers = min(os.cpu_count() or 1, 8)
            if workers > 1:
                try:
                    ctx = multiprocessing.get_context("fork")
                    chunk_size = max(128, (len(checked) + workers * 4 - 1) // (workers * 4))
                    chunks = [(root_str, checked[i:i + chunk_size]) for i in range(0, len(checked), chunk_size)]
                    with ctx.Pool(processes=workers) as pool:
                        for p_part, m_part in pool.map(_stat_checked_chunk, chunks):
                            present.extend(p_part)
                            missing.extend(m_part)
                    self.missing = sorted(missing)
                    self._files_cache = sorted(present)
                    return self._files_cache
                except Exception:
                    present.clear()
                    missing.clear()
        for n in checked:
            full = os.path.join(root_str, n)
            if os.path.isfile(full):
                present.append(n)
            elif not os.path.exists(full):
                missing.append(n)
        self.missing = sorted(missing)
        self._files_cache = sorted(present)
        return self._files_cache

    def read(self, path: str) -> str:
        cached = self._text_cache.get(path)
        if cached is not None:
            return cached
        with open(os.path.join(str(self.root), path), "rb") as handle:
            text = handle.read().decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        self._text_cache[path] = text
        return text

def surface_of(path: str) -> str | None:
    for prefix, name in SURFACES:
        if path.startswith(prefix):
            return name
    return None


def is_checked_file(path: str) -> bool:
    """Whether this check reads PATH: a string table or a non-skipped UI source file under SURFACES."""
    if surface_of(path) is None:
        return False
    if path.endswith(STRING_TABLE_SUFFIX):
        return True
    return path.endswith(SOURCE_SUFFIXES) and not SKIP.search(path)


def policy_bound_ms(tree: Tree) -> int:
    try:
        return int(json.loads(tree.read(NOTICE_TIMING))["connectionQuietMs"])
    except (OSError, KeyError, ValueError):
        return 10_000


def bound_drift(tree: Tree) -> list[str]:
    """Each copy of the bound that does not say the schema's value (none when the tree has no schema)."""
    if not (tree.root / NOTICE_TIMING).is_file():
        return []
    bound = policy_bound_ms(tree)
    problems = []
    for path, pattern, scale in BOUND_COPIES:
        try:
            m = re.search(pattern, tree.read(path))
        except OSError:
            m = None
        if m is None:
            problems.append(f"{path}: no copy of the connection bound ({pattern}); {NOTICE_TIMING} says {bound} ms")
        elif int(m.group(1).replace("_", "")) * scale != bound:
            problems.append(f"{path}: the connection bound is {int(m.group(1).replace('_', '')) * scale} ms; "
                            f"{NOTICE_TIMING} says {bound} ms")
    return problems


def _stat_checked_chunk(args: tuple[str, list[str]]) -> tuple[list[str], list[str]]:
    root_str, paths = args
    present: list[str] = []
    missing: list[str] = []
    join = os.path.join
    isfile = os.path.isfile
    exists = os.path.exists
    for n in paths:
        full = join(root_str, n)
        if isfile(full):
            present.append(n)
        elif not exists(full):
            missing.append(n)
    return present, missing


def _connection_keys_chunk(args: tuple[str, list[str]]) -> set[str]:
    root_str, paths = args
    keys: set[str] = set()
    join = os.path.join
    stems = _WORD_STEMS_B
    key_match = KEY_SHAPE.match
    outcome_search = OUTCOME_KEY.search
    conn_search = CONNECTION_WORDS.search
    for path in paths:
        try:
            with open(join(root_str, path), "rb") as handle:
                raw_b = handle.read()
            if b"\\u" not in raw_b:
                low_b = raw_b.lower()
                if not any(s in low_b for s in stems):
                    continue
            table = json.loads(raw_b.decode("utf-8", errors="replace"))
        except (OSError, ValueError):
            continue
        strings = table.get("strings") if isinstance(table, dict) else None
        if not isinstance(strings, dict):
            continue
        for key, entry in strings.items():
            english = key
            try:
                english = entry["localizations"]["en"]["stringUnit"]["value"]
            except (KeyError, TypeError):
                pass
            if not isinstance(english, str):
                english = key
            if key_match(key) and not outcome_search(key) and conn_search(english or ""):
                keys.add(key)
    return keys


def connection_keys(tree: Tree, files: list[str], *, _pool=None) -> set[str]:
    """Every string-table key whose English value says a connection state."""
    fast_tree = type(tree) is Tree
    root_str = str(tree.root) if fast_tree else ""
    xc_paths = [p for p in files if p.endswith(STRING_TABLE_SUFFIX)]
    if _pool is not None and fast_tree and not tree._text_cache and len(xc_paths) >= 64:
        workers = _pool._processes
        chunk_size = max(64, (len(xc_paths) + workers * 4 - 1) // (workers * 4))
        chunks = [(root_str, xc_paths[i:i + chunk_size]) for i in range(0, len(xc_paths), chunk_size)]
        keys: set[str] = set()
        for part in _pool.map(_connection_keys_chunk, chunks):
            keys.update(part)
        return keys
    if (
        fast_tree
        and not tree._text_cache
        and len(xc_paths) >= 256
        and sys.modules.get(__name__) is not None
        and len(threading.enumerate()) == 1
    ):
        workers = min(os.cpu_count() or 1, 8)
        if workers > 1:
            try:
                ctx = multiprocessing.get_context("fork")
                chunk_size = max(64, (len(xc_paths) + workers * 4 - 1) // (workers * 4))
                chunks = [(root_str, xc_paths[i:i + chunk_size]) for i in range(0, len(xc_paths), chunk_size)]
                keys: set[str] = set()
                with ctx.Pool(processes=workers) as pool:
                    for part in pool.map(_connection_keys_chunk, chunks):
                        keys.update(part)
                return keys
            except Exception:
                pass
    keys = set()
    for path in xc_paths:
        try:
            if fast_tree and path not in tree._text_cache:
                with open(os.path.join(root_str, path), "rb") as handle:
                    raw_b = handle.read()
                if b"\\u" not in raw_b:
                    low_b = raw_b.lower()
                    if not any(s in low_b for s in _WORD_STEMS_B):
                        continue
                raw = raw_b.decode("utf-8", errors="replace")
            else:
                raw = tree.read(path)
                if "\\u" not in raw and not may_say_words(raw):
                    continue
            table = json.loads(raw)
        except (OSError, ValueError):
            continue
        strings = table.get("strings") if isinstance(table, dict) else None
        for key, entry in (strings if isinstance(strings, dict) else {}).items():
            english = key
            try:
                english = entry["localizations"]["en"]["stringUnit"]["value"]
            except (KeyError, TypeError):
                pass
            if not isinstance(english, str):
                english = key
            if KEY_SHAPE.match(key) and not OUTCOME_KEY.search(key) and CONNECTION_WORDS.search(english or ""):
                keys.add(key)
    return keys


LINE_COMMENT_ML = re.compile(r"(^|[^:\"'\\\n])//[^\n]*", re.M)
_NO_COMMENT_PREV = frozenset(":\"'\\")


def strip_comments(source: str) -> str:
    if "/*" in source:
        source = BLOCK_COMMENT.sub(lambda m: "\n" * m.group(0).count("\n"), source)
    pos = source.find("//")
    if pos < 0:
        return source
    out: list[str] = []
    last = 0
    n = len(source)
    no_prev = _NO_COMMENT_PREV
    while pos >= 0:
        if pos == 0 or source[pos - 1] not in no_prev:
            out.append(source[last:pos])
            nl = source.find("\n", pos + 2)
            if nl < 0:
                last = n
                break
            last = nl
            pos = source.find("//", nl + 1)
        else:
            pos = source.find("//", pos + 1)
    if last < n:
        out.append(source[last:])
    return "".join(out)


def says_connection(text: str, keys: set[str]) -> bool:
    if KEY_SHAPE.match(text):
        return text in keys  # a dotted string-table key
    if REGEX_SHAPE.search(text):
        return False  # a pattern that reads errors, not words anyone sees
    return bool(CONNECTION_WORDS.search(text)) and bool(TEXT_SHAPE.match(text))


def resolve_spec(importer: str, spec: str) -> str:
    """A relative import's target, repository-relative, without its suffix (`webviews/src/pages/editor/strings`)."""
    parts: list[str] = []
    for part in (Path(importer).parent / spec).as_posix().split("/"):
        if part == "..":
            if parts:
                parts.pop()
        elif part not in ("", "."):
            parts.append(part)
    return re.sub(r"\.(tsx?|js)$", "", "/".join(parts))


def _match_line_indices(source: str, pattern: re.Pattern[str]) -> set[int]:
    out: set[int] = set()
    prev = 0
    lineno = 0
    for m in pattern.finditer(source):
        pos = m.start()
        lineno += source.count("\n", prev, pos)
        prev = pos
        out.add(lineno)
    return out


def _key_line_indices(source: str, matched_keys: set[str]) -> set[int]:
    out: set[int] = set()
    for key in matched_keys:
        prev = 0
        lineno = 0
        pos = source.find(key)
        while pos >= 0:
            lineno += source.count("\n", prev, pos)
            prev = pos
            out.add(lineno)
            pos = source.find(key, pos + len(key))
    return out


def units_of(path: str, source: str, *, _line_count: int | None = None) -> list[tuple[str, int, int]]:
    """(name, first line, last line) of each top-level declaration; Swift extensions merge into their type."""
    is_swift = path.endswith(".swift")
    top_ml = SWIFT_TOP_ML if is_swift else TS_TOP_ML
    last_line = (_line_count - 1) if _line_count is not None else source.count("\n")
    starts: list[tuple[int, str]] = []
    prev = 0
    lineno = 0
    for m in top_ml.finditer(source):
        pos = m.start()
        lineno += source.count("\n", prev, pos)
        prev = pos
        name = next(g for g in m.groups() if g)
        if is_swift:
            # `extension Credentials.Failure` is the Failure type, not Credentials: its words answer something
            # the person did (ERROR_TYPE), so it keeps its own name instead of merging into its outer type.
            name = name if ERROR_TYPE.search(name) else name.split(".")[0]
        starts.append((lineno, name))
    spans = []
    for n, (i, name) in enumerate(starts):
        end = starts[n + 1][0] - 1 if n + 1 < len(starts) else last_line
        spans.append((name, i, end))
    if not starts or starts[0][0] > 0:
        spans.insert(0, ("<file>", 0, (starts[0][0] - 1) if starts else last_line))
    return spans


def is_provider(unit: Unit) -> bool:
    """A unit that only says the words, for another unit to draw: a TS helper, map or label table (anything but a
    PascalCase component in a .tsx file), or a Swift strings type (`RemoteViewStrings`, `HomeText`)."""
    if unit.name == "<file>":
        return False
    if unit.path.endswith(".swift"):
        return bool(SWIFT_PROVIDER.search(unit.name))
    return not (unit.path.endswith(".tsx") and re.match(r"[A-Z][a-z]", unit.name))


def member_at(unit: Unit, index: int) -> str | None:
    """The member a hit sits in: a map property (`disconnected: "…"`) or a Swift `func/var/let/case` name."""
    if not unit.path.endswith(".swift"):
        m = MAP_PROP.match(unit.lines[index])
        return m.group(1) if m else None
    # A `let` or `var` statement may be a local inside the member (`let state = isLive ? "…on" : "…off"` in
    # `liveTooltip`): it is the member only if no declaration indented less encloses it. Read as the member `state`,
    # which no view names, the words stayed on the strings type and failed there (cmux#53574's Live tooltip).
    local: tuple[str, int] | None = None
    for back in range(index, -1, -1):
        line = unit.lines[back]
        m = SWIFT_MEMBER.search(line)
        if not m or m.group(1) == unit.name:
            continue
        indent = len(line) - len(line.lstrip())
        if line.lstrip().startswith(("let ", "var ")):
            if local is None or indent < local[1]:
                local = (m.group(1), indent)
            continue
        return local[0] if local is not None and indent >= local[1] else m.group(1)
    return local[0] if local is not None else None


def module_of(path: str) -> str:
    m = re.match(r"(.*?/Sources/[^/]+/)", path)
    return m.group(1) if m else str(Path(path).parent) + "/"


def _compile_key_regex(keys: set[str]) -> tuple[re.Pattern[str] | None, tuple[str, ...]]:
    """Compile string-table keys into a single bounded prefix-trie regex so each source file is scanned once in C."""
    token_keys = sorted(k for k in keys if KEY_TOKEN.fullmatch(k))
    other_keys = tuple(sorted(k for k in keys if not KEY_TOKEN.fullmatch(k)))
    if not token_keys:
        return None, other_keys
    trie: dict[str, dict] = {}
    for k in token_keys:
        node = trie
        for ch in k:
            node = node.setdefault(ch, {})
        node[""] = {}

    def _emit_trie(node: dict[str, dict]) -> str:
        if "" in node and len(node) == 1:
            return ""
        parts = [re.escape(ch) + _emit_trie(sub) for ch, sub in sorted((c, s) for c, s in node.items() if c != "")]
        body = parts[0] if len(parts) == 1 else "(?:" + "|".join(parts) + ")"
        if "" in node:
            is_single_atom = len(body) == 1 or (len(body) == 2 and body[0] == "\\")
            return f"{body}?" if (len(parts) > 1 or is_single_atom) else f"(?:{body})?"
        return body

    key_re = re.compile(r"(?<![A-Za-z0-9_.\-])" + _emit_trie(trie) + r"(?![A-Za-z0-9_.\-])")
    return key_re, other_keys


def _compile_key_regex_anchored(keys: set[str]) -> tuple[re.Pattern[str] | None, re.Pattern[str] | None, tuple[str, ...]]:
    """Quote-anchored string-table key tries (7x faster C scan; keys only match whole string literals or TSX JSX text)."""
    token_keys = sorted(k for k in keys if KEY_TOKEN.fullmatch(k))
    other_keys = tuple(sorted(k for k in keys if not KEY_TOKEN.fullmatch(k)))
    if not token_keys:
        return None, None, other_keys
    trie: dict[str, dict] = {}
    for k in token_keys:
        node = trie
        for ch in k:
            node = node.setdefault(ch, {})
        node[""] = {}

    def _emit_trie(node: dict[str, dict]) -> str:
        if "" in node and len(node) == 1:
            return ""
        parts = [re.escape(ch) + _emit_trie(sub) for ch, sub in sorted((c, s) for c, s in node.items() if c != "")]
        body = parts[0] if len(parts) == 1 else "(?:" + "|".join(parts) + ")"
        if "" in node:
            is_single_atom = len(body) == 1 or (len(body) == 2 and body[0] == "\\")
            return f"{body}?" if (len(parts) > 1 or is_single_atom) else f"(?:{body})?"
        return body

    core = _emit_trie(trie)
    quoted = re.compile(r"""["'`]""" + core + r"""["'`]""")
    tsx = re.compile(r"""(?:["'`]|>[^\S\r\n]*)""" + core + r"""(?:["'`]|[^\S\r\n]*<)""")
    return quoted, tsx, other_keys


def _swift_drawn_names_from_lines(unit_name: str, lines: list[str]) -> list[str]:
    drawn: list[str] = []
    for line in lines:
        if "Button" not in line and "Action" not in line:
            continue
        for m in SWIFT_DRAWN.finditer(line):
            nm = m[1]
            if nm != unit_name and DRAWN_ACTION.match(nm) and not SWIFT_DECLARES.search(line[:m.start()]):
                drawn.append(nm)
    return drawn


def _ccn_scan_chunk(args):
    root_str, keys, key_re_quoted, key_re_tsx, other_keys, want_ib, paths = args
    unit_defs: list[tuple[str, str, list[str]]] = []
    unit_hits_out: list[tuple[str, list[Hit]]] = []
    drawn_out: list[tuple[str, bool, list[str], str | None]] = []
    ts_imports_out: list[tuple[str, list[tuple[str, str]], list[tuple[str, str, str]]]] = []
    opaque_out: set[str] = set()
    unresolved_out: set[str] = set()
    ib_out: list[InputBlock] = []

    join = os.path.join
    for path in paths:
        surface = surface_of(path)
        if surface is None:
            continue
        with open(join(root_str, path), "rb") as handle:
            raw = handle.read().decode("utf-8", errors="replace")
        if "\r" in raw:
            raw = raw.replace("\r\n", "\n").replace("\r", "\n")
        source = strip_comments(raw)
        lines = source.split("\n")
        spans = units_of(path, source, _line_count=len(lines))
        if want_ib:
            ib_hits = _input_blocks_for_file(path, surface, raw, stripped=source, lines=lines, spans=spans)
            if ib_hits:
                ib_out.extend(ib_hits)

        is_tsx = path.endswith(".tsx")
        is_ts = is_tsx or path.endswith(".ts")
        hit_set: set[int] = set()
        if may_say_words(source):
            hit_set.update(_match_line_indices(source, CONNECTION_WORDS))
        key_re = key_re_tsx if is_tsx else key_re_quoted
        if key_re is not None and ("." in source or "-" in source):
            hit_set.update(_match_line_indices(source, key_re))
        if other_keys:
            matched_other = {k for k in other_keys if k in source}
            if matched_other:
                hit_set.update(_key_line_indices(source, matched_other))
        hit_lines = sorted(hit_set) if hit_set else []

        if is_ts:
            file_imports: list[tuple[str, str]] = []
            file_pres_imports: list[tuple[str, str, str]] = []
            if "import" in source or "from" in source or "require" in source:
                had_ts_import = False
                for match in TS_IMPORT.finditer(source):
                    had_ts_import = True
                    target = resolve_spec(path, match[2]) if match[2].startswith(".") else None
                    for binding in match[1].split(","):
                        binding = binding.strip()
                        if binding and binding != "type":
                            exported, _, local = binding.partition(" as ")
                            local = local.strip() or exported
                            if target is None:
                                unresolved_out.add(exported.strip())
                            else:
                                file_imports.append((local, target))
                                if not exported.startswith("type "):
                                    file_pres_imports.append((target, exported.strip(), local))
                other_imports = TS_IMPORT.sub("", source) if had_ts_import else source
                for match in _OPAQUE_IMPORT_RE.finditer(other_imports):
                    if match[1].startswith("."):
                        opaque_out.add(resolve_spec(path, match[1]))
                    else:
                        opaque_out.add(re.sub(r"\.(tsx?|js)$", "", match[1]).rsplit("/", 1)[-1])
            ts_imports_out.append((path, file_imports, file_pres_imports))

        names_order: list[str] = []
        line_counts: dict[str, int] = {}
        hits_by_name: dict[str, list[Hit]] = {}
        drawn_lines_by_name: dict[str, list[str]] = {}
        for name, first, last in spans:
            if name not in line_counts:
                names_order.append(name)
                line_counts[name] = 0
                if DRAWN_ACTION.match(name):
                    drawn_lines_by_name[name] = []
            base = line_counts[name]
            line_counts[name] = base + (last - first + 1)
            if name in drawn_lines_by_name:
                drawn_lines_by_name[name].extend(lines[first:last + 1])
            if hit_lines:
                lo = bisect.bisect_left(hit_lines, first)
                hi = bisect.bisect_right(hit_lines, last, lo)
                for idx_pos in range(lo, hi):
                    line_idx = hit_lines[idx_pos]
                    offset = line_idx - first
                    line = lines[line_idx]
                    if NOT_UI_LINE.search(line):
                        continue
                    said = [g for m in STRING_LITERAL.finditer(line) for g in m.groups() if g is not None]
                    if is_tsx:
                        said += [m.group(1).strip() for m in JSX_TEXT.finditer(line)]
                    if any(KEY_SHAPE.match(s) and OUTCOME_KEY.search(s) for s in said):
                        continue
                    hit = next((s for s in said if says_connection(s, keys)), None)
                    if hit is not None:
                        hits_by_name.setdefault(name, []).append(Hit(line_idx + 1, hit, base + offset, 0, path))

        unit_defs.append((path, surface, names_order))
        for name, hlist in hits_by_name.items():
            unit_hits_out.append((f"{path}::{name}", hlist))
        is_swift = path.endswith(".swift")
        for name, dlines in drawn_lines_by_name.items():
            dtext = "\n".join(dlines)
            direct_acted = _PERSON_ACTION_STEMS_RE.search(dtext) is not None and bool(PERSON_ACTIONS.search(dtext))
            s_drawn = _swift_drawn_names_from_lines(name, dlines) if (is_swift and not direct_acted) else []
            tsx_text = dtext if (is_tsx and not direct_acted) else None
            drawn_out.append((f"{path}::{name}", direct_acted, s_drawn, tsx_text))

    return unit_defs, unit_hits_out, drawn_out, ts_imports_out, opaque_out, unresolved_out, ib_out


def _swift_grep_chunk(args) -> list[str]:
    root_str, needles, paths = args
    matched: list[str] = []
    join = os.path.join
    for path in paths:
        try:
            with open(join(root_str, path), "rb") as handle:
                raw_b = handle.read()
        except OSError:
            continue
        if any(n in raw_b for n in needles):
            matched.append(path)
    return matched


def _finalize_scan(
    tree: Tree,
    units: dict[str, Unit],
    by_file: dict[str, list[Unit]],
    imports: dict[str, list[tuple[str, str]]],
    presenter_imports: dict[str, list[tuple[str, str, str]]],
    opaque_modules: set[str],
    unresolved_exports: set[str],
    file_sources: dict[str, str],
    bound: int,
    *,
    unit_texts: dict[int, str],
    acted_checked: set[int],
    pre_drawn_swift: dict[int, list[str]] | None = None,
    hydrate_file=None,
    swift_candidates=None,
    init_swift_candidates=None,
) -> list[Unit]:
    gated_checked: set[int] = set()
    drawn_checked: set[int] = set()

    def text_of_unit(unit: Unit) -> str:
        uid_int = id(unit)
        t = unit_texts.get(uid_int)
        if t is None:
            if hydrate_file is not None:
                hydrate_file(unit.path)
            t = unit_texts[uid_int] = "\n".join(unit.lines)
        return t

    def ensure_acted_direct(unit: Unit) -> None:
        uid_int = id(unit)
        if uid_int in acted_checked:
            return
        acted_checked.add(uid_int)
        text = text_of_unit(unit)
        unit.acted = _PERSON_ACTION_STEMS_RE.search(text) is not None and bool(PERSON_ACTIONS.search(text))

    for unit in units.values():
        if unit.hits and outcome_unit(unit):
            unit.hits = []
        if DRAWN_ACTION.match(unit.name):
            ensure_acted_direct(unit)

    tsx_path_of: dict[str, str] = {}
    tsx_action_units: list[Unit] = []
    for unit in units.values():
        if unit.path.endswith(".tsx"):
            stem = unit.path[:-len(".tsx")]
            tsx_path_of[stem] = unit.path
            tsx_path_of.setdefault(stem.rsplit("/index", 1)[0], unit.path)
            if DRAWN_ACTION.match(unit.name):
                tsx_action_units.append(unit)
    acted_by_file: dict[str, set[str]] = {}
    for _round in range(2):
        acted_by_file = {}
        for unit in tsx_action_units:
            if unit.acted:
                acted_by_file.setdefault(unit.path, set()).add(unit.name)
        moved = False
        for unit in tsx_action_units:
            if unit.acted:
                continue
            names = set(acted_by_file.get(unit.path, set())) - {unit.name}
            for local, target in imports.get(unit.path, []):
                if local in acted_by_file.get(tsx_path_of.get(target, ""), set()):
                    names.add(local)
            if names and re.search(r"<(?:%s)\b" % "|".join(sorted(map(re.escape, names))), text_of_unit(unit)):
                unit.acted = True
                moved = True
        if not moved:
            break
    acted_by_file = {}
    for unit in tsx_action_units:
        if unit.acted:
            acted_by_file.setdefault(unit.path, set()).add(unit.name)
    for unit in tsx_action_units:
        if unit.acted:
            continue
        names = set(acted_by_file.get(unit.path, set())) - {unit.name}
        for local, target in imports.get(unit.path, []):
            if local in acted_by_file.get(tsx_path_of.get(target, ""), set()):
                names.add(local)
        if names and re.search(r"<(?:%s)\b" % "|".join(sorted(map(re.escape, names))), text_of_unit(unit)):
            unit.acted = True

    swift_declared: dict[tuple[str, str], dict[str, list[Unit]]] = {}
    swift_action_units: list[Unit] = []
    for unit in units.values():
        if unit.path.endswith(".swift") and unit.name != "<file>" and DRAWN_ACTION.match(unit.name):
            swift_declared.setdefault((unit.surface, unit.name), {}).setdefault(module_of(unit.path), []).append(unit)
            swift_action_units.append(unit)

    def swift_lends(surface: str, name: str, module: str, acted_ids: set[int] | None = None) -> bool:
        modules = swift_declared.get((surface, name))
        if not modules:
            return False
        scope = [modules[module]] if module in modules else list(modules.values())
        if acted_ids is None:
            return all(any(u.acted for u in group) for group in scope)
        return all(any(id(u) in acted_ids for u in group) for group in scope)

    def swift_drawn_names(unit: Unit) -> list[str]:
        if pre_drawn_swift is not None:
            cached = pre_drawn_swift.get(id(unit))
            if cached is not None:
                return cached
        if hydrate_file is not None:
            hydrate_file(unit.path)
        return _swift_drawn_names_from_lines(unit.name, unit.lines)

    swift_action_cands = [
        (u, module_of(u.path), d)
        for u in swift_action_units
        if not u.acted and (d := (pre_drawn_swift.get(id(u)) if pre_drawn_swift is not None else swift_drawn_names(u)))
    ]
    for _round in range(2):
        moved = False
        for unit, module, drawn in swift_action_cands:
            if unit.acted:
                continue
            if any(swift_lends(unit.surface, name, module) for name in drawn):
                unit.acted = True
                moved = True
        if not moved:
            break
    swift_lending_acted = {id(u) for u in swift_action_units if u.acted}
    for unit, module, drawn in swift_action_cands:
        if unit.acted:
            continue
        if any(swift_lends(unit.surface, name, module, swift_lending_acted) for name in drawn):
            unit.acted = True

    def ensure_status(unit: Unit) -> None:
        uid_int = id(unit)
        ensure_acted_direct(unit)
        if not unit.acted and uid_int not in drawn_checked:
            drawn_checked.add(uid_int)
            if unit.path.endswith(".tsx"):
                names = set(acted_by_file.get(unit.path, set())) - {unit.name}
                for local, target in imports.get(unit.path, []):
                    if local in acted_by_file.get(tsx_path_of.get(target, ""), set()):
                        names.add(local)
                if names and re.search(r"<(?:%s)\b" % "|".join(sorted(map(re.escape, names))), text_of_unit(unit)):
                    unit.acted = True
            elif unit.path.endswith(".swift") and unit.name != "<file>":
                drawn = swift_drawn_names(unit)
                if drawn:
                    mod = module_of(unit.path)
                    if any(swift_lends(unit.surface, name, mod, swift_lending_acted) for name in drawn):
                        unit.acted = True
        if uid_int not in gated_checked:
            gated_checked.add(uid_int)
            text = text_of_unit(unit)
            unit.gated = _TIME_GATE_STEMS_RE.search(text) is not None and bool(TIME_GATES.search(text))
            if "useLasting" in text or "useAfterDelay" in text:
                unit.literal_grace = [m.group(0) for m in LITERAL_GRACE.finditer(text)
                                      if int(m.group(2).replace("_", "")) < bound]
            if "seconds" in text or "milliseconds" in text:
                unit.literal_grace += [m.group(0) + ")" for m in SWIFT_LITERAL_GRACE.finditer(text)
                                       if int(m.group(2).replace("_", "")) * (1000 if m.group(1) == "seconds" else 1) < bound]

    for unit in units.values():
        if unit.hits:
            ensure_status(unit)

    if init_swift_candidates is not None:
        init_swift_provs = {
            u.name for u in units.values()
            if u.hits and not u.ok and u.path.endswith(".swift") and is_provider(u)
        }
        if init_swift_provs:
            init_swift_candidates(init_swift_provs)

    propagate(
        units,
        imports,
        _ensure_status=ensure_status,
        _texts=unit_texts,
        _file_sources=file_sources,
        _hydrate_file=hydrate_file,
        _swift_candidates=swift_candidates,
    )
    attribute_presenters(
        units,
        presenter_imports,
        opaque_modules,
        unresolved_exports,
        _ensure_status=ensure_status,
        _hydrate_file=hydrate_file,
    )
    for unit in units.values():
        if unit.hits:
            ensure_status(unit)
    tree.unit_ids = set(units)
    for unit in units.values():
        unit.lines = []
        unit.numbers = []
    return [u for u in units.values() if u.hits and not outcome_unit(u)]


def _scan_parallel(tree: Tree, *, want_input_blocks: bool = False) -> tuple[list[Unit], list[InputBlock] | None]:
    workers = min(os.cpu_count() or 1, 8)
    ctx = multiprocessing.get_context("fork")
    root_str = str(tree.root)
    bound = policy_bound_ms(tree)

    units: dict[str, Unit] = {}
    by_file: dict[str, list[Unit]] = {}
    imports: dict[str, list[tuple[str, str]]] = {}
    presenter_imports: dict[str, list[tuple[str, str, str]]] = {}
    opaque_modules: set[str] = set()
    unresolved_exports: set[str] = set()
    ib_findings: list[InputBlock] = []
    pre_drawn_swift: dict[int, list[str]] = {}
    unit_texts: dict[int, str] = {}
    acted_checked: set[int] = set()

    pool = ctx.Pool(processes=workers)
    try:
        files = tree.files(_pool=pool)
        src_files = [p for p in files if p.endswith(SOURCE_SUFFIXES)]
        keys = connection_keys(tree, files, _pool=pool)
        key_re_quoted, key_re_tsx, other_keys = _compile_key_regex_anchored(keys)

        chunk_size = max(64, (len(src_files) + workers * 4 - 1) // (workers * 4))
        chunks = [
            (root_str, keys, key_re_quoted, key_re_tsx, other_keys, want_input_blocks, src_files[i:i + chunk_size])
            for i in range(0, len(src_files), chunk_size)
        ]
        parts = pool.map(_ccn_scan_chunk, chunks)

        for unit_defs, unit_hits_out, drawn_out, ts_imports_out, opaque_out, unresolved_out, ib_out in parts:
            opaque_modules.update(opaque_out)
            unresolved_exports.update(unresolved_out)
            if want_input_blocks and ib_out:
                ib_findings.extend(ib_out)
            for path, surface, names_order in unit_defs:
                flist: list[Unit] = []
                for name in names_order:
                    uid = f"{path}::{name}"
                    u = Unit(path, name, surface)
                    units[uid] = u
                    flist.append(u)
                by_file[path] = flist
            for uid, hlist in unit_hits_out:
                units[uid].hits.extend(hlist)
            for uid, direct_acted, s_drawn, tsx_text in drawn_out:
                u = units[uid]
                uid_int = id(u)
                acted_checked.add(uid_int)
                u.acted = direct_acted
                if s_drawn:
                    pre_drawn_swift[uid_int] = s_drawn
                if tsx_text is not None:
                    unit_texts[uid_int] = tsx_text
            for path, file_imports, file_pres_imports in ts_imports_out:
                imports[path] = file_imports
                for target, exported, local in file_pres_imports:
                    presenter_imports.setdefault(target, []).append((path, exported, local))

        file_sources: dict[str, str] = {}
        hydrated_files: set[str] = set()

        def hydrate_file(path: str) -> None:
            if path in hydrated_files:
                return
            hydrated_files.add(path)
            source = strip_comments(tree.read(path))
            file_sources[path] = source
            lines = source.split("\n")
            flist = by_file.get(path, ())
            for u in flist:
                u.lines = []
                u.numbers = []
                unit_texts.pop(id(u), None)
            for name, first, last in units_of(path, source, _line_count=len(lines)):
                u = units.get(f"{path}::{name}")
                if u is not None:
                    u.lines.extend(lines[first:last + 1])
                    u.numbers.extend(range(first + 1, last + 2))

        swift_files = [p for p in src_files if p.endswith(".swift")]
        swift_grep_done: set[str] = set()
        swift_files_by_name: dict[str, list[str]] = {}

        def ensure_swift_candidates(provider_names: set[str]) -> None:
            todo = sorted(provider_names - swift_grep_done)
            if not todo or not swift_files:
                return
            swift_grep_done.update(todo)
            needles = tuple(n.encode("utf-8") for n in todo)
            matched_paths: list[str] = []
            if len(swift_files) >= 256 and workers > 1:
                csize = max(64, (len(swift_files) + workers * 4 - 1) // (workers * 4))
                schunks = [(root_str, needles, swift_files[i:i + csize]) for i in range(0, len(swift_files), csize)]
                for part in pool.map(_swift_grep_chunk, schunks):
                    matched_paths.extend(part)
            else:
                matched_paths = _swift_grep_chunk((root_str, needles, swift_files))
            for p in matched_paths:
                hydrate_file(p)
                src_txt = file_sources[p]
                for nm in todo:
                    if nm in src_txt:
                        swift_files_by_name.setdefault(nm, []).append(p)

        result_units = _finalize_scan(
            tree,
            units,
            by_file,
            imports,
            presenter_imports,
            opaque_modules,
            unresolved_exports,
            file_sources,
            bound,
            unit_texts=unit_texts,
            acted_checked=acted_checked,
            pre_drawn_swift=pre_drawn_swift,
            hydrate_file=hydrate_file,
            swift_candidates=lambda nm: (ensure_swift_candidates({nm}), swift_files_by_name.get(nm, ()))[1],
            init_swift_candidates=ensure_swift_candidates,
        )
    finally:
        pool.close()
        pool.join()

    return result_units, (ib_findings if want_input_blocks else None)


def scan(tree: Tree) -> list[Unit]:
    if tree._scan_cache is not None:
        return tree._scan_cache
    files = tree.files()
    is_base_tree = type(tree) is Tree
    src_count = sum(1 for p in files if p.endswith(SOURCE_SUFFIXES))
    if (
        is_base_tree
        and src_count >= 256
        and sys.modules.get(__name__) is not None
        and len(threading.enumerate()) == 1
        and (os.cpu_count() or 1) > 1
    ):
        try:
            result_units, _ = _scan_parallel(tree, want_input_blocks=False)
            return result_units
        except Exception:
            pass
    keys = connection_keys(tree, files)
    bound = policy_bound_ms(tree)
    units: dict[str, Unit] = {}
    by_file: dict[str, list[Unit]] = {}
    imports: dict[str, list[tuple[str, str]]] = {}
    presenter_imports: dict[str, list[tuple[str, str, str]]] = {}
    opaque_modules: set[str] = set()
    unresolved_exports: set[str] = set()
    key_re_quoted, key_re_tsx, other_keys = _compile_key_regex_anchored(keys)

    file_sources: dict[str, str] = {}
    for path in files:
        if not path.endswith(SOURCE_SUFFIXES):
            continue
        surface = surface_of(path)
        if surface is None or (not is_base_tree and SKIP.search(path)):
            continue
        source = strip_comments(tree.read(path))
        file_sources[path] = source
        lines = source.split("\n")
        hit_lines: list[int] = []
        hit_set: set[int] = set()
        if may_say_words(source):
            hit_set.update(_match_line_indices(source, CONNECTION_WORDS))
        is_tsx = path.endswith(".tsx")
        key_re = key_re_tsx if is_tsx else key_re_quoted
        if key_re is not None and ("." in source or "-" in source):
            hit_set.update(_match_line_indices(source, key_re))
        if other_keys:
            matched_other = {k for k in other_keys if k in source}
            if matched_other:
                hit_set.update(_key_line_indices(source, matched_other))
        if hit_set:
            hit_lines = sorted(hit_set)
        if is_tsx or path.endswith(".ts"):
            imports[path] = []
            if "import" in source or "from" in source or "require" in source:
                had_ts_import = False
                for match in TS_IMPORT.finditer(source):
                    had_ts_import = True
                    target = resolve_spec(path, match[2]) if match[2].startswith(".") else None
                    for binding in match[1].split(","):
                        binding = binding.strip()
                        if binding and binding != "type":
                            exported, _, local = binding.partition(" as ")
                            local = local.strip() or exported
                            if target is None:
                                unresolved_exports.add(exported.strip())
                            else:
                                imports[path].append((local, target))
                                if not exported.startswith("type "):
                                    presenter_imports.setdefault(target, []).append((path, exported.strip(), local))
                other_imports = TS_IMPORT.sub("", source) if had_ts_import else source
                for match in _OPAQUE_IMPORT_RE.finditer(other_imports):
                    if match[1].startswith("."):
                        opaque_modules.add(resolve_spec(path, match[1]))
                    else:
                        opaque_modules.add(re.sub(r"\.(tsx?|js)$", "", match[1]).rsplit("/", 1)[-1])
        for name, first, last in units_of(path, source, _line_count=len(lines)):
            uid = f"{path}::{name}"
            if uid not in units:
                unit = Unit(path, name, surface)
                units[uid] = unit
                by_file.setdefault(path, []).append(unit)
            else:
                unit = units[uid]
            body = lines[first:last + 1]
            base = len(unit.lines)
            unit.lines.extend(body)
            unit.numbers.extend(range(first + 1, last + 2))
            if hit_lines:
                lo = bisect.bisect_left(hit_lines, first)
                hi = bisect.bisect_right(hit_lines, last, lo)
                for idx_pos in range(lo, hi):
                    line_idx = hit_lines[idx_pos]
                    offset = line_idx - first
                    line = lines[line_idx]
                    if NOT_UI_LINE.search(line):
                        continue
                    said = [g for m in STRING_LITERAL.finditer(line) for g in m.groups() if g is not None]
                    if is_tsx:
                        said += [m.group(1).strip() for m in JSX_TEXT.finditer(line)]
                    if any(KEY_SHAPE.match(s) and OUTCOME_KEY.search(s) for s in said):
                        continue
                    hit = next((s for s in said if says_connection(s, keys)), None)
                    if hit is not None:
                        unit.hits.append(Hit(line_idx + 1, hit, base + offset, 0, path))

    return _finalize_scan(
        tree,
        units,
        by_file,
        imports,
        presenter_imports,
        opaque_modules,
        unresolved_exports,
        file_sources,
        bound,
        unit_texts={},
        acted_checked=set(),
    )


def outcome_unit(unit: Unit) -> bool:
    return bool(ERROR_TYPE.search(unit.name) or OUTCOME_UNIT.search(unit.name))


# A component named for the action it draws (`ConnectButton`, `RetryAction`, `CardActions`); a component that only
# holds some other click (a disclosure, a row) does not lend it to the words beside it.
DRAWN_ACTION = re.compile(r"[A-Z]\w*(?:Button|Action|Actions)$")


def drawn_actions(units: dict[str, Unit], imports: dict[str, list[tuple[str, str]]]) -> None:
    """A web view that draws a button component (`<ConnectButton onConnect={...} />`, its `<button onClick>` inside)
    carries that action too: the button sits on the same card as the words. The component is named for its action
    (DRAWN_ACTION) and declared in the same file or imported into it; a few hops, so a button wrapping a button counts."""
    acted_by_file: dict[str, set[str]] = {}
    path_of: dict[str, str] = {}  # module path without suffix (and without a trailing /index) -> file
    for unit in units.values():
        if unit.path.endswith(".tsx"):
            stem = unit.path[:-len(".tsx")]
            path_of[stem] = unit.path
            path_of.setdefault(stem.rsplit("/index", 1)[0], unit.path)
    for _round in range(3):
        acted_by_file = {}
        for unit in units.values():
            if unit.acted and unit.path.endswith(".tsx") and DRAWN_ACTION.match(unit.name):
                acted_by_file.setdefault(unit.path, set()).add(unit.name)
        moved = False
        for unit in units.values():
            if unit.acted or not unit.path.endswith(".tsx"):
                continue
            names = set(acted_by_file.get(unit.path, set())) - {unit.name}
            for local, target in imports.get(unit.path, []):
                if local in acted_by_file.get(path_of.get(target, ""), set()):
                    names.add(local)
            if names and re.search(r"<(?:%s)\b" % "|".join(sorted(map(re.escape, names))), "\n".join(unit.lines)):
                unit.acted = True
                moved = True
        if not moved:
            break


# A Swift view composed into the unit (`RetryButton(action: retry)`, `ConnectButton { … }`): a component named for its
# action, called as a value (an initializer or a trailing closure). Not its declaration (`struct RetryButton: View {`,
# `extension RetryButton {`), a return type (`-> RetryButton {`) or a static member (`RetryButton.defaultTitle`).
SWIFT_DRAWN = re.compile(r"(?<![\w.])([A-Z]\w*(?:Button|Action|Actions))\s*(?:\(|\{)")
SWIFT_DECLARES = re.compile(r"(?:\b(?:struct|class|enum|actor|extension|protocol|typealias|func|case)\s+|->\s*)$")


def swift_drawn_actions(units: dict[str, Unit]) -> None:
    """A Swift view that composes an action view (`RetryButton(action: retry)` beside its failure copy) carries that
    action, as drawn_actions does for a web `<RetryButton>`. The component is named for its action (DRAWN_ACTION) and
    declared in the tree on the same surface with an action of its own (its `Button {`): the same module's
    declaration if it has one, else every declaration of that name on the surface. One declared out of sight (a
    system or kit view) or one that draws no action lends nothing; a few hops, so a button wrapping a button counts."""
    declared: dict[tuple[str, str], dict[str, list[Unit]]] = {}  # (surface, name) -> module -> its units
    swift = [u for u in units.values() if u.path.endswith(".swift") and u.name != "<file>"]
    for unit in swift:
        declared.setdefault((unit.surface, unit.name), {}).setdefault(module_of(unit.path), []).append(unit)

    def lends(surface: str, name: str, module: str) -> bool:
        modules = declared.get((surface, name))
        if not modules:
            return False
        scope = [modules[module]] if module in modules else list(modules.values())
        return all(any(u.acted for u in group) for group in scope)

    candidates: list[tuple[Unit, str, list[str]]] = []
    for unit in swift:
        if unit.acted:
            continue
        drawn: list[str] = []
        for line in unit.lines:
            if "Button" not in line and "Action" not in line:
                continue
            for m in SWIFT_DRAWN.finditer(line):
                name = m[1]
                if name != unit.name and DRAWN_ACTION.match(name) and not SWIFT_DECLARES.search(line[:m.start()]):
                    drawn.append(name)
        if drawn:
            candidates.append((unit, module_of(unit.path), drawn))

    for _round in range(3):
        moved = False
        for unit, module, drawn in candidates:
            if unit.acted:
                continue
            if any(lends(unit.surface, name, module) for name in drawn):
                unit.acted = True
                moved = True
        if not moved:
            break


def propagate(
    units: dict[str, Unit],
    imports: dict[str, list[tuple[str, str]]],
    *,
    _ensure_status=None,
    _texts=None,
    _file_sources=None,
    _hydrate_file=None,
    _swift_candidates=None,
) -> None:
    """Move a provider's unbounded hits to the units that draw them, up to a few hops. A provider with a bound or an
    action keeps its hits (it passes). A map or strings member no unit draws, or a word set read only to drop what it
    names, shows nothing and is dropped; a helper
    function no unit is seen to call keeps its hits (a call the scan cannot follow must not hide it)."""
    by_file: dict[str, list[Unit]] = {}
    for unit in units.values():
        by_file.setdefault(unit.path, []).append(unit)
    swift_units = [u for u in units.values() if u.path.endswith(".swift")]
    swift_by_module: dict[str, list[Unit]] = {}
    for u in swift_units:
        swift_by_module.setdefault(module_of(u.path), []).append(u)
    swift_file_sources = (
        tuple((p, src) for p, src in _file_sources.items() if p.endswith(".swift"))
        if (_file_sources is not None and _swift_candidates is None)
        else None
    )
    importers_by_target_local: dict[tuple[str, str], list[str]] = {}
    for imp_path, bindings in imports.items():
        seen_pairs: set[tuple[str, str]] = set()
        for local, target in bindings:
            pair = (target, local)
            if pair not in seen_pairs:
                seen_pairs.add(pair)
                importers_by_target_local.setdefault(pair, []).append(imp_path)

    texts: dict[int, str] = _texts if _texts is not None else {}

    def text_of(u: Unit) -> str:
        t = texts.get(id(u))
        if t is None:
            if _hydrate_file is not None:
                _hydrate_file(u.path)
            t = texts[id(u)] = "\n".join(u.lines)
        return t

    for _round in range(4):
        moved = False
        for unit in list(units.values()):
            if not unit.hits or unit.ok or not is_provider(unit):
                continue
            if _hydrate_file is not None:
                _hydrate_file(unit.path)
            members = {member_at(unit, h.index) for h in unit.hits}
            helper = None in members and not all(h.table for h in unit.hits)
            if min(h.hops for h in unit.hits) >= (1 if helper else 2):
                continue
            name = re.escape(unit.name)
            if None in members:
                use = re.compile(rf"\b{name}\b")
            else:
                alts = "|".join(sorted(re.escape(m) for m in members if m))
                use = re.compile(rf"\b{name}\s*(?:\.\s*(?P<m>{alts})\b|\[)" if not unit.path.endswith(".swift")
                                 else rf"\b{name}\.(?P<m>{alts})\b")
            instance = (re.compile(rf"\b(?:\w*[sS]trings|\w*[tT]ext|\w*[cC]opy|\w*[wW]ords|l10n)\.(?P<m>{alts})\b")
                        if unit.path.endswith(".swift") and None not in members
                        else None)
            named = re.compile(rf"\b{name}\b")
            if unit.path.endswith(".swift"):
                module = module_of(unit.path)
                if _swift_candidates is not None:
                    cand_paths = _swift_candidates(unit.name)
                    if "/Sources/" in module:
                        pool = [u for p in cand_paths if module_of(p) == module for u in by_file.get(p, ()) if u is not unit]
                    else:
                        pool = [u for p in cand_paths if p.startswith(module) for u in by_file.get(p, ()) if u is not unit]
                    if not any(unit.name in text_of(u) and use.search(text_of(u)) for u in pool):
                        pool = [u for p in cand_paths for u in by_file.get(p, ()) if u is not unit]
                else:
                    if "/Sources/" in module:
                        pool = [u for u in swift_by_module.get(module, ()) if u is not unit]
                    else:
                        pool = [u for u in swift_units if u is not unit and u.path.startswith(module)]
                    if not any(
                        (_file_sources is None or unit.name in _file_sources.get(u.path, unit.name))
                        and unit.name in text_of(u)
                        and use.search(text_of(u))
                        for u in pool
                    ):
                        if swift_file_sources is not None:
                            pool = [
                                u
                                for p, src in swift_file_sources
                                if unit.name in src
                                for u in by_file.get(p, ())
                                if u is not unit
                            ]
                        else:
                            pool = [u for u in swift_units if u is not unit]
            else:
                stem = re.sub(r"\.(tsx?)$", "", unit.path)
                index_stem = stem.rsplit("/index", 1)[0]
                pool = [u for u in by_file.get(unit.path, []) if u is not unit]
                seen_imp: set[str] = {unit.path}
                for target_key in (stem, index_stem):
                    for imp_path in importers_by_target_local.get((target_key, unit.name), ()):
                        if imp_path not in seen_imp:
                            seen_imp.add(imp_path)
                            if _hydrate_file is not None:
                                _hydrate_file(imp_path)
                            pool.extend(by_file.get(imp_path, ()))
            drop = re.compile(rf"\b{name}\.has\([^()]*(?:\([^()]*\)[^()]*)*\)\s*\)\s*(?:\{{\s*)?(?:return|continue)\b")
            consumers = []
            dropped = False
            for other in pool:
                if other.name == "<file>":
                    continue
                if _file_sources is not None and unit.name not in _file_sources.get(other.path, unit.name):
                    continue
                if unit.name not in text_of(other):
                    continue
                by_value = instance is not None and bool(named.search(text_of(other)))
                for i, line in enumerate(other.lines):
                    m = use.search(line) or (instance.search(line) if by_value else None)
                    if m and drop.search(line) and not use.search(drop.sub("", line)):
                        dropped = True
                        continue
                    if m:
                        member = m.groupdict().get("m")
                        said = next((h for h in unit.hits if member_at(unit, h.index) == member), unit.hits[0])
                        consumers.append((other, i, said))
                        break
            if not consumers:
                if dropped or (None not in members and not unit.path.endswith(".swift")):
                    unit.hits = []
                    moved = True
                continue
            for other, i, said in consumers:
                hops = min(h.hops for h in unit.hits) + 1
                other.hits.append(Hit(other.numbers[i], f"{unit.name}: {said.text}", i, hops, said.origin,
                                      None not in members))
                if _ensure_status is not None:
                    _ensure_status(other)
            unit.hits = []
            moved = True
        if not moved:
            break


# Inline text can share its containing row's action. A notice, alert, live region or stateful view
# owns its own connection state even when a larger page also contains a button.
INLINE_TAGS = {"span", "small", "strong", "em", "b", "i"}
OPEN_TAG = re.compile(r"<([A-Za-z][\w.:-]*)(?=[\s/>])")
RETURN_TAG = re.compile(r"(?:\breturn|=>)\s*\(?\s*<([A-Za-z]\w*)(?=[\s/>])")


def inline_presenter(unit: Unit) -> bool:
    if not unit.path.endswith(".tsx") or not unit.name[:1].isupper() or unit.literal_grace:
        return False
    body = "\n".join(unit.lines)
    if not RETURN_TAG.search(body) or re.search(r"""\baria-live\s*=|\brole\s*=|\buse(?!\w*Strings\b|T\b)\w+\(""", body):
        return False
    tags = set(OPEN_TAG.findall(body))
    # A pure forwarding wrapper may render the very child from which it just received the hit.
    children = {hit.text.split(": ", 1)[0] for hit in unit.hits if hit.hops}
    return tags <= INLINE_TAGS | children


# A row that draws its caller's controls (`{children}`) beside a state its caller sets by prop (`ModelRow`'s spinner
# label while `loading`) holds no state of its own: each mount composing those controls owns the state. A live region,
# an alert or a component with its own hooks keeps its finding.
CHILDREN_SLOT = re.compile(r"\{\s*children\s*\}")
LIVE_ROLE = re.compile(r"""\baria-live\s*=|\brole\s*=\s*\{?\s*["'](?:status|alert|log)["']""")


def slot_presenter(unit: Unit) -> bool:
    if not unit.path.endswith(".tsx") or not unit.name[:1].isupper() or unit.literal_grace:
        return False
    body = "\n".join(unit.lines)
    return bool(RETURN_TAG.search(body) and CHILDREN_SLOT.search(body) and not LIVE_ROLE.search(body)
                and not re.search(r"\buse(?!\w*Strings\b|T\b)\w+\(", body))


def attribute_presenters(units: dict[str, Unit], imports: dict[str, list[tuple[str, str, str]]],
                         opaque_modules: set[str], unresolved_exports: set[str], *, _ensure_status=None,
                         _hydrate_file=None) -> None:
    """Follow known JSX mounts of passive inline copy to each drawing. A value use, orphan,
    recursive mount or unresolved import keeps the leaf finding. A slot such as pill={<Pill />}
    belongs to the caller composing that card and its controls."""
    by_file: dict[str, list[Unit]] = {}
    for unit in units.values():
        by_file.setdefault(unit.path, []).append(unit)
    for _ in range(4):  # same bounded depth as copy propagation; longer chains retain a finding
        moved = False
        for unit in units.values():
            if unit.ok or max(h.hops for h in unit.hits) >= 4:
                continue
            if _hydrate_file is not None:
                _hydrate_file(unit.path)
            if not (inline_presenter(unit) or slot_presenter(unit)):
                continue
            stem = unit.path[:-len(".tsx")]
            targets = {stem, stem.removesuffix("/index")}
            if unit.name in unresolved_exports or any(
                target in opaque_modules or target.rsplit("/", 1)[-1] in opaque_modules for target in targets
            ):
                continue
            bindings = {(unit.path, unit.name)}
            bindings.update((path, local) for target in targets for path, exported, local in imports.get(target, ())
                            if exported == unit.name)
            consumers: dict[tuple[str, str], tuple[Unit, int, str]] = {}
            unresolved = False
            for path, local in sorted(bindings):
                if _hydrate_file is not None:
                    _hydrate_file(path)
                name = re.escape(local)
                reference = re.compile(rf"(?P<tag></?)?\b{name}\b")
                for other in by_file.get(path, []):
                    lines = other.lines
                    if other.name == "<file>":
                        lines = TS_IMPORT.sub(lambda m: "\n" * m[0].count("\n"), "\n".join(lines)).split("\n")
                    for index, line in enumerate(lines):
                        if other is unit and index == 0:
                            # The declaration introduces this name; retain recursive uses on the very same line.
                            line = re.sub(rf"\b(function|const|let)\s+{name}\b", "", line, count=1)
                        for ref in reference.finditer(line):
                            quoted = any(s.start() <= ref.start() < s.end() for s in STRING_LITERAL.finditer(line))
                            mounted = (not quoted and ref["tag"] == "<"
                                       and re.match(r"(?:\s|/?>|$)", line[ref.end():]))
                            if mounted and other is not unit and other.name != "<file>":
                                consumers.setdefault((other.id, local), (other, index, local))
                            elif ref["tag"] != "</":
                                unresolved = True
            if consumers and not unresolved:
                for other, index, local in consumers.values():
                    for hit in unit.hits:
                        other.hits.append(Hit(other.numbers[index], f"{local}: {hit.text}", index,
                                              hit.hops + 1, hit.origin))
                    if _ensure_status is not None:
                        _ensure_status(other)
                unit.hits = []
                moved = True
        if not moved:
            break


def read_allowlist(text: str) -> dict[str, tuple[str, str, str]]:
    rows: dict[str, tuple[str, str, str]] = {}
    for line in text.split("\n"):
        if not line.strip() or line.startswith("#"):
            continue
        cells = line.split("\t")
        if len(cells) != 4 or not all(c.strip() for c in cells):
            raise ValueError(f"{ALLOWLIST}: a row needs unit, surface, owner and reason, tab-separated: {line!r}")
        rows[cells[0]] = (cells[1], cells[2], cells[3])
    return rows


def write_allowlist(path: Path, rows: dict[str, tuple[str, str, str]]) -> None:
    body = "".join(f"{unit}\t{s}\t{o}\t{r}\n" for unit, (s, o, r) in sorted(rows.items(), key=lambda kv: (kv[1][0], kv[0])))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(ALLOWLIST_HEADER + body, encoding="utf-8")


class BaseUnreadable(Exception):
    """--base names a revision git cannot read: the ratchet cannot judge, so the check refuses."""


def git(root: Path, *args: str) -> subprocess.CompletedProcess[bytes]:
    try:
        return subprocess.run(["git", "-C", str(root), *args], capture_output=True)
    except OSError as error:
        raise BaseUnreadable(f"git did not run: {error}") from error


def base_allowlist(root: Path, rev: str) -> dict[str, tuple[str, str, str]] | None:
    """The list at REV; None only when REV resolves and has no list (the change that adds it)."""
    if git(root, "rev-parse", "--verify", "--quiet", f"{rev}^{{commit}}").returncode != 0:
        raise BaseUnreadable(f"--base {rev} does not resolve to a commit (fetch it, or a deeper checkout)")
    if git(root, "cat-file", "-e", f"{rev}:{ALLOWLIST}").returncode != 0:
        return None
    proc = git(root, "show", f"{rev}:{ALLOWLIST}")
    if proc.returncode != 0:
        raise BaseUnreadable(f"could not read {ALLOWLIST} at {rev}")
    return read_allowlist(proc.stdout.decode("utf-8", errors="replace"))


def check(root: Path, base: str | None, *, list_all: bool = False, out=sys.stdout, tree: Tree | None = None) -> int:
    tree = tree if tree is not None else Tree(root)
    units = scan(tree)
    if tree.missing:
        print(f"connection notices: cannot judge this tree: {len(tree.missing)} tracked file(s) are not on disk "
              f"(a sparse or partial checkout?), e.g. {', '.join(tree.missing[:3])}; run it in a full checkout",
              file=out)
        return 2
    path = root / ALLOWLIST
    allow = read_allowlist(path.read_text(encoding="utf-8", errors="replace")) if path.exists() else {}
    offenders = {u.id: u for u in units if not u.ok}
    unit_ids = tree.unit_ids
    problems: list[str] = bound_drift(tree)
    # Every unlisted offender is judged on every run, whatever file the change touched: whether a unit offends also
    # depends on files it does not live in (a strings map, a string table, the last in-module user of a Swift strings
    # type), so judging only touched files let an offender in that a later full run then failed on. The base passes
    # a full run, so no change pays for another's debt. --base adds the ratchet on the list's rows.
    try:
        before = base_allowlist(root, base) if base is not None else None
    except BaseUnreadable as error:
        print(f"connection notices: cannot judge the change: {error}", file=out)
        return 2
    unlisted = set(before) - set(allow) if before is not None else set()
    for uid, unit in sorted(offenders.items()):
        if uid in allow:
            continue
        first = unit.hits[0]
        why = (f"a literal grace under the bound ({', '.join(unit.literal_grace)}); name CONNECTION_QUIET_MS"
               if unit.literal_grace else "no action and no time bound")
        problems.append(f"{unit.path}:{first.line}: {unit.name} shows a connection state ({first.text!r}) with {why}")
    for uid in sorted(allow):
        if uid not in offenders:  # every run: the list never holds a fixed unit, whatever file fixed it
            problems.append(f"{ALLOWLIST}: stale row {uid}: it no longer shows an unbounded connection state; "
                            "remove the row in this change")
    if before is not None:
        # A row whose unit moved (same name and surface, another file, and the old unit no longer exists) is the
        # same debt, not a new one; each removed row covers one move. The surface comes from the paths, never from
        # the row's text, which the change writes.
        def move_key(uid: str) -> tuple[str, str | None]:
            path, name = uid.split("::", 1)
            return name, surface_of(path)
        gone = sorted((move_key(uid) for uid in unlisted if uid not in unit_ids), key=str)
        for uid in sorted(set(allow) - set(before)):
            key = move_key(uid)
            if key in gone:
                gone.remove(key)
                continue
            problems.append(f"{ALLOWLIST}: new row {uid}: the list only shrinks; give the state a bound "
                            "(CONNECTION_QUIET_MS) or one action instead")
    if list_all:
        for unit in sorted(units, key=lambda u: u.id):
            state = "action" if unit.acted else "bound" if unit.gated and not unit.literal_grace else (
                "listed" if unit.id in allow else "OFFENDER")
            for hit in unit.hits:
                print(f"{state}\t{unit.surface}\t{unit.path}:{hit.line}\t{unit.name}\t{hit.text}", file=out)
    for line in problems:
        print(line, file=out)
    if problems:
        print(f"connection notices: {len(problems)} finding(s). A connection state the person can do nothing about "
              "waits CONNECTION_QUIET_MS (useLasting / NoticeTiming.connectionQuiet) or carries one action; see "
              "cmuxterm-hq docs/handbook/connection-state-with-no-action-or-bound.md", file=out)
        return 1
    per = {}
    for uid in allow:
        per[allow[uid][0]] = per.get(allow[uid][0], 0) + 1
    print(f"connection notices: ok ({len(units)} units say a connection state; {len(allow)} listed: "
          + ", ".join(f"{k} {v}" for k, v in sorted(per.items())) + ")", file=out)
    return 0


# ---- Input blocked while connecting (report only) ----
# Leo, 2026-11-24, back in the iOS app after minutes in another app: "the reattaching dot, dot, dot type thing. ...
# the entire thing is somehow grayed out and I can't interact with anything at all." The same class as above, one
# step worse: the screen does not only say a connection state, it takes the person's input away (disabled, no hit
# testing, dimmed or grayed) until the link is back. This pass reports each place a control or a screen is disabled
# or dimmed on a connection condition. It reports; it does not fail a run (making it blocking is its own PR).
# A finding is fixed when input is accepted while the link comes back (queued or sent when it is up) and the screen
# stays as drawn; one that must stay (a send that cannot be queued) says why with an action.

# A condition about the link: an identifier or a state tag that names connecting, reconnecting, reattaching,
# handshaking, restoring, resuming, offline or disconnected, or the link's own state.
LINK_CONDITION = re.compile(
    r"(?i)(?<!\w)(?!can(?:dis)?connect|connector|(?-i:on[A-Z]))"
    r"\w*(?:connect|reattach|attaching|handshak|offline|resuming|linkstate|linkup|linkdown|linkislive|islinklive"
    r"|transportstate|socketstate|isreachable|unreachable|isattached)\w*"
    r"|\b(?:hub|link|relay|transport|socket|connection|session)\??\.(?:isReady|isLive|isAttached|ready|live)\b"
    r"|\bisLive\b"
)
# What takes input away or grays a view out, by language.
SWIFT_BLOCKS = re.compile(
    r"\.(?P<kind>disabled|allowsHitTesting|opacity|grayscale|saturation|redacted|blur)\s*\("
    r"|\b(?P<prop>isUserInteractionEnabled|isEnabled|alpha)\s*(?:=(?!=)|:\s)"
)
WEB_BLOCKS = re.compile(
    r"\b(?P<kind>disabled|aria-disabled|inert|readOnly|aria-busy)\s*=\s*\{"
    r"|\b(?P<prop>disabled|pointerEvents|opacity)\s*:\s*(?!\s*(?:boolean|number|string)\b)"
    r"|(?P<cls>pointer-events-none|opacity-\d+|grayscale|is-dimmed|dimmed|is-disabled)\b"
)
# A derived name that is a yes-or-no: a Bool, a comparison, a negation or a logic operator.
BOOLEAN_SHAPE = re.compile(r":\s*Bool\b|[!=]==?|!(?!=)\w|&&|\|\|")
# A dimming value: an opacity strictly between 0 and 1 (`0.6`, `.5`), not a show-or-hide toggle.
PARTIAL_OPACITY = re.compile(r"(?<![\w.])0?\.[0-9]*[1-9]")
# A Swift or TS name the unit derives from the link (`var inputBlocked: Bool { link != .live }`), one hop.
DERIVED = re.compile(r"\b(?:var|let|const)\s+(\w+)\b[^=\n{]*?(?:=(?!=)|\{)(.*)$")


@dataclass
class InputBlock:
    surface: str
    path: str
    line: int
    unit: str
    kind: str
    code: str


def _span(lines: list[str], i: int, start: int) -> str:
    """The modifier's text from START to its closing bracket, at most four lines on."""
    text = lines[i][start:]
    depth = 0
    out = []
    for n in range(i, min(i + 4, len(lines))):
        chunk = text if n == i else lines[n]
        for ch in chunk:
            out.append(ch)
            if ch in "({[":
                depth += 1
            elif ch in ")}]":
                depth -= 1
                if depth <= 0:
                    return "".join(out)
        out.append(" ")
        if depth <= 0 and n == i and not chunk.rstrip().endswith(("(", "{", "[", "?", ":", "&&", "||")):
            return "".join(out)
    return "".join(out)


def _argument(text: str) -> str:
    """A labelled value (`isEnabled: x, …`, `disabled: x,`) up to its own end: the first comma or closing bracket
    outside brackets of its own."""
    depth = 0
    for n, ch in enumerate(text):
        if ch in "({[":
            depth += 1
        elif ch in ")}]":
            if depth == 0:
                return text[:n]
            depth -= 1
        elif ch in ",;" and depth == 0:
            return text[:n]
    return text


_SWIFT_BLOCK_TOKS = (
    ".disabled", ".allowsHitTesting", ".opacity", ".grayscale", ".saturation",
    ".redacted", ".blur", "isUserInteractionEnabled", "isEnabled", "alpha",
)
_WEB_BLOCK_TOKS = (
    "disabled", "inert", "readOnly", "aria-busy", "pointerEvents",
    "opacity", "pointer-events-none", "grayscale", "dimmed",
)
_LINK_COND_TOKS = (
    "connect", "attach", "handshak", "offline", "resuming", "link",
    "transportstate", "socketstate", "reach", "ready", "live",
)
# Zero-lookbehind, zero-backtracking superset of LINK_CONDITION for fast whole-file gating.
_LINK_FAST = re.compile(
    r"(?i)connect|reattach|attaching|handshak|offline|resuming|linkstate|linkup|linkdown|linkislive|islinklive"
    r"|transportstate|socketstate|isreachable|unreachable|isattached"
    r"|\.(?:isReady|isLive|isAttached|ready|live)\b|\bisLive\b"
)


def _input_blocks_for_file(
    path: str,
    surface: str,
    raw: str,
    *,
    stripped: str | None = None,
    lines: list[str] | None = None,
    spans: list[tuple[str, int, int]] | None = None,
) -> list[InputBlock]:
    swift = path.endswith(".swift")
    toks = _SWIFT_BLOCK_TOKS if swift else _WEB_BLOCK_TOKS
    blocks = SWIFT_BLOCKS if swift else WEB_BLOCKS
    if stripped is None:
        if not any(tok in raw for tok in toks):
            return []
        if not blocks.search(raw) or not _LINK_FAST.search(raw):
            return []
        stripped = strip_comments(raw)
    else:
        if not any(tok in stripped for tok in toks):
            return []
    if not blocks.search(stripped) or not _LINK_FAST.search(stripped):
        return []
    block_lines = sorted(_match_line_indices(stripped, blocks))
    if not block_lines:
        return []
    if lines is None:
        lines = stripped.split("\n")
    if spans is None:
        spans = units_of(path, stripped, _line_count=len(lines))
    found: list[InputBlock] = []
    for name, first, last in spans:
        lo = bisect.bisect_left(block_lines, first)
        hi = bisect.bisect_right(block_lines, last, lo)
        if lo == hi:
            continue
        cand_offsets = [
            block_lines[pos] - first
            for pos in range(lo, hi)
            if not NOT_UI_LINE.search(lines[block_lines[pos]])
        ]
        if not cand_offsets:
            continue
        body = lines[first:last + 1]
        decls: list[tuple[str, str]] = []
        for i, line in enumerate(body):
            if "var" not in line and "let" not in line and "const" not in line:
                continue
            m = DERIVED.search(line)
            if not m or not BOOLEAN_SHAPE.search(m.group(0)):
                continue
            rest = m.group(2) + " " + (body[i + 1] if i + 1 < len(body) and len(m.group(2).strip()) < 3 else "")
            decls.append((m.group(1), rest))
        derived: set[str] = set()
        for _round in range(2):
            for dname, rest in decls:
                if dname not in derived and (
                    LINK_CONDITION.search(rest)
                    or any(re.search(rf"\b{re.escape(d)}\b", rest) for d in derived)
                ):
                    derived.add(dname)
        derived_re = re.compile(r"\b(" + "|".join(map(re.escape, sorted(derived))) + r")\b") if derived else None
        for i in cand_offsets:
            line = body[i]
            for m in blocks.finditer(line):
                kind = m.group("kind") or m.group("prop") or m.groupdict().get("cls") or ""
                text = line if m.groupdict().get("cls") else _span(body, i, m.start())
                if m.group("prop"):
                    text = _argument(text)
                if m.groupdict().get("cls"):
                    text = line
                if kind in ("opacity", "alpha") and not PARTIAL_OPACITY.search(text):
                    continue
                if LINK_CONDITION.search(text) or (derived_re is not None and derived_re.search(text)):
                    found.append(InputBlock(surface, path, first + i + 1, name, kind,
                                            re.sub(r"\s+", " ", text.strip())[:160]))
                    break
    return found


def _input_blocks_chunk(args: tuple[str, list[str]]) -> list[InputBlock]:
    root_str, paths = args
    found: list[InputBlock] = []
    join = os.path.join
    for path in paths:
        surface = surface_of(path)
        if surface is None:
            continue
        with open(join(root_str, path), "rb") as handle:
            raw = handle.read().decode("utf-8", errors="replace")
        if "\r" in raw:
            raw = raw.replace("\r\n", "\n").replace("\r", "\n")
        hits = _input_blocks_for_file(path, surface, raw)
        if hits:
            found.extend(hits)
    return found


def input_blocks(tree: Tree) -> list[InputBlock]:
    """Every place a view's input is taken away or the view is grayed out on a link condition."""
    if tree._input_blocks_cache is not None:
        return tree._input_blocks_cache
    files = tree.files()
    is_base_tree = type(tree) is Tree
    src_files = [
        p for p in files
        if p.endswith(SOURCE_SUFFIXES)
        and surface_of(p) is not None
        and (is_base_tree or not SKIP.search(p))
    ]
    if (
        is_base_tree
        and len(src_files) >= 256
        and sys.modules.get(__name__) is not None
        and len(threading.enumerate()) == 1
    ):
        workers = min(os.cpu_count() or 1, 8)
        if workers > 1:
            try:
                ctx = multiprocessing.get_context("fork")
                chunk_size = max(64, (len(src_files) + workers * 4 - 1) // (workers * 4))
                chunks = [(str(tree.root), src_files[i:i + chunk_size]) for i in range(0, len(src_files), chunk_size)]
                found: list[InputBlock] = []
                with ctx.Pool(processes=workers) as pool:
                    for part in pool.map(_input_blocks_chunk, chunks):
                        found.extend(part)
                return found
            except Exception:
                pass
    found = []
    for path in src_files:
        surface = surface_of(path)
        if surface is None:
            continue
        hits = _input_blocks_for_file(path, surface, tree.read(path))
        if hits:
            found.extend(hits)
    return found


def report_input_blocks(root: Path, *, as_json: bool = False, out=sys.stdout, tree: Tree | None = None) -> int:
    tree = tree if tree is not None else Tree(root)
    found = input_blocks(tree)
    if as_json:
        print(json.dumps({"schema": "cmux.input-blocked-while-connecting.v1", "missing": len(tree.missing),
                          "findings": [f.__dict__ for f in found]}, indent=2), file=out)
        return 0
    for f in found:
        print(f"{f.surface}\t{f.path}:{f.line}\t{f.unit}\t{f.kind}\t{f.code}", file=out)
    per: dict[str, int] = {}
    for f in found:
        per[f.surface] = per.get(f.surface, 0) + 1
    note = f"; {len(tree.missing)} tracked file(s) not on disk, unread" if tree.missing else ""
    print(f"input blocked while connecting: {len(found)} place(s) ("
          + (", ".join(f"{k} {v}" for k, v in sorted(per.items())) or "none") + f"){note}. A report, not a failing "
          "check: see cmuxterm-hq docs/handbook/connection-state-with-no-action-or-bound.md", file=out)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--base", help="a revision whose allowlist this one may only shrink from (HEAD^1 on a PR)")
    parser.add_argument("--list", action="store_true", help="print every unit that says a connection state")
    parser.add_argument("--write-allowlist", action="store_true",
                        help="drop rows that are fixed; with --seed, list every offender (the first list only)")
    parser.add_argument("--seed", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--input-block", action="store_true",
                        help="report each view disabled or dimmed while the link connects (exits 0: a report)")
    parser.add_argument("--with-input-block", action="store_true",
                        help="run the non-blocking --input-block report before the check, sharing one tree read")
    parser.add_argument("--json", action="store_true", help="with --input-block, the findings as JSON")
    args = parser.parse_args(argv)
    if args.input_block:
        return report_input_blocks(args.root, as_json=args.json)
    if args.write_allowlist:
        path = args.root / ALLOWLIST
        allow = read_allowlist(path.read_text(encoding="utf-8")) if path.exists() else {}
        offenders = {u.id: u for u in scan(Tree(args.root)) if not u.ok}
        rows = {uid: row for uid, row in allow.items() if uid in offenders}
        if args.seed:
            for uid, unit in offenders.items():
                rows.setdefault(uid, (unit.surface, "unowned", f"says {unit.hits[0].text!r} with no bound or action"))
        write_allowlist(path, rows)
        print(f"wrote {len(rows)} rows to {ALLOWLIST}")
        return 0
    shared = Tree(args.root)
    if args.with_input_block:
        if (
            sys.modules.get(__name__) is not None
            and len(threading.enumerate()) == 1
            and (os.cpu_count() or 1) > 1
        ):
            try:
                units_res, ib_res = _scan_parallel(shared, want_input_blocks=True)
                shared._scan_cache = units_res
                shared._input_blocks_cache = ib_res
            except Exception:
                pass
        try:
            rc = report_input_blocks(args.root, tree=shared)
            if rc != 0:
                print(f"input-block report did not run (exit {rc})")
        except Exception:
            print("input-block report did not run (exit 1)")
    return check(args.root, args.base, list_all=args.list, tree=shared)


if __name__ == "__main__":
    sys.exit(main())
