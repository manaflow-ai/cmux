"""Discover a staged public release with GETs only. Only protected main may finalize it."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from public_release_prepare import REPO, get, require  # noqa: E402

FEEDS = ("appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml")
TITLE = re.compile(r"Prepare public (v[0-9]+(?:\.[0-9]+){2,3}) draft ([1-9][0-9]*) (all|universal)")
WORKFLOW = ".github/workflows/release.yml"


def listing(page, key):
    require(len(page[key]) == page["total_count"] <= 100, "incomplete " + key)
    return page[key]


def receipt_zip(ident):
    return subprocess.check_output(["gh", "api", "--method", "GET", f"repos/{REPO}/actions/artifacts/{ident}/zip"],
                                   timeout=30)


def previous_pins(read):
    # The publisher independently compares each pin with R2 before writing.
    latest = read("releases/latest")
    require(latest["draft"] is False and latest["prerelease"] is False, "unexpected public release")
    previous = {}
    for name in FEEDS:
        asset, = [entry for entry in latest["assets"] if entry["name"] == name]
        require(asset["state"] == "uploaded" and asset["size"] > 0
                and re.fullmatch("sha256:[0-9a-f]{64}", asset.get("digest") or ""), "unverified " + name)
        previous[name] = asset["digest"].removeprefix("sha256:")
    return previous


def candidate(run, read, download):
    """Turn one completed set of staged receipts into input for the independent main verifier."""
    match = TITLE.fullmatch(run["display_title"])
    require(match and run["event"] == "workflow_dispatch" and run["workflow_id"] == 227907677
            and run["path"] == WORKFLOW and run["head_repository"]["id"] == 1144115288
            and (run["head_branch"] == "main" or run["head_branch"].startswith("rc/"))
            and re.fullmatch("[0-9a-f]{40}", run["head_sha"]), "unexpected preparation")
    tag, draft, mode = match.groups()
    rid, attempt = run["id"], run["run_attempt"]
    base = f"actions/runs/{rid}"
    jobs = listing(read(f"{base}/attempts/{attempt}/jobs?per_page=100"), "jobs")
    artifacts = listing(read(f"{base}/artifacts?per_page=100"), "artifacts")

    def artifact(name):
        entry, = [a for a in artifacts if a["name"] == name]
        require(entry["expired"] is False and re.fullmatch("sha256:[0-9a-f]{64}", entry["digest"])
                and type(entry["id"]) is int and entry["id"] > 0, "invalid or expired " + name)
        return entry

    pins = dict(run=str(rid), attempt=str(attempt), source=run["head_sha"], tag=tag, draft=draft)
    receipts = {}
    manifests = set()
    for arch in (["universal"] if mode == "universal" else ["arm64", "x86_64", "universal"]):
        step = "Retain the prepared public release receipt for " + arch
        job, = [j for j in jobs if j["conclusion"] == "success"
                and any(s["name"] == step and s["conclusion"] == "success" for s in j["steps"])]
        require(job["run_id"] == rid and job["run_attempt"] == attempt and job["head_sha"] == pins["source"],
                "different signing job")
        meta = artifact(f"cmux-release-receipt-{arch}-{attempt}")
        require(0 < meta["size_in_bytes"] <= 1024**2, "oversized receipt")
        raw = download(meta["id"])
        require(len(raw) == meta["size_in_bytes"] and "sha256:" + hashlib.sha256(raw).hexdigest() == meta["digest"],
                "receipt ZIP changed")
        with zipfile.ZipFile(io.BytesIO(raw)) as z:
            require(z.namelist() == ["release-receipt.json"] and z.infolist()[0].file_size <= 1024**2, "bad receipt")
            record = json.loads(z.read("release-receipt.json"))
        require(record["arch"] == arch and all(record[k] == v for k, v in pins.items())
                and re.fullmatch("[1-9][0-9]*", record["build"]), "different preparation")
        pins["build"] = record["build"]
        manifests.add(record["manifest"])
        package = artifact("cmux-release-variant-" + arch)
        require(str(package["id"]) == record["artifact_id"]
                and package["digest"] == "sha256:" + record["artifact_digest"].removeprefix("sha256:"),
                "different package")
        receipts[arch] = dict(id=str(meta["id"]), digest=meta["digest"])
    require(len(manifests) == 1 and re.fullmatch("[0-9a-f]{64}", manifests.pop()), "different daemon manifests")
    return dict(**pins, receipts=receipts, previous=previous_pins(read))


def select(env, event, read=get, download=receipt_zip):
    ref, sha = env["GITHUB_REF"], env["GITHUB_SHA"]
    require(env["GITHUB_REPOSITORY"] == REPO and env["GITHUB_EVENT_NAME"] == "push"
            and ref == event["ref"] and ref.startswith("refs/tags/v")
            and env["GITHUB_WORKFLOW_REF"] == f"{REPO}/{WORKFLOW}@{ref}"
            and re.fullmatch("[a-f0-9]{40}", sha) and env["GITHUB_WORKFLOW_SHA"] == sha
            and event["created"] is True and event["deleted"] is False and event["forced"] is False
            and event["before"] == "0"*40 and event["repository"]["id"] == 1144115288,
            "expected a new version tag")
    tag = ref.removeprefix("refs/tags/")
    if not re.fullmatch(r"v[0-9]+(?:\.[0-9]+){2,3}", tag):
        return None  # Other v* tags cannot be prepared.
    require(env["GITHUB_REF_PROTECTED"] == "true", "unprotected version tag")
    current = read("git/ref/tags/" + tag)
    require(current["ref"] == ref and current["object"]["type"] in ("tag", "commit")
            and current["object"]["sha"] == event["after"]
            and read("commits/" + ref)["sha"] == sha, "tag moved")
    page = read(f"actions/workflows/227907677/runs?event=workflow_dispatch&head_sha={sha}&per_page=100")
    staged = [r for r in listing(page, "workflow_runs")
              if r["display_title"].startswith(f"Prepare public {tag} draft ")]
    if not staged:
        return None
    require(len(staged) == 1 and staged[0]["head_sha"] == sha, "ambiguous or mismatched staging")
    return candidate(staged[0], read, download)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run", type=int)
    parser.add_argument("--attempt", type=int)
    args = parser.parse_args()
    if args.run is not None or args.attempt is not None:
        require(args.run and args.attempt and min(args.run, args.attempt) > 0, "specify both run and attempt")
        run = get(f"actions/runs/{args.run}/attempts/{args.attempt}")
        require(run["id"] == args.run and run["run_attempt"] == args.attempt, "wrong attempt")
        print(json.dumps(candidate(run, get, receipt_zip), sort_keys=True))
        return
    result = select(os.environ, json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_bytes()))
    if result:
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
            print("### Prepared release held for explicit publication\n\n"
                  "No Mac build or publication ran. Use the [protected main publisher]"
                  "(https://github.com/manaflow-ai/cmux/actions/workflows/publish-prepared-release.yml) "
                  "to check the live draft and publish with these pins.\n\n"
                  "```json\n" + json.dumps(result, sort_keys=True) + "\n```", file=summary)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print("route=prepared" if result else "route=build", file=output)


if __name__ == "__main__":
    main()
