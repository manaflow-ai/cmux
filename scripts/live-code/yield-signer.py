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
            elif job["name"] == "nightly-next-build" and job["status"] == "in_progress" and any(
                step.get("name") == "Pack the prebuilt app" and step.get("conclusion") == "success"
                for step in job.get("steps", [])
            ):
                active += 1
            if active >= 2:
                return True
    return False


if __name__ == "__main__":
    try:
        busy = primary_pressure()
    except (OSError, subprocess.SubprocessError, KeyError, ValueError, TypeError) as error:
        print(f"Signer demand unavailable ({type(error).__name__}). Keeping the usual variant schedule.")
    else:
        if busy:
            # Run 49201368648 requested the next free Mac 4m09s before the primary pick
            # in 49209973402. Yield once on the preparation runner, never on a signer.
            print("Primary Nightly signing is busy. Giving it five minutes before submitting the variant.", flush=True)
            time.sleep(300)
