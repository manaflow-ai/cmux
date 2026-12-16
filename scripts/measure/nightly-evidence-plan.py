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


@functools.lru_cache(None)
def digest(sha):
    require(isinstance(sha, str) and shadow.SHA.fullmatch(sha), "expected full commit SHA")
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
    submission = record.get("notarization_submission_id")
    if submission is None:
        return dict(status="missing", reason="notarization_submission_id", producer=record["commit"])
    require(isinstance(submission, str) and submission.strip(), "notarization submission")
    return dict(status="completed", producer=record["commit"], bundle_sha256=record["bundle_sha256"],
                notarization_submission_id=submission)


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
            require(isinstance(run, str) and re.fullmatch("[1-9][0-9]{0,19}", run)
                    and type(attempt) is int and 1 <= attempt < 10**9, "invalid attempt")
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
    args = parser.parse_args()
    os.environ.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="", GIT_NO_REPLACE_OBJECTS="1")
    result = inspect(plan, args)
    print(json.dumps(result, sort_keys=True))
    return 0 if "would_run" in result else 2


if __name__ == "__main__":
    sys.exit(main())
