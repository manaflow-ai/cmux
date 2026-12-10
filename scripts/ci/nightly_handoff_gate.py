#!/usr/bin/env python3
"""Require an explicit handoff before a main push can publish classic NIGHTLY."""

from __future__ import annotations

import os


def blocks_main_push(
    repository: str, event_name: str, ref: str, handoff: str
) -> bool:
    """Return whether this event must stop before the nightly build starts."""

    return (
        repository == "manaflow-ai/cmux"
        and event_name == "push"
        and ref == "refs/heads/main"
        and handoff != "1"
    )


def main() -> int:
    if blocks_main_push(
        os.environ.get("GITHUB_REPOSITORY", ""),
        os.environ.get("GITHUB_EVENT_NAME", ""),
        os.environ.get("GITHUB_REF", ""),
        os.environ.get("CLASSIC_NIGHTLY_HANDOFF", ""),
    ):
        print(
            "::error title=Classic NIGHTLY handoff required::"
            "Set the CLASSIC_NIGHTLY_HANDOFF repository variable to 1 "
            "before publishing NEXT from main."
        )
        return 1

    print("Classic NIGHTLY handoff gate passed for this event")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
