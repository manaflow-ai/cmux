#!/usr/bin/env python3
"""Protocol skew: fail a pull request whose app, page or daemon would refuse a peer one version off.

cmux NEXT's chat page, the app's agent pane relay and the daemons do not update together: a web layer, a
`cmux customize use pr:N`, a nightly that is a day old, a remote daemon on another build. When one side
refuses a field or a method the other side sends, every chat fails to open. That happened three times
through the relay's params rule alone: cmux#42185 (`settled`), #42460 (`hold`), and #46563 (`initialize`
`_meta.acpmux.peerRowBatches`, refused 737 times on one NIGHTLY). Leo: "you need to be able to
fix/repair/prevent these in the future".

This gate judges the pull request's merge (HEAD) against each OLD ref: the base, and every Mac build still
shipped, each item of the NEXT NIGHTLY and stable feeds (an app that has not relaunched into the newest NIGHTLY
runs the one before it), when that commit is reachable. A missing ref is reported and skipped, never a pass that
judged nothing: the base is always there. Under --channel-base a shipped build whose commit can't be resolved or
fetched is a refusal instead: the channel holds rather than move unjudged against an app people run.

  1. new page, old relay: a method the page sends to open a chat (OPEN_PATH) that the old relay's
     policy.json does not list. The old relay refuses it and the chat never opens.
  2. new page, old relay: a key the merge's policy adds to an OPEN_PATH method, when the old relay still
     refuses unknown keys (no `stripping_unknown_params`, the P0 strip). Off the open path these are
     warnings: one control fails, not every chat.
  3. new relay, old page: a method the old page sends that the merge's policy drops. Every page still
     running the old build gets refused.
  4. new strict decoders: a line the pull request adds under cmux-tui/ or webviews/src/ that refuses
     unknown fields (`deny_unknown_fields`, `additionalProperties: false`, zod `.strict()`), and a resource
     operation the spec newly marks `"unknown_params": "refuse"` (`"extra": false` alone drops the field). Keep one strict on purpose (a token, a signature,
     a local config file) with `skew: strict <why>` on the line or the line above.
  5. new version-equality gates (cmuxterm-hq RFD 0246 rule 2): a line the pull request adds, in Rust, TypeScript,
     Swift or another supported source, that compares a peer's number to a protocol constant with ==, !=, === or !==
     (`hello.version != PROTOCOL_VERSION`). One equality means an older and a newer peer cannot talk at all. The
     gates already there are counted per file in GATES_ALLOWLIST, which can only shrink: a file over its count fails,
     a file under it fails until the count is lowered, and the list's total never grows. Accept a range
     (`MIN..=MAX`) and gate the feature on a capability instead. A peer that is a child process of the same app
     build says `compat: same-build <why>` on the line or the line above.

  protocol_skew_check.py --base SHA [--old SHA ...] [--nightly-feed URL] [--stable-feed URL] [--head REF]
  protocol_skew_check.py --channel-base URL ...
  protocol_skew_check.py --measure-gates      (every rule-5 gate in the working tree, as the allowlist's JSON)

--channel-base judges a Cloud machine build before its channel moves (cmux-tui-artifacts.yml point-machine-channel):
the base is the commit the channel serves now (what running machines run), so a skew those machines already have
only warns, and a new refusal of a shipped Mac app holds the channel (cmuxterm-hq RFD draft cross-version-ci-matrix).
"""
from __future__ import annotations

import argparse
import base64
import concurrent.futures
import json
import re
import subprocess
import sys
import urllib.request
from pathlib import Path

_CI_DIR = str(Path(__file__).resolve().parent)
if _CI_DIR not in sys.path:
    sys.path.insert(0, _CI_DIR)
import deadline_http  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cmux-next"))
import git_batch  # noqa: E402  (scripts/cmux-next: one cat-file, one fetch for a partial clone's missing blobs)

_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)

POLICY = "cmux-tui/crates/cmux-agent-pane-policy/policy.json"
PARAMS_RS = "cmux-tui/crates/cmux-agent-pane-policy/src/params.rs"
PAGE = "webviews/src/agent-session/"
RESOURCE_SPEC = "cmux-tui/spec/resource-operations-v2.json"
# The frames a chat sends before it shows anything: a refusal of one fails the chat, not one control.
OPEN_PATH = ("initialize", "session/new", "session/load", "session/resume", "_acpmux/attach",
             "_acpmux/sessions", "_acpmux/status")
NIGHTLY_FEED = "https://files-next.cmux.com/nightly-next/appcast-arm64.xml"  # scripts/ci/nightly_next_feed_watch.py
STABLE_FEED = "https://files-next.cmux.com/nightly-next/stable/appcast-arm64.xml"
SOURCE_COMMIT = re.compile(r"<cmux:sourceCommit[^>]*>\s*([0-9a-f]{40})\s*</cmux:sourceCommit>")
STRICT = re.compile(r"deny_unknown_fields|additionalProperties\"?\s*:\s*false|\.strict\(\)")
STRICT_PATHS = re.compile(r"^(cmux-tui/.*\.rs|webviews/src/.*\.(ts|tsx)|cmux-tui/spec/.*\.json)$")
ESCAPE = "skew: strict"
# RFD 0246 rule 2: `x != PROTOCOL_VERSION`, `PROTOCOL == y`, `!== CONTROL_PROTOCOL_VERSION`, `proto::PROTOCOL`.
_PROTO = r"(?:[A-Za-z_][A-Za-z0-9_]*(?:::|\.))*[A-Z0-9_]*PROTO(?:COL)?(?:_VERSION)?\b"
EQUALITY = re.compile(rf"(?:[!=]==?\s*{_PROTO})|(?:\b{_PROTO}\s*[!=]==?(?!=))")
EQUALITY_PATHS = re.compile(r"\.(rs|ts|tsx|swift)$")
EQUALITY_ESCAPE = "compat:"
# A test or bench file decodes nothing a peer sends: its fixtures and detectors (cmux-api-compat's
# tolerant_readers.rs) name `deny_unknown_fields` as text. Same set that ratchet skips.
TEST_PATH = re.compile(r"(_tests\.rs|/tests\.rs|\.test\.tsx?|\.spec\.tsx?)$|/(tests|benches|__tests__)/")
# A comment that names a strict decoder (prose about why a hello stays fixed) refuses nothing.
COMMENT = re.compile(r"^\s*(//|/\*|\*)")
# Rule 5 (RFD 0246 rule 2). A protocol constant: an upper-case name with PROTOCOL or PROTO as one of its
# `_` words (not SUBPROTOCOL, IPPROTO, SWITCHING_PROTOCOLS), or a peer-version constant named otherwise. A
# `*_NAME` constant names the protocol, not its version.
GATES_ALLOWLIST = "scripts/ci/protocol_version_gates.json"
GATE_CONST = re.compile(r"^(?:[A-Z0-9]+_)*(?:PROTOCOL|PROTO)(?:_[A-Z0-9]+)*$|^PROVIDER_VERSION$")
GATE_OP = re.compile(r"(?<![=!<>])(?:===|!==|==|!=)(?!=)")
GATE_HINT = re.compile(r"PROTO|PROVIDER_VERSION")
GATE_PATHS = re.compile(r"\.(rs|ts|tsx|mts|swift|kt|go)$")
GATE_SKIP = re.compile(r"(^|/)(vendor|ghostty|ghostty-next|node_modules|third_party)/|(^|/)[^/]*Tests?/|_test\.go$")
GATE_ESCAPE = "compat: same-build"
OPERAND_LEFT = re.compile(r"([\w:.]+)\s*$")
OPERAND_RIGHT = re.compile(r"^\s*([\w:.]+)")
CFG_TEST = re.compile(r"^\s*#\[cfg\(test\)\]\s*$")


def git(*args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(["git", *args], check=check, capture_output=True, text=True)


_SHOW_CACHE: dict[tuple[str, str], str | None] | None = None


def show(ref: str, path: str) -> str | None:
    if _SHOW_CACHE is not None:
        key = (ref, path)
        if key not in _SHOW_CACHE:
            done = git("show", f"{ref}:{path}", check=False)
            _SHOW_CACHE[key] = done.stdout if done.returncode == 0 else None
        return _SHOW_CACHE[key]
    done = git("show", f"{ref}:{path}", check=False)
    return done.stdout if done.returncode == 0 else None


QUOTES = "\"'`"
_PAGES: dict[tuple[str, str], str] = {}
_SHAS: dict[tuple[str, str], str] = {}  # (cwd, ref) -> commit, for one run: main() clears it (HEAD moves)


def page_text(ref: str) -> str:
    """Every file under PAGE at REF, read once per commit (one ls-tree, one cat-file), not one `git grep` per method.

    The gate asks about each added and dropped method against the head, the base and every shipped build; one
    `git grep` per question spawned hundreds of tree walks and held a loaded host's pre-push for 20+ minutes. A ref
    that does not resolve reads as an empty page, as the failed grep did."""
    named = (str(Path.cwd()), ref)
    if named not in _SHAS:
        done = git("rev-parse", "-q", "--verify", f"{ref}^{{commit}}", check=False)
        _SHAS[named] = done.stdout.strip() if done.returncode == 0 else ""
    sha = _SHAS[named]
    if not sha:
        return ""
    key = (named[0], sha)
    if key in _PAGES:
        return _PAGES[key]
    listing = git("ls-tree", "-r", "-z", "--full-tree", sha, "--", PAGE, check=False).stdout
    specs = [f"{sha}:{entry.split(chr(9), 1)[1]}" for entry in listing.split("\0")
             if entry and entry.split()[1] == "blob"]
    top = git("rev-parse", "--show-toplevel", check=False).stdout.strip() or "."
    # git_batch: a blobless clone (every lane checkout) gets the page's missing blobs in one fetch, not one each.
    parts = [blob.decode("utf-8", "replace") for blob in git_batch.cat_file(Path(top), specs).values() if blob]
    _PAGES[key] = text = "\n".join(parts)
    return text


def sends(ref: str, method: str) -> bool:
    """Whether the page at REF names METHOD as a string literal (what it sends; replies match too, harmlessly)."""
    # The `["'`]METHOD["'`]` match git grep ran, as nine substring finds: a regex with a leading class over the
    # whole page (megabytes, hundreds of methods a ref) costs seconds a method.
    text = page_text(ref)
    return any(f"{q}{method}{e}" in text for q in QUOTES for e in QUOTES)


def methods(policy: dict) -> set[str]:
    return set(policy.get("requests", [])) | set(policy.get("notifications", [])) | {policy.get("initialize", "")}


def known(policy: dict, method: str) -> set[str]:
    entry = policy.get("known_params", {}).get(method, {})
    return set(entry.get("params", [])) | {f"_meta.acpmux.{k}" for k in entry.get("acpmux", [])}


def fetch(url: str) -> str | None:
    try:
        # The CDN refuses Python's default User-Agent with a 403.
        request = urllib.request.Request(url, headers={"User-Agent": "protocol-skew-check/1"})
        _, raw, _ = _HTTP_POOL.request(request, 20.0, follow_redirects=True, raise_errors=True)
        return raw.decode("utf-8", "replace")
    except (OSError, ValueError):
        return None


STABLE_NOTES = "https://files-next.cmux.com/nightly-next/notes/{build}.json"


def notes_head(notes_url: str, build: str) -> str | None:
    # Stable items carry no sourceCommit; the build's notes file names its head.
    raw = fetch(notes_url.format(build=build))
    try:
        head = json.loads(raw).get("head") if raw else None
    except (ValueError, AttributeError):
        return None
    return head if isinstance(head, str) and re.fullmatch(r"[0-9a-f]{40}", head) else None


def shipped_builds(feed_url: str, notes_url: str | None = None) -> list[tuple[int, str | None]] | None:
    """Every build the feed still serves as (build, commit), highest first, one per commit (None: the feed could not
    be read). An item without sourceCommit falls back to notes_url's "head" when given; one neither names is
    (build, None): a shipped app whose commit is unknown, which --channel-base refuses to call judged."""
    feed = fetch(feed_url)
    if feed is None:
        return None
    raw_items: list[tuple[int, str, str | None]] = []
    for item in re.findall(r"<item>.*?</item>", feed, re.S):
        version = re.search(r"<sparkle:version>\s*(\d+)\s*</sparkle:version>", item)
        if not version:
            continue
        commit = SOURCE_COMMIT.search(item)
        raw_items.append((int(version.group(1)), version.group(1), commit.group(1) if commit else None))
    need_notes: list[str] = []
    if notes_url:
        for _, v_str, sha in raw_items:
            if sha is None and v_str not in need_notes:
                need_notes.append(v_str)
    resolved_notes: dict[str, str | None] = {}
    if len(need_notes) > 1 and notes_url:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(need_notes))) as pool:
            futs = {v_str: pool.submit(notes_head, notes_url, v_str) for v_str in need_notes}
            for v_str in need_notes:
                resolved_notes[v_str] = futs[v_str].result()
    elif need_notes and notes_url:
        resolved_notes[need_notes[0]] = notes_head(notes_url, need_notes[0])
    builds: list[tuple[int, str | None]] = [
        (v_int, sha if sha is not None else resolved_notes.get(v_str))
        for v_int, v_str, sha in raw_items
    ]
    out: list[tuple[int, str | None]] = []
    seen: set[str] = set()
    for build, sha in sorted(builds, key=lambda b: b[0], reverse=True):
        if sha is not None and sha in seen:
            continue
        if sha is not None:
            seen.add(sha)
        out.append((build, sha))
    return out


def shipped_commits(feed_url: str, notes_url: str | None = None) -> list[str] | None:
    """Every resolved commit the feed still serves, highest first (None: the feed could not be read)."""
    builds = shipped_builds(feed_url, notes_url)
    return None if builds is None else [sha for _, sha in builds if sha]


def nightly_commit(feed_url: str) -> str | None:
    # The highest build's commit: the nightly an updated app runs.
    commits = shipped_commits(feed_url)
    return commits[0] if commits else None


def channel_commit(url: str) -> str | None:
    """The commit a signed channel file serves ({"payload": base64 JSON, ...}). Read to pick a base, not trusted:
    a bucket writer who forges it can only hide skews the forged commit already has."""
    text = fetch(url)
    try:
        envelope = json.loads(text or "")
        payload = json.loads(base64.b64decode(envelope["payload"]))
        sha = payload["commit"]
    except (ValueError, KeyError, TypeError):
        return None
    return sha if isinstance(sha, str) and re.fullmatch(r"[0-9a-f]{40}", sha) else None


def reachable(ref: str) -> bool:
    if git("cat-file", "-e", f"{ref}^{{commit}}", check=False).returncode == 0:
        return True
    shallow = git("rev-parse", "--is-shallow-repository", check=False).stdout.strip() == "true"
    git("fetch", "-q", *(["--depth=1"] if shallow else []), "origin", ref, check=False)
    return git("cat-file", "-e", f"{ref}^{{commit}}", check=False).returncode == 0


def judge_relay(head: str, old: str, label: str) -> tuple[list[str], list[str]]:
    """Rules 1 to 3 against OLD; (failures, warnings)."""
    fail: list[str] = []
    warn: list[str] = []
    new_text, old_text = show(head, POLICY), show(old, POLICY)
    if new_text is None or old_text is None:
        return fail, [f"{label}: no {POLICY} to compare"]
    new, prior = json.loads(new_text), json.loads(old_text)
    old_strips = "stripping_unknown_params" in (show(old, PARAMS_RS) or "")
    added = methods(new) - methods(prior)
    for method in sorted(added):
        if not sends(head, method):
            continue
        line = f"{label}: the page sends {method}, which that relay does not allow"
        (fail if method in OPEN_PATH else warn).append(line + (", so no chat opens" if method in OPEN_PATH else ""))
    if not old_strips:
        for method in sorted(methods(new) & methods(prior)):
            keys = sorted(known(new, method) - known(method=method, policy=prior))
            if keys:
                line = f"{label}: {method} gains {', '.join(keys)}, and that relay refuses keys it does not know"
                (fail if method in OPEN_PATH else warn).append(line)
    for method in sorted(methods(prior) - methods(new)):
        if sends(old, method):
            fail.append(f"{label}: the page there sends {method}, which this relay no longer allows")
    return fail, warn


def added_lines(base: str, head: str, roots: tuple[str, ...] = ("cmux-tui", "webviews/src"),
                paths: re.Pattern = STRICT_PATHS) -> list[tuple[str, int, str, str]]:
    """(path, line, text, the line above) for every line HEAD adds over BASE under ROOTS matching PATHS."""
    diff = git("diff", "--unified=1", "--no-color", f"{base}...{head}", "--", *roots).stdout
    out: list[tuple[str, int, str, str]] = []
    path, number, previous = "", 0, ""
    for raw in diff.splitlines():
        if raw.startswith("+++ "):
            path = raw[6:] if raw.startswith("+++ b/") else ""
        elif raw.startswith("@@"):
            number = int(re.match(r"@@ -\S+ \+(\d+)", raw).group(1)) - 1
            previous = ""
        elif raw.startswith("+") and path:
            number += 1
            if paths.search(path):
                out.append((path, number, raw[1:], previous))
            previous = raw[1:]
        elif raw.startswith(" "):
            number += 1
            previous = raw[1:]
    return out


def judge_decoders(base: str, head: str) -> list[str]:
    fail = []
    for path, number, text, above in added_lines(base, head):
        if path == RESOURCE_SPEC:
            continue
        if COMMENT.match(text) or TEST_PATH.search(path):
            continue
        if STRICT.search(text) and ESCAPE not in text and ESCAPE not in above:
            fail.append(f"{path}:{number}: a new decoder refuses unknown fields ({text.strip()[:80]}); "
                        f"an older or newer peer's chat fails on it. Ignore unknown fields, or say "
                        f"`{ESCAPE} <why>` beside it")
    new_spec, old_spec = show(head, RESOURCE_SPEC), show(base, RESOURCE_SPEC)
    if new_spec and old_spec:
        # `"extra": false` alone drops an undeclared param (catalog_validation.rs, #49712); only
        # `"unknown_params": "refuse"` refuses the request. Only an operation the old peer already knows can be
        # skewed: a new operation (born strict or not) has no older caller to send it unknown params.
        old_ops, new_ops = strict_ops(old_spec), strict_ops(new_spec)
        flipped = sorted(name for name, strict in new_ops.items() if strict and old_ops.get(name) is False)
        if flipped:
            fail.append(f"{RESOURCE_SPEC}: {len(flipped)} more operation(s) refuse unknown params "
                        f"(\"unknown_params\": \"refuse\"): {', '.join(flipped[:5])}")
    return fail


def judge_equality(base: str, head: str) -> list[str]:
    """RFD 0246 rule 2: no new `==`/`!=` between a peer's version and a protocol constant."""
    fail = []
    for path, number, text, above in added_lines(base, head, (".",), EQUALITY_PATHS):
        if COMMENT.match(text) or TEST_PATH.search(path) or "assert" in text:
            continue
        if EQUALITY.search(text) and EQUALITY_ESCAPE not in text and EQUALITY_ESCAPE not in above:
            fail.append(f"{path}:{number}: a new equality gate on a protocol version ({text.strip()[:80]}); "
                        f"an older or newer peer is refused outright. Accept a range and gate the feature on a "
                        f"capability (cmuxterm-hq RFD 0246 rule 2), or say `compat: same-build <why>` beside it")
    return fail


def strict_ops(spec: str) -> dict[str, bool]:
    """Each operation's name and whether it refuses unknown params; False means it takes them."""
    try:
        tree = json.loads(spec)
    except ValueError:
        return {}
    found: dict[str, bool] = {}

    def walk(node: object, name: str) -> None:
        if isinstance(node, dict):
            params = node.get("params")
            if isinstance(params, dict):
                found[name] = params.get("unknown_params") == "refuse"
            for key, child in node.items():
                walk(child, key)
        elif isinstance(node, list):
            for child in node:
                walk(child, name)

    walk(tree, "")
    return found


def _last(operand: str) -> str:
    return re.split(r"::|\.", operand)[-1] if operand else ""


def is_gate(text: str) -> bool:
    """Whether TEXT compares a peer's value for equality with a protocol constant (and not two constants)."""
    for op in GATE_OP.finditer(text):
        left = OPERAND_LEFT.search(text[:op.start()])
        right = OPERAND_RIGHT.search(text[op.end():])
        sides = [_last(m.group(1)) if m else "" for m in (left, right)]
        consts = [bool(GATE_CONST.match(side)) and not side.endswith("_NAME") for side in sides]
        if any(consts) and not all(re.fullmatch(r"[A-Z0-9_]+", side or "x") for side in sides):
            return True
    return False


def gates(path: str, text: str) -> list[tuple[int, str]]:
    """(line, text) of each rule-5 gate in PATH's TEXT, outside tests, comments and `compat: same-build` lines."""
    if not GATE_PATHS.search(path) or TEST_PATH.search(path) or GATE_SKIP.search(path):
        return []
    out: list[tuple[int, str]] = []
    above = ""
    for number, line in enumerate(text.splitlines(), 1):
        if path.endswith(".rs") and CFG_TEST.match(line):
            break  # a Rust file's `#[cfg(test)] mod tests` sits at its end: nothing below decodes a peer
        if (GATE_HINT.search(line) and not COMMENT.match(line) and GATE_ESCAPE not in line
                and GATE_ESCAPE not in above and is_gate(line)):
            out.append((number, line.strip()))
        above = line
    return out


def _parse_allowlist(text: str | None) -> dict[str, int]:
    if not text:
        return {}
    return {path: int(entry["count"]) for path, entry in json.loads(text).get("gates", {}).items()}


def allowlist(ref: str) -> dict[str, int]:
    return _parse_allowlist(show(ref, GATES_ALLOWLIST))


def judge_gates(base: str, head: str) -> list[str]:
    """Rule 5 over the files BASE...HEAD touches, and the files whose allowlist entry it changes."""
    changed = [p for p in git("diff", "--name-only", "--no-renames", f"{base}...{head}").stdout.splitlines()
               if GATE_PATHS.search(p)]
    head_allow_text = show(head, GATES_ALLOWLIST)
    base_allow_text = show(base, GATES_ALLOWLIST)
    allowed, before = _parse_allowlist(head_allow_text), _parse_allowlist(base_allow_text)
    paths = sorted(set(changed) | {p for p in set(allowed) | set(before) if allowed.get(p) != before.get(p)})
    top = git("rev-parse", "--show-toplevel", check=False).stdout.strip() or "."
    head_sha = git("rev-parse", f"{head}^{{commit}}").stdout.strip()
    blobs = git_batch.cat_file(Path(top), [f"{head_sha}:{p}" for p in paths]) if paths else {}
    fail: list[str] = []
    for path in paths:
        blob = blobs.get(f"{head_sha}:{path}")
        found = gates(path, blob.decode("utf-8", "replace")) if blob else []
        limit = allowed.get(path, 0)
        if len(found) > limit:
            where = "; ".join(f"{path}:{n} ({t[:70]})" for n, t in found)
            fail.append(f"{path}: {len(found)} protocol-version equality gate(s), {limit} allowed ({where}). "
                        f"An old peer and a new one cannot talk across `==`/`!=` on a version: accept a range and "
                        f"gate the feature on a capability (RFD 0246 rule 2), or, for a child process of the same "
                        f"app build, say `{GATE_ESCAPE} <why>` beside it")
        elif len(found) < limit:
            fail.append(f"{path}: {GATES_ALLOWLIST} allows {limit} version gate(s), {len(found)} left; lower it "
                        f"to {len(found)} (the allowlist only shrinks)")
    if base_allow_text is not None and head_allow_text is None:
        fail.append(f"{GATES_ALLOWLIST}: removed; it is the ratchet's list and only shrinks (RFD 0246 rule 2)")
    # The pull request that adds the list has nothing to shrink from; its counts are still judged per file above.
    elif base_allow_text is not None and sum(allowed.values()) > sum(before.values()):
        fail.append(f"{GATES_ALLOWLIST}: allows {sum(allowed.values())} version gates, the base {sum(before.values())}; "
                    f"the allowlist only shrinks (RFD 0246 rule 2)")
    return fail


def measure_gates() -> dict:
    """Every rule-5 gate in the working tree, shaped as GATES_ALLOWLIST's `gates`."""
    listed = git("grep", "-l", "-I", "-E", GATE_HINT.pattern, check=False).stdout.splitlines()
    out: dict = {}
    for path in sorted(listed):
        found = gates(path, Path(path).read_text(errors="replace"))
        if found:
            out[path] = {"count": len(found), "lines": [n for n, _ in found]}
    return out


def main(argv: list[str] | None = None) -> int:
    if argv is None:
        argv = sys.argv[1:]
    if "--measure-gates" in argv:
        found = measure_gates()
        print(json.dumps({"total": sum(e["count"] for e in found.values()), "gates": found}, indent=2))
        return 0
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    base = parser.add_mutually_exclusive_group(required=True)
    base.add_argument("--base")
    base.add_argument("--channel-base", help="a channel file URL: its commit is the base (what running machines run)")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--old", action="append", default=[], help="another deployed commit to judge against")
    parser.add_argument("--nightly-feed", default=NIGHTLY_FEED, help="'' skips the NIGHTLY builds")
    parser.add_argument("--stable-feed", default=STABLE_FEED, help="'' skips the stable builds")
    parser.add_argument("--stable-notes", default=STABLE_NOTES, help="notes/{build}.json URL: a stable item's commit")
    args = parser.parse_args(argv)
    global _SHOW_CACHE
    _SHAS.clear()
    _SHOW_CACHE = {}
    try:
        if args.channel_base:
            args.base = channel_commit(args.channel_base)
            if not args.base or not reachable(args.base):
                print(f"protocol skew: the channel's commit could not be read ({args.base or args.channel_base})")
                return 2
        olds = [(args.base, "base")] + [(sha, f"old {sha[:11]}") for sha in args.old]
        seen = {sha for sha, _ in olds}
        # A shipped build the gate cannot judge (its commit unknown or not fetchable). Before a channel moves that is a
        # refusal, not a pass: the hold must not mean "judged every build but the ones it could not find" (RFD 0247: a
        # missing cell is red). A PR's gate only notes it: one unfetchable NIGHTLY must not red every pull request.
        unjudged: list[str] = []
        feed_specs = [
            spec for spec in (("nightly", args.nightly_feed, None), ("stable", args.stable_feed, args.stable_notes))
            if spec[1]
        ]
        if len(feed_specs) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=len(feed_specs)) as pool:
                feed_results = list(pool.map(lambda s: shipped_builds(s[1], s[2]), feed_specs))
        else:
            feed_results = [shipped_builds(s[1], s[2]) for s in feed_specs]
        for (name, feed, _notes), builds in zip(feed_specs, feed_results):
            if not builds:
                print(f"protocol skew: no {name} build could be read from {feed}")
            for build, sha in builds or []:
                if sha is None:
                    unjudged.append(f"{name} build {build}: its commit could not be resolved (no sourceCommit, no "
                                    f"notes head), so it was not judged")
                    continue
                if sha in seen:
                    continue
                seen.add(sha)
                if reachable(sha):
                    olds.append((sha, f"{name} {sha[:11]}"))
                else:
                    unjudged.append(f"{name} {sha[:11]}: build {build}'s commit was not reachable, so it was not judged")
        failures: list[str] = []
        for ref, label in olds:
            fail, warn = judge_relay(args.head, ref, label)
            # A skew the base already has against this build is not this change's: it fails the base and every PR
            # alike, and only a change on that old side (or it aging out of the feed) clears it.
            on_base = set(judge_relay(args.base, ref, label)[0]) if ref != args.base else set()
            failures += [line for line in fail if line not in on_base]
            for line in warn + [f"{line} (already on the base)" for line in fail if line in on_base]:
                print(f"::warning::protocol skew: {line}")
        failures += judge_decoders(args.base, args.head)
        failures += judge_equality(args.base, args.head)
        if args.channel_base:
            failures += unjudged
        else:
            for line in unjudged:
                print(f"protocol skew: {line}")
        failures += judge_gates(args.base, args.head)
        for line in failures:
            print(f"::error::protocol skew: {line}")
        judged = ", ".join(label for _, label in olds)
        print(f"protocol skew: {len(failures)} refusal(s) against {judged}")
        return 1 if failures else 0
    finally:
        _SHOW_CACHE = None


if __name__ == "__main__":
    sys.exit(main())
