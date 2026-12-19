#!/usr/bin/env python3
"""Explain the remaining arm64 NIGHTLY work from trusted local evidence.

  python3 -IB scripts/measure/nightly-evidence-plan.py DIR --candidate SHA

Run in the candidate repository with the same scripts/ci overlay as the run.
DIR holds builds/app/<digest>/manifest.json and the named DMG at DIR's root.
Pass --decision FILE to compare a saved nightly-input-plan JSON object (.json)
or decide's app_input_digest_sha, app_input_digest and skip_unchanged step
outputs (KEY=value). Include published_sha alongside would_reuse in older
step outputs to replay the input comparison independently.
The plan assumes a rebuild when the snapshot cannot establish reuse. A verified
DMG missing its notary reference needs evidence lookup first.

Use --comparison FILE.json to audit a saved v1 publication comparison for the
same candidate. This reports the next evidence check separately from would_run,
which remains the pre-build estimate. A comparison cannot fill a missing local
file, supply a verification result or establish the digest tool revision.

For the compiled iPhone host, save the resolver's source key as source=...
and builder-key's key=... and toolchain=... together in DIR/host.env. Supply
the expected --toolchain hash and the restored DIR/.nightly-mobile-host/.
Use only trusted snapshots. These checks establish consistency, not authenticity,
signature or notary validity. Nothing here dispatches work or permits publication.
"""
from __future__ import annotations

import argparse
import functools
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(SCRIPTS / "ci"), str(SCRIPTS / "cmux-next")]
import app_build_manifest as manifest
import app_input_digest as inputs
import nightly_mobile_host_reuse as host
import shadow_release_publisher as shadow
from release_tui_snapshot import read_record


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def inspect(check, *args):
    try:
        return check(*args)
    except FileNotFoundError as error:
        return dict(status="missing", reason=Path(error.filename).name)
    except (OSError, subprocess.SubprocessError, inputs.fingerprint.Unresolved) as error:
        return dict(status="unavailable", reason=type(error).__name__)
    except (ValueError, RecursionError) as error:
        return dict(status="invalid", reason=str(error))


def digest(sha):
    require(isinstance(sha, str) and shadow.SHA.fullmatch(sha), "expected full commit SHA")
    return commit_digest(sha)


@functools.lru_cache(None)
def commit_digest(sha):
    require(inputs.git("cat-file", "-t", sha).strip() == "commit", "expected a commit")
    # The digest reader tolerates absent blobs while walking old history.
    # Here they could hide a CI dependency, so fail closed on partial snapshots.
    objects = inputs.git("rev-list", "--objects", "--no-object-names", "--missing=print",
                         sha + "^{tree}", "--", ".github", "scripts/ci", *inputs.KEEP_SOURCES)
    if any(line.startswith("?") for line in objects.splitlines()):
        raise inputs.fingerprint.Unresolved("missing local digest inputs")
    return inputs.digest_for(sha)


def artifact(path):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_size, f"invalid {path.name}")
    return manifest.sha256_file(path)


def app_output(root, key):
    record = read_record(root / shadow.manifest_key("", key))
    require(type(record.get("schema")) is int and record["schema"] == 1, "manifest schema")
    require(shadow.read_manifest(lambda _: json.dumps(record).encode(), "", key), "app manifest")
    name = record.get("bundle_name")
    require(isinstance(name, str) and re.fullmatch(r"cmux-nightly-next-macos-arm64-[1-9][0-9]*\.dmg", name),
            "expected arm64 NIGHTLY bundle")
    require(digest(record["commit"]) == key, "producer digest differs")
    require(artifact(root / name) == record["bundle_sha256"], "DMG checksum")
    output = dict(producer=record["commit"], bundle_name=name, bundle_sha256=record["bundle_sha256"])
    submission = record.get("notarization_submission_id")
    if submission is None:
        return dict(status="missing", reason="notarization_submission_id", **output)
    require(isinstance(submission, str) and submission.strip(), "notarization submission")
    return dict(status="completed", notarization_submission_id=submission, **output)


def host_output(root, source, toolchain):
    if not toolchain:
        return dict(status="unavailable", reason="expected toolchain unknown")
    receipt = read_record(root / "host.env")
    keys = [toolchain, receipt.get("source", ""), receipt.get("key", ""), receipt.get("toolchain", "")]
    require(all(shadow.DIGEST.fullmatch(value) for value in keys), "host keys")
    if receipt["source"] != source or receipt["toolchain"] != toolchain:
        return dict(status="missing", reason="no matching host source and toolchain")
    cache = root / ".nightly-mobile-host"
    record = read_record(cache / "manifest.json")
    require(record.get("key") == receipt["key"], "host cache key")
    for name, field in ((host.BINARY, "sha256"), (host.BINARY + ".ref", "ref_sha256")):
        require(artifact(cache / name) == record.get(field), f"{name} checksum")
    return dict(status="completed", key=receipt["key"])


def check_attempt(run, attempt):
    require(isinstance(run, str) and re.fullmatch("[1-9][0-9]{0,19}", run)
            and type(attempt) is int and 1 <= attempt < 10**9, "invalid attempt")


def publication(path, result, app):
    """Check only the two terminal comparisons for an exact arm64 build."""
    row = read_record(path)
    plan, pick, real = (row.get(k) for k in ("plan", "shadow", "real"))
    require(all(isinstance(obj, dict) for obj in (plan, pick, real)), "incomplete comparison")
    require(all(type(obj.get("schema")) is int and obj["schema"] == 1 for obj in (row, plan))
            and plan.get("mode") == "observe" and row.get("comparison_target") == "publication"
            and row.get("match") is True and row.get("match_by") == "bundle_sha256", "not a v1 publication match")
    require(result["candidate"] == row.get("head") == plan.get("head") == pick.get("commit"),
            "different landing")
    key = result["app_input_digest"]
    require(key == plan.get("app_input_digest") == pick.get("digest") == real.get("digest")
            == digest(pick.get("built_commit")) == digest(real.get("source_commit")), "different inputs")
    build, bundle = real.get("build"), real.get("bundle_sha256")
    require(type(build) is int and 0 < build < 2**64 and all(type(n) is int and n == build for n in
            (row.get("shadow_build"), plan.get("candidate_build"), plan.get("published_build")))
            and pick.get("bundle_name") == f"cmux-nightly-next-macos-arm64-{build}.dmg", "different build")
    require(isinstance(bundle, str) and shadow.DIGEST.fullmatch(bundle) and bundle == pick.get("bundle_sha256"),
            "different bundle")
    run, attempt = row.get("run_id"), row.get("run_attempt")
    require(isinstance(run, str) and re.fullmatch("[1-9][0-9]{0,19}", run), "invalid run")
    if "run_attempt" in row:
        check_attempt(run, attempt)
    if "skip_unchanged" in result and (attempt is not None or "run_id" in result):
        require((run, attempt) == (result.get("run_id"), result.get("run_attempt")), "different workflow attempt")
    submission = pick.get("notarization_submission_id")
    if submission is not None:
        require(isinstance(submission, str) and submission.strip(), "invalid notary reference")
    action = "verify_artifact" if submission else "locate_notarization"
    require(plan.get("next") == action, "unexpected next check")
    if "producer" in app:
        require((app["producer"], app["bundle_name"], app["bundle_sha256"], app.get("notarization_submission_id"))
                == (pick["built_commit"], pick["bundle_name"], bundle, submission), "different local output")
    if submission and app["status"] != "completed":
        action = "locate_head_artifact"
    elif submission and attempt is None:
        action = "resolve_attempt"
    return dict(run_id=run, run_attempt=attempt, next=action, built_commit=pick["built_commit"],
                source_commit=real["source_commit"], build=build, bundle_sha256=bundle)


def compare_decision(path, candidate, key):
    row = read_record(path)
    require(row.get("app_input_digest") == key, "different app digest, check CI overlay")
    result = {}
    if path.suffix == ".json":
        require(type(row.get("schema")) is int and row["schema"] == 1 and row.get("mode") == "observe"
                and row.get("head") == candidate, "different input plan")
        require(type(row.get("skip_unchanged")) is bool, "missing skip decision")
        result["skip_unchanged"] = row["skip_unchanged"]
        if "run_id" in row or "run_attempt" in row:
            run, attempt = row.get("run_id"), row.get("run_attempt")
            check_attempt(run, attempt)
            result.update(run_id=run, run_attempt=attempt)
        if row.get("published_digest") is None:
            return dict(result, agrees_with_inputs=None)
        previous = digest(row.get("published_sha"))
        agrees = row["published_digest"] == previous
    else:
        require(row.get("app_input_digest_sha") == candidate, "different decision candidate")
        require(row.get("skip_unchanged") in ("true", "false"), "missing skip decision")
        result["skip_unchanged"] = row["skip_unchanged"] == "true"
        if "published_sha" not in row or row.get("would_reuse") == "unknown":
            return dict(result, agrees_with_inputs=None)
        require(row.get("would_reuse") in ("true", "false"), "missing reuse decision")
        previous = digest(row["published_sha"])
        agrees = (key == previous) == (row["would_reuse"] == "true")
    return dict(result, published_digest=previous, same_inputs=key == previous, agrees_with_inputs=agrees)


def plan(args):
    # host.source_key runs Git in the tooling checkout. Pin it to the same
    # object database the app digest reads, even with a separate CI overlay.
    os.environ["GIT_DIR"] = inputs.git("rev-parse", "--absolute-git-dir").strip()
    key = digest(args.candidate)
    result = dict(mode="observe", candidate=args.candidate, digest_schema=inputs.SCHEMA,
                  app_input_digest=key)
    if args.decision:
        result.update(compare_decision(args.decision, args.candidate, key))

    app = inspect(app_output, args.directory, key)
    if args.comparison:
        result["publication"] = publication(args.comparison, result, app)

    def mobile_output():
        source = host.source_key(args.candidate, "arm64")
        return dict(inspect(host_output, args.directory, source, args.toolchain), source=source)

    mobile = inspect(mobile_output)
    complete = app["status"] == "completed"
    work = []
    if app.get("reason") == "notarization_submission_id":
        work.append("locate-notarization")
    elif not complete:
        if mobile["status"] != "completed":
            work.append("build-mobile-host")
        work.append("build-nightly-app")
    if args.decision:
        result["agrees_with_skip"] = complete == result["skip_unchanged"]
    return dict(result, app=app, mobile_host=mobile, would_run=work)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--candidate", required=True)
    parser.add_argument("--decision", type=Path)
    parser.add_argument("--toolchain")
    parser.add_argument("--comparison", type=Path)
    args = parser.parse_args()
    os.environ.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="", GIT_NO_REPLACE_OBJECTS="1")
    result = inspect(plan, args)
    print(json.dumps(result, sort_keys=True))
    return 0 if "would_run" in result else 2


if __name__ == "__main__":
    sys.exit(main())
