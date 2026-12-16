#!/usr/bin/env python3
"""Read-only preview of one already signed Stable candidate. Never runs candidate code.

GitHub's artifact list spans attempts. Bind the artifact ID and
ZIP digest to the sign upload and both smoke downloads on the selected attempt.
Log formats are compatibility requirements for this preview, never publish authority.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
import zipfile

REPO = "manaflow-ai/cmux"
REPO_ID = 1144115288
REF = "refs/heads/main"
STABLE = "https://files-next.cmux.com/nightly-next/stable"
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
SOURCE = "{https://cmux.com/xml-namespaces/cmux}sourceCommit"
MAX_ZIP = 2 * 1024 ** 3


def require(ok, message):
    if not ok:
        raise ValueError(message)


def check(record, **fields):
    for key, expected in fields.items():
        require(type(record.get(key)) is type(expected) and record[key] == expected, f"missing or different {key}")


def dmg_name(c):
    return f"cmux-nightly-next-macos-stable-{c['arch']}-{c['build']}-{c['candidate_run']}.dmg"


def validate_receipts(env, c, read):
    check(env, GITHUB_REPOSITORY=REPO, GITHUB_EVENT_NAME="workflow_dispatch",
          GITHUB_REF=REF, GITHUB_REF_PROTECTED="true",
          GITHUB_WORKFLOW_REF=f"{REPO}/.github/workflows/stable-candidate-preview.yml@{REF}",
          GITHUB_WORKFLOW_SHA=env["GITHUB_SHA"])
    require(re.fullmatch("[0-9a-f]{40}", env["GITHUB_SHA"]), "invalid workflow revision")
    _, _, jobs = candidate_receipts(c, read)
    return {name: int(job["id"]) for name, (job, _) in jobs.items()}


def validate_pins(c):
    for field in ("candidate_run", "candidate_attempt", "build", "artifact_id"):
        require(re.fullmatch("[1-9][0-9]{0,18}", c[field]), f"invalid {field}")
    for field, length in (("candidate_workflow_sha", 40), ("source_sha", 40),
                          ("artifact_sha256", 64), ("dmg_sha256", 64)):
        require(len(c[field]) == length and re.fullmatch("[0-9a-f]+", c[field]), f"invalid {field}")


def candidate_receipts(c, read):
    """Check the producer independently of the caller's own dispatch policy."""
    validate_pins(c)
    check(c, arch="arm64")

    run, attempt = int(c["candidate_run"]), int(c["candidate_attempt"])
    sha, build, source = c["candidate_workflow_sha"], c["build"], c["source_sha"]
    path = f"runs/{run}/attempts/{attempt}"
    receipt = json.loads(read(path))
    # A different job may have failed. Only the exact prerequisite jobs count here.
    check(receipt, id=run, run_attempt=attempt, event="workflow_dispatch", head_branch="nightly-next",
          head_sha=sha, workflow_id=401342480, path=".github/workflows/stable-next.yml")
    for field in ("repository", "head_repository"):
        check(receipt[field], id=REPO_ID, full_name=REPO)

    artifact_id, digest = c["artifact_id"], c["artifact_sha256"]
    artifact = json.loads(read(f"artifacts/{artifact_id}"))
    check(artifact, id=int(artifact_id), name="stable-next-signed", digest="sha256:" + digest, expired=False)
    check(artifact["workflow_run"], id=run, head_sha=sha, head_branch="nightly-next",
          repository_id=REPO_ID, head_repository_id=REPO_ID)
    size = artifact["size_in_bytes"]
    require(type(size) is int and 0 < size <= MAX_ZIP, "invalid signed artifact size")

    page = json.loads(read(path + "/jobs?per_page=100"))
    jobs = page["jobs"]
    require(len(jobs) == page["total_count"] <= 100, "incomplete attempt jobs")
    smoke = {
        "- stable-next-signed (": f"ID: {artifact_id}, Size: {size}, Expected Digest: sha256:{digest})",
        "  DMG: ": "stable-signed/" + dmg_name(c),
        "  EXPECT_SHA256: ": c["dmg_sha256"],
        "  SIGNED: ": "true",
    }
    expected = {
        "plan": {"build ": f"{build} was compiled from {source}"},
        "crash-class": {"  COMMIT: ": source},
        "sign": {"  BUILD: ": build, "  COMMIT: ": source, "  SIGN: ": "developer-id",
                 "SHA256 digest of uploaded artifact is ": digest,
                 "Artifact stable-next-signed successfully finalized. Artifact ID ": artifact_id},
        "smoke-26": smoke, "smoke-27": smoke,
    }
    proof = {}
    for name, fields in expected.items():
        matches = [job for job in jobs if job["name"] == name]
        require(len(matches) == 1, f"missing or ambiguous {name}")
        job = matches[0]
        check(job, run_id=run, run_attempt=attempt, head_sha=sha, status="completed", conclusion="success")
        log = read(f"jobs/{int(job['id'])}/logs")
        lines = re.findall(r"^\d{4}-\d\d-\d\dT[\d:.]+Z (.*)$", log, re.M)
        for prefix, value in fields.items():
            found = {line[len(prefix):] for line in lines if line.startswith(prefix)}
            require(found == {value}, f"{name} missing or conflicting {prefix.strip()} receipt")
        proof[name] = job, lines
    return receipt, artifact, proof


def sha256(stream):
    digest = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(block)
    return digest.hexdigest()


def validate_bundle(c, path):
    name = dmg_name(c)
    with path.open("rb") as stream:
        require(sha256(stream) == c["artifact_sha256"], "wrong artifact ZIP")
    with zipfile.ZipFile(path) as bundle:
        require(sorted(bundle.namelist()) == ["appcast-arm64.xml", name], "unexpected signed artifact contents")
        size = bundle.getinfo(name).file_size
        require(0 < size <= MAX_ZIP and bundle.getinfo("appcast-arm64.xml").file_size <= 1024 ** 2,
                "unexpected signed artifact size")
        with bundle.open(name) as dmg:
            require(sha256(dmg) == c["dmg_sha256"], "wrong DMG digest")
        xml = bundle.read("appcast-arm64.xml").decode()
    try:
        root = ET.fromstring(xml)
    except ET.ParseError as error:
        raise ValueError("invalid candidate feed") from error
    item, = root.findall("./channel/item")
    version, = item.findall(SPARKLE + "version")
    require(version.text == c["build"], "different feed build")
    require([tag.text for tag in item.findall(SOURCE)] in ([], [c["source_sha"]]), "different feed source")
    enclosure, = item.findall("enclosure")
    check(enclosure.attrib, url=f"{STABLE}/{name}", length=str(size))
    require(enclosure.get(SPARKLE + "edSignature") not in (None, "", "dry-run"), "missing signed item")
    return xml


def api(path, output=subprocess.PIPE):
    # A stale log or artifact can redirect to a temporary URL. Never print it or the log.
    # Current gh rejects ANSI in a log even through a pipe. Only the two raw
    # downloads go to a private buffer or file. Older gh lacks this flag.
    argv = ["gh", "api"]
    if path.endswith(("/logs", "/zip")):
        help_text = subprocess.run([*argv, "--help"], stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, timeout=10).stdout
        if b"--allow-escape-sequences" in help_text:
            argv.append("--allow-escape-sequences")
    result = subprocess.run([*argv, "--method", "GET", f"repos/{REPO}/actions/{path}"],
                            stdout=output, stderr=subprocess.DEVNULL, timeout=180)
    require(result.returncode == 0, f"cannot read {path}")
    return result.stdout


def main():
    c = json.loads(os.environ["CANDIDATE"])
    proof = validate_receipts(os.environ, c, lambda path: api(path).decode("utf-8-sig").replace("\r\n", "\n"))
    bundle = Path("signed.zip")
    with bundle.open("xb") as out:
        api(f"artifacts/{c['artifact_id']}/zip", out)
    xml = validate_bundle(c, bundle)
    # Do not silently compose against an empty feed on a read failure or downgrade.
    live = ET.parse("live.xml")
    versions = [int(item.findtext(SPARKLE + "version")) for item in live.findall("./channel/item")]
    require(versions and max(versions) < int(c["build"]), "empty feed or candidate already superseded")
    Path("new.xml").write_text(xml)
    print("Preview only. Verified workflow", os.environ["GITHUB_SHA"], "and candidate", json.dumps(c))
    print("Matched jobs", json.dumps(proof))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, ET.ParseError, zipfile.BadZipFile) as error:
        sys.exit(f"Preview refused: {error}")
