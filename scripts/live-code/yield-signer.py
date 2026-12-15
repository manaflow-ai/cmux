"""Give primary Nightlies first use of the two signing Macs before submitting an optional variant."""

import json
import os
import subprocess
import time


OPEN = ("queued", "requested", "pending", "waiting", "in_progress")


def read(path):
    return json.loads(subprocess.check_output(
        ["gh", "api", f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/{path}"], timeout=5,
    ))


def primary_pressure():
    # A single snapshot after the unsigned upload. No runner administration or signing credentials.
    # A run can itself be queued while its primary job waits for the signer.
    runs = read("workflows/nightly.yml/runs?branch=nightly-next&per_page=30")
    others = [run for run in runs["workflow_runs"]
              if run["status"] in OPEN and str(run["id"]) != os.environ["GITHUB_RUN_ID"]]
    active = 0
    for run in others[:8]:
        for job in read(f"runs/{run['id']}/jobs?per_page=100")["jobs"]:
            if job["status"] not in OPEN:
                continue
            if job["name"] == "pick-nightly-next-signer":
                return True
            if job["name"] == "nightly-next-one":
                if job["status"] != "in_progress":
                    return True
                active += 1
            # The signer picker waits for the fallback upload. In 49252202619
            # that left a packed primary invisible until the variant took its runner.
            # A primary build in progress wants a signer within its ~13 min, sooner than the variant's signing
            # (p50 19 min, max 48 min on 12-14/15) ends. Counting it only once packed let the variant take the Mac
            # 49518497367's nightly-next-one then queued 6.4 min for.
            elif job["name"] == "nightly-next-build" and job["status"] == "in_progress":
                active += 1
            if active >= 2:
                return True
    return False


def main():
    # Wait while primaries want the signers, re-reading every CHECK_S, up to BUDGET_S in all; then go, as before.
    budget = int(os.environ.get("NIGHTLY_LIVE_CODE_YIELD_S", "1200"))
    check = int(os.environ.get("NIGHTLY_LIVE_CODE_YIELD_CHECK_S", "120"))
    waited = 0
    while True:
        try:
            busy = primary_pressure()
        except (OSError, subprocess.SubprocessError, KeyError, ValueError, TypeError) as error:
            print(f"Signer demand unavailable ({type(error).__name__}). Keeping the usual variant schedule.")
            return
        if not busy:
            if waited:
                print(f"Primary Nightly signing is clear after {waited} s; submitting the variant.", flush=True)
            return
        if waited >= budget:
            print(f"Primary Nightly signing still busy after {waited} s; submitting the variant anyway.", flush=True)
            return
        # Yield on the preparation runner, never on a signer (run 49201368648 took the next free Mac 4m09s
        # before the primary pick in 49209973402).
        step = min(check, budget - waited)
        print(f"Primary Nightly signing is busy. Waiting {step} s before asking again ({waited} s so far).", flush=True)
        time.sleep(step)
        waited += step


if __name__ == "__main__":
    main()
