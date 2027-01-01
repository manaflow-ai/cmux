"""Read a publish-only handoff from the protected main workflow, never from the release ref."""
import json
import os
from pathlib import Path
import re
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from public_release_publish import REPO, artifact, download, get, missing_assets, require  # noqa: E402


def verify(run, read=get):
    require(run["workflow_id"] == 455842988 and run["event"] == "workflow_dispatch"
            and run["path"] == ".github/workflows/publish-prepared-release.yml"
            and run["conclusion"] == "success" and run["head_branch"] == "main"
            and all(run[k]["id"] == 1144115288 and run[k]["full_name"] == REPO
                    for k in ("repository", "head_repository")), "wrong publisher")
    # head_branch alone does not distinguish a main tag from protected main.
    # A dispatch may finish after main advances, so accept an ancestor.
    comparison = read(f"compare/{run['head_sha']}...main?per_page=1")
    require(comparison["status"] in ("identical", "ahead"), "publisher outside main")
    name = f"homebrew-{run['id']}-{run['run_attempt']}"
    matches = read(f"actions/runs/{run['id']}/artifacts?name={name}")["artifacts"]
    if not matches:  # check mode, skipped finalize or a pre-handoff workflow
        return None
    match, = matches
    jobs = read(f"actions/runs/{run['id']}/attempts/{run['run_attempt']}/jobs")["jobs"]
    job, = [j for j in jobs if j["name"] == "finalize"]
    require(job["conclusion"] == "success" and job["head_sha"] == run["head_sha"]
            and job["run_attempt"] == run["run_attempt"] and job["run_id"] == run["id"],
            "wrong finalize job")
    for step in ("Verify the prepared assets and finalize only in publish mode",
                 "Retain the verified publication for Homebrew"):
        require([s["conclusion"] for s in job["steps"] if s["name"] == step] == ["success"],
                "missing " + step)
    pin = dict(id=str(match["id"]), digest=match["digest"])
    meta = artifact(dict(run=str(run["id"]), source=run["head_sha"]), "main", name, pin, read, 65536)
    with tempfile.TemporaryDirectory() as tmp, download(meta, read, Path(tmp)) as archive:
        require(archive.namelist() == ["homebrew.json"] and archive.infolist()[0].file_size <= 65536,
                "invalid publication receipt")
        receipt = json.loads(archive.read("homebrew.json"))
    tag, source = receipt["tag"], receipt["source"]
    require(receipt["mode"] == "publish" and receipt["run"] == str(run["id"])
            and receipt["attempt"] == str(run["run_attempt"])
            and re.fullmatch(r"v[0-9]+(?:\.[0-9]+){2,3}", tag), "wrong publication")
    latest = read("releases/latest")
    require(latest["id"] == receipt["id"] and latest["tag_name"] == tag
            and latest["draft"] is False and latest["prerelease"] is False
            and latest["target_commitish"] == source == read("commits/refs/tags/" + tag)["sha"],
            "release or tag changed")
    assets = {a["name"]: a for a in latest["assets"]}
    require(len(assets) == len(latest["assets"]) and not missing_assets(assets, receipt["assets"]),
            "incomplete published release")
    digest = assets["cmux-macos.dmg"]["digest"]
    require(re.fullmatch("sha256:[0-9a-f]{64}", digest), "invalid DMG digest")
    return tag, digest[7:]


if __name__ == "__main__":
    result = verify(json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())["workflow_run"])
    if len(sys.argv) > 1:
        require(result == tuple(sys.argv[1:]), "publication changed since gate")
        sys.exit(0)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        if result:
            tag, digest = result
            print(f"tag={tag}\nsha256={digest}\nproceed=true", file=output)
        else:
            print("No publication receipt for this attempt. Skipping Homebrew.")
            print("proceed=false", file=output)
