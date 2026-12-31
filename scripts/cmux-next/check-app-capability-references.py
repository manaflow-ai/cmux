#!/usr/bin/env python3
"""Fails when the cmux-next app references a daemon capability no same-tree daemon can serve.

check-daemon-capabilities.sh starts the bundled cmux-tui and checks that it
serves every capability in DaemonCapability.required and .optional
(plans/cmux-next/daemon-capabilities.json). That export is generated from the
Swift lists (and the base autofix can rewrite it), so a capability the app gates
on through another constant (`Foo.capability`,
`"session-journal-v1"` in a `supports(...)` call) was never checked: when the
daemon dropped or renamed it, the feature went dark with no red build. This
check closes that gap from the source, with no build. check-daemon-capabilities.sh
runs it first (every non-Release app bundle phase, the cmux-next package job,
nightly and release); the cmux-next lanes' push guard runs it too.

It reads every Swift file under Packages/macOS/CmuxNext/Sources and collects the
capability references:
  gate sites      `supports(X)`, `require(X)`, `requires: X` and every
                  `let <name>Capability = "..."` / `let capability = "..."`
                  constant (the app turns a feature on or off with them)
  refusal sites   `needsDaemonCapability(X)` (an action bound unavailable or
                  refused with "not available in this version" or "restart to
                  update")
  the list        every case of `enum DaemonCapability` (cmux-tui/spec/gui-capabilities.json, which the
                  build turns into the enum; DaemonEndpoint.swift at a revision before it), read
                  with check-daemon-capabilities-fresh.py's parser, which also gives the lists
X resolves when it is a string literal, `DaemonCapability.NAME.rawValue` (or
`DaemonCapability.NAME`), `Self.NAME`, `Type.NAME` or a bare constant of the
enclosing type; other expressions forward a value from elsewhere and are not
references. Named gaps: values passed through variables, tuples or arrays
(`supports(docks)`), `capabilities.contains(...)`, and constants initialized
from another constant are not followed; the DaemonCapability lists plus the
identify probe still cover those that use a DaemonCapability case.

It reads every Rust file of cmux-tui-core (the crate whose `identify`
advertises the daemon's capabilities) and of the cmux-tui crates it depends on
directly, and collects the capability strings it
defines: `const|static *CAPABILIT*: &str = "..."` and the string literals in
server/capabilities.rs.

Rules (each violation names the file and line):
  1. A capability the daemon source defines that the app references must be in
     DaemonCapability.required or .optional, so check-daemon-capabilities.sh
     proves the bundled binary serves it (and RefusalStrings says "restart to
     update" for an older daemon). CONDITIONAL lists the few the daemon serves
     only beside a sidecar binary.
  2. A capability the daemon source does not define may appear only at a
     refusal site (a feature not built yet, shown as "not available in this
     version"), in DaemonCapability.unservedByBundledDaemon, in PEERS (a
     capability of another server, not cmux-tui), or in the bundled acpmux's own
     capability list (ACPMUX_LIST: the ids its `initialize` advertises in
     `_meta.acpmux.capabilities`, read from the same tree, so a gate on a name
     acpmux does not define still fails). At a gate site it is the
     error class P10 forbids: the feature waits for a capability the bundled
     daemon never serves.
  3. An unservedByBundledDaemon entry the daemon source now defines moves to
     optional.
  4. A capability is a case of DaemonCapability: a static of the catalog type (in
     DaemonEndpoint.swift or an extension in any file) that is or may be a String
     (stored or computed, typed String or untyped, or a func returning one) is in
     no list, so the export, check-daemon-capabilities.sh and DaemonCompatibility
     never see it, and the gate APIs take any String, so it compiles at a gate.
     check-daemon-capabilities-fresh.py's catalog_strays finds them for both checks.
     A stopgap with known gaps (a static in a type nested in an extension, a
     `typealias` of String, a brace in a string literal of the catalog body, a
     two-part name such as `DaemonCapability.More.orphan` at a gate): the fix is
     typed gates (architecture-refactor-DESIGN.md slice B6), which deletes this
     rule and catalog_strays.

Usage: check-app-capability-references.py [--repo ROOT] [--list]
  --list prints every reference (capability, kind, file:line) and exits 0.
"""
from __future__ import annotations

import argparse
import importlib.util
import multiprocessing
import os
import re
import sys
import threading
from dataclasses import dataclass
from pathlib import Path

# The catalog parser shared with the export's freshness check (one way to read the lists).
_FRESH = importlib.util.spec_from_file_location(
    "check_daemon_capabilities_fresh", Path(__file__).resolve().parent / "check-daemon-capabilities-fresh.py")
fresh = importlib.util.module_from_spec(_FRESH)
_FRESH.loader.exec_module(fresh)
CATALOG = "DaemonCapability"

SWIFT_ROOT = "Packages/macOS/CmuxNext/Sources"
RUST_ROOT = "cmux-tui/crates/cmux-tui-core/src"
# identify's list: its string literals are capabilities too ("attach-identity-v1").
RUST_LIST = "cmux-tui/crates/cmux-tui-core/src/server/capabilities.rs"
ENDPOINT = "Packages/macOS/CmuxNext/Sources/CmuxNextDaemon/Connection/DaemonEndpoint.swift"
# The bundled acpmux's capability list: the `id: "..."` of each entry, which its `initialize` advertises.
ACPMUX_LIST = "cmux-tui/crates/acpmux/src/capabilities.rs"

# Served by cmux-tui only under a host condition (a sidecar binary beside it,
# or a cmux Cloud host), so the isolated identify probe of
# check-daemon-capabilities.sh cannot require it.
CONDITIONAL = {
    "apps-v1": "only with cmux-app-host beside the binary (cmux-tui-core apps.rs advertised())",
    "fs-v1": "only on a cmux Cloud host: a root-owned image stamp and the model plane identity (cmux-tui link/cloud_fs.rs)",
    "agent-session-start-owner-cloud-v1": "only on a cmux Cloud VM with no team evidence (cmux-tui-core server/capabilities.rs serves_owner_cloud_start)",
    "agent-session-start-credentials-v1": "only on a cmux Cloud VM with no team evidence, beside agent-session-start-owner-cloud-v1 (cmux-tui-core server/capabilities.rs serves_owner_cloud_start)",
    "agent-session-start-codex-credentials-v1": "only on a cmux Cloud VM with no team evidence, beside agent-session-start-credentials-v1 (cmux-tui-core server/capabilities.rs serves_owner_cloud_start); the app updates a machine without it before a Codex start carries a credential (cmux#45774)",
    "agent-session-start-endpoint-credentials-v1": "only on a cmux Cloud VM with no team evidence, beside agent-session-start-credentials-v1 (cmux-tui-core server/capabilities.rs serves_owner_cloud_start); the app updates a machine without it before a start carries an endpoint credential (cmux-tui docs/model-connections.md Revision 3)",
    "agent-session-start-subscription-credentials-v1": "only on an owner Cloud VM beside agent-session-start-credentials-v1 (cmux-tui-core server/capabilities.rs serves_owner_cloud_start)",
    "agent-session-bound-credentials-v1": "only on an owner Cloud VM, where credential writes name the tab's durable session (cmux-tui-core server/capabilities.rs serves_owner_cloud_start)",
    "agent-session-credential-withdrawal-v1": "only on an owner Cloud VM beside agent-session-bound-credentials-v1 (cmux-tui-core server/capabilities.rs serves_owner_cloud_start); the owner's Mac withdraws credentials by scoped binding",
    "agent-session-start-claude-machine-login-v1": "only on an owner Cloud VM beside agent-session-start-credentials-v1 (cmux-tui-core server/capabilities.rs serves_owner_cloud_start); a Claude launch ready through the machine's own sign-in selects it",
    "agent-session-credential-reattach-v1": "only on an owner Cloud VM beside agent-session-start-credentials-v1 (cmux-tui-core server/capabilities.rs serves_owner_cloud_start); a respawn there waits for the owner's Mac to deliver the credential again on reattach",
    "agent-session-start-hosted-mcp-v1": "only on an owner Cloud VM beside agent-session-start-credentials-v1 (cmux-tui-core server/capabilities.rs serves_owner_cloud_start); narrows cmux-hosted to the chat's picked MCP servers",
    "agent-session-prewarm-v1": "only on a cmux Cloud VM with no team evidence, beside agent-session-start-owner-cloud-v1 (cmux-tui-core server/capabilities.rs serves_owner_cloud_start); the app warms a Cloud send's agent only where it is served (cmux#45953)",
    "agent-session-prewarm-chat-folder-v1": "only on a cmux Cloud VM with no team evidence, beside agent-session-prewarm-v1 (cmux-tui-core server/capabilities.rs serves_owner_cloud_start); the app warms a no-folder Cloud start's agent in its own ~/chats/<id> only where it is served",
    "agent-session-prewarm-claude-auth-v1": "only on a cmux Cloud VM with no team evidence, beside agent-session-prewarm-v1 (cmux-tui-core server/capabilities.rs serves_owner_cloud_start); the app sends a prewarm's Claude auth choice only where it is served (cmux#64654)",
    "agent-session-prewarm-trust-v1": "only on a cmux Cloud VM with no team evidence, beside agent-session-prewarm-v1 (cmux-tui-core server/capabilities.rs serves_owner_cloud_start); the app records a copied folder's trust on the prewarm only where it is served, else trusts it first as before",
    "agent-session-prewarm-early-v1": "only on a cmux Cloud VM with no team evidence, beside agent-session-prewarm-v1 (cmux-tui-core server/capabilities.rs serves_owner_cloud_start); the app starts folder trust and agent prewarm by workspace_key before opening the tab only where it is served",
}

# Capabilities of other servers that the app gates on with the same helpers.
PEERS = {
    "serve.owner-pid": "the computer-use helper's manifest (CuaHelperManifestReader)",
    "serve.motion": "the computer-use helper's manifest (CuaHelperManifestReader)",
    "optchat-chief-brain": "the cloud pairing server (CloudPairingSource)",
}

GATE, REFUSAL, LISTED = "gate", "refusal", "listed"
TYPE_DECL = re.compile(r"\b(?:struct|enum|class|actor|extension|protocol)\s+(?!(?:func|var|let|subscript|init)\b)([A-Za-z_][\w.]*)[^{;]*\{")
CONSTANT = re.compile(r'\blet\s+([A-Za-z_]\w*)\s*(?::\s*String\s*)?=\s*"([^"\\]*)"')
CALLS = (
    (re.compile(r"\bsupports\(\s*([^()]*?)\s*\)"), GATE),
    (re.compile(r"\brequire\(\s*([^(),]*?)\s*[,)]"), GATE),
    (re.compile(r"\brequires:\s*([^,()\[\]]+?)\s*[,)]"), GATE),
    (re.compile(r"\bneedsDaemonCapability\(\s*([^()]*?)\s*\)"), REFUSAL),
)
CALL_NAMES = {pattern: re.match(r"\\b(\w+)", pattern.pattern).group(1) for pattern, _ in CALLS}
RUST_CONST = re.compile(r'\b(?:const|static)\s+([A-Z0-9_]*CAPABILIT[A-Z0-9_]*)\s*:\s*&(?:\'static\s+)?str\s*=\s*"([^"]+)"')


@dataclass(frozen=True)
class Ref:
    capability: str
    kind: str
    where: str


_MASK_NEXT = re.compile(r'//|/\*|"|#{1,7}"')
_NOT_NL = re.compile(r"[^\n]")
_STRING_STOPS: dict[tuple[int, bool], re.Pattern] = {}


def mask(source: str) -> str:
    """Comments and string contents blanked (same length, line breaks kept), for scope and call matching.

    Handles raw strings (`#"..."#`), multi-line strings and quotes nested in
    `\\( ... )` interpolations, so braces inside strings never shift a scope.
    Each scan jumps to the next character that can start or end a token, so a
    file costs regex time, not one Python step per character.
    """
    out: list[str] = []
    n, i, kept = len(source), 0, 0

    def blank(a: int, b: int) -> None:
        nonlocal kept
        b = min(b, n)
        if b <= a:
            return
        out.append(source[kept:a])
        out.append(_NOT_NL.sub(" ", source[a:b]))
        kept = b

    def string_end(i: int) -> int:
        """Index just past the string literal that starts at i (at `#` or `"`)."""
        hashes = 0
        while i + hashes < n and source[i + hashes] == "#":
            hashes += 1
        j = i + hashes
        multi = source.startswith('"""', j)
        close = ('"""' if multi else '"') + "#" * hashes
        j += 3 if multi else 1
        escape = "\\" + "#" * hashes
        stops = _STRING_STOPS.get((hashes, multi))
        if stops is None:
            alts = [re.escape(escape), re.escape(close)] + ([] if multi else ["\n"])
            stops = _STRING_STOPS[(hashes, multi)] = re.compile("|".join(alts))
        while j < n:
            m = stops.search(source, j)
            if not m:
                return n
            j = m.start()
            if source.startswith(escape + "(", j):
                j += len(escape) + 1
                depth = 1
                while j < n and depth:
                    if source[j] == '"' or (source[j] == "#" and source.startswith('"', j + 1)):
                        j = string_end(j)
                        continue
                    depth += {"(": 1, ")": -1}.get(source[j], 0)
                    j += 1
                continue
            if source.startswith(escape, j):
                j += len(escape) + 1
                continue
            if source.startswith(close, j):
                return j + len(close)
            if source[j] == "\n" and not multi:
                return j
            j += 1
        return n

    while i < n:
        m = _MASK_NEXT.search(source, i)
        if not m:
            break
        i = m.start()
        if source.startswith("//", i):
            j = source.find("\n", i)
            j = n if j < 0 else j
            blank(i, j)
            i = j
        elif source.startswith("/*", i):
            j = source.find("*/", i + 2)
            j = n if j < 0 else j + 2
            blank(i, j)
            i = j
        else:
            j = string_end(i)
            q = source.index('"', i)
            blank(q + 1, j - 1)
            i = j
    out.append(source[kept:])
    return "".join(out)


def brace_ends(masked: str) -> dict[int, int]:
    """{index of a `{`: index just past its matching `}`, or len(masked) when it has none}."""
    ends, stack = {}, []
    for m in re.finditer(r"[{}]", masked):
        if m.group() == "{":
            stack.append(m.start())
        elif stack:
            ends[stack.pop()] = m.start() + 1
    for p in stack:
        ends[p] = len(masked)
    return ends


_EXPR_LITERAL = re.compile(r'"[^"\\]*"')
_EXPR_CATALOG = re.compile(CATALOG + r"\.([A-Za-z_]\w*)(?:\.rawValue)?")
_EXPR_SELF_RAW = re.compile(r"Self\.([A-Za-z_]\w*)\.rawValue")
_EXPR_QUAL = re.compile(r"(?:Self|([A-Z]\w*))\.([A-Za-z_]\w*)")
_EXPR_IDENT = re.compile(r"[A-Za-z_]\w*")
_CALL_BYTES = (b"supports(", b"require(", b"requires:", b"needsDaemonCapability(")
_CALL_BYTES_RE = re.compile(rb"\b(?:supports\(|require\(|requires:|needsDaemonCapability\()")
_CAP_CONST_BYTES_RE = re.compile(rb'\blet\s+(?:[A-Za-z_]\w*Capability|capability)\s*(?::\s*String\s*)?=\s*"')


def _decode_utf8(raw: bytes) -> str:
    text = raw.decode("utf-8")
    return text.replace("\r\n", "\n").replace("\r", "\n") if "\r" in text else text


def _walk_sorted_ext(base: Path, suffix: str) -> list[Path]:
    if not base.is_dir():
        return []
    found: list[Path] = []
    stack = [os.fspath(base)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                        elif entry.name.endswith(suffix):
                            found.append(Path(entry.path))
                    except OSError:
                        pass
        except OSError:
            pass
    found.sort()
    return found


def _walk_sorted_ext_rel(base: Path, repo: Path, suffix: str) -> list[tuple[str, str]]:
    if not base.is_dir():
        return []
    base_str = os.fspath(base)
    repo_str = os.fspath(repo)
    rel_base = os.path.relpath(base_str, repo_str).replace(os.sep, "/")
    init_prefix = "" if rel_base == "." else f"{rel_base}/"
    found: list[tuple[str, str]] = []
    stack = [(base_str, init_prefix)]
    while stack:
        cur, prefix = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, f"{prefix}{entry.name}/"))
                        elif entry.name.endswith(suffix):
                            found.append((entry.path, f"{prefix}{entry.name}"))
                    except OSError:
                        pass
        except OSError:
            pass
    found.sort(key=lambda item: item[0])
    return found


def _needed_key(expr: str, owner: str | None) -> tuple[str, str] | None:
    """Return the `(owner, name)` key that `resolve` would query in `by_type`, or None."""
    if _EXPR_LITERAL.fullmatch(expr):
        return None
    match = _EXPR_CATALOG.fullmatch(expr)
    if match:
        return (CATALOG, match.group(1))
    match = _EXPR_SELF_RAW.fullmatch(expr)
    if match and owner == CATALOG:
        return (CATALOG, match.group(1))
    match = _EXPR_QUAL.fullmatch(expr)
    if match:
        return (match.group(1) or owner or "", match.group(2))
    if _EXPR_IDENT.fullmatch(expr) and owner:
        return (owner, expr)
    return None


class SwiftFile:
    def __init__(self, path: Path, rel: str, text: str | None = None):
        self.rel = rel
        self.text = path.read_text(encoding="utf-8") if text is None else text
        self.masked = mask(self.text)
        self.scopes = []  # (start, end, type name)
        ends = brace_ends(self.masked)
        for match in TYPE_DECL.finditer(self.masked):
            self.scopes.append((match.end(), ends[match.end() - 1], match.group(1).split(".")[-1]))
        # Constants: masked text locates them outside comments, the raw text gives the value.
        self.constants = []  # (pos, name, value, type)
        if "let" in self.masked and '"' in self.masked:
            for match in CONSTANT.finditer(self.masked):
                raw = CONSTANT.match(self.text, match.start())
                if raw:
                    self.constants.append((match.start(), raw.group(1), raw.group(2), self.type_at(match.start())))

    def type_at(self, pos: int) -> str | None:
        inner = [s for s in self.scopes if s[0] <= pos < s[1]]
        return min(inner, key=lambda s: s[1] - s[0])[2] if inner else None

    def line(self, pos: int) -> int:
        return self.text.count("\n", 0, pos) + 1


_PASS1_NEED_ENDPOINT = False
_PASS2_NEEDED_RE: re.Pattern[bytes] | None = None
_PASS2_NEEDED_BYTES: list[tuple[bytes, bytes]] = []


def _swift_pass1_chunk(
    chunk: list[tuple[int, str, str]],
) -> tuple[
    list[tuple[int, str, list[tuple[str, str, str]], list[Ref], list[tuple[str, int, str, str | None]], list[str], tuple[str, str] | None]],
    list[tuple[int, list[str]]],
    list[tuple[int, str, str]],
    set[tuple[str, str]],
]:
    parsed_items = []
    catalog_strays_items = []
    deferred_items = []
    needed_keys: set[tuple[str, str]] = set()
    need_endpoint = _PASS1_NEED_ENDPOINT
    for idx, full, rel in chunk:
        with open(full, "rb") as handle:
            raw = handle.read()
        has_call = any(needle in raw for needle in _CALL_BYTES) and bool(_CALL_BYTES_RE.search(raw))
        has_cap_const = (
            b"let" in raw
            and b'"' in raw
            and (b"capability" in raw or b"Capability" in raw)
            and bool(_CAP_CONST_BYTES_RE.search(raw))
        )
        has_catalog = b"DaemonCapability" in raw
        is_endpoint = need_endpoint and rel == ENDPOINT
        if has_call or has_cap_const or is_endpoint:
            f = SwiftFile(Path(full), rel, text=_decode_utf8(raw))
            type_consts = [(name, value, owner) for _, name, value, owner in f.constants if owner]
            gate_refs = [
                Ref(value, GATE, f"{f.rel}:{f.line(pos)}")
                for pos, name, value, owner in f.constants
                if owner != CATALOG and (name == "capability" or name.endswith("Capability"))
            ]
            sites: list[tuple[str, int, str, str | None]] = []
            if has_call:
                for pattern, kind in CALLS:
                    if CALL_NAMES[pattern] not in f.masked:
                        continue
                    for match in pattern.finditer(f.masked):
                        expr_start = match.start(1)
                        expr = f.text[expr_start:match.end(1)].strip()
                        owner = f.type_at(expr_start)
                        sites.append((kind, f.line(expr_start), expr, owner))
                        key = _needed_key(expr, owner)
                        if key is not None:
                            needed_keys.add(key)
            file_strays = fresh.catalog_strays(f.text, f.rel) if CATALOG in f.text else []
            endpoint_data = (f.text, f.masked) if is_endpoint else None
            parsed_items.append((idx, rel, type_consts, gate_refs, sites, file_strays, endpoint_data))
        else:
            if has_catalog:
                file_strays = fresh.catalog_strays(_decode_utf8(raw), rel)
                if file_strays:
                    catalog_strays_items.append((idx, file_strays))
            if b"let" in raw and b'"' in raw:
                deferred_items.append((idx, full, rel))
    return parsed_items, catalog_strays_items, deferred_items, needed_keys


def _swift_pass2_chunk(
    chunk: list[tuple[int, str, str]],
) -> list[tuple[int, str, list[tuple[str, str, str]], list[Ref], list[str]]]:
    matched = []
    needed_re = _PASS2_NEEDED_RE
    needed_bytes = _PASS2_NEEDED_BYTES
    if needed_re is None:
        return matched
    for idx, full, rel in chunk:
        with open(full, "rb") as handle:
            raw = handle.read()
        if needed_re.search(raw) and any(ob in raw and nb in raw for ob, nb in needed_bytes):
            f = SwiftFile(Path(full), rel, text=_decode_utf8(raw))
            type_consts = [(name, value, owner) for _, name, value, owner in f.constants if owner]
            gate_refs = [
                Ref(value, GATE, f"{f.rel}:{f.line(pos)}")
                for pos, name, value, owner in f.constants
                if owner != CATALOG and (name == "capability" or name.endswith("Capability"))
            ]
            file_strays = fresh.catalog_strays(f.text, f.rel) if CATALOG in f.text else []
            matched.append((idx, rel, type_consts, gate_refs, file_strays))
    return matched


def _rust_caps_chunk(chunk: list[tuple[int, str, str]]) -> list[tuple[int, list[tuple[str, str]]]]:
    out = []
    for idx, full, rel in chunk:
        with open(full, "rb") as handle:
            raw = handle.read()
        if rel != RUST_LIST and b"CAPABILIT" not in raw:
            continue
        text = raw.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        pattern = _RUST_LIST_PAT if rel == RUST_LIST else RUST_CONST
        entries = [
            (match.group(match.lastindex), f"{rel}:{text.count(chr(10), 0, match.start()) + 1}")
            for match in pattern.finditer(text)
        ]
        if entries:
            out.append((idx, entries))
    return out


def collect(repo: Path):
    global _PASS1_NEED_ENDPOINT, _PASS2_NEEDED_RE, _PASS2_NEEDED_BYTES
    swift_paths = _walk_sorted_ext_rel(repo / SWIFT_ROOT, repo, ".swift")
    catalog = fresh.gen.read_text(repo, None)
    work = [(idx, full, rel) for idx, (full, rel) in enumerate(swift_paths)]
    workers = min(os.cpu_count() or 1, 8)
    can_fork = (
        len(work) >= 256
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_swift_pass1_chunk", None) is _swift_pass1_chunk
    )

    parsed_by_idx: dict[int, tuple[str, list[tuple[str, str, str]], list[Ref], list[tuple[str, int, str, str | None]], list[str]]] = {}
    catalog_strays_by_idx: dict[int, list[str]] = {}
    deferred: list[tuple[int, str, str]] = []
    needed_keys: set[tuple[str, str]] = set()
    endpoint_data: tuple[str, str] | None = None

    # Pass 1: parse only files with capability calls, `*Capability` constants, or the endpoint catalog.
    _PASS1_NEED_ENDPOINT = catalog is None
    try:
        if can_fork:
            chunk_size = max(64, (len(work) + workers * 4 - 1) // (workers * 4))
            chunks = [work[i:i + chunk_size] for i in range(0, len(work), chunk_size)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    results = pool.map(_swift_pass1_chunk, chunks)
            except (OSError, ValueError):
                can_fork = False
                results = [_swift_pass1_chunk(work)]
        else:
            results = [_swift_pass1_chunk(work)]
    finally:
        _PASS1_NEED_ENDPOINT = False

    for p_items, c_items, d_items, keys in results:
        for idx, rel, type_consts, gate_refs, sites, file_strays, ep_data in p_items:
            parsed_by_idx[idx] = (rel, type_consts, gate_refs, sites, file_strays)
            if ep_data is not None:
                endpoint_data = ep_data
        for idx, file_strays in c_items:
            catalog_strays_by_idx[idx] = file_strays
        deferred.extend(d_items)
        needed_keys.update(keys)

    # Pass 2: parse only deferred files that actually declare `let <name> = "..."` for a needed `(owner, name)` key.
    if needed_keys and deferred:
        needed_bytes = [(o.encode("utf-8"), n.encode("utf-8")) for o, n in needed_keys if o]
        needed_names = sorted({n for o, n in needed_keys if o})
        if needed_bytes and needed_names:
            _PASS2_NEEDED_RE = re.compile(
                rb'\blet\s+(?:'
                + b"|".join(re.escape(n.encode("utf-8")) for n in needed_names)
                + rb')\s*(?::\s*String\s*)?=\s*"'
            )
            _PASS2_NEEDED_BYTES = needed_bytes
            try:
                if (
                    can_fork
                    and len(deferred) >= 256
                    and getattr(sys.modules.get(__name__), "_swift_pass2_chunk", None) is _swift_pass2_chunk
                ):
                    chunk_size = max(64, (len(deferred) + workers * 4 - 1) // (workers * 4))
                    chunks = [deferred[i:i + chunk_size] for i in range(0, len(deferred), chunk_size)]
                    try:
                        ctx = multiprocessing.get_context("fork")
                        with ctx.Pool(processes=workers) as pool:
                            p2_results = pool.map(_swift_pass2_chunk, chunks)
                    except (OSError, ValueError):
                        p2_results = [_swift_pass2_chunk(deferred)]
                else:
                    p2_results = [_swift_pass2_chunk(deferred)]
            finally:
                _PASS2_NEEDED_RE = None
                _PASS2_NEEDED_BYTES = []
            for part in p2_results:
                for idx, rel, type_consts, gate_refs, file_strays in part:
                    parsed_by_idx[idx] = (rel, type_consts, gate_refs, [], file_strays)
                    catalog_strays_by_idx.pop(idx, None)

    by_type: dict[tuple[str, str], str] = {}
    for idx in sorted(parsed_by_idx):
        for name, value, owner in parsed_by_idx[idx][1]:
            by_type.setdefault((owner, name), value)

    refs: list[Ref] = []
    if catalog is not None:
        # The build writes the enum from the catalog JSON; a case's site is its line there.
        try:
            source = fresh.gen.render(fresh.gen.parse(catalog))
        except fresh.gen.CatalogError as error:
            sys.exit(f"check-app-capability-references: {error}")
        cases, lists = fresh.swift_catalog(source)
        json_lines = catalog.splitlines()
        for name, value in cases.items():
            by_type.setdefault((CATALOG, name), value)
            line = next((i for i, text in enumerate(json_lines, 1) if f'"case": "{name}"' in text), 1)
            refs.append(Ref(value, LISTED, f"{fresh.CATALOG_JSON}:{line}"))
    else:
        if endpoint_data is None:
            sys.exit(f"check-app-capability-references: {ENDPOINT} is missing")
        ep_text, ep_masked = endpoint_data
        cases, lists = fresh.swift_catalog(ep_text)
        for name, value in cases.items():
            by_type.setdefault((CATALOG, name), value)
            found = re.search(r"\bcase\s+" + re.escape(name) + r"\b", ep_masked)
            ep_line = ep_text.count("\n", 0, found.start()) + 1 if found else 1
            refs.append(Ref(value, LISTED, f"{ENDPOINT}:{ep_line}"))
    lists = {name: lists[name] for name in ("required", "optional", "unservedByBundledDaemon")}
    strays: list[str] = []
    for idx in range(len(swift_paths)):
        if idx in catalog_strays_by_idx:
            strays += catalog_strays_by_idx[idx]
            continue
        entry = parsed_by_idx.get(idx)
        if entry is None:
            continue
        rel, _, gate_refs, sites, file_strays = entry
        if file_strays:
            strays += file_strays
        if gate_refs:
            refs.extend(gate_refs)
        for kind, line_no, expr, owner in sites:
            value = resolve(expr, owner, by_type)
            if value is not None:
                refs.append(Ref(value, kind, f"{rel}:{line_no}"))
    return refs, lists, rust_capabilities(repo), strays


def resolve(expr: str, owner: str | None, by_type: dict[tuple[str, str], str]) -> str | None:
    if _EXPR_LITERAL.fullmatch(expr):
        return expr[1:-1]
    match = _EXPR_CATALOG.fullmatch(expr)
    if match:
        return by_type.get((CATALOG, match.group(1)))
    match = _EXPR_SELF_RAW.fullmatch(expr)
    if match and owner == CATALOG:
        return by_type.get((CATALOG, match.group(1)))
    match = _EXPR_QUAL.fullmatch(expr)
    if match:
        return by_type.get((match.group(1) or owner or "", match.group(2)))
    if _EXPR_IDENT.fullmatch(expr) and owner:
        return by_type.get((owner, expr))
    return None


def daemon_source_roots(repo: Path) -> list[Path]:
    """cmux-tui-core's src plus the src of every cmux-tui workspace crate it depends on directly."""
    core = repo / RUST_ROOT
    workspace = (repo / "cmux-tui/Cargo.toml").read_text(encoding="utf-8")
    paths = dict(re.findall(r'^([\w-]+)\s*=\s*\{[^}\n]*\bpath\s*=\s*"([^"]+)"', workspace, re.M))
    manifest = (core.parent / "Cargo.toml").read_text(encoding="utf-8")
    deps = manifest.split("[dependencies]", 1)[-1].split("\n[", 1)[0]
    roots = [core]
    for name in re.findall(r"^([\w-]+)(?:\.workspace\s*=\s*true|\s*=\s*\{[^}\n]*\bworkspace\s*=\s*true)", deps, re.M):
        if name in paths and (repo / "cmux-tui" / paths[name] / "src").is_dir():
            roots.append(repo / "cmux-tui" / paths[name] / "src")
    return roots


_RUST_LIST_PAT = re.compile(r'"([a-z][a-z0-9.-]*)"')


def rust_capabilities(repo: Path) -> dict[str, str]:
    work: list[tuple[int, str, str]] = []
    for root in daemon_source_roots(repo):
        for full, rel in _walk_sorted_ext_rel(root, repo, ".rs"):
            work.append((len(work), full, rel))
    workers = min(os.cpu_count() or 1, 8)
    if (
        len(work) >= 256
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_rust_caps_chunk", None) is _rust_caps_chunk
    ):
        chunk_size = max(64, (len(work) + workers * 4 - 1) // (workers * 4))
        chunks = [work[i:i + chunk_size] for i in range(0, len(work), chunk_size)]
        try:
            ctx = multiprocessing.get_context("fork")
            with ctx.Pool(processes=workers) as pool:
                parts = pool.map(_rust_caps_chunk, chunks)
        except (OSError, ValueError):
            parts = [_rust_caps_chunk(work)]
    else:
        parts = [_rust_caps_chunk(work)]
    found: dict[str, str] = {}
    for part in parts:
        for _, entries in part:
            for cap, where in entries:
                found.setdefault(cap, where)
    if not found:
        sys.exit(f"check-app-capability-references: found no capability constants under {RUST_ROOT}")
    return found


RUST_CHAR = re.compile(r"'(\\.[^']*|[^\\'])'")


_RUST_TOKEN = re.compile(r'"(?:\\[\s\S]|[^"\\])*(?:"|\\|$)|\'(?:\\.[^\']*|[^\\\'])\'|//[^\n]*|/\*')
_NOT_NL = re.compile(r"[^\n]")


def rust_without_comments(text: str) -> str:
    """`text` with every Rust comment (line, block, nested block) blanked to spaces, newlines kept so line
    numbers hold; string and char literals stay as they are, and a comment marker inside one is not one."""
    if "//" not in text and "/*" not in text:
        return text
    out: list[str] = []
    pos = 0
    n = len(text)
    while pos < n:
        m = _RUST_TOKEN.search(text, pos)
        if m is None:
            out.append(text[pos:])
            break
        start = m.start()
        if start > pos:
            out.append(text[pos:start])
        tok = m.group(0)
        if tok.startswith("//"):
            out.append(" " * len(tok))
            pos = m.end()
        elif tok == "/*":
            depth, j = 1, m.end()
            while j < n and depth:
                if text.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif text.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            chunk = text[start:j]
            out.append(" " * len(chunk) if "\n" not in chunk else _NOT_NL.sub(" ", chunk))
            pos = j
        else:
            out.append(tok)
            pos = m.end()
    return "".join(out)


def rust_initializer(text: str, name: str) -> tuple[int, int] | None:
    """The span of `name`'s `&[ ... ]` initializer in comment-free `text` (brackets in strings skipped)."""
    head = re.search(rf"\bconst\s+{name}\s*:[^=]*=\s*&\s*\[", text)
    if not head:
        return None
    depth, i = 1, head.end()
    while i < len(text) and depth:
        c = text[i]
        if c == '"':
            i += 1
            while i < len(text) and text[i] != '"':
                i += 2 if text[i] == "\\" else 1
        elif c == "[":
            depth += 1
        elif c == "]":
            depth -= 1
        i += 1
    return (head.end(), i) if depth == 0 else None


def acpmux_capabilities(repo: Path) -> dict[str, str]:
    """The capabilities the same-tree acpmux advertises, each with its file and line (none without the file):
    the `id`s of its `CAPABILITIES` initializer alone, comments masked, so an id in a comment, a doc or
    another constant never counts. An id given as a `&str` constant (`SESSION_MESSAGES`,
    `crate::hub::row_log::CAPABILITY`) counts as the string it holds."""
    path = repo / ACPMUX_LIST
    if not path.is_file():
        return {}
    text = rust_without_comments(path.read_text(encoding="utf-8", errors="replace"))
    span = rust_initializer(text, "CAPABILITIES")
    if span is None:
        sys.exit(f"check-app-capability-references: found no `CAPABILITIES` initializer in {ACPMUX_LIST}")
    pattern = re.compile(r'\bid:\s*(?:"([a-z][a-z0-9.-]*)"|((?:crate::)?(?:[a-z_][a-z0-9_]*::)*[A-Z][A-Z0-9_]*)\b)')
    found: dict[str, str] = {}
    for m in pattern.finditer(text, span[0], span[1]):
        capability = m.group(1) or acpmux_constant(repo, text, m.group(2))
        if capability:
            found[capability] = f"{ACPMUX_LIST}:{text.count(chr(10), 0, m.start()) + 1}"
    return found


def acpmux_const_value(text: str, name: str) -> str | None:
    """Return only a literal or a direct path, never part of an expression."""
    match = re.search(r'\b(?:const|static)\s+' + re.escape(name)
                      + r'\s*:\s*&(?:\'static\s+)?str\s*=\s*'
                        r'("[a-z][a-z0-9.-]*"|(?:[a-z_][a-z0-9_]*::)+[A-Z][A-Z0-9_]*)\s*;', text)
    return match.group(1) if match else None


def acpmux_constant(repo: Path, list_text: str, path: str) -> str | None:
    """Read an advertised literal or one alias from the list to a module in this or a sibling crate."""
    src = (repo / ACPMUX_LIST).parent
    local = path.removeprefix("crate::")
    if "::" not in local:
        value = acpmux_const_value(list_text, local)
        if value is None:
            return None
        if value.startswith('"'):
            return value[1:-1]
        path = value
    *modules, name = path.split("::")
    if modules[0] == "crate":
        modules.pop(0)
    elif modules[0].startswith("acpmux_"):
        src = src.parent.parent / modules.pop(0).replace("_", "-") / "src"
    if not modules:
        return None
    base = src.joinpath(*modules)
    source = next((f for f in (base.with_suffix(".rs"), base / "mod.rs") if f.is_file()), None)
    if source is None:
        return None
    text = rust_without_comments(source.read_text(encoding="utf-8", errors="replace"))
    value = acpmux_const_value(text, name)
    return value[1:-1] if value and value.startswith('"') else None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--list", action="store_true")
    args = parser.parse_args()
    refs, lists, daemon, strays = collect(args.repo)
    acpmux = acpmux_capabilities(args.repo)
    if args.list:
        for ref in sorted(refs, key=lambda r: (r.capability, r.kind, r.where)):
            served = "daemon" if ref.capability in daemon else "acpmux" if ref.capability in acpmux else "-"
            print(f"{ref.capability}\t{ref.kind}\t{served}\t{ref.where}")
        return 0

    checked = set(lists["required"]) | set(lists["optional"])
    unserved = set(lists["unservedByBundledDaemon"])
    problems: list[str] = []
    for stray in strays:
        problems.append(f"{stray}: a String static of the capability catalog is in no list, so no build checks "
                        f"it; make it an entry of {fresh.CATALOG_JSON} with its tier, or give it "
                        "a non-String type.")
    stubs: dict[str, list[str]] = {}
    for capability in sorted({r.capability for r in refs}):
        sites = [r for r in refs if r.capability == capability]
        gates = [r.where for r in sites if r.kind == GATE]
        if capability in daemon:
            if capability not in checked and capability not in CONDITIONAL:
                problems.append(
                    f"{capability}: the app references it ({', '.join(r.where for r in sites[:3])}) and the daemon "
                    f"defines it ({daemon[capability]}), but it is not in DaemonCapability.required or .optional, so "
                    "no build proves the bundled daemon serves it. Add it to " + fresh.CATALOG_JSON
                    + " with tier `optional` and regenerate plans/cmux-next/daemon-capabilities.json "
                    "(check-daemon-capabilities-fresh.py --write).")
            if capability in unserved:
                problems.append(f"{capability}: the daemon defines it ({daemon[capability]}); move it from "
                                "DaemonCapability.unservedByBundledDaemon to optional.")
        elif capability in PEERS or capability in unserved or capability in acpmux:
            continue
        elif gates:
            problems.append(
                f"{capability}: the app gates a feature on it ({', '.join(gates[:3])}), but no cmux-tui crate defines "
                "it, so the bundled daemon never serves it and the feature stays off. Land the daemon half on this "
                "branch (a `*_CAPABILITY` constant that identify advertises, or an entry in " + ACPMUX_LIST
                + " for an acpmux capability), fix the name, or remove the gate.")
        else:
            stubs[capability] = [r.where for r in sites]
    references = len({r.capability for r in refs})
    if stubs:
        print("check-app-capability-references: note: actions not built yet (refused as not available in this "
              "version): " + ", ".join(sorted(stubs)))
    if problems:
        print(f"check-app-capability-references: {len(problems)} problem(s) in {references} referenced capabilities:",
              file=sys.stderr)
        for problem in problems:
            print(f"  error: {problem}", file=sys.stderr)
        return 1
    print(f"check-app-capability-references: PASS: {references} capabilities referenced; every gated one is defined "
          f"by the daemon source ({len(daemon)} defined) and listed for the same-tree identify check "
          f"({len(checked)} listed)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
