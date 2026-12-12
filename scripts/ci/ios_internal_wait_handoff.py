#!/usr/bin/env python3
"""Wait in the INTERNAL signer until this run's archive job hands off its archive.

The signer job used to `needs: [archive, notes]`, then started with the run (2026-11-29) so its queue
(0.4-2 min, runs 46232340084 and 46233472511) and ~35 s of setup overlapped the archive build. That
held a paid Mac idle through the whole build: this wait took 528 s and 656 s (jobs 146323554333,
146342343518, 2026-12-07). The signers now `needs: archive` again (not notes): this script returns at
once on the archive artifact and gives the What to Test note its grace, which is all it waits for.

Started from a JavaScript step (the workflow's actions/github-script), it reads this run's artifact
list every 5 s with the job's runtime token: the artifact service download-artifact uses, outside the
repository's shared REST budget. It reads no REST endpoint: run 46284261962 (2026-11-29) read the job
list on github.token and got HTTP 403 "rate-limited until 16:55Z" for 20 min after the hand-off at
16:35:37 (tests/test_ci_no_github_token_own_run_reads.py is the detector). The archive is handed off
once its artifact is listed with a size (finalized) and the name-filtered lookup download-artifact
makes (ListArtifacts with name_filter) finds it too: in run 48125247813 (2026-12-08) the plain list
showed the finalized archive at 18:17:57.7 and the next step's download-artifact, 0.5 s later, answered
"Artifact not found" from the filtered lookup, so the signer failed with the archive uploaded. A
failing archive or notes job uploads a small `...-failed-RUN` marker artifact (`if: failure()`), which
is how this script learns it ended without a hand-off. Exits 0 when the archive is handed off; 1 on
the archive's failure marker, the deadline, or no runtime token. The note is optional: once the
archive is ready, the note (or its failure marker) gets a short grace, then the signer goes on without
it (the upload writes the first line only, as when `notes` fails).
"""
from __future__ import annotations

import argparse
import os
import sys
import time
from pathlib import Path
from typing import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))  # run with -I: the script's folder is not on the path
import deadline_http  # noqa: E402
import fetch_run_artifact  # noqa: E402

POLL_S = 5.0
NOTES_GRACE_S = 90.0
# Consecutive list failures tolerated (5 s apart) before the wait gives up: 10 min of a broken service.
MAX_ERRORS = 120

Listed = Callable[[], dict[str, int]]
# Looks one artifact up by name as download-artifact does; raises a READ_ERRORS error while it misses it.
Found = Callable[[str], object]

READ_ERRORS = (OSError, TimeoutError, ValueError, deadline_http.BrokenAnswer, fetch_run_artifact.Failed)


def names(run_id: str) -> dict[str, str]:
    """The artifacts the archive and notes jobs upload in run RUN_ID (the workflow's names)."""
    return {"archive": f"cmux-mobile-internal-archive-{run_id}",
            "archive_failed": f"cnx-ios-internal-archive-failed-{run_id}",
            "notes": f"cnx-ios-internal-notes-{run_id}",
            "notes_failed": f"cnx-ios-internal-notes-failed-{run_id}"}


def wait(listed: Listed, artifacts: dict[str, str], *, deadline_s: float,
         clock: Callable[[], float] = time.monotonic, sleep: Callable[[float], None] = time.sleep,
         log: Callable[[str], None] = print, notes_grace_s: float = NOTES_GRACE_S,
         found: Found | None = None) -> int:
    start = clock()

    def downloadable(name: str) -> bool:
        if found is None:
            return True
        try:
            found(name)
            return True
        except READ_ERRORS as err:
            log(f"{name} is listed, but the by-name lookup download-artifact makes misses it yet: {err}")
            return False

    ready_at: float | None = None
    errors = 0
    while True:
        now = clock()
        sizes: dict[str, int] = {}
        try:
            sizes = listed()
            errors = 0
        except READ_ERRORS as err:
            errors += 1
            log(f"artifact list failed ({errors}): {err}")
            if errors >= MAX_ERRORS:
                log(f"::error::the artifact list failed {errors} times in a row; giving up")
                return 1
        if ready_at is None:
            if artifacts["archive_failed"] in sizes:
                log("::error::the archive job failed before handing off the archive; nothing to sign")
                return 1
            if sizes.get(artifacts["archive"], 0) > 0 and downloadable(artifacts["archive"]):
                ready_at = now
                log(f"archive handed off after {now - start:.0f} s of waiting")
        if ready_at is not None:
            if sizes.get(artifacts["notes"], 0) > 0:
                log(f"note handed off; signing ({now - start:.0f} s after this step began)")
                return 0
            if artifacts["notes_failed"] in sizes:
                log("::warning::the notes job failed; signing with the first line only")
                return 0
            if now - ready_at >= notes_grace_s:
                log(f"::warning::no What to Test note {notes_grace_s:.0f} s after the archive; signing with the first line only")
                return 0
        if now - start >= deadline_s:
            log(f"::error::no archive hand-off within {deadline_s:.0f} s")
            return 1
        sleep(POLL_S)


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[1])
    p.add_argument("--deadline-minutes", type=float, default=85.0)
    args = p.parse_args(argv)
    env = os.environ
    missing = [k for k in ("GITHUB_RUN_ID", "ACTIONS_RUNTIME_TOKEN", "ACTIONS_RESULTS_URL") if not env.get(k)]
    if missing:
        print(f"::error::missing {', '.join(missing)} (start this from a JavaScript step, as the workflow does)",
              file=sys.stderr)
        return 1
    try:
        api = fetch_run_artifact.Api(env["ACTIONS_RESULTS_URL"], env["ACTIONS_RUNTIME_TOKEN"])
    except fetch_run_artifact.Failed as err:
        print(f"::error::artifact list unavailable: {err}", file=sys.stderr)
        return 1
    return wait(api.listed, names(env["GITHUB_RUN_ID"]), deadline_s=args.deadline_minutes * 60,
                log=lambda m: print(m, flush=True), found=api.artifact)


if __name__ == "__main__":
    sys.exit(main())
