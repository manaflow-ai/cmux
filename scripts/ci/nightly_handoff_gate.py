#!/usr/bin/env python3
"""Require an explicit handoff before main can publish the classic NIGHTLY feed."""

from __future__ import annotations

import os


TRUE = "true"
MAIN_REF = "refs/heads/main"
REPOSITORY = "manaflow-ai/cmux"
PUBLICATION_SCHEDULE = "47 8 * * *"


def blocks_classic_publication(
    repository: str,
    event_name: str,
    ref: str,
    handoff: str,
    *,
    schedule: str = "",
    build_only: str = "",
    seed_only: str = "",
    fast_build: str = "",
) -> bool:
    """Return whether an event could publish NEXT into classic NIGHTLY."""

    if repository != REPOSITORY or ref != MAIN_REF or handoff == "1":
        return False
    if event_name == "push":
        return True
    if event_name == "schedule":
        return schedule == PUBLICATION_SCHEDULE
    if event_name == "workflow_dispatch":
        return not any(value == TRUE for value in (build_only, seed_only, fast_build))
    return False


def blocks_main_push(repository: str, event_name: str, ref: str, handoff: str) -> bool:
    """Compatibility wrapper for callers that only classify push events."""

    return blocks_classic_publication(repository, event_name, ref, handoff)


def main() -> int:
    if blocks_classic_publication(
        os.environ.get("GITHUB_REPOSITORY", ""),
        os.environ.get("GITHUB_EVENT_NAME", ""),
        os.environ.get("GITHUB_REF", ""),
        os.environ.get("CLASSIC_NIGHTLY_HANDOFF", ""),
        schedule=os.environ.get("NIGHTLY_SCHEDULE", ""),
        build_only=os.environ.get("NIGHTLY_BUILD_ONLY", ""),
        seed_only=os.environ.get("NIGHTLY_SEED_ONLY", ""),
        fast_build=os.environ.get("NIGHTLY_FAST", ""),
    ):
        print(
            "::error title=Classic NIGHTLY handoff required::"
            "Set the CLASSIC_NIGHTLY_HANDOFF repository variable to 1 "
            "before a publication-capable main event."
        )
        return 1

    print("Classic NIGHTLY handoff gate passed for this event")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
