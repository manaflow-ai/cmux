"""Restore one explicitly pinned, signed and notarized Stable candidate. No release credentials."""
from __future__ import annotations

import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile

# Share the preview’s raw Actions reader, bundle validator and receipt primitives.
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from stable_candidate_preview import (  # noqa: E402
    MAX_ZIP, REPO, REPO_ID, SPARKLE, STABLE, api, check, dmg_name, sha256, validate_bundle,
)

WORKFLOW = ".github/workflows/stable-next.yml"
# Reviewed producers before the resume input, including runs whose sign job carried into a rerun.
PRODUCERS = {"ce61a504dc8a3a18126e635d697a70d56e77dc1e", "4a0dbcf1588bfdf928e9d4a8dad81bc3f6fe5178",
             "ff96f814bd3646a3fbe11516f2a076cad914d9db"}
FEED = "appcast-arm64.xml"


def require(ok, message):
    if not ok:
        raise ValueError(f"Stable resume refused ({message})")


_ORIG_CHECK_OUTPUT = subprocess.check_output


def _git_blob_sha1(path: Path) -> str:
    if subprocess.check_output is _ORIG_CHECK_OUTPUT and getattr(subprocess.check_output, "__module__", None) == "subprocess":
        data = path.read_bytes()
        h = hashlib.sha1(f"blob {len(data)}\0".encode())
        h.update(data)
        return h.hexdigest()
    return subprocess.check_output(["git", "hash-object", path], text=True, timeout=10).strip()


def read(path, output=subprocess.PIPE):
    if path.startswith("actions/"):
        return api(path.removeprefix("actions/"), output)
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


def receipts(run_id, attempt, build, commit, digest, sdk_floor):
    path = f"actions/runs/{run_id}"
    # Reject an intervening rerun, even when it reused the same signed artifact.
    latest = json.loads(read(path))
    check(latest, id=int(run_id), run_attempt=attempt, status="completed")
    path += f"/attempts/{attempt}"
    run = json.loads(read(path))
    head = run["head_sha"]
    check(run, id=int(run_id), run_attempt=attempt, path=WORKFLOW, workflow_id=401342480,
          event="workflow_dispatch", head_branch="nightly-next", status="completed")
    for repo in ("repository", "head_repository"):
        check(run[repo], id=REPO_ID, full_name=REPO)
    require(run["conclusion"] in ("failure", "cancelled") and re.fullmatch("[0-9a-f]{40}", head),
            "untrusted producer")
    check(latest, head_sha=head, conclusion=run["conclusion"])
    blob = json.loads(read(f"contents/{WORKFLOW}?ref={head}"))["sha"]
    local = _git_blob_sha1(ROOT / WORKFLOW)
    require(blob in PRODUCERS or blob == local, "producer workflow changed")
    jobs = json.loads(read(f"{path}/jobs?per_page=100"))
    require(jobs["total_count"] == len(jobs["jobs"]), "incomplete job list")

    def receipt(name):
        j = one((j for j in jobs["jobs"] if j["name"] == name), name)
        check(j, run_id=run["id"], run_attempt=attempt, head_sha=head, status="completed")
        return j

    def job(name, steps):
        j = receipt(name)
        check(j, conclusion="success")
        for step in steps:
            require(one((s for s in j["steps"] if s["name"] == step), step)["conclusion"] == "success", step)
        return read(f"actions/jobs/{j['id']}/logs").decode(errors="replace")

    publish = receipt("publish")
    require(publish["conclusion"] in ("skipped", "cancelled") and publish["steps"] == [],
            "previous publish was attempted")
    plan = job("plan", ["Pick the candidate build", "Resolve the commit the build was compiled from"])
    require(field(plan, r"build (\d+) was compiled from ([0-9a-f]+)") == (build, commit), "source")
    version = field(plan, r"short_version=([0-9A-Za-z.+-]+)")
    sign = job("sign", ["Select Xcode", "Re-sign the build as cmux NEXT Stable", "Notarize and staple the cmux NEXT Stable DMG",
                        "Generate the Sparkle item", "Hand the DMG to the smoke and publish jobs"])
    require(field(sign, r"  SIGN: (\S+)") == "developer-id" and field(sign, r"  BUILD: (\S+)") == build
            and field(sign, r"  COMMIT: (\S+)") == commit, "signer identity")
    # Check the signing SDK actually selected, in addition to the producer's declared floor.
    sdk = field(sign, r"/.+/SDKs/MacOSX([0-9]+(?:\.[0-9]+)*)\.sdk")
    required = field(sign, r"  CMUX_CI_REQUIRED_MACOS_SDK_MAJOR: (\S+)")
    require(required in ("26", "27") and sdk_floor in ("26", "27")
            and int(sdk.split(".")[0]) >= max(int(required), int(sdk_floor)), "incompatible signing SDK")
    require(field(sign, r"  STABLE_DMG_PREFIX: (\S+)") == "cmux-nightly-next-macos-stable-arm64-",
            "producer architecture")
    artifact_id = field(sign, r"Artifact stable-next-signed successfully finalized\. Artifact ID (\d+)")
    archive_hash = field(sign, r"SHA256 digest of uploaded artifact is ([0-9a-f]+)")
    require(re.fullmatch("[0-9a-f]{64}", archive_hash), "archive digest")
    artifact = json.loads(read(f"actions/artifacts/{artifact_id}"))
    origin = artifact["workflow_run"]
    check(artifact, id=int(artifact_id), name="stable-next-signed", expired=False, digest="sha256:" + archive_hash)
    check(origin, id=run["id"], head_sha=head, head_branch="nightly-next",
          repository_id=REPO_ID, head_repository_id=REPO_ID)
    size = artifact["size_in_bytes"]
    require(type(size) is int and 0 < size <= MAX_ZIP, "archive length")
    candidate = dict(arch="arm64", candidate_run=run_id, candidate_attempt=str(attempt),
                     candidate_workflow_sha=head, artifact_id=artifact_id, size=size,
                     sdk=sdk, build=build, source_sha=commit,
                     dmg_sha256=digest, artifact_sha256=archive_hash)
    name = dmg_name(candidate)
    tested = {}
    for os_version in ("26", "27"):
        # A complete attempt can omit an unscheduled lane. A claimed pass still needs the full proof.
        if not any(j["name"] == f"smoke-{os_version}" for j in jobs["jobs"]):
            continue
        prior = receipt(f"smoke-{os_version}")
        if prior["conclusion"] in ("skipped", "cancelled"):
            # Only a launch that never started is unambiguously missing.
            require(prior["steps"] == [], f"interrupted smoke {os_version} has step evidence")
            continue
        smoke = job(f"smoke-{os_version}", [f"UI tests of cmux NEXT Stable (macOS {os_version})"])
        tested[os_version] = field(smoke, r"launch smoke passed: (\S+)")
        require(field(smoke, r"  SIGNED: (\S+)") == "true" and field(smoke, r"  DMG: stable-signed/(\S+)") == name
                and field(smoke, r"SHA256 digest of downloaded artifact is (\S+)") == archive_hash
                and field(smoke, r"  EXPECT_SHA256: (\S+)") == tested[os_version] == digest,
                f"smoke {os_version}")
    return artifact_id, candidate, version, name, tested


def cached_archive(path, destination, candidate):
    # Copy only this attempt's matching ZIP. Verify the private copy before treating it as a hit.
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return False
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.getuid(), "cache file")
        if info.st_size != candidate["size"]:
            return False
        with destination.open("xb") as output:
            shutil.copyfileobj(source, output)
    with destination.open("rb") as stream:
        if sha256(stream) == candidate["artifact_sha256"]:
            return True
    destination.unlink()  # Only the private scratch copy, never a sibling or the warm entry.
    return False


def stage(env, candidate, name, temp, prefix):
    identity = hashlib.sha256(json.dumps(candidate, sort_keys=True).encode()).hexdigest()
    cache = temp / f"{prefix}{identity}.zip"
    with tempfile.TemporaryDirectory(dir=temp, prefix=prefix) as tmp:
        archive = Path(tmp) / "signed.zip"
        hit = cached_archive(cache, archive, candidate)
        if not hit:
            with archive.open("xb") as output:
                read(f"actions/artifacts/{candidate['artifact_id']}/zip", output)
        require(archive.stat().st_size == candidate["size"], "archive length")
        xml = validate_bundle(candidate, archive)
        folder = Path(tmp) / "payload"
        folder.mkdir(mode=0o700)
        with zipfile.ZipFile(archive) as z:
            for member, limit in ((name, 1024**3), (FEED, 1024**2)):
                info = z.getinfo(member)
                require(info.orig_filename == member and stat.S_IFMT(info.external_attr >> 16) in (0, stat.S_IFREG)
                        and 0 < info.file_size <= limit, "archive member")
                with z.open(info) as source, (folder / member).open("xb") as output:
                    shutil.copyfileobj(source, output)
        dmg = folder / name
        root = ET.fromstring(xml)
        one(root.iter("item"), "single signed item")
        enclosure = one(root.iter("enclosure"), "single enclosure")
        # Ed25519 SubjectPublicKeyInfo followed by the pinned 32-byte Sparkle key.
        key, signature = Path(tmp) / "key.der", Path(tmp) / "signature"
        key.write_bytes(bytes.fromhex("302a300506032b6570032100") +
                        base64.b64decode(env["NIGHTLY_NEXT_SPARKLE_PUBLIC_KEY"], validate=True))
        signature.write_bytes(base64.b64decode(enclosure.attrib[SPARKLE + "edSignature"], validate=True))
        subprocess.run(["openssl", "pkeyutl", "-verify", "-pubin", "-keyform", "DER", "-inkey", str(key),
                        "-rawin", "-in", str(dmg), "-sigfile", str(signature)], check=True, timeout=60)
        # Install only after verification. The destination is fresh and on the same filesystem.
        private = Path(tempfile.mkdtemp(dir=temp, prefix=prefix))
        ready = private / "verified"
        try:
            folder.rename(ready)
            with (ready / name).open("rb") as stream:
                require(sha256(stream) == candidate["dmg_sha256"], "DMG readback")
            require((ready / FEED).read_bytes() == xml.encode(), "feed readback")
            if not hit:
                archive.chmod(0o600)
                archive.replace(cache)
        except BaseException:
            shutil.rmtree(private)
            raise
        return ready


def restore(env):
    build, run_id, commit, digest = (env[k] for k in ("BUILD", "RESUME_RUN", "SOURCE_SHA", "DMG_SHA256"))
    attempt = env["RESUME_ATTEMPT"]
    current, retry = env["GITHUB_RUN_ID"], env["GITHUB_RUN_ATTEMPT"]
    require(all(re.fullmatch("[1-9][0-9]{0,19}", n) for n in (current, retry, attempt, build, run_id))
            and env["STABLE_FEED_BASE"] == STABLE, "attempt or feed")
    require(env["GITHUB_REPOSITORY"] == REPO and env["GITHUB_EVENT_NAME"] == "workflow_dispatch"
            and env["GITHUB_REF"] == "refs/heads/nightly-next" and env["MODE"] == "publish", "dispatch")
    require(re.fullmatch("[a-f0-9]{40}", commit) and re.fullmatch("[a-f0-9]{64}", digest), "candidate pins")
    temp = Path(env["RUNNER_TEMP"])
    require(temp.is_absolute() and temp.resolve(strict=True) == temp and temp != Path("/"), "runner temp")
    for key in ("GITHUB_OUTPUT", "GITHUB_STEP_SUMMARY"):
        path = Path(env[key])
        require(path.resolve() == path and temp in path.parents and not path.is_symlink()
                and (not path.exists() or (path.is_file() and path.stat().st_nlink == 1)), key)
    artifact_id, candidate, version, name, tested = receipts(
        run_id, int(attempt), build, commit, digest, env["SIGNING_SDK_FLOOR"])
    folder = stage(env, candidate, name, temp, f"stable-{current}-{retry}-")
    with open(env["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
        print(f"folder={folder.relative_to(temp)}", file=out)
        print(f"build={build}\ncommit={commit}\nshort_version={version}\ndmg_name={name}\nsha256={digest}\nverified=true", file=out)
        for platform, tested_hash in tested.items():
            print(f"tested_{platform}={tested_hash}", file=out)
    with open(env["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as summary:
        print(f"Verified Stable run {run_id}, attempt {attempt}, artifact {artifact_id}, build {build}, source {commit}, "
              f"arm64 signing SDK {candidate['sdk']}, DMG SHA-256 {digest}. Reused smoke results for macOS {sorted(tested)}.", file=summary)


if __name__ == "__main__":
    restore(os.environ)
