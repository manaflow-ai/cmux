#!/usr/bin/env python3
"""Inspect one Nightly or RC run before preparing Stable. See docs/ci/prepare-candidate.md.

Read a pinned JSON request on stdin. The result is diagnostic only. Logs can
explain what ran, but cannot authorize a release or replace package verification.
"""
import json
import re
import subprocess
import sys

REPO = "manaflow-ai/cmux"
REPO_ID = 1144115288
VARIANTS = {"arm64": ("arm64",), "x86_64": ("x86_64",), "universal": ("universal",),
            "split": ("arm64", "x86_64")}
PREFIX = {"nightly-next": "cmux-nightly-next-macos", "rc": "cmux-rc-macos"}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def match(obj, **fields):
    for field, expected in fields.items():
        require(type(obj.get(field)) is type(expected) and obj[field] == expected, f"wrong {field}")


def validate(c):
    require(set(c) == {"track", "run_id", "attempt", "workflow_sha", "source_sha", "build", "variants", "artifacts"},
            "expected an exact candidate request")
    require(c["track"] in PREFIX and c["variants"] in VARIANTS, "unknown track or variant")
    require(c["track"] != "nightly-next" or c["variants"] != "universal", "Nightly NEXT has no universal lane")
    for field in ("run_id", "attempt"):
        require(type(c[field]) is int and c[field] > 0, f"invalid {field}")
    for field in ("workflow_sha", "source_sha"):
        require(re.fullmatch("[a-f0-9]{40}", c[field]), f"invalid {field}")
    require(re.fullmatch("[1-9][0-9]*", c["build"]), "invalid build")
    artifacts = c["artifacts"]
    require(isinstance(artifacts, dict) and artifacts and set(artifacts) <= set(VARIANTS[c["variants"]]),
            "pin at least one artifact belonging to the requested lanes")
    for artifact in artifacts.values():
        require(set(artifact) == {"id", "zip_sha256", "dmg_sha256"}, "unexpected artifact fields")
        require(type(artifact["id"]) is int and artifact["id"] > 0, "invalid artifact id")
        for field in ("zip_sha256", "dmg_sha256"):
            require(re.fullmatch("[a-f0-9]{64}", artifact[field]), f"invalid {field}")
    for field in ("id", "zip_sha256", "dmg_sha256"):
        require(len({a[field] for a in artifacts.values()}) == len(artifacts), f"repeated {field} across lanes")


def inspect(c, read):
    validate(c)
    path = f"runs/{c['run_id']}/attempts/{c['attempt']}"
    run = json.loads(read(path))
    match(run, id=c["run_id"], run_attempt=c["attempt"], head_sha=c["workflow_sha"],
          workflow_id=234270400, path=".github/workflows/nightly.yml")
    for key in ("repository", "head_repository"):
        match(run[key], id=REPO_ID, full_name=REPO)
    branch = run["head_branch"]
    require(run["event"] in ("push", "workflow_dispatch"), "unexpected event")
    if c["track"] == "rc":
        require(re.fullmatch(r"rc/v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?", branch), "not a version RC")
    else:
        require(branch == "nightly-next", "not Nightly NEXT")
    page = json.loads(read(path + "/jobs?per_page=100"))
    require(len(page["jobs"]) == page["total_count"] <= 100, "incomplete attempt")

    def job(name, *steps):
        matches = [j for j in page["jobs"] if j["name"] == name]
        require(len(matches) == 1, f"expected one {name}")
        j = matches[0]
        match(j, run_id=run["id"], run_attempt=run["run_attempt"], head_sha=run["head_sha"],
              status="completed", conclusion="success")
        require(type(j["id"]) is int and j["id"] > 0, "invalid job ID")
        for step in steps:
            outcomes = [s["conclusion"] for s in j["steps"] if s["name"] == step]
            require(outcomes == ["success"], f"missing or unsuccessful {step}")
        log = read(f"jobs/{j['id']}/logs")
        lines = re.findall(r"^\d{4}-\d\d-\d\dT[\d:.]+Z (.*)$", log, re.M)
        return j["id"], lines

    resolver, lines = job("resolve-nightly-cmux-tui-client")
    resolved = {s for s in lines if s.startswith("built_sha=")}
    require(resolved == {f"built_sha={c['source_sha']} tip_sha={c['workflow_sha']}"}, "wrong source or tip")

    def lane(arch, pin):
        name = f"cmux-nightly-variant-{arch}"
        artifact = json.loads(read(f"artifacts/{pin['id']}"))
        match(artifact, name=name, id=pin["id"], expired=False, digest="sha256:" + pin["zip_sha256"])
        match(artifact["workflow_run"], id=run["id"], head_branch=branch, head_sha=c["workflow_sha"],
              repository_id=REPO_ID, head_repository_id=REPO_ID)
        # The one-job path sometimes uploads only feed files and a second job
        # reconstructs the variant from R2. Never substitute a different attempt.
        one = arch == "arm64" and c["track"] == "nightly-next" and any(
            j["name"] == "nightly-next-one" and j["conclusion"] == "success" for j in page["jobs"])
        notarize = "Notarize app ticket through final DMG"
        verify = "Verify final DMG artifact"
        if one:
            signer, signed = job("nightly-next-one", notarize, verify, "Finish verifying the final DMG")
            verifier, tested = signer, signed
        else:
            signer, signed = job(f"build-sign-notarize-nightly ({arch})", notarize)
            verifier, tested = job(f"Verify final nightly DMG ({arch})", verify)
        uploaded, upload = signer, signed
        prefix = f"Artifact {name} successfully finalized. Artifact ID "
        stem = f"{PREFIX[c['track']]}-{arch}"
        filename = f"{stem}-{c['build']}.dmg"
        if one and not any(s.startswith(prefix) for s in signed):
            uploaded, upload = job("nightly-next-variant-from-r2")
            for key, value in (("NIGHTLY_BUILD", c["build"]), ("CHANNEL_DMG_PREFIX", PREFIX[c["track"]])):
                field = f"  {key}: "
                require({s for s in upload if s.startswith(field)} == {field + value}, f"wrong R2 {key}")
            marker = " from R2 matches the tested digest"
            require([s.split(marker)[0] for s in upload if marker in s] ==
                    [f"{filename} ({pin['dmg_sha256']})"], "different R2 download")
        # Matrix jobs upload several artifacts. Bind the digest emitted by
        # upload-artifact to its following finalization, not an unrelated ZIP.
        uploads = []
        digest = None
        for line in upload:
            if line.startswith("SHA256 digest of uploaded artifact is "):
                digest = line.split()[-1]
            elif line.startswith("Artifact ") and " successfully finalized. Artifact ID " in line:
                if line.startswith(prefix):
                    uploads.append((line[len(prefix):], digest))
                digest = None
        require(uploads == [(str(pin["id"]), pin["zip_sha256"])], "different upload")
        for log in (signed, tested):
            for key, value in (("NIGHTLY_VARIANT", arch), ("NIGHTLY_BUILD", c["build"]), ("TRACK", c["track"])):
                field = f"  {key}: "
                require({s for s in log if s.startswith(field)} == {field + value}, f"different {key}")
        for s in signed + tested + upload:
            if s.startswith(("  BUILD_SHA: ", "  SOURCE_SHA: ")):
                require(s.split(": ", 1)[1] == c["source_sha"], "mixed sources")
        tested_files = [s.split("  ", 1) for s in tested if re.fullmatch(r"[0-9a-f]{64}  .+\.dmg", s)]
        require([pin["dmg_sha256"], filename] in tested_files, "missing tested DMG")
        require(all(digest == pin["dmg_sha256"] for digest, name in tested_files
                    if name in (filename, stem + ".dmg")), "different tested DMG")
        return dict(state="matched", signer=signer, verifier=verifier, uploader=uploaded, **pin)

    lanes = {}
    for arch in VARIANTS[c["variants"]]:
        if arch not in c["artifacts"]:
            lanes[arch] = {"state": "unfinished"}
            continue
        try:
            lanes[arch] = lane(arch, c["artifacts"][arch])
        except (ValueError, KeyError, subprocess.SubprocessError) as error:
            lanes[arch] = {"state": "rejected", "reason": str(error)}
    return {**c, "resolver": resolver, "lanes": lanes, "publish": False}


def read_api(path):
    return subprocess.check_output(["gh", "api", "--method", "GET", f"repos/{REPO}/actions/{path}"],
                                   text=True, stderr=subprocess.DEVNULL, timeout=45)


def main():
    result = inspect(json.load(sys.stdin), read_api)
    print(json.dumps(result, indent=2, sort_keys=True))
    return 0 if all(v["state"] == "matched" for v in result["lanes"].values()) else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        sys.exit(f"Cannot inspect candidate: {error}")
