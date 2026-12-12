#!/usr/bin/env python3
"""Fail closed unless a nightly published, handed off, or recorded an allowed skip."""

from __future__ import annotations

import os
import sys


def classify(env: dict[str, str]) -> tuple[str, str]:
    """Return the machine outcome and its explicit non-publication reason."""
    probe = env.get("PROBE_MODE", "off")
    if probe and probe != "off":
        return "skipped", f"Permission probe mode {probe}: this dispatch intentionally builds and publishes nothing."
    if env.get("PROMOTE_SHA"):
        return "skipped", "Nightly-next promotion dispatch: the promoted branch's push run owns publication."

    if env.get("DECIDE_RESULT") != "success":
        raise ValueError("decide did not succeed, so no allowed publication decision was recorded")

    should_build = env.get("SHOULD_BUILD") == "true"
    should_publish = env.get("SHOULD_PUBLISH") == "true"
    reason = env.get("DECIDE_SKIP_REASON", "").strip()

    # The in-workflow publisher currently serves non-publishing/private artifact builds, but keep
    # its real publication marker authoritative if the publishing path moves back into this graph.
    attempt = env.get("GITHUB_RUN_ATTEMPT")
    if (
        attempt
        and env.get("PUBLISH_ATTEMPT") == attempt
        and env.get("PUBLISH_RESULT") == "success"
        and env.get("TAG_STATUS") in {"updated", "stale"}
    ):
        return "published", ""

    # decide deliberately leaves should_build/should_publish eligible for the six-hour cache
    # schedule so its cache routing can run, but appBuildSelected is false and this reason records
    # that no app publication was selected. The explicit decision is authoritative.
    if reason:
        return "skipped", reason

    if should_build and should_publish:
        required = (env.get("BUILD_RESULT"), env.get("SIGN_RESULT"), env.get("VERIFY_RESULT"))
        if required == ("success", "success", "success"):
            return "deferred", (
                "Signed artifacts were submitted for notarization; auto-resume-nightly-notarization.yml "
                "owns publication after Apple accepts them."
            )
        raise ValueError(f"publication was expected, but build/sign/verify results were {required}")

    raise ValueError("nothing published and decide recorded no allowed skip reason")


def append(path: str | None, text: str) -> None:
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(text)


def main() -> int:
    try:
        outcome, reason = classify(dict(os.environ))
    except ValueError as error:
        append(os.environ.get("GITHUB_OUTPUT"), "outcome=failed\nskip_reason=\n")
        append(
            os.environ.get("GITHUB_STEP_SUMMARY"),
            f"### Nightly publication outcome: failed\n\n{error}.\n",
        )
        print(f"nightly publication outcome: {error}", file=sys.stderr)
        return 1

    append(os.environ.get("GITHUB_OUTPUT"), f"outcome={outcome}\nskip_reason={reason}\n")
    detail = reason or "`publish-nightly` succeeded in this attempt and recorded the channel publication marker."
    summary_outcome = "no-op for shipping" if outcome == "skipped" else outcome
    append(
        os.environ.get("GITHUB_STEP_SUMMARY"),
        f"### Nightly publication outcome: {summary_outcome}\n\n{detail}\n",
    )
    print(f"nightly publication outcome: {outcome}: {detail}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
