"""Read-only Stable rehearsal. Run on an independently reviewed checkout after
an unsigned Stable compile, before packaging. Supply the approved source SHA
and immutable Actions identifiers from the release record. Never install or
execute the candidate. A mismatch leaves the local product untouched.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import compiled_product as product  # noqa: E402

REPO = "manaflow-ai/cmux"
WORKFLOW = ".github/workflows/nightly.yml"
APP = "cmux.app"
MAIN = APP + "/Contents/MacOS/cmux"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def api(path):
    return json.loads(product.output("gh", "api", f"repos/{REPO}/actions/{path}"))


def evidence(source, run, attempt, job, artifact):
    require(re.fullmatch("[0-9a-f]{40}", source) and source == product.output("git", "rev-parse", "HEAD"),
            "approved checkout required")
    build = api(f"runs/{run}/attempts/{attempt}")
    repo = build["repository"]
    branch = build["head_branch"]
    require(repo["full_name"] == REPO and build["head_repository"]["id"] == repo["id"]
            and build["id"] == run and build["run_attempt"] == attempt
            and build["event"] == "workflow_dispatch" and build["path"] == WORKFLOW
            and build["head_sha"] == source and build["conclusion"] == "success"
            and (branch == "nightly-next" or branch.startswith("rc/")), "producer run")
    task = api(f"jobs/{job}")
    require(task["id"] == job and task["run_id"] == run and task["run_attempt"] == attempt
            and task["head_sha"] == source and task["name"] == "build-nightly-app"
            and task["conclusion"] == "success"
            and any(s["name"] == "Retain unsigned compiled product for Stable"
                    and s["conclusion"] == "success" for s in task["steps"]), "producer job")
    item = api(f"artifacts/{artifact}")
    origin = item["workflow_run"]
    require(item["id"] == artifact and item["expired"] is False
            and item["name"] == f"cmux-compiled-v1-{run}-{attempt}"
            and origin["id"] == run and origin["repository_id"] == repo["id"]
            and origin["head_repository_id"] == repo["id"] and origin["head_sha"] == source
            and re.fullmatch("sha256:[0-9a-f]{64}", item["digest"]), "producer artifact")
    ref = "refs/heads/" + branch
    return dict(repository=REPO, repository_id=str(repo["id"]), ref=ref, event_name="workflow_dispatch",
                workflow_ref=f"{REPO}/{WORKFLOW}@{ref}", workflow_sha=source, run_id=str(run),
                run_attempt=str(attempt), job="build-nightly-app"), item["digest"]


def compare_bundle(archive, app, executable_hash):
    # Read the candidate as data. Only paths from the local reference are opened.
    pending = {APP + "/" + str(path.relative_to(app)): path for path in app.rglob("*")}
    pending[APP] = app
    require(MAIN in pending and not pending[MAIN].is_symlink() and pending[MAIN].is_file()
            and product.digest(pending[MAIN]) == executable_hash, "main executable")
    count = len(pending)
    with tarfile.open(archive, "r|") as bundle:
        for entry in bundle:
            path = pending.pop(entry.name, None)
            require(path is not None, f"unexpected or duplicate member {entry.name}")
            local = path.lstat()
            require(entry.mode == stat.S_IMODE(local.st_mode), f"mode {entry.name}")
            if stat.S_ISDIR(local.st_mode):
                require(entry.isdir(), entry.name)
            elif stat.S_ISLNK(local.st_mode):
                require(entry.issym() and entry.linkname == os.readlink(path), entry.name)
            else:
                require(stat.S_ISREG(local.st_mode) and entry.isfile() and entry.size == local.st_size,
                        f"type or size {entry.name}")
                with bundle.extractfile(entry) as src:
                    digest = hashlib.sha256()
                    for chunk in iter(lambda: src.read(1024 * 1024), b""):
                        digest.update(chunk)
                require(digest.hexdigest() == product.digest(path), f"bytes {entry.name}")
    require(not pending, f"missing {next(iter(pending), '')}")
    return count


def compare(package, producer, digest, app, archs):
    require("sha256:" + product.digest(package) == digest, "Actions digest")
    with zipfile.ZipFile(package) as z, tempfile.TemporaryDirectory() as tmp:
        require(sorted(z.namelist()) == ["cmux.app.tar", "manifest.json"], "artifact members")
        receipt = json.loads(z.read("manifest.json"))
        track = "rc" if producer["ref"].startswith("refs/heads/rc/") else "nightly-next"
        expected = dict(source_sha=producer["workflow_sha"], source_tree=product.output("git", "rev-parse", "HEAD^{tree}"),
                        architectures=archs.split(), toolchain=product.toolchain(),
                        compile={**product.compile_spec(archs), "overlay": product.source_inputs()})
        key = hashlib.sha256(json.dumps(expected, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
        require(receipt["schema"] == 1 and receipt["producer"] == producer and receipt["track"] == track
                and receipt["compile_sha256"] == key and all(receipt[k] == v for k, v in expected.items()),
                "compile inputs or producer")
        require(sorted(product.output("lipo", "-archs", app / "Contents/MacOS/cmux").split()) == archs.split(),
                "reference slices")
        archive = Path(tmp) / "cmux.app.tar"
        with z.open(archive.name) as src, archive.open("wb") as dst:
            shutil.copyfileobj(src, dst, 1024 * 1024)
        require(receipt["archive"] == dict(name=archive.name, size=archive.stat().st_size,
                                           sha256=product.digest(archive)), "archive digest")
        return compare_bundle(archive, app, receipt["executable_sha256"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for field in ("run", "attempt", "job", "artifact"):
        parser.add_argument("--" + field, type=int, required=True)
    parser.add_argument("--source", required=True)
    parser.add_argument("--archs", choices=("arm64", "arm64 x86_64"), required=True)
    args = parser.parse_args()
    producer, digest = evidence(args.source, args.run, args.attempt, args.job, args.artifact)
    with tempfile.TemporaryDirectory() as tmp:
        package = Path(tmp) / "product.zip"
        with package.open("wb") as dst:
            subprocess.run(["gh", "api", f"repos/{REPO}/actions/artifacts/{args.artifact}/zip"],
                           stdout=dst, check=True)
        app = Path("build-universal/Build/Products/Release/cmux.app")
        print(json.dumps(dict(producer=producer, digest=digest,
                              matched_entries=compare(package, producer, digest, app, args.archs))))
