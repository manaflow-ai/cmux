"""Publish one previously tested NEXT Stable package through injected, trusted I/O.

No runner, network client, secrets or production store are installed here. Only a
protected nightly-next dispatch with release-next can supply the production adapters.
"""
from __future__ import annotations

import base64
from datetime import datetime
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET
import zipfile

from stable_candidate_preview import (
    REPO, SOURCE, SPARKLE, STABLE, candidate_receipts, check, dmg_name, require, sha256, validate_bundle, validate_pins,
)

REF = "refs/heads/nightly-next"
BUCKET = "cmux-nightly-next"
PREFIX = "nightly-next/stable/"
FEED = PREFIX + "appcast-arm64.xml"
NEXT = "nightly-next/next/"
PUBLIC_KEY = base64.b64decode("IOPItMLjtc4NsROTNZ6a/jsUW+C4fcicl6SNjVVvzRM=")
# Reviewed stable-next.yml blobs at dde592b7 and 601fa161 on nightly-next.
PRODUCERS = {"ce61a504dc8a3a18126e635d697a70d56e77dc1e", "4a0dbcf1588bfdf928e9d4a8dad81bc3f6fe5178"}
PINS = {"candidate_run", "candidate_attempt", "candidate_workflow_sha", "source_sha", "build",
        "arch", "artifact_id", "artifact_sha256", "dmg_sha256"}


def select(candidates):
    """Validate the whole selection before touching the first destination."""
    require(isinstance(candidates, list) and 1 <= len(candidates) <= 3, "expected one to three packages")
    lanes = {}
    for c in candidates:
        require(isinstance(c, dict) and set(c) == PINS and all(type(v) is str for v in c.values()),
                "expected only candidate pins")
        validate_pins(c)
        require(c["arch"] in {"arm64", "x86_64", "universal"}, "unknown architecture")
        lanes[c["arch"]] = dict(c)
    for field in ("candidate_run", "candidate_attempt", "candidate_workflow_sha", "build", "source_sha"):
        require(len({c[field] for c in candidates}) == 1, f"mixed {field}")
    for field in ("arch", "artifact_id", "artifact_sha256", "dmg_sha256"):
        require(len({c[field] for c in candidates}) == len(candidates), f"reused {field}")
    return lanes


def verify_producer(env, c, github):
    check(env, GITHUB_REPOSITORY=REPO, GITHUB_EVENT_NAME="workflow_dispatch",
          GITHUB_REF=REF, GITHUB_REF_PROTECTED="true", GITHUB_WORKFLOW_SHA=env["GITHUB_SHA"],
          GITHUB_WORKFLOW_REF=f"{REPO}/.github/workflows/stable-candidate-publish.yml@{REF}")
    require(re.fullmatch("[0-9a-f]{40}", env["GITHUB_SHA"]), "wrong workflow revision")
    run, artifact, jobs = candidate_receipts(c, lambda path: github("actions/" + path))
    check(run, status="completed")
    blob = json.loads(github(f"contents/{run['path']}?ref={run['head_sha']}"))
    require(blob["sha"] in PRODUCERS, "unreviewed producer")

    def steps(name, *required):
        job, lines = jobs[name]
        for step in required:
            results = [s["conclusion"] for s in job["steps"] if s["name"] == step]
            require(results == ["success"], f"missing or ambiguous {step}")
        return lines

    plan = steps("plan", "Pick the candidate build", "Resolve the commit the build was compiled from")
    crash = steps("crash-class", "Crash-class concurrency rules", "No crash-class hit added since the last stable build")
    steps("sign", "Re-sign the build as cmux NEXT Stable", "Notarize and staple the cmux NEXT Stable DMG",
          "Generate the Sparkle item", "Hand the DMG to the smoke and publish jobs")
    for platform in ("26", "27"):
        lines = steps("smoke-" + platform, f"UI tests of cmux NEXT Stable (macOS {platform})")
        require([s for s in lines if s.startswith("launch smoke passed: ")] ==
                ["launch smoke passed: " + c["dmg_sha256"]], "wrong tested bytes")
    return artifact, plan, crash


def stage(folder, c, github, artifact, plan):
    archive = folder / "signed.zip"
    with archive.open("xb") as output:
        github(f"actions/artifacts/{c['artifact_id']}/zip", output)
    require(archive.stat().st_size == artifact["size_in_bytes"], "wrong archive size")
    xml = validate_bundle(c, archive)
    root = ET.fromstring(xml)
    item, = root.iter("item")
    enclosure, = root.iter("enclosure")
    version, = item.findall(SPARKLE + "shortVersionString")
    require(re.fullmatch(r"[0-9A-Za-z.+-]+", version.text or "") and
            {s for s in plan if s.startswith("short_version=")} == {"short_version=" + version.text},
            "wrong crash release")
    dmg = folder / dmg_name(c)
    with zipfile.ZipFile(archive) as bundle, bundle.open(dmg.name) as src, dmg.open("xb") as dst:
        shutil.copyfileobj(src, dst)
    with dmg.open("rb") as stream:
        require(sha256(stream) == c["dmg_sha256"], "changed staged DMG")
    signature = enclosure.attrib[SPARKLE + "edSignature"]
    key, sig = folder / "key.der", folder / "signature"
    key.write_bytes(bytes.fromhex("302a300506032b6570032100") + PUBLIC_KEY)
    sig.write_bytes(base64.b64decode(signature, validate=True))
    result = subprocess.run(["openssl", "pkeyutl", "-verify", "-pubin", "-keyform", "DER", "-inkey", key,
                             "-rawin", "-in", dmg, "-sigfile", sig], capture_output=True, timeout=90)
    require(result.returncode == 0, "wrong NEXT Sparkle signature")

    # Same sidecar fields as publish-nightly-next-r2.signature. The immutable
    # artifact timestamp keeps a retry byte-identical even after a partial upload.
    issued = datetime.strptime(artifact["created_at"], "%Y-%m-%dT%H:%M:%S%z")
    sidecar = folder / (dmg.name + ".signature.json")
    payload = dict(name=dmg.name, edSignature=signature, length=dmg.stat().st_size,
                   sha256=c["dmg_sha256"], signedAt=int(issued.timestamp()))
    sidecar.write_text(json.dumps(payload) + "\n", encoding="utf-8")
    return xml, version.text, dmg, sidecar


def check_verdicts(store, build):
    # Only a confirmed 404 may return None. Stable has no ledger until its first rollback.
    for prefix in (NEXT, PREFIX):
        raw = store.read(BUCKET, prefix + "pulled.json")
        if raw is None and prefix == PREFIX:
            continue
        require(raw, "unreadable pull ledger")
        rows = json.loads(raw)
        if isinstance(rows, dict):
            rows = [rows]
        require(isinstance(rows, list), "invalid pull ledger")
        for row in rows:
            value = str(row["build"])
            require(re.fullmatch("[0-9]+", value) and int(value) != int(build), "pulled or invalid build")
    verdict = store.read(BUCKET, NEXT + f"verdicts/{build}.json")
    require(verdict is None or json.loads(verdict)["verdict"] == "pass", "failed or invalid canary")


def feed_items(xml):
    root = ET.fromstring(xml)
    items = root.findall("./channel/item")
    require(items and items == list(root.iter("item")), "empty or ambiguous Stable feed")
    versions = []
    for item in items:
        version, = item.findall(SPARKLE + "version")
        channel, = item.findall(SPARKLE + "channel")
        require(channel.text == "cmux-next-stable" and re.fullmatch("[1-9][0-9]*", version.text),
                "invalid Stable item")
        versions.append(int(version.text))
        enclosure, = item.findall("enclosure")
        require(re.fullmatch(re.escape(STABLE) + rf"/cmux-nightly-next-macos-stable-arm64-{version.text}-[0-9]+\.dmg",
                             enclosure.attrib["url"]), "outside Stable")
    require(versions == sorted(set(versions), reverse=True) and len(versions) <= 3, "invalid feed order")
    require(len(list(root.iter("enclosure"))) == len(items) and not list(root.iter(SPARKLE + "enclosure")),
            "unexpected enclosure")
    return versions, items


def publish(env, candidates, *, github, store, merge_feed, new_crashes):
    """github reads repo-relative GETs (text or a binary sink). Use trusted stable_next.merge_feed.

    store.create must be atomic write-once, store.replace must use the given SHA-256
    precondition. Both raise on conflict. Read errors must propagate. new_crashes
    evaluates the current Sentry release and returns the issues per deployment policy.
    """
    lanes = select(candidates)
    # Only this producer has both signed Stable launch receipts and an approved
    # appcast. Never derive a new write destination from an input architecture.
    require(set(lanes) == {"arm64"}, "no Stable destination for this selection")
    c = lanes["arm64"]
    artifact, plan, crash = verify_producer(env, c, github)
    with tempfile.TemporaryDirectory() as tmp:
        xml, short, dmg, sidecar = stage(Path(tmp), c, github, artifact, plan)
        live = store.read(BUCKET, FEED)
        require(live, "missing live Stable feed")
        versions, items = feed_items(live)
        build, source = int(c["build"]), c["source_sha"]
        require(versions[0] <= build, "downgrade")
        retry = versions[0] == build
        if not retry:
            base, = items[0].findall(SOURCE)
            expected = f"stable serves {versions[0]} ({base.text}); candidate {source}"
            require(re.fullmatch("[0-9a-f]{40}", base.text or "") and
                    [s for s in crash if s.startswith("stable serves ")] == [expected], "stale crash baseline")
            data = merge_feed(xml, live.decode(), source=source).encode()
            merged, items = feed_items(data)
            require(merged == [build] + versions[:2], "wrong composed feed")
        require([tag.text for tag in items[0].findall(SPARKLE + "shortVersionString")] == [short] and
                [tag.text for tag in items[0].findall(SOURCE)] == [source] and
                items[0].find("enclosure").attrib == ET.fromstring(xml).find("./channel/item/enclosure").attrib,
                "different candidate at this build")

        check_verdicts(store, c["build"])
        require(new_crashes(f"cmux-next@{short}+{build}") == [], "new crashes")
        for file, digest in ((dmg, c["dmg_sha256"]), (sidecar, hashlib.sha256(sidecar.read_bytes()).hexdigest())):
            key = PREFIX + file.name
            if not retry and store.digest(BUCKET, key) is None:
                store.create(BUCKET, key, file)
            require(store.digest(BUCKET, key) == digest, "missing or conflicting immutable object")
        check_verdicts(store, c["build"])
        if not retry:
            store.replace(BUCKET, FEED, hashlib.sha256(live).hexdigest(), data)
        require(store.read(BUCKET, FEED) == (live if retry else data), "feed readback changed")
