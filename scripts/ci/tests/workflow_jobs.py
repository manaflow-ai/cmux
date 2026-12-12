"""Small workflow helpers shared by the runner-label guards.

The guards need the same handling for the three forms GitHub accepts for
``runs-on`` and for matrix substitutions. Keeping that parsing here avoids
each guard making a different approximation of a workflow job.
"""

from __future__ import annotations

import itertools
import re
from collections.abc import Mapping
from typing import Any


_MATRIX_REFERENCE = re.compile(
    r"matrix\s*(?:\.\s*([A-Za-z_][A-Za-z0-9_-]*)|\[\s*(['\"])([A-Za-z_][A-Za-z0-9_-]*)\2\s*\])",
    re.IGNORECASE,
)


def runs_on_items(job: Mapping[str, Any]) -> list[Any]:
    """Return each label item in a job's ``runs-on`` value."""
    raw = job.get("runs-on")
    if isinstance(raw, Mapping):
        labels = raw.get("labels")
        items = list(labels) if isinstance(labels, list) else [labels] if labels else []
        if raw.get("group"):
            items.append(raw["group"])
        return items
    if isinstance(raw, list):
        return list(raw)
    return [] if raw in (None, "") else [raw]


def _matrix(job: Mapping[str, Any]) -> Mapping[str, Any] | None:
    strategy = job.get("strategy")
    matrix = strategy.get("matrix") if isinstance(strategy, Mapping) else None
    return matrix if isinstance(matrix, Mapping) else None


def _scalar(value: Any) -> str:
    if value is True:
        return "true"
    if value is False:
        return "false"
    if value is None:
        return "null"
    return str(value)


def _matrix_values(job: Mapping[str, Any], key: str) -> list[Any] | None:
    matrix = _matrix(job)
    if matrix is None:
        return None

    values: list[Any] = []
    axis_key = next((name for name in matrix if str(name).lower() == key.lower()), None)
    if axis_key is not None:
        axis = matrix[axis_key]
        if not isinstance(axis, list):
            return None
        values.extend(axis)

    include = matrix.get("include")
    if include is not None and not isinstance(include, list):
        return None
    for entry in include or []:
        if not isinstance(entry, Mapping):
            return None
        found = next((name for name in entry if str(name).lower() == key.lower()), None)
        if found is not None:
            values.append(entry[found])

    return values if values else None


def _expression_spans(text: str) -> list[tuple[int, int]] | None:
    spans: list[tuple[int, int]] = []
    start = text.find("${{")
    while start != -1:
        index = start + 3
        quote = ""
        while index < len(text):
            char = text[index]
            if quote:
                if char == quote:
                    if index + 1 < len(text) and text[index + 1] == quote:
                        index += 2
                        continue
                    quote = ""
            elif char in "'\"":
                quote = char
            elif text.startswith("}}", index):
                break
            index += 1
        if index >= len(text):
            return None
        spans.append((start, index + 2))
        start = text.find("${{", index + 2)
    return spans


def _replacement(body: str, values: Mapping[str, str]) -> str | None:
    references = list(_MATRIX_REFERENCE.finditer(body))
    if not references:
        return body
    output: list[str] = []
    at = 0
    for reference in references:
        key = (reference.group(1) or reference.group(3)).lower()
        value = values.get(key)
        if value is None:
            return None
        output.extend((body[at:reference.start()], value))
        at = reference.end()
    output.append(body[at:])
    return "".join(output)


def expand_matrix(job: Mapping[str, Any], text: str, reads: Any = None) -> list[str] | None:
    """Expand every matrix value referenced by ``text``.

    ``None`` means a matrix reference cannot be resolved from the job. The
    optional ``reads`` argument is accepted for compatibility with the shared
    cmux workflow helper.
    """
    del reads
    spans = _expression_spans(text)
    if spans is None:
        return None

    keys: list[str] = []
    for start, end in spans:
        for reference in _MATRIX_REFERENCE.finditer(text[start + 3:end - 2]):
            key = (reference.group(1) or reference.group(3)).lower()
            if key not in keys:
                keys.append(key)
    if not keys:
        return [text]

    choices: list[list[str]] = []
    for key in keys:
        values = _matrix_values(job, key)
        if values is None:
            return None
        choices.append([_scalar(value) for value in values])

    expanded: list[str] = []
    for combination in itertools.product(*choices):
        selected = dict(zip(keys, combination))
        output: list[str] = []
        at = 0
        for start, end in spans:
            body = text[start + 3:end - 2]
            replacement = _replacement(body, selected)
            if replacement is None:
                return None
            if _MATRIX_REFERENCE.fullmatch(body.strip()):
                replacement = replacement.strip()
            else:
                replacement = "${{" + replacement + "}}"
            output.extend((text[at:start], replacement))
            at = end
        output.append(text[at:])
        value = "".join(output)
        if value not in expanded:
            expanded.append(value)
    return expanded
