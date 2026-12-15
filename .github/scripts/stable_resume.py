"""Restore one explicitly pinned, signed and notarized Stable candidate. No release credentials."""
from __future__ import annotations

import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET
import zipfile

REPO = "manaflow-ai/cmux"
WORKFLOW = ".github/workflows/stable-next.yml"
# Reviewed producers before the resume input, including runs whose sign job carried into a rerun.
PRODUCERS = {"ce61a504dc8a3a18126e635d697a70d56e77dc1e", "4a0dbcf1588bfdf928e9d4a8dad81bc3f6fe5178",
             "ff96f814bd3646a3fbe11516f2a076cad914d9db"}
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
FEED = "appcast-arm64.xml"


def require(ok, message):
    if not ok:
        raise ValueError(f"Stable resume refused ({message})")


def read(path, output=subprocess.PIPE):
    return subprocess.run(["gh", "api", f"repos/{REPO}/{path}"], stdout=output,
                          check=True, timeout=300).stdout


def one(values, label):
    values = list(values)
    require(len(values) == 1, label)
    return values[0]


def field(log, pattern):
    # Only complete runner lines. Reject conflicting values even if one matches the pin.
    values = set(re.findall(r"(?m)^\d{4}-\d\d-\d\dT[\d:.]+Z " + pattern + r"\r?$", log))
    return one(values, pattern)


def receipts(run_id, build, commit, digest):
    path = f"actions/runs/{run_id}"
    run = json.loads(read(path))
    head, attempt = run["head_sha"], run["run_attempt"]
    require(str(run["id"]) == run_id and run["repository"]["full_name"] == REPO
            and run["head_repository"]["full_name"] == REPO and run["path"] == WORKFLOW
            and run["event"] == "workflow_dispatch" and run["head_branch"] == "nightly-next"
            and run["status"] == "completed" and run["conclusion"] in ("failure", "cancelled")
            and re.fullmatch("[0-9a-f]{40}", head) and isinstance(attempt, int), "untrusted producer")
    blob = json.loads(read(f"contents/{WORKFLOW}?ref={head}"))["sha"]
    local = subprocess.check_output(["git", "hash-object", WORKFLOW], text=True, timeout=10).strip()
    require(blob in PRODUCERS or blob == local, "producer workflow changed")
    jobs = json.loads(read(f"{path}/attempts/{attempt}/jobs?per_page=100"))
    require(jobs["total_count"] == len(jobs["jobs"]), "incomplete job list")

    def job(name, steps):
        j = one((j for j in jobs["jobs"] if j["name"] == name), name)
        require(j["run_id"] == run["id"] and j["run_attempt"] == attempt and j["head_sha"] == head
                and j["conclusion"] == "success", name)
        for step in steps:
            require(one((s for s in j["steps"] if s["name"] == step), step)["conclusion"] == "success", step)
        return read(f"actions/jobs/{j['id']}/logs").decode(errors="replace")

    publish = one((j for j in jobs["jobs"] if j["name"] == "publish"), "publish")
    require(publish["conclusion"] in ("skipped", "cancelled") and publish["steps"] == [],
            "previous publish was attempted")
    plan = job("plan", ["Pick the candidate build", "Resolve the commit the build was compiled from"])
    require(field(plan, r"build (\d+) was compiled from ([0-9a-f]+)") == (build, commit), "source")
    version = field(plan, r"short_version=([0-9A-Za-z.+-]+)")
    sign = job("sign", ["Re-sign the build as cmux NEXT Stable", "Notarize and staple the cmux NEXT Stable DMG",
                        "Generate the Sparkle item", "Hand the DMG to the smoke and publish jobs"])
    require(field(sign, r"  SIGN: (\S+)") == "developer-id" and field(sign, r"  BUILD: (\S+)") == build
            and field(sign, r"  COMMIT: (\S+)") == commit, "signer identity")
    artifact_id = field(sign, r"Artifact stable-next-signed successfully finalized\. Artifact ID (\d+)")
    archive_hash = field(sign, r"SHA256 digest of uploaded artifact is ([0-9a-f]+)")
    artifact = json.loads(read(f"actions/artifacts/{artifact_id}"))
    origin = artifact["workflow_run"]
    require(str(artifact["id"]) == artifact_id and artifact["name"] == "stable-next-signed"
            and not artifact["expired"] and origin["id"] == run["id"] and origin["head_sha"] == head
            and artifact["digest"] == "sha256:" + archive_hash, "signed artifact provenance")
    name = f"cmux-nightly-next-macos-stable-arm64-{build}-{run_id}.dmg"
    tested = {}
    for os_version in ("26", "27"):
        # A cancelled or skipped launch provides no result. Schedule it on the same verified bytes.
        prior = one((j for j in jobs["jobs"] if j["name"] == f"smoke-{os_version}"), "smoke")
        if prior["conclusion"] in ("skipped", "cancelled"):
            continue
        smoke = job(f"smoke-{os_version}", [f"UI tests of cmux NEXT Stable (macOS {os_version})"])
        tested[os_version] = field(smoke, r"launch smoke passed: (\S+)")
        require(field(smoke, r"  SIGNED: (\S+)") == "true" and field(smoke, r"  DMG: stable-signed/(\S+)") == name
                and field(smoke, r"SHA256 digest of downloaded artifact is (\S+)") == archive_hash
                and field(smoke, r"  EXPECT_SHA256: (\S+)") == tested[os_version] == digest,
                f"smoke {os_version}")
    return artifact_id, archive_hash, version, name, tested


def sha256(path):
    h = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def restore(env):
    build, run_id, commit, digest = (env[k] for k in ("BUILD", "RESUME_RUN", "SOURCE_SHA", "DMG_SHA256"))
    require(env["GITHUB_REPOSITORY"] == REPO and env["GITHUB_EVENT_NAME"] == "workflow_dispatch"
            and env["GITHUB_REF"] == "refs/heads/nightly-next" and env["MODE"] == "publish", "dispatch")
    require(re.fullmatch("[1-9][0-9]{0,19}", build) and re.fullmatch("[1-9][0-9]{0,19}", run_id)
            and re.fullmatch("[a-f0-9]{40}", commit) and re.fullmatch("[a-f0-9]{64}", digest), "candidate pins")
    artifact_id, archive_hash, version, name, tested = receipts(run_id, build, commit, digest)
    folder = Path(env["RUNNER_TEMP"]) / "verified-stable"
    folder.mkdir()
    with tempfile.TemporaryDirectory() as tmp:
        archive = Path(tmp) / "signed.zip"
        with archive.open("xb") as output:
            read(f"actions/artifacts/{artifact_id}/zip", output)
        require(sha256(archive) == archive_hash, "archive digest")
        with zipfile.ZipFile(archive) as z:
            require(sorted(z.namelist()) == sorted([name, FEED]), "archive contents")
            for member, limit in ((name, 1024**3), (FEED, 1024**2)):
                require(0 < z.getinfo(member).file_size <= limit, "archive size")
                with z.open(member) as source, (folder / member).open("xb") as output:
                    shutil.copyfileobj(source, output)
        dmg = folder / name
        require(sha256(dmg) == digest, "DMG digest")
        root = ET.parse(folder / FEED)
        item = one(root.iter("item"), "single signed item")
        enclosure = one(root.iter("enclosure"), "single enclosure")
        require(item.findtext(SPARKLE + "version") == build and item.find("enclosure") is enclosure
                and enclosure.get("url") == env["STABLE_FEED_BASE"] + "/" + name
                and enclosure.get("length") == str(dmg.stat().st_size), "enclosure")
        # Ed25519 SubjectPublicKeyInfo followed by the pinned 32-byte Sparkle key.
        key, signature = Path(tmp) / "key.der", Path(tmp) / "signature"
        key.write_bytes(bytes.fromhex("302a300506032b6570032100") +
                        base64.b64decode(env["NIGHTLY_NEXT_SPARKLE_PUBLIC_KEY"], validate=True))
        signature.write_bytes(base64.b64decode(enclosure.attrib[SPARKLE + "edSignature"], validate=True))
        subprocess.run(["openssl", "pkeyutl", "-verify", "-pubin", "-keyform", "DER", "-inkey", str(key),
                        "-rawin", "-in", str(dmg), "-sigfile", str(signature)], check=True, timeout=60)
    with open(env["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
        print(f"build={build}\ncommit={commit}\nshort_version={version}\ndmg_name={name}\nsha256={digest}\nverified=true", file=out)
        for platform, tested_hash in tested.items():
            print(f"tested_{platform}={tested_hash}", file=out)
    with open(env["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as summary:
        print(f"Verified Stable run {run_id}, artifact {artifact_id}, build {build}, source {commit}, "
              f"DMG SHA-256 {digest}. Reused smoke results for macOS {sorted(tested)}.", file=summary)


if __name__ == "__main__":
    restore(os.environ)
