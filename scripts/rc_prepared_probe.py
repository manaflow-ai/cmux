"""Probe a retained RC ZIP on the signer. A miss leaves the normal download in charge."""
import argparse
import os
from pathlib import Path
import re
import sys
import tempfile
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from rc_fetch_prepared import MEMBER, REPO, cache_context, cached_zip, extract_payload, request, require, validate_artifact


def probe(env):
    # Only the trusted producer's needs output supplies the producer attempt.
    # Rerunning just the signer leaves that successful matrix leg on an older attempt.
    run, attempt, source, arch, tar, artifact, digest = env["RC_PREPARED_PIN"].split(",")
    digest = digest.removeprefix("sha256:")
    branch = env["GITHUB_REF"].removeprefix("refs/heads/")
    require(env["GITHUB_REPOSITORY"] == REPO and env["GITHUB_JOB"] == "build-sign-notarize-nightly"
            and env["GITHUB_EVENT_NAME"] == "push" and env["TRACK"] == "rc"
            and env["GITHUB_REF_PROTECTED"] == "true" and env["GITHUB_REF"] == "refs/heads/" + branch
            and re.fullmatch(r"rc/v[0-9]+(?:\.[0-9]+){2,3}", branch)
            and run == env["GITHUB_RUN_ID"] and source == env["GITHUB_SHA"]
            and arch == env["NIGHTLY_VARIANT"] and arch in {"arm64", "x86_64", "universal"}
            and re.fullmatch("[0-9a-f]{40}", source)
            and all(re.fullmatch("[1-9][0-9]{0,18}", n) for n in (run, attempt, artifact))
            and int(attempt) < int(env["GITHUB_RUN_ATTEMPT"])
            and all(re.fullmatch("[0-9a-f]{64}", h) for h in (tar, digest)), "wrong preparation")
    name = f"cmux-rc-prepared-app-{arch}-{source[:7]}"
    require(name == env["PREPARED_APP_ARTIFACT"], "wrong artifact")
    pin = argparse.Namespace(run=int(run), attempt=int(attempt), source=source, branch=branch, arch=arch,
                             zip_sha256=digest, tar_sha256=tar, artifact=int(artifact), lan_cache=True)
    context = cache_context(pin)
    if not context:
        return False
    with tempfile.TemporaryDirectory(dir=".") as tmp:
        archive = cached_zip(context, Path(tmp))
        if not archive:
            return False
        # The durable upload must still be authorized, unexpired and exact.
        metadata = request(f"actions/artifacts/{pin.artifact}")
        validate_artifact(pin, metadata, name)
        jobs = request(f"actions/runs/{pin.run}/attempts/{pin.attempt}/jobs?per_page=100")
        require(len(jobs["jobs"]) == jobs["total_count"] <= 100, "incomplete producer attempt")
        producer, = [j for j in jobs["jobs"] if j["name"] == f"prepare-nightly-variant-primary ({arch})"]
        require(producer["run_id"] == pin.run and producer["run_attempt"] == pin.attempt
                and producer["head_sha"] == source and producer["head_branch"] == branch
                and producer["status"] == "completed" and producer["conclusion"] == "success"
                and producer["started_at"] <= metadata["created_at"] <= producer["completed_at"],
                "different producer")
        payload = Path(tmp) / MEMBER
        extract_payload(pin, metadata, archive, payload)
        out = Path("prepared-app")
        out.mkdir()
        os.link(payload, out / MEMBER)
    return True


if __name__ == "__main__":
    try:
        sys.exit(0 if probe(os.environ) else 1)
    except (OSError, ValueError, KeyError, TypeError, RuntimeError, zipfile.BadZipFile):
        sys.exit(1)
