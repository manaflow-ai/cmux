#!/usr/bin/env python3
"""Outbound host guard: every host name in cmux NEXT's code is listed in docs/privacy.md.

docs/privacy.md is the one list of the hosts the NEXT app talks to (Leo, 2026-11-08: "Every conceivable possible
aspect of the app, and also in how we do the app, and just that, like how we work, how we look like to other
people"). Each host is a table row `| `host` | kind | what for |`, with kind one of KINDS:

  connects     the app (the Mac app, its daemon, its web pages or the iPhone app) opens a connection to it
  opens        a page shown only when a person opens it: a link, a search engine, a sign-in page, a site suggestion
  identifier   a name the app compares or writes, never fetches: an XML namespace, a JSON schema id, a domain list
  example      a sample, placeholder or mock value in shipping code; the app does not contact it
  not-a-host   a string that only looks like a host name: a file name, a bundle id, a symbol name

The scan reads NEXT's source (SCAN, minus test, mock and fixture files and Rust #[cfg(test)] modules, the same
rules as tests/test_classic_cloud_routes.py) with comments blanked, and finds three forms:

  url    a URL's host: "https://api.example.dev/x", `wss://${x}` has none, "https://KEY@host/1" gives host
  bare   a string literal that is a lowercase host name and nothing else ("presence.cmux.dev", "ssh.github.com"),
         ending in one of BARE_TLDS and not starting with one (a bundle id: "com.cmuxterm.app")
  built  either form with a placeholder (`\\(x)`, `${x}`, `{x}`) in the host and two fixed labels after it:
         "https://${site}.atlassian.net" gives `*.atlassian.net`; a host that is all placeholders is not seen

Reserved names (RFC 2606 and 6761: .example, .test, .invalid, .localhost, example.com), local names (.local, .lan,
.internal, .home.arpa) and IP addresses are never listed. The test fails when code names a host with no row (add
the row, saying what the app sends there), when a row's host is no longer in the code (remove it, so the list stays
exact), on a row with an unknown kind or no reason, and on a host listed twice.

On a pull request (CMUX_GUARDS_BASE_SHA set) the scan reads only the files the change touched, at the base and at
the head (tests/guard_delta.py): a host they name with no row fails, and a host they stopped naming, or a row the
change added or removed, is looked up across the tree with a git grep for its fixed text. A change to RULES scans
everything, as a run with no base does.

Run it: python3 tests/test_outbound_hosts.py. List the hosts and where they are: python3 tests/test_outbound_hosts.py --print
"""

from __future__ import annotations

import multiprocessing
import os
import re
import subprocess
import sys
import threading
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import guard_delta  # noqa: E402
from test_classic_cloud_routes import clean, in_scope  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
DOC = ROOT / "docs" / "privacy.md"
KINDS = ("connects", "opens", "identifier", "example", "not-a-host")
SCAN = {
    # The customize templates are app code too: an installed widget runs in NEXT's app host and fetches through it.
    "include": ["Packages/macOS/CmuxNext/", "Packages/Shared/", "cmux-tui/", "webviews/src/", "cmux-next-ios/",
                "skills/cmux-customization/templates/"],
    # Servers and developer tools, not the app: relays and the iPhone push backend run on our side.
    "exclude": ["cmux-tui/relays/", "cmux-next-ios/backend/", "/tools/", "/src/bin/", "/benches/",
                "/typed_corpus.rs", "/hot_bench.rs", "/smoke.ts", "Fixture.swift", "/Mock", "/prototype/"],
}

LABEL = r"[a-z0-9](?:[a-z0-9-]*[a-z0-9])?"
URL = re.compile(rf"(?<![\w.+-])(?:https?|wss?)://(?:[^\s/@\"'`<>()\\]+@)?((?:{LABEL}\.)+{LABEL})(?![\w-])", re.I)
# Bare literals need a known TLD: any TLD would match thousands of string keys ("accounts.teams.new"). `.me`,
# `.in`, `.to`, `.run`, `.page`, `.link`, `.info`, `.one`, `.live` and `.cloud` are left out for that reason (string
# keys end in them); a host there is still found in URL form. Measured on feat-cmux-next 2026-11-08: this list adds
# one host (twitch.tv), ten public suffixes and one file name over the first twelve.
BARE_TLDS = ("com", "net", "org", "dev", "io", "ai", "app", "sh", "so", "gg", "co", "edu", "tv", "us", "uk", "de",
             "jp", "fr", "ca", "cn", "ru", "br", "gov", "xyz", "ly", "fm", "eu", "nl", "se", "ch", "au", "nz", "kr",
             "tw", "hk", "sg")
BARE = re.compile(rf"""(?<![\w\\])(["'`])((?:{LABEL}\.)+(?:{"|".join(BARE_TLDS)}))(?:\1|[/:])""")
# A host built from parts: a Swift `\(x)`, JS `${x}` or Rust format `{x}` placeholder in a host whose last two
# labels are fixed text ("https://${site}.atlassian.net", "https://preview-{n}.debussy.workers.dev"). Each
# placeholder reads as `*`, and the doc lists the pattern (`*.atlassian.net`). A host whose only fixed part is its
# TLD (`www.\(typed).com`) names no one: it is what a person typed.
PLACEHOLDER = re.compile(r"\\\((?:[^()\n]|\((?:[^()\n]|\([^()\n]*\))*\))*\)|\$\{[^{}\n]*\}|\{[\w:?.]*\}")
HOLE = "\x01"
PART = rf"(?:[a-z0-9-]|{HOLE})"
BUILT = rf"(?=[a-z0-9.-]*{HOLE})(?:{PART}+\.)+{LABEL}\.{LABEL}"
URL_BUILT = re.compile(rf"(?<![\w.+-])(?:https?|wss?)://(?:[^\s/@\"'`<>()\\]+@)?({BUILT})(?![\w.{HOLE}-])", re.I)
BARE_BUILT = re.compile(rf"""(["'`])((?=[a-z0-9.-]*{HOLE})(?:{PART}+\.)+{LABEL}\.(?:{"|".join(BARE_TLDS)}))(?:\1|[/:])""")
RESERVED = re.compile(r"(^|\.)(example|test|invalid|localhost|local|lan|internal|home\.arpa)$"
                      r"|(^|\.)example\.(com|net|org)$|^\d+(\.\d+){3}$")
# A change to one of these scans everything: the scanner's own rules (guard_delta.py adds itself).
RULES = ["tests/test_outbound_hosts.py", "tests/test_classic_cloud_routes.py"]
ROW = re.compile(r"^\|\s*`([^`]+)`\s*\|\s*([\w-]+)\s*\|\s*(.*?)\s*\|\s*$")
PREFILTER = ("://", *(f".{tld}" for tld in BARE_TLDS))


_BARE_TLDS_SET = frozenset(BARE_TLDS)
_HOLE_RUN = re.compile(f"{HOLE}+")
_SCAN_ROOT: Path | None = None
_SCAN_RELS: list[str] | None = None


def hosts_in(text: str, rel: str) -> dict[str, list[int]]:
    """{host: [line, ...]} for one file's source, comments blanked."""
    code = clean(text, Path(rel).suffix)
    out: dict[str, list[int]] = {}

    def add(host: str, at: int, text: str = code) -> None:
        host = host.lower().rstrip(".")
        if not RESERVED.search(host):
            out.setdefault(host, []).append(text.count("\n", 0, at) + 1)

    built = PLACEHOLDER.sub(HOLE, code) if ("\\(" in code or "{" in code) else code
    has_scheme = "://" in built
    if has_scheme:
        for m in URL.finditer(built):  # with placeholders out, "https://\\(token)@api.cmux.dev" gives its host
            add(m.group(1), m.start(), built)
    has_quote = '"' in code or "'" in code or "`" in code
    if has_quote:
        for m in BARE.finditer(code):
            if m.group(2).split(".", 1)[0] not in _BARE_TLDS_SET:  # a reverse-DNS bundle id or log subsystem: com.cmuxterm.app
                add(m.group(2), m.start())
    if HOLE in built:
        if has_scheme:
            for m in URL_BUILT.finditer(built):
                if HOLE in m.group(1):
                    add(_HOLE_RUN.sub("*", m.group(1)), m.start(), built)
        if has_quote:
            for m in BARE_BUILT.finditer(built):
                if HOLE in m.group(2):
                    add(_HOLE_RUN.sub("*", m.group(2)), m.start(), built)
    return out


def candidate_files(root: Path) -> list[str]:
    argv = ["git", "-C", str(root), "grep", "-I", "-l", "-z", "-F"]
    for word in PREFILTER:
        argv += ["-e", word]
    p = subprocess.run([*argv, "--", *SCAN["include"]], capture_output=True, timeout=60)
    if p.returncode not in (0, 1):
        raise RuntimeError(p.stderr.decode(errors="replace"))
    return sorted(rel for rel in p.stdout.decode().split("\0") if rel and in_scope(rel, SCAN))


def _scan_slice(args: tuple[int, int]) -> list[tuple[int, str, dict[str, list[int]]]]:
    assert _SCAN_ROOT is not None and _SCAN_RELS is not None
    start, stride = args
    root = _SCAN_ROOT
    rels = _SCAN_RELS
    out: list[tuple[int, str, dict[str, list[int]]]] = []
    for pos in range(start, len(rels), stride):
        rel = rels[pos]
        path = root / rel
        if path.is_symlink() or not path.is_file():
            continue
        try:
            text = path.read_text()
        except (UnicodeDecodeError, OSError):
            continue
        hosts = hosts_in(text, rel)
        if hosts:
            out.append((pos, rel, hosts))
    return out


def scan(root: Path = ROOT) -> dict[str, dict[str, list[int]]]:
    """{host: {file: [line, ...]}} across NEXT's source."""
    rels = candidate_files(root)
    global _SCAN_ROOT, _SCAN_RELS
    prev_root, prev_rels = _SCAN_ROOT, _SCAN_RELS
    _SCAN_ROOT, _SCAN_RELS = root, rels
    try:
        try:
            cpus = len(os.sched_getaffinity(0))
        except (AttributeError, OSError):
            cpus = os.cpu_count() or 1
        workers = min(cpus, 8)
        if (
            len(rels) >= 64
            and workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_slice", None) is _scan_slice
        ):
            slices = [(w, workers) for w in range(workers)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    parts = pool.map(_scan_slice, slices)
                    pool.close()
                    pool.join()
            except (OSError, ValueError):
                parts = [_scan_slice((0, 1))]
        else:
            parts = [_scan_slice((0, 1))]
    finally:
        _SCAN_ROOT, _SCAN_RELS = prev_root, prev_rels
    rows = [item for part in parts for item in part]
    rows.sort(key=lambda item: item[0])
    found: dict[str, dict[str, list[int]]] = {}
    for _, rel, hosts in rows:
        for host, lines in hosts.items():
            found.setdefault(host, {})[rel] = lines
    return found


def found_in(texts: dict[str, str]) -> dict[str, dict[str, list[int]]]:
    """``scan`` of the given {file: text}, the files outside SCAN left out."""
    found: dict[str, dict[str, list[int]]] = {}
    for rel, text in sorted(texts.items()):
        if in_scope(rel, SCAN):
            for host, lines in hosts_in(text, rel).items():
                found.setdefault(host, {})[rel] = lines
    return found


def named_anywhere(hosts: set[str], root: Path = ROOT) -> dict[str, dict[str, list[int]]]:
    """``scan`` for just `hosts`. A found host is text in its file (any case): a URL or bare host as written, a
    built one (`*.atlassian.net`) as the part after its last placeholder. So a git grep for that text finds every
    file that can name it, and the scan of those files says which do."""
    if not hosts:
        return {}
    argv = ["git", "-C", str(root), "grep", "-I", "-l", "-z", "-i", "-F"]
    for host in sorted(hosts):
        argv += ["-e", host.rsplit("*", 1)[-1]]
    p = subprocess.run([*argv, "--", *SCAN["include"]], capture_output=True)
    if p.returncode not in (0, 1):
        raise RuntimeError(p.stderr.decode(errors="replace"))
    rels = [rel for rel in p.stdout.decode().split("\0") if rel and in_scope(rel, SCAN)]
    return {h: where for h, where in found_in(guard_delta.text_at_head(rels, root)).items() if h in hosts}


def change_problems(base: str, paths: list[str], doc: str, root: Path = ROOT) -> list[str] | None:
    """``problems`` for what the change since `base` added, reading only the files it touched (None: no base doc).

    A host a changed file names now is found. Any other host is named or not as on the base, except a host the
    changed files named there and no longer do, and a row the doc added or removed: those are looked up
    (``named_anywhere``). A problem the base already had in a file the change left alone is not reported."""
    rel_doc = DOC.relative_to(ROOT).as_posix()
    base_doc = guard_delta.blobs_at(base, [rel_doc], root).get(rel_doc)
    if base_doc is None:
        return None
    rows, _ = listed(doc)
    base_rows, _ = listed(base_doc)
    scoped = [p for p in paths if in_scope(p, SCAN)]
    head = found_in(guard_delta.text_at_head(scoped, root))
    was = found_in(guard_delta.blobs_at(base, scoped, root))
    unsure = (set(was) | (set(rows) ^ set(base_rows))) - set(head)
    found = {**named_anywhere(unsure, root), **head}
    return problems(found, doc, stale_of=unsure)


def listed(doc: str) -> tuple[dict[str, tuple[str, str]], list[str]]:
    """({host: (kind, reason)}, problems) from the doc's table rows."""
    rows: dict[str, tuple[str, str]] = {}
    bad = []
    for line in doc.splitlines():
        m = ROW.match(line)
        if not m:
            continue
        host, kind, reason = m.group(1).strip().lower(), m.group(2), m.group(3)
        if host in rows:
            bad.append(f"{host}: listed twice")
        if kind not in KINDS:
            bad.append(f"{host}: kind {kind!r} is not one of {', '.join(KINDS)}")
        if not reason:
            bad.append(f"{host}: say what the app sends there, or why it is not contacted")
        rows[host] = (kind, reason)
    return rows, bad


def problems(found: dict[str, dict[str, list[int]]], doc: str, stale_of: set[str] | None = None) -> list[str]:
    """Every host in `found` needs a row, and a row whose host is not in `found` is stale. `stale_of`: `found` is
    not every host the code names but every one of these it names, so only rows for these can be stale."""
    rows, out = listed(doc)
    for host, where in sorted(found.items()):
        if host not in rows:
            rel, lines = sorted(where.items())[0]
            more = f" (and {len(where) - 1} more files)" if len(where) > 1 else ""
            out.append(f"{host}: not in docs/privacy.md, named at {rel}:{lines[0]}{more}")
    stale = set(rows) - set(found)
    for host in sorted(stale if stale_of is None else stale & stale_of):
        out.append(f"{host}: listed in docs/privacy.md but no longer in NEXT's code; remove its row")
    return out


def check(root: Path = ROOT) -> list[str]:
    """The guard: the changed files only on a pull request, else the whole scan."""
    base = guard_delta.base_commit(root)
    paths = guard_delta.changed(RULES, root, base) if base else None
    if paths is not None:
        bad = change_problems(base, paths, DOC.read_text(), root)
        if bad is not None:
            guard_delta.note("outbound hosts", base, paths)
            return bad
    return problems(scan(root), DOC.read_text())


HOW = ("every host NEXT's code names has a row in docs/privacy.md: `| `host` | kind | what the app sends there |`, "
       f"kind one of {', '.join(KINDS)}")


class OutboundHosts(unittest.TestCase):
    def test_every_host_is_listed(self):
        bad = check()
        self.assertEqual(bad, [], f"outbound host guard ({HOW}):\n  " + "\n  ".join(bad))

    def test_scanned_paths_exist(self):
        for prefix in SCAN["include"]:
            with self.subTest(prefix=prefix):
                hits = subprocess.run(["git", "-C", str(ROOT), "ls-files", "--", prefix + "*"],
                                      capture_output=True, text=True).stdout
                self.assertTrue(hits.strip(), f"{prefix} matches no tracked file")


class Matcher(unittest.TestCase):
    def hosts(self, source: str, rel: str = "Packages/macOS/CmuxNext/Sources/CmuxNextApp/X.swift") -> set[str]:
        return set(hosts_in(source, rel))

    def test_urls_and_bare_hosts_are_found(self):
        self.assertEqual(self.hosts('let u = URL(string: "https://api.cmux.dev/v1/x")'), {"api.cmux.dev"})
        self.assertEqual(self.hosts('static let host = "presence.cmux.dev"'), {"presence.cmux.dev"})
        self.assertEqual(self.hosts('let dsn = "https://abc123@o1.ingest.us.sentry.io/42"'), {"o1.ingest.us.sentry.io"})
        self.assertEqual(self.hosts("const ws = `wss://Relay.Chatmux.dev/socket`;", "webviews/src/a.ts"),
                         {"relay.chatmux.dev"})
        self.assertEqual(self.hosts('const HOSTS: [&str; 2] = ["ssh.github.com", "hf.co"];', "cmux-tui/x/src/a.rs"),
                         {"ssh.github.com", "hf.co"})
        self.assertEqual(self.hosts('export const TOP_SITES = ["twitch.tv", "bbc.co.uk"];', "webviews/src/a.ts"),
                         {"twitch.tv", "bbc.co.uk"})
        self.assertEqual(self.hosts('let u = "http://cmux-lawrences-mac-mini.tail137216.ts.net:31415"'),
                         {"cmux-lawrences-mac-mini.tail137216.ts.net"})

    def test_hosts_built_from_parts_are_found(self):
        self.assertEqual(self.hosts("site = `https://${site}.atlassian.net`;", "webviews/src/a.ts"), {"*.atlassian.net"})
        self.assertEqual(self.hosts('format!("https://cmux-api-preview-{number}.debussy.workers.dev")',
                                    "cmux-tui/x/src/a.rs"), {"cmux-api-preview-*.debussy.workers.dev"})
        self.assertEqual(self.hosts('let h = "\\(team.slug(for: "x")).presence.cmux.dev"'), {"*.presence.cmux.dev"})
        self.assertEqual(self.hosts('let u = "https://\\(token)@api.cmux.dev/v1"'), {"api.cmux.dev"})
        # A JS regex literal with `//` in it is not a comment: the host after it on the line is still read.
        self.assertEqual(self.hosts("if (!/^https:\\/\\//.test(s)) s = `https://${s}.atlassian.net`;",
                                    "webviews/src/a.ts"), {"*.atlassian.net"})
        for source in ('let u = "https://\\(host)/v1"',            # all parts: a host someone configured
                       'resolver.url(for: "www.\\(typed).com")',   # only a TLD fixed: what a person typed
                       'let f = "\\(name).app"',
                       'format!("{run_id}.sh")',
                       'let s = "\\(name).session.json"'):
            with self.subTest(source=source):
                self.assertEqual(self.hosts(source), set())

    def test_comments_reserved_names_and_non_hosts_are_skipped(self):
        for source in ('// see https://cmux.com/docs\nlet x = 1',
                       '/* https://api.cmux.dev */ let x = 1',
                       'let u = "https://api.example.com/v1"',
                       'let u = "https://evil.example/x"',
                       'let u = "http://localhost:3000"',
                       'let u = "http://127.0.0.1:7320"',
                       'let u = "http://nas.lan/share"',
                       'let u = "https://\\(host)/v1"',
                       'let f = "App.tsx"',
                       'let f = "build.rs"',
                       'let v = "1.2.3"',
                       'Logger(subsystem: "com.cmuxterm.app", category: "auth")'):
            with self.subTest(source=source):
                self.assertEqual(self.hosts(source), set())

    def test_rust_cfg_test_modules_are_skipped(self):
        source = ('const A: &str = "https://a.cmux.dev";\n#[cfg(test)]\nmod tests {\n'
                  '    const B: &str = "https://b.cmux.dev";\n}\n')
        self.assertEqual(set(hosts_in(source, "cmux-tui/crates/x/src/lib.rs")), {"a.cmux.dev"})

    def test_test_mock_and_server_files_are_out_of_scope(self):
        self.assertTrue(in_scope("Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/ReleasePushListener.swift", SCAN))
        for rel in ("Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/X.swift",
                    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Mock/MockOutput.swift",
                    "Packages/macOS/CmuxNext/Sources/CmuxNextHome/McpConnect/McpConnectCardFixture.swift",
                    "webviews/src/a/b.test.ts",
                    "cmux-tui/relays/cloudflare-do/src/index.ts",
                    "cmux-next-ios/backend/src/push.ts"):
            with self.subTest(rel=rel):
                self.assertFalse(in_scope(rel, SCAN))

    def test_the_list_is_exact(self):
        doc = ("| Host | Kind | What for |\n|---|---|---|\n"
               "| `api.cmux.dev` | connects | the Cloud API |\n| `cmux.com` | opens | docs links |\n")
        found = {"api.cmux.dev": {"a.swift": [1]}, "cmux.com": {"b.swift": [2]}}
        self.assertEqual(problems(found, doc), [])
        self.assertTrue(any("not in docs/privacy.md" in p and "a.swift:9" in p
                            for p in problems({**found, "new.cmux.dev": {"a.swift": [9]}}, doc)))
        self.assertTrue(any("no longer in NEXT's code" in p for p in problems({"api.cmux.dev": {"a.swift": [1]}}, doc)))
        self.assertTrue(any("not one of" in p for p in problems(found, doc.replace("| opens |", "| linked |"))))
        self.assertTrue(any("say what" in p for p in problems(found, doc.replace("docs links", ""))))
        self.assertTrue(any("listed twice" in p for p in problems(found, doc + "| `cmux.com` | opens | again |\n")))


def print_hosts() -> None:
    for host, where in sorted(scan().items()):
        for rel, lines in sorted(where.items()):
            print(f"{host}\t{rel}\t{','.join(map(str, lines))}")


if __name__ == "__main__":
    if sys.argv[1:] == ["--print"]:
        print_hosts()
    else:
        unittest.main()
