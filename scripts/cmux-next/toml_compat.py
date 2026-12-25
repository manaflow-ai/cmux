"""Load the small exemption TOML on Python versions with or without tomllib."""

from __future__ import annotations

import ast
from typing import Any, BinaryIO


def _fallback_load(handle: BinaryIO) -> dict[str, list[dict[str, Any]]]:
    """Parse the exemption ledger when Python 3.9 has no TOML library installed.

    The ledger deliberately uses only an array of tables with scalar string and
    integer values. Keeping this parser narrow makes the Python 3.9 path fail
    closed for any syntax outside that reviewed format.
    """
    raw = handle.read()
    text = raw.decode("utf-8") if isinstance(raw, bytes) else raw
    document: dict[str, list[dict[str, Any]]] = {}
    current: dict[str, Any] | None = None
    for number, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if stripped == "[[exemption]]":
            current = {}
            document.setdefault("exemption", []).append(current)
            continue
        if current is None or "=" not in stripped:
            raise ValueError(f"invalid exemption TOML at line {number}")
        key, value = (part.strip() for part in stripped.split("=", 1))
        if not key or key in current:
            raise ValueError(f"invalid exemption TOML key at line {number}")
        if value.startswith('"'):
            try:
                end = 1
                escaped = False
                while end < len(value):
                    char = value[end]
                    if char == '"' and not escaped:
                        break
                    escaped = char == "\\" and not escaped
                    if char != "\\":
                        escaped = False
                    end += 1
                if end >= len(value):
                    raise ValueError
                literal = value[: end + 1]
                if value[end + 1 :].strip() and not value[end + 1 :].lstrip().startswith("#"):
                    raise ValueError
                current[key] = ast.literal_eval(literal)
            except (SyntaxError, ValueError) as error:
                raise ValueError(f"invalid exemption TOML value at line {number}") from error
        elif value.isdigit():
            current[key] = int(value)
        else:
            raise ValueError(f"invalid exemption TOML value at line {number}")
    return document


def load(handle: BinaryIO) -> dict[str, Any]:
    """Use the standard parser when present, with a narrow Python 3.9 fallback."""
    try:
        import tomllib
    except ModuleNotFoundError:
        try:
            import tomli as tomllib  # type: ignore[no-redef]
        except ModuleNotFoundError:
            return _fallback_load(handle)
    return tomllib.load(handle)
