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
_WORD_STEMS_OR_U_B_RE = re.compile(rb"\\u|" + b"|".join(re.escape(s) for s in _WORD_STEMS_B), re.I)
_TSX_DRAWN_TAG_RE = re.compile(r"<([A-Z]\w*(?:Button|Action|Actions))\b")
_SWIFT_PROVIDER_REF_RE = re.compile(r"\b\w*(?:Strings|Text|Copy|Words|Labels?|L10n|Phrases)\b")
_SWIFT_BLOCKS_PRE = re.compile(
    r"disabled|allowsHitTesting|opacity|grayscale|saturation|redacted|blur|isUserInteractionEnabled|isEnabled|alpha"
)
_WEB_BLOCKS_PRE = re.compile(
    r"disabled|inert|readOnly|aria-busy|pointerEvents|opacity|pointer-events-none|grayscale|dimmed"
)
_LINK_COND_PRE = re.compile(
    r"(?i)connect|reattach|attaching|handshak|offline|resuming|linkstate|linkup|linkdown|linkislive|islinklive"
    r"|transportstate|socketstate|isreachable|unreachable|isattached|isready|islive|\.ready|\.live"
)


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _can_fork_pool(n_items: int, min_items: int, fn) -> int:
    if n_items < min_items or sys.platform == "win32" or threading.active_count() != 1:
        return 0
    if getattr(sys.modules.get(__name__), fn.__name__, None) is not fn:
        return 0
    workers = min(_usable_cpus(), 8)
    if workers < 2:
        return 0
    try:
        multiprocessing.get_context("fork")
    except ValueError:
        return 0
    return workers


def _map_fork_pool(fn, items: list, workers: int, chunks_per_worker: int = 4) -> list:
    chunk_size = max(1, (len(items) + workers * chunks_per_worker - 1) // (workers * chunks_per_worker))
    chunks = [items[i:i + chunk_size] for i in range(0, len(items), chunk_size)]
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        out = pool.map(fn, chunks)
        pool.close()
        pool.join()
        return out
    except BaseException:
        pool.terminate()
        pool.join()
        raise


_POOL_ROOT_STR = ""
_POOL_KEYS: set[str] = set()
_POOL_KEY_RE: re.Pattern[str] | None = None
_POOL_OTHER_KEYS: tuple[str, ...] = ()
_POOL_WITH_INPUT_BLOCK = False


def _stat_files_chunk(paths: list[str]) -> tuple[list[str], list[str]]:
    root_str = _POOL_ROOT_STR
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


def _scan_xcstrings_chunk(paths: list[str]) -> set[str]:
    root_str = _POOL_ROOT_STR
    join = os.path.join
    stem_re = _WORD_STEMS_OR_U_B_RE
    keys: set[str] = set()
    for path in paths:
        try:
            with open(join(root_str, path), "rb") as handle:
                raw_b = handle.read()
            if stem_re.search(raw_b) is None:
                continue
            table = json.loads(raw_b.decode("utf-8", errors="replace"))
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
        self._prefetched_input_blocks: list[InputBlock] | None = None
        self._prefetched_scan: tuple[list[Unit], set[str]] | None = None

    def files(self) -> list[str]:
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
            names = [str(p.relative_to(self.root)) for pre in prefixes for p in (self.root / pre).rglob("*")
                     if p.is_file()]
        checked = [n for n in names if is_checked_file(n)]
        root_str = str(self.root)
        missing: list[str] = []
        present: list[str] = []
        workers = _can_fork_pool(len(checked), 1024, _stat_files_chunk) if type(self) is Tree else 0
        if workers:
            global _POOL_ROOT_STR
            _POOL_ROOT_STR = root_str
            try:
                for p_chunk, m_chunk in _map_fork_pool(_stat_files_chunk, checked, workers):
                    present.extend(p_chunk)
                    missing.extend(m_chunk)
            except (OSError, ValueError):
                present.clear()
                missing.clear()
                workers = 0
        if not workers:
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


def connection_keys(tree: Tree, files: list[str]) -> set[str]:
    """Every string-table key whose English value says a connection state."""
    keys: set[str] = set()
    fast_tree = type(tree) is Tree
    root_str = str(tree.root) if fast_tree else ""
    xc_uncached: list[str] = []
    xc_other: list[str] = []
    for path in files:
        if not path.endswith(STRING_TABLE_SUFFIX):
            continue
        if fast_tree and path not in tree._text_cache:
            xc_uncached.append(path)
        else:
            xc_other.append(path)
    if xc_uncached:
        workers = _can_fork_pool(len(xc_uncached), 64, _scan_xcstrings_chunk)
        if workers:
            global _POOL_ROOT_STR
            _POOL_ROOT_STR = root_str
            try:
                for part in _map_fork_pool(_scan_xcstrings_chunk, xc_uncached, workers):
                    keys.update(part)
            except (OSError, ValueError):
                workers = 0
        if not workers:
            _POOL_ROOT_STR = root_str
            keys.update(_scan_xcstrings_chunk(xc_uncached))
    for path in xc_other:
        try:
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


def _swift_drawn_names_from_lines(name: str, lines: list[str]) -> tuple[str, ...]:
    drawn: list[str] = []
    for line in lines:
        if "Button" not in line and "Action" not in line:
            continue
        for m in SWIFT_DRAWN.finditer(line):
            nm = m[1]
            if nm != name and DRAWN_ACTION.match(nm) and not SWIFT_DECLARES.search(line[:m.start()]):
                drawn.append(nm)
    return tuple(drawn)


def _scan_source_chunk(paths: list[str]) -> list[tuple]:
    root_str = _POOL_ROOT_STR
    keys = _POOL_KEYS
    key_re = _POOL_KEY_RE
    other_keys = _POOL_OTHER_KEYS
    with_ib = _POOL_WITH_INPUT_BLOCK
    join = os.path.join
    out: list[tuple] = []
    for path in paths:
        surface = surface_of(path)
        if surface is None:
            continue
        with open(join(root_str, path), "rb") as handle:
            raw = handle.read().decode("utf-8", errors="replace")
        source = strip_comments(raw)
        lines = source.split("\n")
        spans = units_of(path, source, _line_count=len(lines))
        ib_hits = _input_blocks_for_file(path, surface, raw, stripped=source, lines=lines, spans=spans) if with_ib else None

        hit_lines: list[int] = []
        hit_set: set[int] = set()
        if may_say_words(source):
            hit_set.update(_match_line_indices(source, CONNECTION_WORDS))
        if key_re is not None and ("." in source or "-" in source):
            hit_set.update(_match_line_indices(source, key_re))
        if other_keys:
            matched_other = {k for k in other_keys if k in source}
            if matched_other:
                hit_set.update(_key_line_indices(source, matched_other))
        if hit_set:
            hit_lines = sorted(hit_set)

        is_tsx = path.endswith(".tsx")
        is_ts = is_tsx or path.endswith(".ts")
        is_swift = path.endswith(".swift")
        file_imports: list[tuple[str, str]] | None = None
        file_presenter_imports: list[tuple[str, str, str]] | None = None
        file_opaque: list[str] | None = None
        file_unresolved: list[str] | None = None
        if is_ts:
            file_imports = []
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
                                if file_unresolved is None:
                                    file_unresolved = []
                                file_unresolved.append(exported.strip())
                            else:
                                file_imports.append((local, target))
                                if not exported.startswith("type "):
                                    if file_presenter_imports is None:
                                        file_presenter_imports = []
                                    file_presenter_imports.append((target, exported.strip(), local))
                other_imports = TS_IMPORT.sub("", source) if had_ts_import else source
                for match in _OPAQUE_IMPORT_RE.finditer(other_imports):
                    if file_opaque is None:
                        file_opaque = []
                    if match[1].startswith("."):
                        file_opaque.append(resolve_spec(path, match[1]))
                    else:
                        file_opaque.append(re.sub(r"\.(tsx?|js)$", "", match[1]).rsplit("/", 1)[-1])

        merged: dict[str, tuple[list[str], list[int], list[Hit]]] = {}
        order: list[str] = []
        for name, first, last in spans:
            entry = merged.get(name)
            if entry is None:
                entry = ([], [], [])
                merged[name] = entry
                order.append(name)
            u_lines, u_nums, u_hits = entry
            base = len(u_lines)
            u_lines.extend(lines[first:last + 1])
            u_nums.extend(range(first + 1, last + 2))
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
                        u_hits.append(Hit(line_idx + 1, hit, base + offset, 0, path))

        unit_records: list[tuple] = []
        for name in order:
            u_lines, u_nums, u_hits = merged[name]
            if u_hits and (ERROR_TYPE.search(name) or OUTCOME_UNIT.search(name)):
                u_hits = []
            is_da = bool(DRAWN_ACTION.match(name))
            da_acted = False
            da_refs = None
            if is_da:
                body_text = "\n".join(u_lines)
                da_acted = _PERSON_ACTION_STEMS_RE.search(body_text) is not None and bool(PERSON_ACTIONS.search(body_text))
                if not da_acted:
                    if is_tsx:
                        da_refs = frozenset(_TSX_DRAWN_TAG_RE.findall(body_text))
                    elif is_swift and name != "<file>":
                        da_refs = _swift_drawn_names_from_lines(name, u_lines)
            if u_hits:
                unit_records.append((name, u_hits, u_lines, u_nums, is_da, da_acted, da_refs))
            else:
                unit_records.append((name, None, None, None, is_da, da_acted, da_refs))

        swift_refs = frozenset(_SWIFT_PROVIDER_REF_RE.findall(source)) if is_swift else None
        out.append((
            path, surface, unit_records, file_imports, file_presenter_imports,
            file_opaque, file_unresolved, swift_refs, ib_hits,
        ))
    return out


def scan(tree: Tree, *, _with_input_block: bool = False) -> list[Unit]:
    if not _with_input_block and getattr(tree, "_prefetched_scan", None) is not None:
        pref_units, pref_ids = tree._prefetched_scan
        tree.unit_ids = pref_ids
        return pref_units
    files = tree.files()
    keys = connection_keys(tree, files)
    bound = policy_bound_ms(tree)
    units: dict[str, Unit] = {}
    imports: dict[str, list[tuple[str, str]]] = {}  # file -> (local name, resolved module path without suffix)
    presenter_imports: dict[str, list[tuple[str, str, str]]] = {}
    opaque_modules: set[str] = set()
    unresolved_exports: set[str] = set()
    key_re, other_keys = _compile_key_regex(keys)

    file_sources: dict[str, str] = {}
    is_base_tree = type(tree) is Tree
    source_files = [
        path for path in files
        if path.endswith(SOURCE_SUFFIXES) and surface_of(path) is not None and (is_base_tree or not SKIP.search(path))
    ]

    unit_texts: dict[int, str] = {}
    acted_checked: set[int] = set()
    gated_checked: set[int] = set()
    drawn_checked: set[int] = set()
    by_file_map: dict[str, list[Unit]] = {}
    loaded_files: set[str] = set()
    swift_files_by_ref: dict[str, list[str]] | None = None
    tsx_da_refs: dict[int, frozenset[str]] = {}
    swift_da_refs: dict[int, tuple[str, ...]] = {}
    used_parallel = False

    workers = _can_fork_pool(len(source_files), 64, _scan_source_chunk) if is_base_tree else 0
    if workers:
        global _POOL_ROOT_STR, _POOL_KEYS, _POOL_KEY_RE, _POOL_OTHER_KEYS, _POOL_WITH_INPUT_BLOCK
        _POOL_ROOT_STR = str(tree.root)
        _POOL_KEYS = keys
        _POOL_KEY_RE = key_re
        _POOL_OTHER_KEYS = other_keys
        _POOL_WITH_INPUT_BLOCK = _with_input_block
        try:
            chunks_out = _map_fork_pool(_scan_source_chunk, source_files, workers)
            used_parallel = True
        except (OSError, ValueError):
            chunks_out = []
            used_parallel = False
        finally:
            _POOL_WITH_INPUT_BLOCK = False
        if used_parallel:
            swift_files_by_ref = {}
            ib_all: list[InputBlock] | None = [] if _with_input_block else None
            for chunk in chunks_out:
                for (
                    path, surface, unit_records, file_imports, file_presenter_imports,
                    file_opaque, file_unresolved, swift_refs, ib_hits,
                ) in chunk:
                    if ib_all is not None and ib_hits:
                        ib_all.extend(ib_hits)
                    if file_imports is not None:
                        imports[path] = file_imports
                    if file_presenter_imports:
                        for target, exported, local in file_presenter_imports:
                            presenter_imports.setdefault(target, []).append((path, exported, local))
                    if file_opaque:
                        opaque_modules.update(file_opaque)
                    if file_unresolved:
                        unresolved_exports.update(file_unresolved)
                    if swift_refs:
                        for ref in swift_refs:
                            swift_files_by_ref.setdefault(ref, []).append(path)
                    f_units: list[Unit] = []
                    for name, u_hits, u_lines, u_nums, is_da, da_acted, da_refs in unit_records:
                        uid = f"{path}::{name}"
                        unit = Unit(path, name, surface)
                        if u_hits is not None:
                            unit.hits = u_hits
                            unit.lines = u_lines
                            unit.numbers = u_nums
                        if is_da:
                            acted_checked.add(id(unit))
                            unit.acted = da_acted
                            if not da_acted and da_refs:
                                if path.endswith(".tsx"):
                                    tsx_da_refs[id(unit)] = da_refs
                                else:
                                    swift_da_refs[id(unit)] = da_refs
                        units[uid] = unit
                        f_units.append(unit)
                    by_file_map[path] = f_units
            if ib_all is not None:
                tree._prefetched_input_blocks = ib_all

    if not used_parallel:
        ib_all_s: list[InputBlock] | None = [] if _with_input_block else None
        # A hit is a literal that is a key in `keys` or says CONNECTION_WORDS. A key literal is a whole KEY_TOKEN of its
        # line (it sits between quotes, `>` or spaces) and CONNECTION_WORDS needs one of WORD_STEMS, so a file or line with
        # neither can say nothing and skips the per-literal reads below.
        for path in source_files:
            surface = surface_of(path)
            assert surface is not None
            raw = tree.read(path)
            source = strip_comments(raw)
            file_sources[path] = source
            loaded_files.add(path)
            lines = source.split("\n")
            spans = units_of(path, source, _line_count=len(lines))
            if ib_all_s is not None:
                ib_all_s.extend(_input_blocks_for_file(path, surface, raw, stripped=source, lines=lines, spans=spans))
            hit_lines: list[int] = []
            hit_set: set[int] = set()
            if may_say_words(source):
                hit_set.update(_match_line_indices(source, CONNECTION_WORDS))
            if key_re is not None and ("." in source or "-" in source):
                hit_set.update(_match_line_indices(source, key_re))
            if other_keys:
                matched_other = {k for k in other_keys if k in source}
                if matched_other:
                    hit_set.update(_key_line_indices(source, matched_other))
            if hit_set:
                hit_lines = sorted(hit_set)
            is_tsx = path.endswith(".tsx")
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
                                    # Bundler aliases or bare specifiers are not relative module paths. An
                                    # unresolved import of this export can hide another JSX consumer.
                                    unresolved_exports.add(exported.strip())
                                else:
                                    imports[path].append((local, target))
                                    if not exported.startswith("type "):
                                        presenter_imports.setdefault(target, []).append((path, exported.strip(), local))
                    # A default, namespace, re-export or dynamic module edge cannot identify every drawing.
                    other_imports = TS_IMPORT.sub("", source) if had_ts_import else source
                    for match in _OPAQUE_IMPORT_RE.finditer(other_imports):
                        if match[1].startswith("."):
                            opaque_modules.add(resolve_spec(path, match[1]))
                        else:
                            # Only the filename survives an unknown namespace/default/dynamic alias.
                            opaque_modules.add(re.sub(r"\.(tsx?|js)$", "", match[1]).rsplit("/", 1)[-1])
            for name, first, last in spans:
                uid = f"{path}::{name}"
                unit = units.get(uid)
                if unit is None:
                    unit = Unit(path, name, surface)
                    units[uid] = unit
                    by_file_map.setdefault(path, []).append(unit)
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
                            continue  # an outcome key and its default English (`defaultValue:`)
                        hit = next((s for s in said if says_connection(s, keys)), None)
                        if hit is not None:
                            unit.hits.append(Hit(line_idx + 1, hit, base + offset, 0, path))
        if ib_all_s is not None:
            tree._prefetched_input_blocks = ib_all_s

    def ensure_file_loaded(path: str) -> str:
        src_text = file_sources.get(path)
        if src_text is not None:
            return src_text
        src_text = strip_comments(tree.read(path))
        file_sources[path] = src_text
        if path in loaded_files:
            return src_text
        loaded_files.add(path)
        lines = src_text.split("\n")
        spans = units_of(path, src_text, _line_count=len(lines))
        by_name: dict[str, Unit] = {u.name: u for u in by_file_map.get(path, ())}
        populated: set[str] = {u.name for u in by_file_map.get(path, ()) if u.lines}
        for name, first, last in spans:
            if name in populated:
                continue
            unit = by_name.get(name)
            if unit is None:
                continue
            unit.lines.extend(lines[first:last + 1])
            unit.numbers.extend(range(first + 1, last + 2))
        return src_text

    def text_of_unit(unit: Unit) -> str:
        uid_int = id(unit)
        t = unit_texts.get(uid_int)
        if t is None:
            if not unit.lines:
                ensure_file_loaded(unit.path)
            t = unit_texts[uid_int] = "\n".join(unit.lines)
        return t

    def ensure_acted_direct(unit: Unit) -> None:
        uid_int = id(unit)
        if uid_int in acted_checked:
            return
        acted_checked.add(uid_int)
        text = text_of_unit(unit)
        unit.acted = _PERSON_ACTION_STEMS_RE.search(text) is not None and bool(PERSON_ACTIONS.search(text))

    # Precompute acted closure over DRAWN_ACTION units only (buttons wrapping buttons; non-DRAWN_ACTION units
    # can never lend actions to other units, so their own acted/gated status is only needed if they receive hits).
    if not used_parallel:
        for unit in units.values():
            if unit.hits and outcome_unit(unit):
                # An error type's or failure helper's copy is the outcome of a request wherever it is drawn
                # (`deviceFailure` drawn by `ChatGPTDeviceForm`): it shows no connection state to pass on.
                unit.hits = []
            if DRAWN_ACTION.match(unit.name):
                ensure_acted_direct(unit)

    # 1. TSX DRAWN_ACTION closure (3 rounds)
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
            if not names:
                continue
            if used_parallel:
                matched = bool(names & tsx_da_refs.get(id(unit), frozenset()))
            else:
                matched = bool(re.search(r"<(?:%s)\b" % "|".join(sorted(map(re.escape, names))), text_of_unit(unit)))
            if matched:
                unit.acted = True
                moved = True
        if not moved:
            break
    acted_by_file = {}
    for unit in tsx_action_units:
        if unit.acted:
            acted_by_file.setdefault(unit.path, set()).add(unit.name)
    # Round 3 updates DRAWN_ACTION units themselves without changing what lends to non-DRAWN_ACTION callers.
    for unit in tsx_action_units:
        if unit.acted:
            continue
        names = set(acted_by_file.get(unit.path, set())) - {unit.name}
        for local, target in imports.get(unit.path, []):
            if local in acted_by_file.get(tsx_path_of.get(target, ""), set()):
                names.add(local)
        if not names:
            continue
        if used_parallel:
            matched = bool(names & tsx_da_refs.get(id(unit), frozenset()))
        else:
            matched = bool(re.search(r"<(?:%s)\b" % "|".join(sorted(map(re.escape, names))), text_of_unit(unit)))
        if matched:
            unit.acted = True

    # 2. Swift DRAWN_ACTION closure (3 rounds)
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
        if not unit.lines:
            ensure_file_loaded(unit.path)
        return list(_swift_drawn_names_from_lines(unit.name, unit.lines))

    if used_parallel:
        swift_action_cands = [
            (u, module_of(u.path), d)
            for u in swift_action_units
            if not u.acted and (d := swift_da_refs.get(id(u)))
        ]
    else:
        swift_action_cands = [
            (u, module_of(u.path), d)
            for u in swift_action_units
            if not u.acted and (d := swift_drawn_names(u))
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
    # Snapshot which DRAWN_ACTION units can lend to non-DRAWN_ACTION callers on round 3 (exact 3-hop bound).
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
    propagate(
        units,
        imports,
        _ensure_status=ensure_status,
        _texts=unit_texts,
        _file_sources=file_sources if not used_parallel else None,
        _ensure_file_loaded=ensure_file_loaded if used_parallel else None,
        _swift_files_by_ref=swift_files_by_ref,
    )
    attribute_presenters(
        units,
        presenter_imports,
        opaque_modules,
        unresolved_exports,
        _ensure_status=ensure_status,
        _ensure_file_loaded=ensure_file_loaded if used_parallel else None,
    )
    for unit in units.values():
        if unit.hits:
            ensure_status(unit)
    tree.unit_ids = set(units)  # every declaration read, connection words or not
    for unit in units.values():
        unit.lines = []
        unit.numbers = []
    out_units = [u for u in units.values() if u.hits and not outcome_unit(u)]
    if _with_input_block:
        tree._prefetched_scan = (out_units, tree.unit_ids)
    return out_units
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
    _ensure_file_loaded=None,
    _swift_files_by_ref=None,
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
        if _file_sources is not None
        else None
    )
    ts_importers: dict[tuple[str, str], list[str]] = {}
    ts_import_order: dict[str, int] = {}
    for imp_idx, (imp_path, bindings) in enumerate(imports.items()):
        ts_import_order[imp_path] = imp_idx
        seen_keys: set[tuple[str, str]] = set()
        for local, target in bindings:
            k = (target, local)
            if k not in seen_keys:
                seen_keys.add(k)
                ts_importers.setdefault(k, []).append(imp_path)
    texts: dict[int, str] = _texts if _texts is not None else {}  # a unit's joined lines; propagate only adds hits, so they hold for every round

    def text_of(u: Unit) -> str:
        t = texts.get(id(u))
        if t is None:
            if not u.lines and _ensure_file_loaded is not None:
                _ensure_file_loaded(u.path)
            t = texts[id(u)] = "\n".join(u.lines)
        return t

    for _round in range(4):
        moved = False
        for unit in list(units.values()):
            if not unit.hits or unit.ok or not is_provider(unit):
                continue
            if not unit.lines and _ensure_file_loaded is not None:
                _ensure_file_loaded(unit.path)
            hit_members = [member_at(unit, h.index) for h in unit.hits]
            members = set(hit_members)
            # A label table or strings type passes its words on through two hops; a helper function through one,
            # so a call chain (a host bridge's error key) does not spread to every caller. A helper that only relays
            # a table's words (`cloudPickerReason` reading `reasonLabels`) spends the table's budget, not its own.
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
            # A Swift strings type held as a value (`let strings: RemoteViewStrings`, `strings.reconnecting`).
            instance = (re.compile(rf"\b(?:\w*[sS]trings|\w*[tT]ext|\w*[cC]opy|\w*[wW]ords|l10n)\.(?P<m>{alts})\b")
                        if unit.path.endswith(".swift") and None not in members
                        else None)
            named = re.compile(rf"\b{name}\b")
            if unit.path.endswith(".swift"):
                module = module_of(unit.path)
                use_ref_index = _swift_files_by_ref is not None and _SWIFT_PROVIDER_REF_RE.fullmatch(unit.name) is not None
                if use_ref_index:
                    ref_paths = _swift_files_by_ref.get(unit.name, ())
                    in_mod_paths = (
                        [p for p in ref_paths if module_of(p) == module]
                        if "/Sources/" in module
                        else [p for p in ref_paths if p.startswith(module)]
                    )
                    pool = [u for p in in_mod_paths for u in by_file.get(p, ()) if u is not unit]
                    if not any(unit.name in text_of(u) and use.search(text_of(u)) for u in pool):
                        pool = [u for p in ref_paths for u in by_file.get(p, ()) if u is not unit]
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
                idx_stem = stem.rsplit("/index", 1)[0]
                pool = [u for u in by_file.get(unit.path, []) if u is not unit]
                imp_paths_1 = ts_importers.get((stem, unit.name), ())
                if idx_stem == stem:
                    matched_paths = [p for p in imp_paths_1 if p != unit.path]
                else:
                    imp_paths_2 = ts_importers.get((idx_stem, unit.name), ())
                    if not imp_paths_2:
                        matched_paths = [p for p in imp_paths_1 if p != unit.path]
                    elif not imp_paths_1:
                        matched_paths = [p for p in imp_paths_2 if p != unit.path]
                    else:
                        matched_paths = sorted(
                            (set(imp_paths_1) | set(imp_paths_2)) - {unit.path},
                            key=lambda p: ts_import_order[p],
                        )
                for imp_path in matched_paths:
                    pool.extend(by_file.get(imp_path, []))
            # A word set read only to drop what it names (`if (SELF_HEALING.has(raw.words)) return undefined;`,
            # composerStatusModel.ts since cmux#55968) draws none of its words: that use is no drawing.
            drop = re.compile(rf"\b{name}\.has\([^()]*(?:\([^()]*\)[^()]*)*\)\s*\)\s*(?:\{{\s*)?(?:return|continue)\b")
            first_hit_by_member: dict[str | None, Hit] = {}
            for h, mem in zip(unit.hits, hit_members):
                first_hit_by_member.setdefault(mem, h)
            consumers = []
            dropped = False
            for other in pool:
                if other.name == "<file>":
                    continue  # its imports, not a drawing
                if _file_sources is not None and unit.name not in _file_sources.get(other.path, unit.name):
                    continue
                other_text = text_of(other)
                if unit.name not in other_text:
                    continue  # `use`, `drop` and the by-value read all need the provider's name in the text
                by_value = instance is not None and bool(named.search(other_text))
                for i, line in enumerate(other.lines):
                    m = use.search(line) or (instance.search(line) if by_value else None)
                    if m and drop.search(line) and not use.search(drop.sub("", line)):
                        dropped = True
                        continue
                    if m:
                        member = m.groupdict().get("m")
                        said = first_hit_by_member.get(member, unit.hits[0])
                        consumers.append((other, i, said))
                        break
            if not consumers:
                if dropped or (None not in members and not unit.path.endswith(".swift")):
                    # A strings map's member that no unit draws (`L.x`, `L[...]`) shows nothing. A Swift strings
                    # member can reach its drawing through a value the scan cannot follow, so it keeps its hits.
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
                         _ensure_file_loaded=None) -> None:
    """Follow known JSX mounts of passive inline copy to each drawing. A value use, orphan,
    recursive mount or unresolved import keeps the leaf finding. A slot such as pill={<Pill />}
    belongs to the caller composing that card and its controls."""
    by_file: dict[str, list[Unit]] = {}
    for unit in units.values():
        by_file.setdefault(unit.path, []).append(unit)
    for _ in range(4):  # same bounded depth as copy propagation; longer chains retain a finding
        moved = False
        for unit in units.values():
            if unit.ok or not (inline_presenter(unit) or slot_presenter(unit)) or max(h.hops for h in unit.hits) >= 4:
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
                if _ensure_file_loaded is not None:
                    _ensure_file_loaded(path)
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
    blocks_pre = _SWIFT_BLOCKS_PRE if swift else _WEB_BLOCKS_PRE
    if blocks_pre.search(raw) is None or _LINK_COND_PRE.search(raw) is None:
        return []
    blocks = SWIFT_BLOCKS if swift else WEB_BLOCKS
    if not blocks.search(raw) or not LINK_CONDITION.search(raw):
        return []
    if stripped is None:
        stripped = strip_comments(raw)
    if not blocks.search(stripped) or not LINK_CONDITION.search(stripped):
        return []
    if lines is None:
        lines = stripped.split("\n")
    if spans is None:
        spans = units_of(path, stripped, _line_count=len(lines))
    found: list[InputBlock] = []
    for name, first, last in spans:
        body = lines[first:last + 1]
        derived: set[str] = set()
        pending_derived: list[tuple[str, str]] = []
        cur_derived_re: re.Pattern[str] | None = None
        for i, line in enumerate(body):
            if "var" not in line and "let" not in line and "const" not in line:
                continue
            m = DERIVED.search(line)
            if not m:
                continue
            if not BOOLEAN_SHAPE.search(m.group(0)):
                continue  # an object (`let model = …`), not a yes-or-no about the link
            rest = m.group(2) + " " + (body[i + 1] if i + 1 < len(body) and len(m.group(2).strip()) < 3 else "")
            if LINK_CONDITION.search(rest) or (cur_derived_re is not None and cur_derived_re.search(rest)):
                if m.group(1) not in derived:
                    derived.add(m.group(1))
                    cur_derived_re = re.compile(r"\b(?:" + "|".join(map(re.escape, sorted(derived))) + r")\b")
            else:
                pending_derived.append((m.group(1), rest))
        if derived and pending_derived:
            for var_name, rest in pending_derived:
                if cur_derived_re is not None and cur_derived_re.search(rest):
                    if var_name not in derived:
                        derived.add(var_name)
                        cur_derived_re = re.compile(r"\b(?:" + "|".join(map(re.escape, sorted(derived))) + r")\b")
        derived_re = re.compile(r"\b(" + "|".join(map(re.escape, sorted(derived))) + r")\b") if derived else None
        for i, line in enumerate(body):
            if blocks_pre.search(line) is None:
                continue
            if NOT_UI_LINE.search(line):
                continue
            for m in blocks.finditer(line):
                kind = m.group("kind") or m.group("prop") or m.groupdict().get("cls") or ""
                text = line if m.groupdict().get("cls") else _span(body, i, m.start())
                if m.group("prop"):
                    text = _argument(text)
                if m.groupdict().get("cls"):
                    # A class is a block only when its own condition is the link: `link.up ? "" : "dimmed"`.
                    text = line
                if kind in ("opacity", "alpha") and not PARTIAL_OPACITY.search(text):
                    continue  # shown or hidden (`shown ? 1 : 0`), not grayed out
                if LINK_CONDITION.search(text) or (derived_re is not None and derived_re.search(text)):
                    found.append(InputBlock(surface, path, first + i + 1, name, kind,
                                            re.sub(r"\s+", " ", text.strip())[:160]))
                    break
    return found


def _input_blocks_chunk(paths: list[str]) -> list[InputBlock]:
    root_str = _POOL_ROOT_STR
    join = os.path.join
    out: list[InputBlock] = []
    for path in paths:
        surface = surface_of(path)
        if surface is None:
            continue
        with open(join(root_str, path), "rb") as handle:
            raw = handle.read().decode("utf-8", errors="replace")
        out.extend(_input_blocks_for_file(path, surface, raw))
    return out


def input_blocks(tree: Tree) -> list[InputBlock]:
    """Every place a view's input is taken away or the view is grayed out on a link condition."""
    if getattr(tree, "_prefetched_input_blocks", None) is not None:
        return tree._prefetched_input_blocks
    is_base_tree = type(tree) is Tree
    source_files = [
        path for path in tree.files()
        if surface_of(path) is not None and path.endswith(SOURCE_SUFFIXES) and (is_base_tree or not SKIP.search(path))
    ]
    workers = _can_fork_pool(len(source_files), 64, _input_blocks_chunk) if is_base_tree else 0
    if workers:
        global _POOL_ROOT_STR
        _POOL_ROOT_STR = str(tree.root)
        try:
            batches = _map_fork_pool(_input_blocks_chunk, source_files, workers)
            return [item for batch in batches for item in batch]
        except (OSError, ValueError):
            pass
    found: list[InputBlock] = []
    for path in source_files:
        surface = surface_of(path)
        assert surface is not None
        found.extend(_input_blocks_for_file(path, surface, tree.read(path)))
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
        try:
            scan(shared, _with_input_block=True)
            rc = report_input_blocks(args.root, tree=shared)
            if rc != 0:
                print(f"input-block report did not run (exit {rc})")
        except Exception:
            print("input-block report did not run (exit 1)")
    return check(args.root, args.base, list_all=args.list, tree=shared)


if __name__ == "__main__":
    sys.exit(main())
