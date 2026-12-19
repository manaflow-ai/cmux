#!/usr/bin/env python3
"""Check a saved arm64 NIGHTLY DMG against independently pinned evidence.

DIR holds manifest.json (app_build_manifest.py), the immutable DMG,
cmux-tui.version from that app, and receipt.json. Supply --receipt-sha256
from a trusted source outside DIR. Never derive the pin from a download.

receipt.json is a local fixture format (see NightlyArtifactEvidenceTests in
tests/test_release_fast_linux_preflight_gate.py).
It combines the authenticated nightly-signed-v1 identity and index from
signed-checkpoint.cjs, the original nightly_prebuild.py handoff, the app's
observed archs, and the verified arm64 TUI producer and installed digest.
This scope requires a first-attempt push whose workflow and source SHAs match.
The live workflow does not export this combined receipt. Verified means the
saved evidence agrees with the pins and DMG bytes. This neither opens a
checkpoint nor runs codesign, contacts Apple or authorizes publication.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "ci"))
import nightly_prebuild as prebuild
from release_tui_snapshot import LIMIT, read_record, unique
from release_tui_slice_preflight import COMMIT_RE, DEFAULT_BASE_URL, SHA256_RE

REF = "refs/heads/nightly-next"
SUBMISSION = re.compile(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}", re.I)
EXIT = {"verified": 0, "missing": 1, "unavailable": 2, "mismatched": 3}


def read_bytes(path, *, receipt=False):
    # Hash and parse the same bytes. Never follow an artifact-supplied path.
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or not info.st_size:
            raise ValueError("expected nonempty regular file")
        if receipt:
            data = stream.read(LIMIT + 1)
            if len(data) > LIMIT:
                raise ValueError("oversized receipt")
            return data
        digest = hashlib.sha256()
        remaining = info.st_size
        while remaining:
            chunk = stream.read(min(1 << 20, remaining))
            if not chunk:
                raise OSError("DMG changed during verification")
            remaining -= len(chunk)
            digest.update(chunk)
        if os.fstat(fd).st_mtime_ns != info.st_mtime_ns or stream.read(1):
            raise OSError("DMG changed during verification")
        return digest.hexdigest()


def verify(args):
    problems = {"missing": [], "unavailable": [], "mismatched": []}

    def check(ok, label):
        if not ok:
            problems["mismatched"].append(label)
        return ok

    def read(name, reader):
        try:
            return reader(args.directory / name)
        except FileNotFoundError:
            problems["missing"].append(name)
        except OSError:
            problems["unavailable"].append(name)
        except (ValueError, RecursionError):
            problems["mismatched"].append(name)
        return None

    def present(record, label, key):
        if record.get(key) is None:
            problems["missing"].append(f"{label}.{key}")
            return False
        return True

    def fields(record, label, **expected):
        for key, value in expected.items():
            if present(record, label, key):
                actual = record[key]
                check(type(actual) is type(value) and actual == value, f"{label}.{key}")

    if not check(all(COMMIT_RE.fullmatch(s) for s in (args.candidate, args.tui_key, args.tui_producer))
                 and SHA256_RE.fullmatch(args.input_digest)
                 and re.fullmatch(r"[1-9][0-9]{0,18}", args.run_id), "candidate pins"):
        return problems
    build = args.run_id + "01"
    dmg = f"cmux-nightly-next-macos-arm64-{build}.dmg"
    manifest = read("manifest.json", read_record)
    if manifest is not None:
        fields(manifest, "manifest", schema=1, app_input_digest=args.input_digest,
               commit=args.candidate, run_id=args.run_id, bundle_name=dmg)
    version = read("cmux-tui.version", read_record)
    if version is not None:
        fields(version, "tui", mode="tree", source="release-manifest", key=args.tui_key)
        commit = version.get("commit", "")
        if present(version, "tui", "commit") and check(COMMIT_RE.fullmatch(commit), "tui.commit"):
            fields(version, "tui", url=f"{DEFAULT_BASE_URL}/{commit}/manifest.json")
        # The Nightly writer can omit producer_arm64. The installed binary
        # must still report the independently verified producer, even on adoption.
        match = re.match(r"^cmux(?:-tui)? [^()]+ \(([0-9a-f]{40})[;)]", version.get("version", ""))
        if present(version, "tui", "version"):
            check(match and match[1] == args.tui_producer, "tui.version")
        if "producer_arm64" in version:
            fields(version, "tui", producer_arm64=args.tui_producer)
        if commit != args.tui_producer or "adopted_from" in version:
            fields(version, "tui", adopted_from=args.tui_producer)

    if not args.receipt_sha256:
        problems["unavailable"].append("trusted receipt pin")
        return problems

    def pinned(path):
        data = read_bytes(path, receipt=True)
        if hashlib.sha256(data).hexdigest() != args.receipt_sha256:
            raise ValueError("wrong pin")
        value = json.loads(data.decode("utf-8"), object_pairs_hook=unique)
        if not isinstance(value, dict):
            raise ValueError("expected object")
        return value

    receipt = read("receipt.json", pinned)
    if receipt is None:
        return problems

    def section(name):
        value = receipt.get(name)
        if value is None:
            problems["missing"].append(name)
            return {}
        return value if check(isinstance(value, dict), name) else {}

    fields(receipt, "receipt", schema="nightly-evidence/1", archs=["arm64"],
           app_input_digest=args.input_digest, tui_producer_arm64=args.tui_producer,
           tui_key=args.tui_key)
    identity, index, handoff = (section(name) for name in ("identity", "index", "handoff"))
    fields(identity, "identity", schema="nightly-signed-v1", repo="manaflow-ai/cmux",
           job=prebuild.CONSUMER_JOB, ref=REF, run=args.run_id, attempt=1, build=build,
           source=args.candidate, workflow=args.candidate, variant="arm64", team="7WLXT3NR37",
           channel="nightly", bundle="com.cmuxterm.app.nightly", appName="cmux NIGHTLY.app")
    fields(handoff, "handoff", schema=prebuild.HANDOFF_SCHEMA, archive=prebuild.ARCHIVE_NAME,
           run_id=args.run_id, run_attempt="1", source_sha=args.candidate, ref=REF)
    if present(handoff, "handoff", "producer_job"):
        check(handoff["producer_job"] in prebuild.PRODUCER_JOBS, "handoff.producer_job")
    if handoff.get("ref") == REF and all(present(handoff, "handoff", k) for k in ("clean_env", "cache_trust")):
        check(not prebuild.provenance_problems(handoff, REF), "handoff.provenance")
    if version is not None and present(receipt, "receipt", "tui_commit"):
        fields(version, "tui", commit=receipt["tui_commit"])

    def digest(value, name):
        if value is None:
            problems["missing"].append(name)
            return False
        return check(isinstance(value, str) and SHA256_RE.fullmatch(value), name)

    if digest(identity.get("prebuild"), "identity.prebuild"):
        fields(handoff, "handoff", sha256=identity["prebuild"])
    if digest(receipt.get("tui_sha256"), "receipt.tui_sha256") and version is not None:
        fields(version, "tui", sha256=receipt["tui_sha256"])
    notary = index.get("notary")
    if notary is None:
        problems["missing"].append("index.notary")
    elif check(isinstance(notary, str) and SUBMISSION.fullmatch(notary), "index.notary"):
        # The v1 writer allows a null submission ID. Only the pinned index
        # can supply that missing evidence, and a conflicting ID always fails.
        if manifest is not None and manifest.get("notarization_submission_id") is not None:
            fields(manifest, "manifest", notarization_submission_id=notary)
    hashes = index.get("hashes", {})
    if not check(isinstance(hashes, dict), "index.hashes"):
        return problems
    check(all(name == dmg or not name.endswith(".dmg") for name in hashes), "index.bundle_name")
    if digest(hashes.get(dmg), "index.dmg"):
        if manifest is not None:
            fields(manifest, "manifest", bundle_sha256=hashes[dmg])
        actual = read(dmg, read_bytes)
        if actual is not None:
            check(actual == hashes[dmg], "dmg.sha256")
    return problems


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("directory", type=Path)
    for name in ("candidate", "input-digest", "run-id", "tui-key", "tui-producer"):
        parser.add_argument("--" + name, required=True)
    parser.add_argument("--receipt-sha256")
    args = parser.parse_args()
    problems = verify(args)
    status = next((s for s in ("mismatched", "unavailable", "missing") if problems[s]), "verified")
    report = dict(scope="offline nightly-next-one arm64", candidate=args.candidate,
                  run_id=args.run_id, status=status, **problems)
    if status == "verified":
        report.update(receipt_sha256=args.receipt_sha256, app_input_digest=args.input_digest,
                      tui_key=args.tui_key, tui_producer_arm64=args.tui_producer)
    print(json.dumps(report, sort_keys=True))
    return EXIT[status]


if __name__ == "__main__":
    sys.exit(main())
