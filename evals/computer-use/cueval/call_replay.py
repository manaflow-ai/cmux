# SPDX-License-Identifier: MIT
"""Rebuild per-call telemetry from the exact scored evaluation attempts."""

from __future__ import annotations

import json
import os
from collections import defaultdict
from pathlib import Path
from tempfile import NamedTemporaryFile
from typing import Callable


def _rows(path: Path) -> list[dict]:
    if not path.exists():
        return []
    with path.open(encoding="utf-8") as f:
        return [json.loads(line) for line in f if line.strip()]


def _identity(row: dict) -> tuple[str, str, str, int]:
    return row["run_id"], row["task"], row["arm"], row["trial"]


def _log_path(root: Path, key: tuple[str, str, str, int], attempt: int) -> Path:
    run, task, arm, trial = key
    for part in (run, task, arm):
        if not isinstance(part, str) or not part or part in (".", "..") or "/" in part or "\\" in part:
            raise ValueError(f"invalid evaluation identifier in {key!r}")
    if type(trial) is not int or trial < 0 or type(attempt) is not int or attempt < 0:
        raise ValueError(f"invalid trial or attempt in {key!r}")
    suffix = f"-a{attempt}" if attempt else ""
    return root / "logs" / run / f"{task}-{arm}-t{trial}{suffix}.jsonl"


def _indexed(rows: list[dict], key: tuple[str, str, str, int]) -> dict[int, dict]:
    indexed = {}
    for row in rows:
        i = row["i"]
        if _identity(row) != key or type(i) is not int or i < 0 or i in indexed:
            raise ValueError(f"invalid or duplicate call identity in {key!r}")
        indexed[i] = row
    return indexed


def rebuild_call_rows(out_dir: str, parse: Callable[[Path, dict], list[dict]]) -> str:
    """Replay only scored attempts; retain matching live image metadata.

    The result ledger selects the attempt, including retries. Scripted runs
    may have no raw log: preserve their existing complete call rows. Refuse an
    incomplete reconstruction before replacing calls.jsonl.
    """
    root = Path(out_dir)
    path = root / "calls.jsonl"
    scores = [row for row in _rows(root / "results.jsonl") if row.get("tier") == "agent"]
    if not scores:
        raise ValueError("reparse requires scored agent rows in results.jsonl")
    old = defaultdict(list)
    for row in _rows(path):
        old[_identity(row)].append(row)
    seen = set()
    rebuilt = []
    for score in scores:
        key = _identity(score)
        if key in seen:
            raise ValueError(f"duplicate scored attempt identity: {key!r}")
        seen.add(key)
        log = _log_path(root, key, score.get("api_attempt", 0))
        count = score["steps"]
        if type(count) is not int or count < 0:
            raise ValueError(f"invalid scored step count for {key!r}")
        if not count:
            continue  # a failed reset or zero-call attempt has no scored calls
        previous = _indexed(old[key], key)
        rows = _indexed(parse(log, score), key) if log.is_file() else previous
        if len(rows) != count or set(rows) != set(range(count)):
            raise ValueError(f"incomplete call replay for {key!r}: expected {count}, got {len(rows)}")
        for i in range(count):
            row = dict(rows[i])
            prior = previous.get(i)
            if (prior and prior.get("images") and prior.get("name") == row.get("name")
                    and prior.get("args") == row.get("args")):
                row["images"] = prior["images"]
            rebuilt.append(row)
    tmp = None
    try:
        with NamedTemporaryFile(mode="w", encoding="utf-8", dir=root, prefix="calls.", suffix=".tmp", delete=False) as f:
            tmp = f.name
            for row in rebuilt:
                f.write(json.dumps(row) + "\n")
        os.replace(tmp, path)
    finally:
        if tmp is not None and os.path.exists(tmp):
            os.unlink(tmp)
    return str(path)
