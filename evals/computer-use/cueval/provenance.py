# SPDX-License-Identifier: MIT
"""Inputs to a pre-registered comparison that are outside the task JSON."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path


def source_digest(root: str) -> str:
    """Hash the shipped harness, fixtures and baseline resolver, independent of checkout path."""
    base = Path(root)
    paths = set((base / "cueval").glob("*.py"))
    paths.update((base / "arms").glob("*.py"))
    paths.update(p for p in (base / "fixtures").rglob("*")
                 if p.suffix in {".py", ".json", ".html", ".css", ".js"})
    files = {p.relative_to(base).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
             for p in sorted(paths) if p.is_file()}
    policy = base.parent.parent / "cmux-tui/crates/cmux-computer-use/src/policy.rs"
    files["engine-default-policy"] = hashlib.sha256(policy.read_bytes()).hexdigest() if policy.is_file() else None
    return hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()


def experiment_fields(root: str, arm_ids: list[str], seed: int, platform: str | None) -> dict:
    """Record ordering, reset randomness and non-secret retry/prewarm controls."""
    return {
        "harness_sha256": source_digest(root),
        "arm_order": list(arm_ids),
        "seed": seed,
        "platform": platform,
        "api_retries": int(os.environ.get("CUEVAL_API_RETRIES", "2")),
        "api_backoff_s": float(os.environ.get("CUEVAL_API_BACKOFF_S", "60")),
        "prewarm": os.environ.get("CUEVAL_PREWARM", "1") != "0",
    }
