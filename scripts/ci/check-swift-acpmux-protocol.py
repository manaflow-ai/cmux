#!/usr/bin/env python3
"""Fails when the Swift app names an acpmux method or param the protocol does not define.

acpmux's wire contract is cmux-tui/crates/acpmux/spec/acpmux-protocol.json, emitted from
its Rust method registry (protocol_ir_is_current keeps it current; the webviews generate
their client from it). The app's Swift side names methods and params by hand:

  * every string literal in the app's Swift sources that has an acpmux method's shape
    (`_acpmux/...`, `session/...`, `acp.*`, `trigger/...`) must be a protocol method;
  * every method and param key in the agent pane's frame policy
    (CmuxNextAgentPane/AcpmuxPaneMethods*.swift, and the tables the build generates from
    cmux-agent-pane-policy policy.json: `requests`, `notifications`, `knownParams`)
    must be a protocol method and, where the method's params are typed, a property of them;
  * every `_meta.acpmux` key the app writes into a request (knownParams' second set, and the
    `acpmux["key"] = ...` / `setAcpmuxMeta(...)` / `setDecision(..., field:)` writes) must be a
    property of the protocol's `AcpmuxRequestMeta`.

A name that is not one (a host-side op that shares the shape, a method acpmux has not
registered yet) is listed in scripts/ci/swift-acpmux-protocol-allowlist.txt with its reason.
A listed name the Swift side no longer uses, or that the protocol now defines, fails too, so
the list only shrinks.

Usage: scripts/ci/check-swift-acpmux-protocol.py [--root DIR]
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

PROTOCOL = "cmux-tui/crates/acpmux/spec/acpmux-protocol.json"
SOURCES = "Packages/macOS/CmuxNext/Sources"
PANE = "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane"
ALLOWLIST = "scripts/ci/swift-acpmux-protocol-allowlist.txt"
# The pane's policy tables are generated from this file at build time (AgentPanePolicyPlugin).
POLICY = "cmux-tui/crates/cmux-agent-pane-policy/policy.json"
POLICY_GENERATOR = "scripts/cmux-next/gen-agent-pane-policy-swift.py"

# A literal with an acpmux method's shape.
METHOD_SHAPE = re.compile(r'"((?:_acpmux/|session/|acp\.|trigger/)[A-Za-z0-9_./-]+)"')
STRING = re.compile(r'"((?:[^"\\\n]|\\.)*)"')


_STRIP_TOK = re.compile(r'#?"""|#?"|//|/\*')


def strip_comments(text: str) -> str:
    """Swift source without // and /* */ comments (string contents kept)."""
    if "//" not in text and "/*" not in text:
        return text
    out: list[str] = []
    last = 0
    i = 0
    n = len(text)
    while i < n:
        match = _STRIP_TOK.search(text, i)
        if match is None:
            break
        tok = match.group(0)
        pos = match.start()
        if tok in ('"""', '#"""'):
            # A multiline string: kept whole, so a `//` inside it is not a comment.
            end = text.find('"""', match.end())
            i = n if end < 0 else end + 3
        elif tok == '#"':
            # A raw string `#"..."#`: no escapes, so a backslash never ends it early.
            end = text.find('"#', match.end())
            i = n if end < 0 else end + 2
        elif tok == '"':
            j = pos + 1
            while j < n and text[j] != '"' and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            i = j + 1
        elif tok == "//":
            out.append(text[last:pos])
            nl = text.find("\n", pos + 2)
            last = i = n if nl < 0 else nl
        else:
            out.append(text[last:pos])
            end = text.find("*/", pos + 2)
            after = end + 2 if end >= 0 else n
            nl_count = text.count("\n", pos, after)
            if nl_count:
                out.append("\n" * nl_count)
            last = i = after
    if last == 0:
        return text
    out.append(text[last:])
    return "".join(out)


class Protocol:
    def __init__(self, path: Path):
        spec = json.loads(path.read_text())
        self.types = spec["types"]
        self.methods = {m["name"]: m for m in spec["methods"]}

    def _resolve(self, schema):
        if isinstance(schema, dict) and "$ref" in schema:
            return self._resolve(self.types[schema["$ref"].rsplit("/", 1)[-1]])
        return schema

    def properties(self, method: str) -> set[str] | None:
        """The method's param names, or None when its params are untyped or open. A closed object
        with no properties (`{"additionalProperties": false}`) takes no key: an empty set."""
        params = self.methods[method].get("params")
        if not isinstance(params, dict):
            return None
        return self.schema_properties(params)

    def type_properties(self, name: str) -> set[str] | None:
        """A named type's property names (as ``schema_properties``), or None when it is missing."""
        if name not in self.types:
            return None
        return self.schema_properties(self.types[name])

    def schema_properties(self, root) -> set[str] | None:
        names: set[str] = set()
        closed = False
        stack = [root]
        while stack:
            schema = self._resolve(stack.pop())
            if not isinstance(schema, dict):
                return None
            branches = [b for key in ("allOf", "anyOf", "oneOf") for b in schema.get(key, [])]
            # `null` beside an object (an optional param) adds no key.
            if schema.get("type") == "null":
                continue
            is_object = "properties" in schema or schema.get("type") == "object" or "additionalProperties" in schema
            # A JSON Schema object takes keys beyond its properties unless additionalProperties is false.
            if is_object and schema.get("additionalProperties") is not False:
                return None
            if is_object:
                closed = True
            names.update(schema.get("properties", {}))
            stack.extend(branches)
        return names if closed else (names or None)


def swift_string_at(text: str, i: int) -> tuple[int, str] | None:
    """The Swift string literal starting at `i` (`"..."`, `#"..."#`, `\"\"\"...\"\"\"`, `#\"\"\"...\"\"\"#`, any
    number of `#`): (index just past it, its value), or None when no literal starts there. A raw string
    keeps its backslashes; a multiline one is its lines without their common indentation, joined."""
    j = i
    while j < len(text) and text[j] == "#":
        j += 1
    hashes = j - i
    if not text.startswith('"', j):
        return None
    if text.startswith('"""', j):
        close = '"""' + "#" * hashes
        end = text.find(close, j + 3)
        end = len(text) if end < 0 else end
        lines = text[j + 3 : end].split("\n")[1:]
        if lines and not lines[-1].strip():
            lines = lines[:-1]
        value = "\n".join(line.strip() for line in lines)
        return end + len(close), value
    close = '"' + "#" * hashes
    k = j + 1
    value = []
    while k < len(text) and text[k] != "\n":
        if text.startswith(close, k):
            return k + len(close), "".join(value)
        if text[k] == "\\" and hashes == 0:
            value.append(text[k + 1 : k + 2])
            k += 2
            continue
        value.append(text[k])
        k += 1
    return k, "".join(value)


def swift_tokens(text: str) -> list[tuple[str, str]]:
    """Swift source as ("str", value) for each string literal and ("p", char) for each bracket,
    paren, comma or colon; everything else dropped."""
    out: list[tuple[str, str]] = []
    i = 0
    while i < len(text):
        literal = swift_string_at(text, i) if text[i] in '"#' else None
        if literal:
            i, value = literal
            out.append(("str", value))
        elif text[i] in "[](),:":
            out.append(("p", text[i]))
            i += 1
        else:
            i += 1
    return out


def declaration_tokens(text: str, name: str) -> list[tuple[str, str]]:
    """The tokens of `static let NAME: T = [ ... ]`'s array, outer brackets excluded."""
    m = re.search(rf"static let {name}\s*:[^=]*=\s*\[", text)
    if not m:
        return []
    tokens = swift_tokens(text[m.end() :])
    depth = 1
    for index, (kind, value) in enumerate(tokens):
        if kind == "p" and value in "[(":
            depth += 1
        elif kind == "p" and value in "])":
            depth -= 1
            if depth == 0:
                return tokens[:index]
    return tokens


def set_literal(text: str, name: str) -> list[str]:
    """The strings of `static let NAME: Set<String> = [ ... ]` (or `[String]`), raw and multiline included."""
    return [value for kind, value in declaration_tokens(text, name) if kind == "str"]


def known_params_with_meta(text: str) -> dict[str, tuple[list[str], list[str]]]:
    """`knownParams`: method -> (its top-level param names, its `_meta.acpmux` keys)."""
    tokens = declaration_tokens(text, "knownParams")
    out: dict[str, tuple[list[str], list[str]]] = {}
    i = 0
    while i < len(tokens):
        # "method" : ( [ ... ] , [ ... ] )
        if tokens[i][0] == "str" and tokens[i + 1 : i + 3] == [("p", ":"), ("p", "(")]:
            method = tokens[i][1]
            lists: list[list[str]] = []
            j = i + 3
            depth = 1
            current: list[str] | None = None
            while j < len(tokens) and depth:
                kind, value = tokens[j]
                if kind == "p" and value == "[":
                    current = []
                elif kind == "p" and value == "]":
                    lists.append(current or [])
                    current = None
                elif kind == "p" and value == "(":
                    depth += 1
                elif kind == "p" and value == ")":
                    depth -= 1
                elif kind == "str" and current is not None:
                    current.append(value)
                j += 1
            params, meta = out.setdefault(method, ([], []))
            params.extend(lists[0] if lists else [])
            meta.extend(lists[1] if len(lists) > 1 else [])
            i = j
        else:
            i += 1
    return out


def known_params(text: str) -> dict[str, list[str]]:
    """`knownParams`: method -> its top-level param names (the tuple's first set)."""
    return {method: params for method, (params, _) in known_params_with_meta(text).items()}


# The `_meta.acpmux` keys the app writes into a request frame outside knownParams.
META_WRITES = (
    re.compile(r'\bacpmux\["([A-Za-z0-9_]+)"\]\s*=(?!=)'),
    re.compile(r'\bsetAcpmuxMeta\(\s*"([A-Za-z0-9_]+)"'),
    re.compile(r'\bsetAcpmuxMeta\(\s*\[\s*"([A-Za-z0-9_]+)"\s*:'),
    re.compile(r'\bsetDecision\([^)]*\bfield:\s*(?:String\s*=\s*)?"([A-Za-z0-9_]+)"'),
)


def load_allowlist(path: Path) -> dict[str, str]:
    allowed: dict[str, str] = {}
    if not path.exists():
        return allowed
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name, _, reason = line.partition(" ")
        if not reason.strip():
            raise SystemExit(f"{path}: '{name}' has no reason")
        allowed[name] = reason.strip()
    return allowed


def generated_policy(root: Path) -> str:
    """The Swift the build generates for the pane's policy tables (`requests`, `knownParams`, ...) from
    policy.json (AgentPanePolicyPlugin), which no checkout holds: rendered here by the same generator."""
    script, policy = root / POLICY_GENERATOR, root / POLICY
    if not script.exists() or not policy.exists():
        return ""
    spec = importlib.util.spec_from_file_location("gen_agent_pane_policy_swift", script)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.render(json.loads(policy.read_text()))



def _iter_swift_paths(top: Path) -> list[Path]:
    """Sorted `.swift` files under `top` using symlink-safe `os.scandir`."""
    if not top.is_dir():
        return []
    found: list[Path] = []
    stack = [str(top)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        is_dir = entry.is_dir(follow_symlinks=True)
                    except OSError:
                        continue
                    if is_dir:
                        if not entry.is_symlink():
                            stack.append(entry.path)
                    elif name.endswith(".swift"):
                        try:
                            if not entry.is_file(follow_symlinks=True):
                                continue
                        except OSError:
                            continue
                        found.append(Path(entry.path))
        except OSError:
            continue
    found.sort()
    return found


def _swift_candidates(top: Path, needles: tuple[str, ...], needles_b: tuple[bytes, ...]) -> list[Path]:
    """Sorted `.swift` files under `top` containing at least one fixed literal in `needles`."""
    if not top.is_dir():
        return []
    if shutil.which("rg") is not None:
        cmd = [
            "rg", "--no-config", "--no-ignore", "--hidden", "--case-sensitive",
            "-a", "-l", "-F", "-0", "-g", "*.swift",
        ]
        for needle in needles:
            cmd.extend(["-e", needle])
        cmd.extend(["--", "."])
        try:
            res = subprocess.run(cmd, cwd=str(top), capture_output=True, timeout=30)
        except (OSError, subprocess.TimeoutExpired):
            res = None
        if res is not None and res.returncode in (0, 1):
            found: list[Path] = []
            for raw_rel in res.stdout.decode("utf-8", errors="surrogateescape").split("\0"):
                if not raw_rel:
                    continue
                rel = raw_rel[2:] if raw_rel.startswith("./") else raw_rel
                found.append(top / rel)
            found.sort()
            return found
    out: list[Path] = []
    for p in _iter_swift_paths(top):
        try:
            raw_b = p.read_bytes()
        except OSError:
            continue
        for nb in needles_b:
            if nb in raw_b:
                out.append(p)
                break
    return out

def check(root: Path) -> list[str]:
    protocol = Protocol(root / PROTOCOL)
    allowed = load_allowlist(root / ALLOWLIST)
    used: set[str] = set()
    problems: list[str] = []

    def unknown(name: str, where: str) -> None:
        used.add(name)
        if name not in allowed:
            problems.append(f"{where}: '{name}' is not in {PROTOCOL}")

    # 1. Method-shaped literals anywhere in the app's sources.
    for path in _swift_candidates(
        root / SOURCES,
        ('"_acpmux/', '"session/', '"acp.', '"trigger/'),
        (b'"_acpmux/', b'"session/', b'"acp.', b'"trigger/'),
    ):
        raw = path.read_text(errors="ignore")
        # Stripping comments only removes text, so a file with no method-shaped literal has none after it:
        # skip the character scan of strip_comments for the ~99% of files that have none.
        if not METHOD_SHAPE.search(raw):
            continue
        text = strip_comments(raw)
        rel = path.relative_to(root)
        for lineno, line in enumerate(text.splitlines(), 1):
            for name in METHOD_SHAPE.findall(line):
                # A prefix the code joins a name to (`"_acpmux/" + op`) is not a method.
                if name.endswith(("/", ".")):
                    continue
                if name not in protocol.methods:
                    unknown(name, f"{rel}:{lineno}")

    # 2. The agent pane's frame policy: every method it lets through, and their param keys.
    pane = "".join(strip_comments(p.read_text()) for p in sorted((root / PANE).glob("AcpmuxPaneMethods*.swift")))
    pane += strip_comments(generated_policy(root))
    methods = set(set_literal(pane, "requests")) | set(set_literal(pane, "notifications"))
    # The first frame of every connection (`static let initialize = "initialize"`).
    methods |= set(re.findall(r'static let initialize\s*=\s*"([^"]+)"', pane))
    params_with_meta = known_params_with_meta(pane)
    params = {method: p for method, (p, _) in params_with_meta.items()}
    for method in sorted(methods | set(params)):
        if method not in protocol.methods:
            if method not in used:
                unknown(method, "AcpmuxPaneMethods")
            continue
        names = protocol.properties(method)
        if names is None:
            continue
        for key in params.get(method, []):
            if key not in names:
                unknown(f"{method}#{key}", f"AcpmuxPaneMethods.knownParams[{method}]")

    # 3. The `_meta.acpmux` keys the app writes into requests.
    meta_keys = protocol.type_properties("AcpmuxRequestMeta")
    if meta_keys is None:
        problems.append(f"{PROTOCOL}: no closed AcpmuxRequestMeta type, so the app's _meta.acpmux keys go unchecked")
    else:
        for method, (_, keys) in sorted(params_with_meta.items()):
            for key in keys:
                if key not in meta_keys:
                    unknown(f"_meta.acpmux#{key}", f"AcpmuxPaneMethods.knownParams[{method}]")
        for path in _swift_candidates(
            root / PANE,
            ("acpmux[", "setAcpmuxMeta(", "setDecision(", "/*"),
            (b"acpmux[", b"setAcpmuxMeta(", b"setDecision(", b"/*"),
        ):
            raw = path.read_text(errors="ignore")
            if (
                "acpmux[" not in raw
                and "setAcpmuxMeta(" not in raw
                and "setDecision(" not in raw
                and "/*" not in raw
            ):
                continue
            text = strip_comments(raw)
            rel = path.relative_to(root)
            for lineno, line in enumerate(text.splitlines(), 1):
                for pattern in META_WRITES:
                    for key in pattern.findall(line):
                        if key not in meta_keys:
                            unknown(f"_meta.acpmux#{key}", f"{rel}:{lineno}")

    for name in sorted(set(allowed) - used):
        if "#" not in name and name in protocol.methods:
            problems.append(f"{ALLOWLIST}: '{name}' is in the protocol now; remove it from the list")
        else:
            problems.append(f"{ALLOWLIST}: '{name}' is no longer named by the Swift side; remove it from the list")
    return problems


def _load_prism_cache():
    script_dir = str(Path(__file__).resolve().parent)
    if script_dir not in sys.path:
        sys.path.insert(0, script_dir)
    try:
        import swift_acpmux_protocol_prism_cache  # noqa: E402
        return swift_acpmux_protocol_prism_cache
    except Exception:
        return None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args()
    prism = _load_prism_cache()
    prism_probe: dict | None = None
    if prism is not None:
        try:
            prism_probe = prism.check_cached_pass(args.root)
            if prism_probe.get("hit"):
                print(
                    f"swift-acpmux-protocol: reused verified pass from prismd L1 AC "
                    f"(key={prism_probe['input_key'][:12]}, {prism_probe.get('elapsed_ms', 0.0):.1f}ms)"
                )
                return 0
        except Exception:
            prism_probe = None

    problems = check(args.root)
    if problems:
        print("The Swift app names acpmux methods or params the protocol does not define:", file=sys.stderr)
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        print(
            "Fix the name, register the method in acpmux (its spec regenerates), or list it in "
            f"{ALLOWLIST} with the reason.",
            file=sys.stderr,
        )
        return 1
    if prism is not None and prism_probe and prism_probe.get("input_key") and prism_probe.get("socket"):
        try:
            prism.record_pass(
                args.root,
                expected_input_key=prism_probe["input_key"],
                expected_protocol_sha=prism_probe["protocol_sha256"],
                sock_path=prism_probe["socket"],
            )
        except Exception:
            pass
    print("swift-acpmux-protocol: every Swift method and param is in the protocol (or listed)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
