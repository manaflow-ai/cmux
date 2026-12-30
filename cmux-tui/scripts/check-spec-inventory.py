#!/usr/bin/env python3
"""Reject drift between cmux-tui runtime surfaces and the protocol inventory."""

from __future__ import annotations

import functools
import json
import os
import re
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
TUI = ROOT / "cmux-tui"
SPEC = TUI / "spec"


def fail(message: str) -> None:
    print(f"spec inventory error: {message}", file=sys.stderr)
    raise SystemExit(1)


def unique(values: list[str], label: str) -> set[str]:
    duplicates = sorted({value for value in values if values.count(value) > 1})
    if duplicates:
        fail(f"duplicate {label}: {', '.join(duplicates)}")
    return set(values)


def validate_schema_literals(value: object, schema: dict[str, object], path: str) -> None:
    if "const" in schema and value != schema["const"]:
        fail(f"{path} must equal {schema['const']!r}")
    if "enum" in schema and value not in schema["enum"]:
        fail(f"{path} must be one of {schema['enum']!r}")


def validate_schema_type(value: object, schema: dict[str, object], path: str) -> None:
    expected_type = schema.get("type")
    type_matches = {
        "object": isinstance(value, dict),
        "array": isinstance(value, list),
        "string": isinstance(value, str),
        "integer": isinstance(value, int) and not isinstance(value, bool),
    }
    if isinstance(expected_type, list):
        if not any(type_matches.get(item, False) for item in expected_type):
            fail(f"{path} must be one of the JSON types {expected_type!r}")
    elif expected_type in type_matches and not type_matches[expected_type]:
        fail(f"{path} must be a JSON {expected_type}")


def validate_schema_string(value: str, schema: dict[str, object], path: str) -> None:
    if len(value) < int(schema.get("minLength", 0)):
        fail(f"{path} is shorter than minLength")
    pattern = schema.get("pattern")
    if pattern and not re.search(str(pattern), value):
        fail(f"{path} does not match {pattern!r}")


def validate_schema_integer(value: int, schema: dict[str, object], path: str) -> None:
    minimum = schema.get("minimum")
    if minimum is not None and value < int(minimum):
        fail(f"{path} is smaller than {minimum}")


def validate_schema_array(value: list, schema: dict[str, object], path: str) -> None:
    if len(value) < int(schema.get("minItems", 0)):
        fail(f"{path} has too few items")
    if schema.get("uniqueItems"):
        encoded = [json.dumps(item, sort_keys=True, separators=(",", ":")) for item in value]
        if len(encoded) != len(set(encoded)):
            fail(f"{path} contains duplicate items")
    item_schema = schema.get("items")
    if isinstance(item_schema, dict):
        for index, item in enumerate(value):
            validate_schema(item, item_schema, f"{path}[{index}]")


def validate_schema_object(value: dict, schema: dict[str, object], path: str) -> None:
    required = schema.get("required", [])
    for key in required:
        if key not in value:
            fail(f"{path} is missing required property {key!r}")
    properties = schema.get("properties", {})
    additional = schema.get("additionalProperties", True)
    for key, item in value.items():
        child_path = f"{path}.{key}"
        if key in properties:
            validate_schema(item, properties[key], child_path)
        elif additional is False:
            fail(f"{path} has unknown property {key!r}")
        elif isinstance(additional, dict):
            validate_schema(item, additional, child_path)


def validate_schema(value: object, schema: dict[str, object], path: str = "$") -> None:
    """Validate the JSON Schema subset used by inventory.schema.json."""
    validate_schema_literals(value, schema, path)
    validate_schema_type(value, schema, path)
    if isinstance(value, str):
        validate_schema_string(value, schema, path)
    elif isinstance(value, int) and not isinstance(value, bool):
        validate_schema_integer(value, schema, path)
    elif isinstance(value, list):
        validate_schema_array(value, schema, path)
    elif isinstance(value, dict):
        validate_schema_object(value, schema, path)


def rust_enum_body(source: str, name: str) -> str:
    match = re.search(rf"\benum\s+{re.escape(name)}\s*\{{", source)
    if not match:
        fail(f"cannot find Rust enum {name}")
    start = match.end()
    depth = 1
    for index in range(start, len(source)):
        char = source[index]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return source[start:index]
    fail(f"unterminated Rust enum {name}")
    return ""


def rust_enum_variants(source: str, name: str) -> set[str]:
    body = rust_enum_body(source, name)
    return set(
        re.findall(
            r"(?m)^    ([A-Z][A-Za-z0-9]*)[ \t]*(?=,|\(|\{|(?://.*)?$)",
            body,
        )
    )


def wire_enum_variants(source: str, name: str) -> set[str]:
    """A wire enum's variants without a tolerant reader's unit `Unknown` (cmux#67458: the
    catch-all for a name a newer peer sends, never a name of the protocol itself)."""
    variants = rust_enum_variants(source, name)
    if re.search(r"(?m)^    Unknown[ \t]*,?[ \t]*(?://.*)?$", rust_enum_body(source, name)):
        variants.discard("Unknown")
    return variants


def camel_to_kebab(name: str) -> str:
    return re.sub(r"(?<!^)(?=[A-Z])", "-", name).lower()


def camel_to_snake(name: str) -> str:
    return re.sub(r"(?<!^)(?=[A-Z])", "_", name).lower()


def load_sdk_catalog() -> dict:
    path = SPEC / "sdk-schema.json"
    try:
        document = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot load raw SDK catalog {path}: {error}")
    if not isinstance(document, dict):
        fail("raw SDK catalog must be an object")
    return document


def command_names() -> set[str]:
    source = (TUI / "crates/cmux-tui-core/src/server.rs").read_text()
    variants = rust_enum_variants(source, "Command")
    return {camel_to_kebab(variant) for variant in variants}


_RUST_BODY_SCAN_RE = re.compile(
    r"(?P<raw>(?:br|cr|r)#*\")"
    r"|(?P<str>\"(?:\\[\s\S]?|[^\"\\])*(?:\"|$))"
    r"|(?P<brace>[{}])"
)


def _iter_rs_files(root: Path, *, skip_tests_dir: bool = False) -> list[Path]:
    found: list[Path] = []
    stack = [str(root)]
    while stack:
        current = stack.pop()
        try:
            with os.scandir(current) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if skip_tests_dir and entry.name == "tests":
                                continue
                            stack.append(entry.path)
                        elif entry.name.endswith(".rs") and entry.is_file(follow_symlinks=False):
                            found.append(Path(entry.path))
                    except OSError:
                        continue
        except OSError:
            continue
    found.sort()
    return found


def rust_function_body(source: str, name: str) -> str:
    match = re.search(
        rf"\bfn\s+{re.escape(name)}(?:\s*<[^>]*>)?\s*\([^)]*\)[^{{]*\{{",
        source,
    )
    if not match:
        fail(f"cannot find Rust function {name}")
    start = match.end()
    depth = 1
    pos = start
    scan = _RUST_BODY_SCAN_RE.search
    while True:
        hit = scan(source, pos)
        if hit is None:
            break
        kind = hit.lastgroup
        if kind == "brace":
            if hit.group() == "{":
                depth += 1
            else:
                depth -= 1
                if depth == 0:
                    return source[start : hit.start()]
            pos = hit.end()
        elif kind == "raw":
            token = hit.group()
            hashes = len(token) - (3 if token[0] != "r" else 2)
            terminator = '"' + ("#" * hashes)
            closing = source.find(terminator, hit.end())
            if closing < 0:
                break
            pos = closing + len(terminator)
        else:
            pos = hit.end()
    fail(f"unterminated Rust function {name}")
    return ""


def rust_match_arms(source: str, function: str, enum_name: str) -> dict[str, str]:
    """Return top-level match-arm source keyed by an enum variant.

    This intentionally reads the dispatch function, rather than every mention
    of the enum in a file. The current server enforces privileged command
    profiles inside its command arms.
    """
    body = rust_function_body(strip_rust_comments(source), function)
    matches = list(
        re.finditer(
            rf"(?ms)^[ \t]+{re.escape(enum_name)}::([A-Z][A-Za-z0-9]*)\b"
            rf"(?:(?!^[ \t]+{re.escape(enum_name)}::).)*?=>",
            body,
        )
    )
    arms: dict[str, str] = {}
    for index, match in enumerate(matches):
        variant = match.group(1)
        if variant in arms:
            fail(f"duplicate {enum_name} dispatch arm for {variant}")
        end = matches[index + 1].start() if index + 1 < len(matches) else len(body)
        arms[variant] = body[match.start() : end]
    return arms


def command_handler_body(module: str, function: str) -> str:
    """Body of a command handler that a dispatch arm delegates to
    (`cmd_<family>::<function>(...)` in server/cmd_<family>.rs)."""
    path = TUI / "crates/cmux-tui-core/src/server" / f"{module}.rs"
    if not path.exists():
        fail(f"dispatch arm calls {module}::{function} but {path.name} is missing")
    return rust_function_body(strip_rust_comments(path.read_text()), function)


def guarded_command_profiles(source: str) -> dict[str, str]:
    arms = rust_match_arms(source, "handle_command_with_cancellation", "Command")
    profiles: dict[str, str] = {}
    for variant, arm in arms.items():
        # Command families live in server/cmd_*.rs; a guard inside the
        # handler an arm calls belongs to that arm.
        for module, function in re.findall(r"\b(cmd_[a-z0-9_]+)::([a-z0-9_]+)\(", arm):
            arm += command_handler_body(module, function)
        if (
            "authorize_provider_workspace_command" in arm
            or "with_provider_workspace_authority" in arm
        ):
            profiles[camel_to_kebab(variant)] = "provider-authority"
        elif (
            "begin_daemon_handoff" in arm
            or re.search(r"if\s+!\s*mux\.control_clients\.is_unix\(", arm)
        ):
            profiles[camel_to_kebab(variant)] = "local-admin"
    return profiles


def command_profiles() -> dict[str, set[str]]:
    # The Command router lives in server/command_dispatch.rs (cx-6so.3).
    source = (TUI / "crates/cmux-tui-core/src/server/command_dispatch.rs").read_text()
    runtime_commands = command_names()
    sdk_commands = load_sdk_catalog().get("commands")
    if not isinstance(sdk_commands, dict):
        fail("raw SDK catalog commands must be an object")
    stale_sdk_commands = sorted(set(sdk_commands) - runtime_commands)
    if stale_sdk_commands:
        fail(
            "raw SDK command metadata references commands absent from Rust: "
            + ", ".join(stale_sdk_commands)
        )

    profiles: dict[str, set[str]] = {}
    for name in runtime_commands:
        descriptor = sdk_commands.get(name)
        if descriptor is None:
            # New raw commands are control operations unless their dispatch
            # arm has a privileged guard. check-sdk-schema.py separately
            # requires the language-neutral SDK catalog to catch up.
            profile = "control"
        elif isinstance(descriptor, dict) and isinstance(
            descriptor.get("authority"), str
        ):
            profile = descriptor["authority"]
        else:
            fail(f"raw SDK command {name} has no authority metadata")
        profiles.setdefault(profile, set()).add(name)

    guarded = guarded_command_profiles(source)
    for name, guarded_profile in guarded.items():
        if name not in runtime_commands:
            fail(f"privileged command guard references unknown command {name}")
        current_profile = next(
            (
                profile
                for profile, commands in profiles.items()
                if name in commands
            ),
            None,
        )
        if current_profile != guarded_profile:
            fail(
                f"command profile guard drift for {name}, "
                f"SDK={current_profile}, runtime={guarded_profile}"
            )
    return profiles


def rust_raw_string_end(source: str, start: int) -> int | None:
    if source[start] not in "rbc":
        return None
    if source.startswith(("br", "cr"), start):
        marker = start + 2
    elif source.startswith("r", start):
        marker = start + 1
    else:
        return None
    hashes = 0
    while marker + hashes < len(source) and source[marker + hashes] == "#":
        hashes += 1
    quote = marker + hashes
    if quote >= len(source) or source[quote] != '"':
        return None
    terminator = '"' + ("#" * hashes)
    closing = source.find(terminator, quote + 1)
    return len(source) if closing < 0 else closing + len(terminator)


RUST_CHARACTER_LITERAL_RE = re.compile(r"'(?:\\(?:x[0-9A-Fa-f]{2}|u\{[0-9A-Fa-f_]+\}|.)|[^'\\\n])'")


# The only characters that can open a raw string, character literal, string or comment; strip_rust_comments
# jumps from one to the next. It stepped through every character, testing four prefixes at each, and
# the spec inventory read the same server sources about 5,000 times, so its checker tests took about
# 2 minutes of every spec checks job (job 141534511100, 2026-11-29: 34 tests in 122.9 s).
RUST_COMMENT_SCAN_RE = re.compile(r"""[rbc'"/]""")
_RUST_COMMENT_OPENER_RE = re.compile(
    r"(?P<line>//[^\n]*)"
    r"|(?P<block>/\*)"
    r"|(?P<raw>(?:br|cr|r)#*\")"
    r"|(?P<str>\"(?:\\[\s\S]?|[^\"\\])*(?:\"|$))"
    r"|(?P<chr>'(?:\\(?:x[0-9A-Fa-f]{2}|u\{[0-9A-Fa-f_]+\}|.)|[^'\\\n])')"
)
_BLOCK_COMMENT_EDGE_RE = re.compile(r"/\*|\*/")
_NON_NEWLINE_RE = re.compile(r"[^\n]")
_RUST_TOKEN_FLAT_RE = re.compile(
    r'(?:br|cr|r)(?:"[^"]*(?:"|$)|#"[\s\S]*?(?:"#|$)|##"[\s\S]*?(?:"##|$))'
    r'|"(?:\\[\s\S]?|[^"\\])*(?:"|$)'
    r"|'(?:\\(?:x[0-9A-Fa-f]{2}|u\{[0-9A-Fa-f_]+\}|.)|[^'\\\n])'"
    r"|[A-Za-z_][A-Za-z0-9_]*"
    r"|[{}()\[\],:;!.=#]"
)
_RUST_TOKEN_RE = re.compile(
    r"(?P<raw>(?:br|cr|r)#*\")"
    r"|(?P<other>"
    r"\"(?:\\[\s\S]?|[^\"\\])*(?:\"|$)"
    r"|'(?:\\(?:x[0-9A-Fa-f]{2}|u\{[0-9A-Fa-f_]+\}|.)|[^'\\\n])'"
    r"|[A-Za-z_][A-Za-z0-9_]*"
    r"|[{}()\[\],:;!.=#]"
    r")"
)
_RUST_LINE_COMMENT_SUB_RE = re.compile(
    r'(?:br|cr|r)(?:"[^"]*(?:"|$)|#"[\s\S]*?(?:"#|$)|##"[\s\S]*?(?:"##|$))'
    r'|"(?:\\[\s\S]?|[^"\\])*(?:"|$)'
    r"|'(?:\\(?:x[0-9A-Fa-f]{2}|u\{[0-9A-Fa-f_]+\}|.)|[^'\\\n])'"
    r"|(?P<line>//[^\n]*)"
)
_PLAIN_JSON_STR_RE = re.compile(r'^"[^"\\\x00-\x1f]*"$')
_RUST_RAW_STR_FULL_RE = re.compile(r'(?:br|cr|r)(#*)"(.*)"\1', re.DOTALL)
_WIRE_NAME_RE = re.compile(r"[a-z][a-z0-9-]*")
_SERIALIZED_EVENT_RE = re.compile(r'\bevent\s*:\s*"([a-z]+(?:-[a-z]+)*)"')
_ESCAPED_EVENT_RE = re.compile(r'\\"event\\":\\"([a-z]+(?:-[a-z]+)*)\\"')
_CFG_TEST_FAST_RE = re.compile(r"#\s*\[\s*cfg\s*\(\s*test\s*\)\s*\]")


def _blank_line_comment(match: re.Match[str]) -> str:
    if match.lastgroup == "line":
        return " " * (match.end() - match.start())
    return match.group()


@functools.lru_cache(maxsize=None)
def strip_rust_comments(source: str) -> str:
    if "//" not in source and "/*" not in source:
        return source
    if "/*" not in source and "r###" not in source:
        return _RUST_LINE_COMMENT_SUB_RE.sub(_blank_line_comment, source)
    pieces: list[str] = []
    last = 0
    pos = 0
    scan = _RUST_COMMENT_OPENER_RE.search
    edge_scan = _BLOCK_COMMENT_EDGE_RE.search
    while True:
        hit = scan(source, pos)
        if hit is None:
            break
        kind = hit.lastgroup
        if kind == "line":
            start, end = hit.span()
            if start > last:
                pieces.append(source[last:start])
            pieces.append(" " * (end - start))
            last = pos = end
        elif kind == "block":
            start = hit.start()
            depth = 1
            cur = hit.end()
            while depth:
                edge = edge_scan(source, cur)
                if edge is None:
                    cur = len(source)
                    break
                depth += 1 if edge.group() == "/*" else -1
                cur = edge.end()
            if start > last:
                pieces.append(source[last:start])
            pieces.append(_NON_NEWLINE_RE.sub(" ", source[start:cur]))
            last = pos = cur
        elif kind == "raw":
            token = hit.group()
            hashes = len(token) - (3 if token[0] != "r" else 2)
            terminator = '"' + ("#" * hashes)
            closing = source.find(terminator, hit.end())
            pos = len(source) if closing < 0 else closing + len(terminator)
        else:
            pos = hit.end()
    if last == 0:
        return source
    if last < len(source):
        pieces.append(source[last:])
    return "".join(pieces)


def rust_token_spans(source: str) -> list[tuple[str, int, int]]:
    """Tokenize Rust with offsets so source exclusions preserve surrounding code."""
    return list(_rust_token_spans(source))


@functools.lru_cache(maxsize=None)
def _rust_token_spans(source: str) -> tuple[tuple[str, int, int], ...]:
    if "r###" not in source:
        return tuple((m.group(), m.start(), m.end()) for m in _RUST_TOKEN_FLAT_RE.finditer(source))
    tokens: list[tuple[str, int, int]] = []
    append = tokens.append
    scan = _RUST_TOKEN_RE.search
    pos = 0
    source_len = len(source)
    while True:
        hit = scan(source, pos)
        if hit is None:
            break
        if hit.lastgroup == "raw":
            start = hit.start()
            token = hit.group()
            hashes = len(token) - (3 if token[0] != "r" else 2)
            terminator = '"' + ("#" * hashes)
            closing = source.find(terminator, hit.end())
            end = source_len if closing < 0 else closing + len(terminator)
            append((source[start:end], start, end))
            pos = end
        else:
            start, end = hit.span()
            append((hit.group(), start, end))
            pos = end
    return tuple(tokens)


@functools.lru_cache(maxsize=None)
def _rust_tokens_tuple(source: str) -> tuple[str, ...]:
    if "r###" not in source:
        return tuple(_RUST_TOKEN_FLAT_RE.findall(source))
    return tuple(token for token, _, _ in _rust_token_spans(source))


def rust_tokens(source: str) -> list[str]:
    """Tokenize the Rust subset needed to inspect JSON event construction."""
    return list(_rust_tokens_tuple(source))


@functools.lru_cache(maxsize=None)
def _rust_string_constants_for_source(cleaned_source: str) -> dict[str, str]:
    return rust_string_constants(_rust_tokens_tuple(cleaned_source))


@functools.lru_cache(maxsize=None)
def strip_rust_test_modules(source: str) -> str:
    """Blank cfg(test) modules, retaining production code on either side."""
    if "cfg" not in source or "test" not in source or "mod" not in source:
        return source
    cleaned = strip_rust_comments(source)
    if _CFG_TEST_FAST_RE.search(cleaned) is None:
        return source
    spans = _rust_token_spans(cleaned)
    tokens = [token for token, _, _ in spans]
    n_tokens = len(tokens)
    blank_ranges: list[tuple[int, int]] = []
    search_from = 2
    while search_from < n_tokens - 4:
        try:
            cfg_pos = tokens.index("cfg", search_from)
        except ValueError:
            break
        index = cfg_pos - 2
        if (
            tokens[index] != "#"
            or tokens[index + 1] != "["
            or tokens[cfg_pos + 1] != "("
            or tokens[cfg_pos + 2] != "test"
            or tokens[cfg_pos + 3] != ")"
            or tokens[cfg_pos + 4] != "]"
        ):
            search_from = cfg_pos + 1
            continue
        item = index + 7
        # More attributes and visibility may occur between cfg(test) and mod.
        while item + 1 < n_tokens and tokens[item] == "#" and tokens[item + 1] == "[":
            end = matching_token(tokens, item + 1)
            if end is None:
                break
            item = end + 1
        if item < n_tokens and tokens[item] == "pub":
            item += 1
            if item < n_tokens and tokens[item] == "(":
                end = matching_token(tokens, item)
                if end is not None:
                    item = end + 1
        if item >= n_tokens or tokens[item] != "mod" or item + 2 >= n_tokens:
            search_from = index + 9
            continue
        opening = item + 2
        if tokens[opening] == ";":
            closing = opening
        elif tokens[opening] == "{":
            closing = matching_token(tokens, opening)
        else:
            closing = None
        if closing is None:
            search_from = index + 9
            continue
        blank_ranges.append((spans[index][1], spans[closing][2]))
        search_from = closing + 3
    if not blank_ranges:
        return source
    pieces: list[str] = []
    last = 0
    for start, end in blank_ranges:
        if start > last:
            pieces.append(source[last:start])
        pieces.append(_NON_NEWLINE_RE.sub(" ", source[start:end]))
        last = end
    if last < len(source):
        pieces.append(source[last:])
    return "".join(pieces)


def rust_string_value(token: str) -> str | None:
    if not token:
        return None
    first = token[0]
    if first == '"':
        if _PLAIN_JSON_STR_RE.match(token):
            return token[1:-1]
        try:
            value = json.loads(token)
        except json.JSONDecodeError:
            return None
        return value if isinstance(value, str) else None
    if first in "rbc" and '"' in token:
        raw = _RUST_RAW_STR_FULL_RE.fullmatch(token)
        return raw.group(2) if raw else None
    return None


def matching_token(tokens: list[str], start: int) -> int | None:
    pairs = {"(": ")", "[": "]", "{": "}"}
    opener = tokens[start]
    if opener not in pairs:
        return None
    stack = [pairs[opener]]
    for index in range(start + 1, len(tokens)):
        token = tokens[index]
        if token in pairs:
            stack.append(pairs[token])
        elif token in {")", "]", "}"}:
            if not stack or token != stack[-1]:
                return None
            stack.pop()
            if not stack:
                return index
    return None


def expression_tokens(tokens: list[str], start: int) -> list[str]:
    pairs = {"(": ")", "[": "]", "{": "}"}
    stack: list[str] = []
    expression: list[str] = []
    for token in tokens[start:]:
        if token in pairs:
            stack.append(pairs[token])
        elif token in {")", "]", "}"}:
            if not stack:
                break
            if token != stack[-1]:
                break
            stack.pop()
        elif token in {",", ";"} and not stack:
            break
        expression.append(token)
    return expression


def split_rust_arguments(tokens: list[str]) -> list[list[str]]:
    pairs = {"(": ")", "[": "]", "{": "}"}
    stack: list[str] = []
    arguments: list[list[str]] = [[]]
    for token in tokens:
        if token == "," and not stack:
            arguments.append([])
            continue
        arguments[-1].append(token)
        if token in pairs:
            stack.append(pairs[token])
        elif token in {")", "]", "}"} and stack and token == stack[-1]:
            stack.pop()
    return arguments


def rust_string_constants(tokens: list[str] | tuple[str, ...]) -> dict[str, str]:
    constants: dict[str, str] = {}
    n_tokens = len(tokens)
    pos = 0
    while pos < n_tokens - 1:
        try:
            index = tokens.index("const", pos)
        except ValueError:
            break
        pos = index + 1
        if index + 1 >= n_tokens:
            break
        name = tokens[index + 1]
        try:
            equals = tokens.index("=", index + 2)
            semicolon = tokens.index(";", equals + 1)
        except ValueError:
            continue
        for candidate in tokens[equals + 1 : semicolon]:
            value = rust_string_value(candidate)
            if value is not None:
                constants[name] = value
                break
    return constants


def wire_names_from_tokens(tokens: list[str], constants: dict[str, str]) -> set[str]:
    names: set[str] = set()
    fullmatch = _WIRE_NAME_RE.fullmatch
    for token in tokens:
        value = rust_string_value(token)
        if value is None:
            value = constants.get(token)
        if value is not None and fullmatch(value):
            names.add(value)
    return names


def json_macro_event_names(tokens: list[str] | tuple[str, ...], constants: dict[str, str]) -> set[str]:
    names: set[str] = set()
    limit = len(tokens) - 2
    pos = 0
    while pos < limit:
        try:
            index = tokens.index("json", pos)
        except ValueError:
            break
        pos = index + 1
        if index >= limit or tokens[index + 1] != "!":
            continue
        close = matching_token(tokens, index + 2)
        if close is None:
            continue
        body = tokens[index + 3 : close]
        body_len = len(body) - 2
        for key_index in range(body_len):
            if body[key_index + 1] != ":" or rust_string_value(body[key_index]) != "event":
                continue
            names.update(
                wire_names_from_tokens(
                    expression_tokens(body, key_index + 2),
                    constants,
                )
            )
    return names


def inserted_event_names(tokens: list[str] | tuple[str, ...], constants: dict[str, str]) -> set[str]:
    names: set[str] = set()
    limit = len(tokens) - 1
    pos = 0
    while pos < limit:
        try:
            index = tokens.index("insert", pos)
        except ValueError:
            break
        pos = index + 1
        if index >= limit or tokens[index + 1] != "(":
            continue
        close = matching_token(tokens, index + 1)
        if close is None:
            continue
        arguments = split_rust_arguments(tokens[index + 2 : close])
        if len(arguments) < 2:
            continue
        keys = {
            rust_string_value(candidate) or constants.get(candidate)
            for candidate in arguments[0]
        }
        if "event" in keys:
            names.update(wire_names_from_tokens(arguments[1], constants))
    return names


def assigned_event_names(tokens: list[str] | tuple[str, ...], constants: dict[str, str]) -> set[str]:
    names: set[str] = set()
    limit = len(tokens) - 3
    pos = 0
    while pos < limit:
        try:
            index = tokens.index("[", pos)
        except ValueError:
            break
        pos = index + 1
        if (
            index < limit
            and tokens[index + 2] == "]"
            and tokens[index + 3] == "="
            and rust_string_value(tokens[index + 1]) == "event"
        ):
            names.update(
                wire_names_from_tokens(
                    expression_tokens(tokens, index + 4),
                    constants,
                )
            )
    return names


def serialized_literal_event_names(source: str) -> set[str]:
    """Find event discriminants in struct serializers and manual JSON writers."""
    if "event" not in source:
        return set()
    names = set(_SERIALIZED_EVENT_RE.findall(source))
    names.update(_ESCAPED_EVENT_RE.findall(source))
    return names


# machine_state_push.rs left server/ in #64801 (RFD 0174 step 3b); its apps-cloud-machine
# event still goes to the app on its control connection. activity_stream.rs left
# server/activity.rs in #67161 (step 3f) with the activity-changed worker.
CONTROL_EVENT_MODULES = (
    "server/url_open.rs",
    "server/clipboard_read.rs",
    "server/activity.rs",
    "machine_state_push.rs",
    "activity_stream.rs",
)


def modules_that_build_events(names: set[str]) -> dict[str, list[str]]:
    """The cmux-tui-core (and extracted sibling crate) production files whose json! builds each
    of `names` (relative to cmux-tui/), for the stale-event error: a module that left server/
    says where it went."""
    found: dict[str, list[str]] = {}
    roots = [
        TUI / "crates/cmux-tui-core/src",
        TUI / "crates/cmux-tui-hosts/src",
        TUI / "crates/cmux-tui-apps/src",
        TUI / "crates/cmux-tui-git/src",
        TUI / "crates/cmux-tui-stores/src",
        TUI / "crates/cmux-tui-runtime/src",
    ]
    for root in roots:
        for path in sorted(root.rglob("*.rs")) if root.is_dir() else []:
            relative = path.relative_to(root)
            if path.name.endswith("_tests.rs") or "tests" in relative.parts[:-1]:
                continue
            source = strip_rust_comments(strip_rust_test_modules(path.read_text()))
            tokens = rust_tokens(source)
            for name in sorted(json_macro_event_names(tokens, rust_string_constants(tokens)) & names):
                found.setdefault(name, []).append(str(path.relative_to(TUI)))
    return found


# server/ modules (and their child directories) whose events are not in the
# raw SDK catalog yet: they speak their own wire families (agent session
# attach, loopback forwarding, scripts, terminal snapshot digests). The
# inventory does not read them until the spec covers those events (cx-chun).
SERVER_MODULES_OUTSIDE_RAW_SDK = frozenset(
    {
        "agent_session_attach",
        "agent_session_stream",  # Existing attach events moved here; same wire family.
        # cmux#66086: rides the owner's agent session attachment stream, dispatched
        # beside agent-session-attach; same wire family.
        "agent_session_host_call",
        "loopback_forward",
        "scripts",
        "terminal_snapshot",
    }
)


# Modules of cmux-tui-core (and crates extracted from it) that hold
# control-protocol serializers outside src/server/ (the tree JSON, `tree_wire`:
# RFD 0174 server cycle step 2; the Cloud machine state push and its
# `apps-cloud-machine` events, `machine_state_push`: step 3b, cmux#64801,
# extracted into `cmux-tui-hosts` in cmux#90434; conversation/chief/avatar
# event serializers extracted into `cmux-tui-stores`).
WIRE_MODULES_BELOW_SERVER = (
    ("cmux-tui-core", "tree_wire"),
    ("cmux-tui-hosts", "machine_state_push"),
    ("cmux-tui-stores", "conversation_events"),
)


def server_module_sources() -> list[str]:
    """Production source of every Rust file under src/server/ (server.rs's
    child modules), sorted by path. server.rs moves code into these files, so
    they are read the same way as server.rs; test files, inline test modules
    and SERVER_MODULES_OUTSIDE_RAW_SDK are left out."""
    sources = []
    # Wire modules below `server` (RFD 0174: breaking cmux-tui-core's cycle at
    # `server` moves serializers mux needs out of it) are read the same way.
    for crate, name in WIRE_MODULES_BELOW_SERVER:
        module = TUI / "crates" / crate / "src" / f"{name}.rs"
        if module.is_file():
            sources.append(strip_rust_test_modules(module.read_text()))
        directory = module.with_suffix("")
        if directory.is_dir():
            for path in _iter_rs_files(directory, skip_tests_dir=True):
                if not path.name.endswith("_tests.rs") and "tests" not in path.parts:
                    sources.append(strip_rust_test_modules(path.read_text()))
    root = TUI / "crates/cmux-tui-core/src/server"
    if not root.is_dir():
        return sources
    for path in _iter_rs_files(root, skip_tests_dir=True):
        parts = path.relative_to(root).parts
        if (
            path.name.endswith("_tests.rs")
            or "tests" in parts[:-1]
            or parts[0].removesuffix(".rs") in SERVER_MODULES_OUTSIDE_RAW_SDK
        ):
            continue
        sources.append(strip_rust_test_modules(path.read_text()))
    return sources


def event_names() -> set[str]:
    server = (TUI / "crates/cmux-tui-core/src/server.rs").read_text()
    production = strip_rust_comments(strip_rust_test_modules(server))
    tokens = rust_tokens(production)
    constants = rust_string_constants(tokens)
    names = json_macro_event_names(tokens, constants)
    names.update(inserted_event_names(tokens, constants))
    names.update(assigned_event_names(tokens, constants))
    names.update(serialized_literal_event_names(production))
    for module_source in server_module_sources():
        source = strip_rust_comments(module_source)
        module_tokens = rust_tokens(source)
        # A moved module still names server.rs's constants (super::...).
        module_constants = {**constants, **rust_string_constants(module_tokens)}
        names.update(json_macro_event_names(module_tokens, module_constants))
        names.update(inserted_event_names(module_tokens, module_constants))
        names.update(assigned_event_names(module_tokens, module_constants))
        names.update(serialized_literal_event_names(source))

    # Frontend brokers build their targeted control events in their own
    # server modules.
    for module in CONTROL_EVENT_MODULES:
        # Absent in minimal test trees; in the real tree a missing module
        # drops its events, which the SDK drift check then reports.
        path = TUI / "crates/cmux-tui-core/src" / module
        if not path.exists():
            continue
        source = path.read_text()
        source = strip_rust_comments(strip_rust_test_modules(source))
        module_tokens = rust_tokens(source)
        module_constants = rust_string_constants(module_tokens)
        names.update(json_macro_event_names(module_tokens, module_constants))

    # The VM activity stream's worker sends `activity-changed` itself, below server since #67161.
    activity = TUI / "crates/cmux-tui-core/src/activity_stream.rs"
    if activity.exists():
        source = strip_rust_comments(strip_rust_test_modules(activity.read_text()))
        names.update(json_macro_event_names(rust_tokens(source), {}))

    # The local conversation owner builds its subscribe-stream events itself.
    conversations = TUI / "crates/cmux-tui-core/src/conversation_store.rs"
    if conversations.exists():
        names.update(function_event_names(strip_rust_test_modules(conversations.read_text()), "wire_json"))
    # So does the cloud conversations proxy (cloud-conversations-v1).
    cloud = TUI / "crates/cmux-tui-cloud-conversations/src/stream.rs"
    if cloud.exists():
        names.update(function_event_names(strip_rust_test_modules(cloud.read_text()), "wire_json"))

    # TreeDeltaKind may live in mux.rs or in any module under src/mux/.
    mux_root = TUI / "crates/cmux-tui-core/src"
    mux_sources = [mux_root / "mux.rs", *(_iter_rs_files(mux_root / "mux") if (mux_root / "mux").is_dir() else ())]
    mux = strip_rust_comments("\n".join(strip_rust_test_modules(path.read_text()) for path in mux_sources if path.exists()))
    delta_impl = mux.split("impl TreeDeltaKind", 1)
    if len(delta_impl) != 2:
        fail("cannot find TreeDeltaKind implementation")
    delta_impl = delta_impl[1].split("\n}", 1)[0]
    names.update(re.findall(r'=>\s*"([a-z]+(?:-[a-z]+)+)"', delta_impl))
    return names


def function_event_names(source: str, name: str) -> set[str]:
    cleaned = strip_rust_comments(source)
    body = rust_function_body(cleaned, name)
    tokens = _rust_tokens_tuple(body)
    constants = _rust_string_constants_for_source(cleaned)
    names = json_macro_event_names(tokens, constants)
    names.update(inserted_event_names(tokens, constants))
    names.update(assigned_event_names(tokens, constants))
    names.update(serialized_literal_event_names(body))
    return names


def first_function_event_names(source: str, *names: str) -> set[str]:
    for name in names:
        if re.search(rf"\bfn\s+{re.escape(name)}(?:\s*<[^>]*>)?\s*\(", source):
            return function_event_names(source, name)
    fail(f"cannot find Rust function {' or '.join(names)}")
    return set()


def runtime_event_stream_hints() -> dict[str, set[str]]:
    parts = [strip_rust_comments(strip_rust_test_modules((TUI / "crates/cmux-tui-core/src/server.rs").read_text()))]
    for module_source in server_module_sources():
        parts.append(strip_rust_comments(module_source))
    server = "\n".join(parts)
    hints: dict[str, set[str]] = {}

    def add(names: set[str], stream: str) -> None:
        for name in names:
            hints.setdefault(name, set()).add(stream)

    add(function_event_names(server, "subscribed_event_json"), "subscribe")
    add(function_event_names(server, "tree_delta_json"), "subscribe-deltas")
    # tree-selection-deltas-v1 (#32408): a delta subscriber that also says it reads them gets the
    # workspace's whole selection and its presentation in their own serializers (tree_wire/tree_json.rs).
    for serializer in ("selection_changed_json", "workspace_presentation_changed_json"):
        if re.search(rf"\bfn\s+{serializer}(?:\s*<[^>]*>)?\s*\(", server):
            add(function_event_names(server, serializer), "subscribe-deltas")
    # sidebar-doc-deltas-v1: the sidebar document's changed rows, to a subscriber that says it
    # reads them, in their own serializer (server/sidebar_doc_follow.rs).
    if re.search(r"\bfn\s+sidebar_doc_changed_json(?:\s*<[^>]*>)?\s*\(", server):
        add(function_event_names(server, "sidebar_doc_changed_json"), "subscribe")
    if re.search(
        r"\bfn\s+complete_daemon_shutdown_after_ack(?:\s*<[^>]*>)?\s*\(",
        server,
    ):
        add(
            function_event_names(server, "complete_daemon_shutdown_after_ack"),
            "control",
        )
    # kick_client's connection-wide notice reaches the kicked client on whatever
    # stream it holds, so it is a control-connection event like the shutdown one.
    if re.search(r"\bfn\s+kick_client(?:\s*<[^>]*>)?\s*\(", server):
        add(function_event_names(server, "kick_client"), "control")
    add(
        first_function_event_names(server, "render_state_message", "render_state_json"),
        "attach-render",
    )
    add(
        first_function_event_names(server, "browser_state_message", "browser_state_json"),
        "attach-browser",
    )
    # These internal owner-watch events are targeted on the subscribing
    # native control connection, independently of the tree subscribe stream.
    inventory_watch = TUI / "crates/cmux-tui-core/src/server/agent_inventory_watch/state.rs"
    if inventory_watch.is_file():
        source = strip_rust_test_modules(inventory_watch.read_text())
        add(function_event_names(source, "observe"), "control")
        add(function_event_names(source, "stop"), "control")
    return hints


def event_streams(runtime_events: set[str] | None = None) -> dict[str, set[str]]:
    if runtime_events is None:
        runtime_events = event_names()
    sdk_events = load_sdk_catalog().get("events")
    if not isinstance(sdk_events, dict):
        fail("raw SDK catalog events must be an object")
    stale_sdk_events = sorted(set(sdk_events) - runtime_events)
    if stale_sdk_events:
        moved = modules_that_build_events(set(stale_sdk_events))
        fail(
            "raw SDK event metadata references events absent from Rust: "
            + ", ".join(stale_sdk_events)
            + "".join(
                f"; {name} is built in {', '.join(paths)}: add the module to CONTROL_EVENT_MODULES"
                for name, paths in sorted(moved.items())
            )
        )

    streams_by_event: dict[str, set[str]] = {}
    for name, descriptor in sdk_events.items():
        if not isinstance(descriptor, dict) or not isinstance(
            descriptor.get("streams"), list
        ):
            fail(f"raw SDK event {name} has no stream metadata")
        streams = set(descriptor["streams"])
        if not streams:
            fail(f"raw SDK event {name} has no runtime stream")
        streams_by_event[name] = streams

    hints = runtime_event_stream_hints()
    for name, inferred in hints.items():
        declared = streams_by_event.get(name)
        if declared is not None and not inferred.issubset(declared):
            fail(
                f"raw SDK event stream metadata contradicts Rust for {name}, "
                f"SDK={sorted(declared)}, runtime includes={sorted(inferred)}"
            )
    for name in sorted(runtime_events - set(streams_by_event)):
        inferred = hints.get(name)
        if not inferred:
            fail(f"runtime event {name} has no discoverable stream metadata")
        streams_by_event[name] = set(inferred)
    return streams_by_event


def config_source() -> str:
    """config.rs and its child modules (config/*.rs, not tests): the Action catalog source."""
    root = TUI / "crates/cmux-tui/src"
    paths = [root / "config.rs", *sorted((root / "config").glob("*.rs"))]
    return "\n".join(
        path.read_text() for path in paths if path.name != "tests.rs" and path.is_file()
    )


def action_variants() -> set[str]:
    source = strip_rust_comments(config_source())
    return rust_enum_variants(source, "Action")


def action_metadata() -> dict[str, dict[str, object]]:
    source = strip_rust_comments(config_source())
    body = rust_function_body(source, "metadata")
    metadata: dict[str, dict[str, object]] = {}
    for variant, key, classification, route, execution in re.findall(
        r"Action::([A-Z][A-Za-z0-9]*)"
        r"(?:\s*\([^)]*\))?\s*=>\s*ActionMetadata::new\(\s*"
        r'"([^"]+)"\s*,\s*'
        r"ActionClassification::([A-Z][A-Za-z0-9]*)\s*,\s*"
        r'"([^"]+)"\s*,\s*'
        r"ActionExecution::([A-Z][A-Za-z0-9]*)",
        body,
        re.DOTALL,
    ):
        if variant in metadata:
            fail(f"duplicate action metadata for {variant}")
        if execution != variant:
            fail(
                f"action metadata dispatch mismatch for {variant}: "
                f"executes {execution}"
            )
        metadata[variant] = {
            "key": key,
            "classification": camel_to_kebab(classification),
            "route": route,
        }
    for (
        variant,
        key,
        classification,
        ownership_source,
        session_kind,
        session_operation,
        provider_kind,
        provider_operation,
        unknown_ownership,
        execution,
    ) in re.findall(
        r"Action::([A-Z][A-Za-z0-9]*)"
        r"(?:\s*\([^)]*\))?\s*=>\s*ActionMetadata::workspace_ownership\(\s*"
        r'"([^"]+)"\s*,\s*'
        r"ActionClassification::([A-Z][A-Za-z0-9]*)\s*,\s*"
        r"WorkspaceOwnershipSource::([A-Z][A-Za-z0-9]*)\s*,\s*"
        r'ActionRouteTarget::([A-Z][A-Za-z0-9]*)\(\s*"([^"]+)"\s*\)\s*,\s*'
        r'ActionRouteTarget::([A-Z][A-Za-z0-9]*)\(\s*"([^"]+)"\s*\)\s*,\s*'
        r"UnknownOwnership::([A-Z][A-Za-z0-9]*)\s*,\s*"
        r"ActionExecution::([A-Z][A-Za-z0-9]*)",
        body,
        re.DOTALL,
    ):
        if variant in metadata:
            fail(f"duplicate action metadata for {variant}")
        if execution != variant:
            fail(
                f"action metadata dispatch mismatch for {variant}: "
                f"executes {execution}"
            )
        metadata[variant] = {
            "key": key,
            "classification": camel_to_kebab(classification),
            "route": {
                "ownership_source": camel_to_kebab(ownership_source),
                "session_owned": {
                    "kind": camel_to_kebab(session_kind),
                    "operation": session_operation,
                },
                "provider_owned": {
                    "kind": camel_to_kebab(provider_kind),
                    "operation": provider_operation,
                },
                "unknown_ownership": camel_to_kebab(unknown_ownership),
            },
        }
    variants = rust_enum_variants(source, "Action")
    if set(metadata) != variants:
        missing = sorted(variants - set(metadata))
        stale = sorted(set(metadata) - variants)
        fail(f"action metadata is not exhaustive, missing={missing}, stale={stale}")
    return metadata


def app_rust_source() -> str:
    """The TUI app module: app.rs plus its child modules under app/ (tests excluded)."""
    root = TUI / "crates/cmux-tui/src"
    parts = [(root / "app.rs").read_text()]
    app_dir = root / "app"
    if app_dir.is_dir():
        for path in sorted(app_dir.rglob("*.rs")):
            relative = path.relative_to(app_dir)
            if relative.parts[0] in ("tests", "tests.rs"):
                continue
            parts.append(path.read_text())
    return "\n".join(parts)


def menu_action_variants() -> set[str]:
    return rust_enum_variants(app_rust_source(), "MenuAction")


MENU_ONLY_METADATA: dict[str, dict[str, str]] = {
    "RunConfigured": {
        "classification": "composite",
        "route": "frontend configured menu + the referenced action's own route",
    },
    "RenameClientMachine": {
        "classification": "composite",
        "route": "frontend prompt + client-local machine catalog",
    },
    "RenameManagedMachine": {
        "classification": "external-protocol",
        "route": "machine-provider rename_machine",
    },
    "DeleteManagedMachine": {
        "classification": "external-protocol",
        "route": "machine-provider delete_machine",
    },
    "RestoreManagedMachine": {
        "classification": "external-protocol",
        "route": "machine-provider restore_machine",
    },
    "PurgeManagedMachine": {
        "classification": "external-protocol",
        "route": "machine-provider purge_machine",
    },
    "RenameManagedWorkspace": {
        "classification": "external-protocol",
        "route": "machine-provider rename_workspace plus provider mirror commit",
    },
    "CopyWorkspaceId": {
        "classification": "presentation-only",
        "route": "tree snapshot + frontend clipboard",
    },
    "PinWorkspace": {
        "classification": "direct",
        "route": "sidebar.pin or sidebar.unpin (sidebar-doc-v1)",
    },
    "DeleteManagedWorkspace": {
        "classification": "external-protocol",
        "route": "machine-provider delete_workspace",
    },
    "RestoreManagedWorkspace": {
        "classification": "external-protocol",
        "route": "machine-provider restore_workspace",
    },
    "PurgeManagedWorkspace": {
        "classification": "external-protocol",
        "route": "machine-provider purge_workspace",
    },
    "BrowserCopyUrl": {
        "classification": "presentation-only",
        "route": "browser state + frontend clipboard",
    },
    "BrowserActivate": {
        "classification": "direct",
        "route": "browser-activate",
    },
    "MoveTabToWorkspace": {
        "classification": "direct",
        "route": "move-tab-to-workspace",
    },
    "RenameSurface": {
        "classification": "composite",
        "route": "frontend prompt + rename-surface",
    },
    "CopyTabId": {
        "classification": "presentation-only",
        "route": "tree snapshot + frontend clipboard",
    },
    "CopyPaneId": {
        "classification": "presentation-only",
        "route": "tree snapshot + frontend clipboard",
    },
    "CopyStatusMessage": {
        "classification": "presentation-only",
        "route": "status snapshot + frontend clipboard",
    },
    "ActivateSidebarProfile": {
        "classification": "presentation-only",
        "route": "frontend sidebar profile composition",
    },
    "SetSidebarViewVisible": {
        "classification": "presentation-only",
        "route": "frontend per-profile view visibility",
    },
    "SetClientSizing": {
        "classification": "direct",
        "route": "set-client-sizing",
    },
    "UseClientSize": {
        "classification": "direct",
        "route": "set-client-sizing exclusive:true",
    },
    "RestoreAllClientSizing": {
        "classification": "direct",
        "route": "set-client-sizing enabled:true without client",
    },
    "DisconnectClient": {
        "classification": "composite",
        "route": "self: close frontend transport; peer: detach-client",
    },
    "SetSizeMode": {
        "classification": "direct",
        "route": "set-size-policy",
    },
    "SetSizeCounts": {
        "classification": "direct",
        "route": "set-size-counts participant",
    },
    "DisconnectSizeParticipant": {
        "classification": "composite",
        "route": "self: close frontend transport; peer: detach-client participant",
    },
    "SelectProviderScope": {
        "classification": "external-protocol",
        "route": "machine-provider select_scope",
    },
    "InvokeProviderAction": {
        "classification": "external-protocol",
        "route": "machine-provider invoke_action",
    },
    "CreateMachineFrom": {
        "classification": "composite",
        "route": "native source picker + client-local machine catalog",
    },
    "ConnectMachineTarget": {
        "classification": "composite",
        "route": "SSH config picker + client-local machine connector",
    },
    "ConnectOtherMachine": {
        "classification": "composite",
        "route": "frontend prompt + client-local machine connector",
    },
    "FocusAttention": {
        "classification": "presentation-only",
        "route": "frontend attention list + client focus",
    },
}


def menu_keyboard_actions(source: str) -> dict[str, str]:
    body = rust_function_body(strip_rust_comments(source), "keyboard_action_for_menu")
    mapping: dict[str, str] = {}
    for menu_variant, action_variant in re.findall(
        r"MenuAction::([A-Z][A-Za-z0-9]*)"
        r"(?:\s*\([^)]*\)|\s*\{[^}]*\})?\s*=>\s*"
        r"Some\(\s*Action::([A-Z][A-Za-z0-9]*)",
        body,
        re.DOTALL,
    ):
        if menu_variant in mapping:
            fail(f"duplicate menu keyboard adapter for {menu_variant}")
        mapping[menu_variant] = action_variant
    return mapping


def menu_action_metadata() -> dict[str, dict[str, str]]:
    app_source = app_rust_source()
    variants = rust_enum_variants(strip_rust_comments(app_source), "MenuAction")
    action_metadata_by_variant = action_metadata()
    mapping = menu_keyboard_actions(app_source)
    metadata = {
        variant: value.copy()
        for variant, value in MENU_ONLY_METADATA.items()
        if variant in variants
    }
    for menu_variant, action_variant in mapping.items():
        if menu_variant not in variants:
            fail(f"menu keyboard adapter references unknown menu action {menu_variant}")
        action = action_metadata_by_variant.get(action_variant)
        if action is None:
            fail(f"menu keyboard adapter references unknown TUI action {action_variant}")
        route = action["route"]
        if menu_variant == "CloseWorkspace":
            if not isinstance(route, dict):
                fail("CloseWorkspace keyboard route must describe workspace ownership")
            route = (
                "workspace ownership: "
                f"{route['session_owned']['operation']} or "
                f"machine-provider {route['provider_owned']['operation']}"
            )
        elif menu_variant == "BrowserEditUrl":
            route = str(route).replace("frontend prompt", "frontend omnibar")
        elif menu_variant == "TogglePaneZoom":
            route = f"{route} explicit mode"
        metadata[menu_variant] = {
            "classification": str(action["classification"]),
            "route": str(route),
        }
    if set(metadata) != variants:
        missing = sorted(variants - set(metadata))
        stale = sorted(set(metadata) - variants)
        fail(
            f"menu action metadata is not exhaustive, missing={missing}, stale={stale}"
        )
    return metadata


def mux_protocol_version() -> int:
    source = (TUI / "crates/cmux-tui-core/src/server.rs").read_text()
    constants = {
        name: expression
        for name, expression in re.findall(
            r"(?m)^pub const ([A-Z][A-Z0-9_]*): u32 = ([A-Z][A-Z0-9_]*|[0-9]+);",
            source,
        )
    }

    def resolve(name: str, seen: set[str]) -> int:
        if name in seen:
            fail(f"cyclic Rust protocol constant {name}")
        expression = constants.get(name)
        if expression is None:
            fail(f"cannot resolve Rust protocol constant {name}")
        if expression.isdigit():
            return int(expression)
        return resolve(expression, seen | {name})

    return resolve("PROTOCOL_VERSION", set())


def secondary_protocols() -> dict[str, object]:
    host_source = strip_rust_comments(
        (TUI / "crates/cmux-terminal-host-protocol/src/terminal_host_protocol.rs").read_text()
    )
    host_body = rust_enum_body(host_source, "MessageKind")
    host_messages = {
        name: int(value)
        for name, value in re.findall(
            r"(?m)^    ([A-Z][A-Za-z0-9]*)\s*=\s*([0-9]+)"
            r"[ \t]*(?=,|(?://.*)?$)",
            host_body,
        )
    }

    provider_source = strip_rust_comments(
        (TUI / "crates/cmux-tui-machine-protocol/src/lib.rs").read_text()
    )
    provider_requests = {
        camel_to_snake(name)
        for name in wire_enum_variants(provider_source, "ProviderRequest")
    }
    # `Unknown` is how a reader takes an event a newer provider sends (#67458), not an event on
    # the wire.
    provider_events = {
        camel_to_snake(name)
        for name in wire_enum_variants(provider_source, "ProviderEvent")
    }

    agent_source = strip_rust_comments(
        (TUI / "crates/cmux-tui-machine-agent-protocol/src/lib.rs").read_text()
    )
    agent_messages = {
        camel_to_snake(name)
        for name in wire_enum_variants(agent_source, "Message")
    }

    management_source = strip_rust_comments(
        (TUI / "crates/cmux-tui-core/src/provider_management.rs").read_text()
    )
    management_operations = {
        camel_to_snake(name)
        for name in rust_enum_variants(management_source, "Request")
    }
    return {
        "terminal_host_v1": host_messages,
        "machine_provider_v1_requests": provider_requests,
        "machine_provider_v1_events": provider_events,
        "machine_agent_v1": agent_messages,
        "provider_management_v1": management_operations,
    }


def documented_headings(path: Path) -> list[str]:
    return re.findall(r"(?m)^### ([a-z][a-z0-9-]*(?: / [a-z][a-z0-9-]*)?)$", path.read_text())


def documented_sections(path: Path) -> dict[str, str]:
    sections: dict[str, str] = {}
    source = path.read_text()
    pattern = re.compile(
        r"(?ms)^### ([a-z][a-z0-9-]*(?: / [a-z][a-z0-9-]*)?)\n"
        r"(.*?)(?=^### |^## |\Z)"
    )
    for heading, body in pattern.findall(source):
        for name in heading.split(" / "):
            sections[name] = body
    return sections


def compare(actual: set[str], expected: set[str], label: str) -> None:
    missing = sorted(actual - expected)
    stale = sorted(expected - actual)
    if missing or stale:
        details = []
        if missing:
            details.append(f"missing from inventory: {', '.join(missing)}")
        if stale:
            details.append(f"not implemented: {', '.join(stale)}")
        fail(f"{label} drift, {'; '.join(details)}")


def compare_mapping(
    actual: dict[str, set[str]],
    expected: dict[str, set[str]],
    label: str,
) -> None:
    changed = sorted(
        key
        for key in set(actual) | set(expected)
        if actual.get(key, set()) != expected.get(key, set())
    )
    if not changed:
        return
    details = [
        f"{key}: inventory={sorted(actual.get(key, set()))}, "
        f"policy={sorted(expected.get(key, set()))}"
        for key in changed
    ]
    fail(f"{label} drift, {'; '.join(details)}")


def load_inventory() -> tuple[dict, dict]:
    inventory = json.loads((SPEC / "inventory.json").read_text())
    schema = json.loads((SPEC / "inventory.schema.json").read_text())
    validate_schema(inventory, schema)
    return inventory, schema


def validate_inventory_header(inventory: dict, schema: dict) -> None:
    if inventory.get("schema_version") != schema["properties"]["schema_version"]["const"]:
        fail("inventory schema_version does not match its schema")
    runtime_mux_version = mux_protocol_version()
    if inventory["mux_protocol"] != runtime_mux_version:
        fail(
            "mux protocol drift, "
            f"runtime is {runtime_mux_version} and inventory is {inventory['mux_protocol']}"
        )


def validate_commands(inventory: dict) -> set[str]:
    profiles = inventory["profiles"]
    expected_profiles = {"control", "frontend", "local-admin", "provider-authority"}
    if set(profiles) != expected_profiles:
        fail("profile definitions must be control, frontend, local-admin, provider-authority")
    command_groups = inventory["commands"]
    if set(command_groups) != set(profiles):
        fail("command profile keys must exactly match profile definitions")
    actual_profiles = {
        profile: set(names)
        for profile, names in command_groups.items()
    }
    runtime_profiles = command_profiles()
    compare_mapping(actual_profiles, runtime_profiles, "command profile")
    commands = [name for group in command_groups.values() for name in group]
    inventory_commands = unique(commands, "command")
    runtime_commands = command_names()
    profile_commands = set().union(*runtime_profiles.values())
    compare(runtime_commands, profile_commands, "command profile metadata")
    compare(runtime_commands, inventory_commands, "command")

    command_sections = documented_sections(SPEC / "commands.md")
    command_headings = set(command_sections)
    sdk_commands = set(load_sdk_catalog().get("commands", {}))
    undocumented_commands = sorted(inventory_commands - command_headings - sdk_commands)
    if undocumented_commands:
        fail(
            "commands without raw schema metadata or a commands.md section: "
            + ", ".join(undocumented_commands)
        )
    return inventory_commands


def validate_events(inventory: dict) -> set[str]:
    events = inventory["events"]
    inventory_events = unique([event["name"] for event in events], "event")
    runtime_events = event_names()
    policy_streams = event_streams(runtime_events)
    inventory_streams = {
        event["name"]: set(event["streams"])
        for event in events
    }
    compare(runtime_events, set(policy_streams), "event stream policy")
    compare(runtime_events, inventory_events, "event")
    compare_mapping(inventory_streams, policy_streams, "event stream")
    event_headings = documented_headings(SPEC / "events.md")
    duplicate_event_sections = sorted(
        name for name in inventory_events if event_headings.count(name) > 1
    )
    if duplicate_event_sections:
        fail(
            "implemented events may have at most one events.md section: "
            + ", ".join(duplicate_event_sections)
        )
    sdk_events = load_sdk_catalog().get("events", {})
    for event in events:
        sdk_event = sdk_events.get(event["name"])
        if not isinstance(sdk_event, dict):
            continue
        inventory_emission = (
            "serialized-never-emitted"
            if event.get("emission") == "serialized-never-emitted"
            else "emitted"
        )
        if sdk_event.get("emission") != inventory_emission:
            fail(
                f"event emission drift for {event['name']}, "
                f"inventory={inventory_emission}, SDK={sdk_event.get('emission')}"
            )
    return inventory_events


def validate_tui_action_route(inventory: dict, action: dict) -> None:
    route = action["route"]
    variant = action["variant"]
    if variant not in {"NewWorkspace", "CloseWorkspace"}:
        if not isinstance(route, str) or not route.strip():
            fail(f"TUI action {variant} has no programmability route")
        return
    if not isinstance(route, dict):
        fail(f"{variant} requires a structured workspace ownership route")
    if route.get("ownership_source") != "active-workspace-session":
        fail(f"{variant} has an unknown workspace ownership source")

    session_owned = route.get("session_owned")
    if not isinstance(session_owned, dict) or session_owned.get("kind") != "mux-command":
        fail(f"{variant} session-owned route must target a mux command")
    session_operation = session_owned.get("operation")
    commands = {
        name
        for profile_commands in inventory["commands"].values()
        for name in profile_commands
    }
    if session_operation not in commands:
        fail(f"{variant} references unknown mux command {session_operation!r}")

    provider_owned = route.get("provider_owned")
    if (
        not isinstance(provider_owned, dict)
        or provider_owned.get("kind") != "machine-provider-request"
    ):
        fail(f"{variant} provider-owned route must target a machine-provider request")
    provider_operation = provider_owned.get("operation")
    provider_requests = set(
        inventory["secondary_protocols"]["machine_provider_v1"]["requests"]
    )
    if provider_operation not in provider_requests:
        fail(
            f"{variant} references unknown machine-provider request "
            f"{provider_operation!r}"
        )
    if route.get("unknown_ownership") != "reject":
        fail(f"{variant} unknown workspace ownership must reject")


def validate_tui_actions(inventory: dict) -> list[dict]:
    actions = inventory["tui_actions"]
    inventory_actions = unique([action["variant"] for action in actions], "TUI action")
    compare(action_variants(), inventory_actions, "TUI action")
    for action in actions:
        validate_tui_action_route(inventory, action)
    runtime_metadata = action_metadata()
    inventory_metadata = {
        action["variant"]: {
            "key": action["key"],
            "classification": action["classification"],
            "route": action["route"],
        }
        for action in actions
    }
    changed = sorted(
        variant
        for variant in set(runtime_metadata) | set(inventory_metadata)
        if runtime_metadata.get(variant) != inventory_metadata.get(variant)
    )
    if changed:
        details = [
            f"{variant}: inventory={inventory_metadata.get(variant)}, "
            f"runtime={runtime_metadata.get(variant)}"
            for variant in changed
        ]
        fail(f"TUI action metadata drift, {'; '.join(details)}")
    allowed = {"direct", "composite", "presentation-only"}
    for action in actions:
        if action["classification"] not in allowed:
            fail(f"bad TUI action classification for {action['variant']}")
    return actions


def validate_menu_actions(inventory: dict) -> list[dict]:
    menu_actions = inventory["menu_actions"]
    inventory_menu_actions = unique(
        [action["variant"] for action in menu_actions], "menu action"
    )
    compare(menu_action_variants(), inventory_menu_actions, "menu action")
    runtime_metadata = menu_action_metadata()
    inventory_metadata = {
        action["variant"]: {
            "classification": action["classification"],
            "route": action["route"],
        }
        for action in menu_actions
    }
    changed = sorted(
        variant
        for variant in set(runtime_metadata) | set(inventory_metadata)
        if runtime_metadata.get(variant) != inventory_metadata.get(variant)
    )
    if changed:
        details = [
            f"{variant}: inventory={inventory_metadata.get(variant)}, "
            f"runtime={runtime_metadata.get(variant)}"
            for variant in changed
        ]
        fail(f"menu action metadata drift, {'; '.join(details)}")
    menu_allowed = {"direct", "composite", "presentation-only", "external-protocol"}
    for action in menu_actions:
        if action["classification"] not in menu_allowed:
            fail(f"bad menu action classification for {action['variant']}")
        if not action["route"].strip():
            fail(f"menu action {action['variant']} has no programmability route")
    return menu_actions


def validate_feature_families(inventory: dict, schema: dict) -> list[dict]:
    families = inventory["feature_families"]
    family_ids = unique([family["id"] for family in families], "feature family")
    schema_family_ids = set(
        schema["properties"]["feature_families"]["items"]["properties"]["id"]["enum"]
    )
    compare(schema_family_ids, family_ids, "feature family")
    wire_statuses = {
        "implemented",
        "partial",
        "proposed",
        "presentation-only",
        "external-protocol",
    }
    programmability_statuses = {"complete", "partial", "missing", "not-applicable"}
    for family in families:
        if (
            family["wire_status"] not in wire_statuses
            or family["programmability"] not in programmability_statuses
            or not family["route"].strip()
        ):
            fail(f"feature family {family['id']} has no valid status and route")
    return families


def validate_secondary_protocols(
    inventory: dict,
) -> tuple[dict[str, int], list[str], list[str]]:
    secondary = inventory["secondary_protocols"]
    runtime_secondary = secondary_protocols()
    expected_host = secondary["terminal_host_v1"]["messages"]
    if runtime_secondary["terminal_host_v1"] != expected_host:
        fail("terminal-host v1 message inventory drift")
    terminal_host_doc = (SPEC / "terminal-host.md").read_text()
    terminal_host_source = (
        TUI / "crates/cmux-terminal-host-protocol/src/terminal_host_protocol.rs"
    ).read_text()
    source_documented_host = set(
        re.findall(
            r"(?m)(?:^[ \t]*///[^\n]*\n)+[ \t]*"
            r"([A-Z][A-Za-z0-9]*)[ \t]*=",
            terminal_host_source,
        )
    )
    undocumented_host = sorted(
        name
        for name in expected_host
        if f"`{name}`" not in terminal_host_doc and name not in source_documented_host
    )
    if undocumented_host:
        fail(f"terminal-host messages without prose: {', '.join(undocumented_host)}")
    compare(
        runtime_secondary["machine_provider_v1_requests"],
        unique(secondary["machine_provider_v1"]["requests"], "machine-provider request"),
        "machine-provider request",
    )
    compare(
        runtime_secondary["machine_provider_v1_events"],
        unique(secondary["machine_provider_v1"]["events"], "machine-provider event"),
        "machine-provider event",
    )
    compare(
        runtime_secondary["machine_agent_v1"],
        unique(secondary["machine_agent_v1"]["messages"], "machine-agent message"),
        "machine-agent message",
    )
    compare(
        runtime_secondary["provider_management_v1"],
        unique(
            secondary["provider_management_v1"]["operations"],
            "provider-management operation",
        ),
        "provider-management operation",
    )
    provider_doc = (SPEC / "machine-provider.md").read_text()
    undocumented_provider = sorted(
        name
        for name in secondary["machine_provider_v1"]["requests"]
        if f"`{name}`" not in provider_doc
    )
    if undocumented_provider:
        fail(f"machine-provider requests without prose: {', '.join(undocumented_provider)}")
    undocumented_provider_events = sorted(
        name
        for name in secondary["machine_provider_v1"]["events"]
        if f"`{name}`" not in provider_doc
    )
    if undocumented_provider_events:
        fail(
            "machine-provider events without prose: "
            + ", ".join(undocumented_provider_events)
        )
    machine_agent_doc = (SPEC / "machine-agent.md").read_text()
    undocumented_agent = sorted(
        name
        for name in secondary["machine_agent_v1"]["messages"]
        if f"`{name}`" not in machine_agent_doc
    )
    if undocumented_agent:
        fail(f"machine-agent messages without prose: {', '.join(undocumented_agent)}")
    management_doc = (SPEC / "provider-management.md").read_text()
    undocumented_management = sorted(
        name
        for name in secondary["provider_management_v1"]["operations"]
        if f'"operation":"{name}"' not in management_doc
    )
    if undocumented_management:
        fail(
            "provider-management operations without examples: "
            + ", ".join(undocumented_management)
        )
    return (
        expected_host,
        secondary["machine_provider_v1"]["requests"],
        secondary["machine_agent_v1"]["messages"],
    )


def validate_protocol_domains(inventory: dict) -> None:
    for domain in inventory["protocol_domains"]:
        if not (SPEC / domain["spec"]).is_file():
            fail(f"protocol domain {domain['id']} points to missing {domain['spec']}")


def main() -> None:
    inventory, schema = load_inventory()
    validate_inventory_header(inventory, schema)
    inventory_commands = validate_commands(inventory)
    inventory_events = validate_events(inventory)
    actions = validate_tui_actions(inventory)
    menu_actions = validate_menu_actions(inventory)
    families = validate_feature_families(inventory, schema)
    expected_host, provider_requests, agent_messages = validate_secondary_protocols(inventory)
    validate_protocol_domains(inventory)

    print(
        "spec inventory ok: "
        f"{len(inventory_commands)} commands, "
        f"{len(inventory_events)} events, "
        f"{len(actions)} TUI actions, "
        f"{len(menu_actions)} menu actions, "
        f"{len(families)} feature families, "
        f"{len(expected_host)} terminal-host messages, "
        f"{len(provider_requests)} machine-provider requests, "
        f"{len(agent_messages)} machine-agent messages"
    )


if __name__ == "__main__":
    main()
