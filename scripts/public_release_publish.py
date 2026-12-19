"""Finalize a private release from verified release.yml receipts on protected main."""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
import zipfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import public_release_feeds as feeds  # noqa: E402
from ci import compose_stable_appcast as composer  # noqa: E402

spec = importlib.util.spec_from_file_location("finalizer", HERE / "ci/finalize-release.py")
finalizer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(finalizer)
publisher = finalizer.publisher
require = feeds.require

REPO = "manaflow-ai/cmux"
REF = "refs/heads/main"
PRODUCER = ".github/workflows/release.yml"
# Reviewed file blobs, never fetched as executable code.
BLOBS = {PRODUCER: "50cb2538fa3fab8a5e78e0d44a660cec37b7d3c4",
         "scripts/cmux-next/appcast-require-arm64.py": "b6bf0af078175b9f1e257ce20780935b4a4e7ebd",
         ".github/scripts/public_release_prepare.py": "a4d2604cd1c071804f9038ab1edb4bf49e106961"}
# #85066 adds a tag-only read step. Keep the original #85039 handoff
# valid for its retention window and require both new files as a pair.
TAG_ROUTE = {**BLOBS, PRODUCER: "c5108e79e7c02dc3ffaffd01ecab71d702f58d2e",
             ".github/scripts/public_release_tag.py": "6209948635e13392515c3290f1cf0aa26fe602ae"}
# Reviewed feat-cmux-next release.yml producers paired with the reviewed #85134
# tag bridge (.github/scripts/public_release_tag.py) and reviewed prepare script.
TAG_BRIDGE_SELECTOR = "c337460cf7ada749617a33b9848f89e56b760ccc"
PREPARE_ZERO_REST = "85a290841d6b6a6f84a2893905b17e6bf506f9a9"
TAG_BRIDGE_PRODUCERS = (
    "29ae5fbb5170f605acc69a6a6d4f844c2a1651e3",  # #85122/#85134/#85150/#85152/#85164
    "d4cea7eaee43d18fca47086ce43df62388dddcc7",  # + #85118/#85231 (live v2.0.0 RC 6a51584a3e72 / b6e2b3602ac9)
    "8cf5a1f19a7907fcd7956e99ec70d72faa2ca632",  # + #85283 (sealed post-notarization checkpoint, 7f60c0338ab0)
    "96cd0d473cde2e88ba41137a8e5dfa4c61a58204",  # + #85229 (pre-#85231)
    "22dc7c5c4c996a0003d33f7f055bb3d187d51815",  # + #85229 (on #85231)
    "96a17ee48c405f3e57fc15398ed6bf7d2b5fa7f9",  # + #85230 (pre-#85231)
    "cb63f4ac9aad2d298bb77ad27dc5331de491644c",  # + #85230 (on #85231)
    "465ff9e948207e6410916125556fedc5d55e660b",  # + #85229 + #85230 (pre-#85231)
    "8fd402bd1303dad3bc71cfbede9cd930277c13a1",  # + #85229 + #85230 (on #85231)
)
ZERO_REST_PREPARE_PRODUCERS = (
    "a78ff4699b0b8cdf2191866290e785563f90b4a2",  # + #85287 (0-REST ls-remote + release App token)
    "8f2d3e1b37d8f68507a9c2755fff860254f43115",  # + #85230/#85287/#85294/#85314/#85303 (d8c8d3de1c6a)
    "7b791678e6c1f2b6b826aa3081252931d9077f23",  # + #85331 (prepare public app permissions before signing, 64c06ac766cf)
    "d59b80b5d5146328fe7b7f45681529e39c156206",  # + #85328 (restore pinned Go before setup-go, d9bd4e27b6de)
)
PREPARE_ONLY_TAG_SELECTOR = "b46ef6dfb19b8a02e7b416dbdacfa903e1483036"  # + #85342 (Prepare ONLY run-name)
PREPARE_ONLY_PRODUCERS = (
    "c4062f711162cfee4e66c1071066a08e8903dc08",  # + #85331/#85348/#85342 (feat-cmux-next b571c7317f09)
)
# Auto-synced reviewed producer tuples from feat-cmux-next (human review required on main).
# sync-reviewed-release-producers:begin
SYNCED_PRODUCERS = {
    'd25cb3ceb28640dfe30d23f0bcc5b0eb90bb9e99': {  # feat-cmux-next b6b6347aa82f: feat(release): extract typed release and publish state machine (RFD 0026) (#85623)
        '.github/workflows/release.yml': 'd25cb3ceb28640dfe30d23f0bcc5b0eb90bb9e99',
        'scripts/cmux-next/appcast-require-arm64.py': 'b6bf0af078175b9f1e257ce20780935b4a4e7ebd',
        '.github/scripts/public_release_prepare.py': '538457772b9af411ff7a55e35d59d23a22497bf1',
        '.github/scripts/public_release_tag.py': 'b88d6a1ebb3c149f936b71802fab204e908b442a',
    },
    '982e0d7a3ed335f2f88a680018b8405b56cd82ff': {  # feat-cmux-next 977fc5868f9a: ci(release): add Linux R2 fast-path and macOS 26 fallback for Ghostty CLI helper (#85719)
        '.github/workflows/release.yml': '982e0d7a3ed335f2f88a680018b8405b56cd82ff',
        'scripts/cmux-next/appcast-require-arm64.py': 'b6bf0af078175b9f1e257ce20780935b4a4e7ebd',
        '.github/scripts/public_release_prepare.py': '538457772b9af411ff7a55e35d59d23a22497bf1',
        '.github/scripts/public_release_tag.py': 'b88d6a1ebb3c149f936b71802fab204e908b442a',
    },
    '0bc4a0264aefeccd45316daa8f15f71404afd848': {  # feat-cmux-next 1dea3ad4c1dd: perf(nightly): restore web bundles from files.cmux.com R2 and variant DMGs from CDN feed before Azur
        '.github/workflows/release.yml': '0bc4a0264aefeccd45316daa8f15f71404afd848',
        'scripts/cmux-next/appcast-require-arm64.py': 'b6bf0af078175b9f1e257ce20780935b4a4e7ebd',
        '.github/scripts/public_release_prepare.py': '538457772b9af411ff7a55e35d59d23a22497bf1',
        '.github/scripts/public_release_tag.py': 'b88d6a1ebb3c149f936b71802fab204e908b442a',
    },
    'd8d668b346d1f3e9006d3da0694f1d2f71b96858': {  # feat-cmux-next 31964c107710: fix(release): propagate manifest-universal.json from TUI preflight to build-sign-notarize (#85784)
        '.github/workflows/release.yml': 'd8d668b346d1f3e9006d3da0694f1d2f71b96858',
        'scripts/cmux-next/appcast-require-arm64.py': 'b6bf0af078175b9f1e257ce20780935b4a4e7ebd',
        '.github/scripts/public_release_prepare.py': '538457772b9af411ff7a55e35d59d23a22497bf1',
        '.github/scripts/public_release_tag.py': 'b88d6a1ebb3c149f936b71802fab204e908b442a',
    },
    'fb96dc64abee7a1d08b6601c8c88b504f6e9ce25': {  # feat-cmux-next ef7679d44890: ci(release): route release Linux control-plane jobs onto deploy pool on attempt 1 (#85811)
        '.github/workflows/release.yml': 'fb96dc64abee7a1d08b6601c8c88b504f6e9ce25',
        'scripts/cmux-next/appcast-require-arm64.py': 'b6bf0af078175b9f1e257ce20780935b4a4e7ebd',
        '.github/scripts/public_release_prepare.py': '538457772b9af411ff7a55e35d59d23a22497bf1',
        '.github/scripts/public_release_tag.py': 'b88d6a1ebb3c149f936b71802fab204e908b442a',
    },
    '13683780ef08a5ef31401c602c97c69723236c03': {  # feat-cmux-next 08ca583d8150: Verify each reused cmux-tui slice against its producer before the release build (#85820)
        '.github/workflows/release.yml': '13683780ef08a5ef31401c602c97c69723236c03',
        'scripts/cmux-next/appcast-require-arm64.py': 'b6bf0af078175b9f1e257ce20780935b4a4e7ebd',
        '.github/scripts/public_release_prepare.py': '538457772b9af411ff7a55e35d59d23a22497bf1',
        '.github/scripts/public_release_tag.py': 'b88d6a1ebb3c149f936b71802fab204e908b442a',
    },
    '1fa2cc3be7acb208a2474befcb57bd3ed15d7506': {  # feat-cmux-next ec088bca3ac2: ci(release): compile universal once, thin 3x, and sign+notarize in parallel (#85826)
        '.github/workflows/release.yml': '1fa2cc3be7acb208a2474befcb57bd3ed15d7506',
        'scripts/cmux-next/appcast-require-arm64.py': 'b6bf0af078175b9f1e257ce20780935b4a4e7ebd',
        '.github/scripts/public_release_prepare.py': '538457772b9af411ff7a55e35d59d23a22497bf1',
        '.github/scripts/public_release_tag.py': 'b88d6a1ebb3c149f936b71802fab204e908b442a',
    },
    '33b2abafe8912cf30c94db6a2275734449483eba': {  # feat-cmux-next f73c0fbe62d7: ci(release): require the universal handoff and retain signer receipts (#86074)
        '.github/workflows/release.yml': '33b2abafe8912cf30c94db6a2275734449483eba',
        'scripts/cmux-next/appcast-require-arm64.py': 'b6bf0af078175b9f1e257ce20780935b4a4e7ebd',
        '.github/scripts/public_release_prepare.py': '9f888c7db353c907253b9e5eaa9b37c3ac1df523',
        '.github/scripts/public_release_tag.py': '8a741b553a6a6e6d757dc4b83c858c221e5cb008',
    },
    '749c95b69d391479b0eeb9530303c52e942b6c75': {  # feat-cmux-next 0c7e1b55378b: ci: unify Release Xcode CompilationCache and size-opt flags across channels (#86868)
        '.github/workflows/release.yml': '749c95b69d391479b0eeb9530303c52e942b6c75',
        'scripts/cmux-next/appcast-require-arm64.py': 'b6bf0af078175b9f1e257ce20780935b4a4e7ebd',
        '.github/scripts/public_release_prepare.py': '9f888c7db353c907253b9e5eaa9b37c3ac1df523',
        '.github/scripts/public_release_tag.py': '8a741b553a6a6e6d757dc4b83c858c221e5cb008',
    },
}
# sync-reviewed-release-producers:end
REVIEWED_PRODUCERS = {
    BLOBS[PRODUCER]: BLOBS,
    TAG_ROUTE[PRODUCER]: TAG_ROUTE,
    **{
        workflow_sha: {
            **BLOBS,
            PRODUCER: workflow_sha,
            ".github/scripts/public_release_tag.py": TAG_BRIDGE_SELECTOR,
        }
        for workflow_sha in TAG_BRIDGE_PRODUCERS
    },
    **{
        workflow_sha: {
            **BLOBS,
            PRODUCER: workflow_sha,
            ".github/scripts/public_release_prepare.py": PREPARE_ZERO_REST,
            ".github/scripts/public_release_tag.py": TAG_BRIDGE_SELECTOR,
        }
        for workflow_sha in ZERO_REST_PREPARE_PRODUCERS
    },
    **{
        workflow_sha: {
            **BLOBS,
            PRODUCER: workflow_sha,
            ".github/scripts/public_release_prepare.py": PREPARE_ZERO_REST,
            ".github/scripts/public_release_tag.py": PREPARE_ONLY_TAG_SELECTOR,
        }
        for workflow_sha in PREPARE_ONLY_PRODUCERS
    },
    **SYNCED_PRODUCERS,
}
DMGS = {"arm64": "cmux-macos-arm64.dmg", "x86_64": "cmux-macos-x86_64.dmg", "universal": "cmux-macos.dmg"}
COMMON = {"cmuxd-remote-" + name for name in ("darwin-arm64", "darwin-amd64", "linux-arm64", "linux-amd64",
          "manifest.json", "checksums.txt", "THIRD_PARTY_LICENSES.txt")} | {
    "com.manaflow.cmux.intune.plist", "com.manaflow.cmux.json", "com.manaflow.cmux.plist",
    "cmux-example.mobileconfig", "ddm-legacy-profile-declaration.json", "managed-preferences.md"}
STEPS = ("Check the intended public tag before signing", "Validate Sparkle build number is monotonic",
         "Verify binary architectures", "Codesign app", "Verify signed app SSH daemon contract", "Notarize app",
         "Gate distribution with syspolicy_check", "Generate Sparkle appcast", "Verify shipped libintl has its source",
         "Upload signed variant bundle", "Record the prepared public release and stage only to the pinned draft")
RECEIPT_STEP = "Retain the prepared public release receipt for "


def dispatch(env, c):
    require(env["GITHUB_REPOSITORY"] == REPO and env["GITHUB_REF"] == REF
            and env["GITHUB_EVENT_NAME"] == "workflow_dispatch" and env["GITHUB_REF_PROTECTED"] == "true"
            and env["GITHUB_WORKFLOW_REF"] == f"{REPO}/.github/workflows/publish-prepared-release.yml@{REF}"
            and env["GITHUB_SHA"] == env["GITHUB_WORKFLOW_SHA"]
            and re.fullmatch("[a-f0-9]{40}", env["GITHUB_SHA"]), "wrong publisher")
    require(set(c) == {"run", "attempt", "tag", "source", "build", "draft", "receipts", "previous"}
            and all(re.fullmatch("[1-9][0-9]{0,18}", c[k]) for k in ("run", "attempt", "build", "draft"))
            and re.fullmatch(r"v[0-9]+(?:\.[0-9]+){2,3}", c["tag"]) and re.fullmatch("[a-f0-9]{40}", c["source"]),
            "wrong release pins")
    require(set(c["receipts"]) in (set(DMGS), {"universal"}),
            "public latest requires a universal archive for Sparkle 2.8.1")
    require(set(c["previous"]) == set(feeds.NAMES)
            and all(re.fullmatch("[a-f0-9]{64}", v) for v in c["previous"].values()), "missing feed pins")


def get(path, out=None):
    command = ["gh", "api", "--method", "GET", f"repos/{REPO}/{path}"]
    app_token = os.environ.get("GH_APP_TOKEN", "")
    fallback_token = os.environ.get("GH_TOKEN", "")
    if app_token and app_token != fallback_token:
        app_env = dict(os.environ, GH_TOKEN=app_token)
        result = subprocess.run(command, stdout=out or subprocess.PIPE, stderr=subprocess.DEVNULL,
                                env=app_env, timeout=150)
        if result.returncode == 0:
            return None if out is not None else json.loads(result.stdout)
        if not fallback_token:
            require(False, f"cannot read {path}")
        if out is not None:
            out.seek(0)
            out.truncate(0)
    result = subprocess.run(command, stdout=out or subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=150)
    require(result.returncode == 0, f"cannot read {path}")
    if out is None:
        return json.loads(result.stdout)


def producer(c, read):
    path = f"actions/runs/{c['run']}/attempts/{c['attempt']}"
    run = read(path)
    require(run["id"] == int(c["run"]) and run["run_attempt"] == int(c["attempt"])
            and run["workflow_id"] == 227907677 and run["event"] == "workflow_dispatch"
            and run["path"] == PRODUCER and run["head_sha"] == c["source"]
            and (run["head_branch"] in ("main", "feat-cmux-next") or run["head_branch"].startswith("rc/"))
            and all(run[k]["id"] == 1144115288 and run[k]["full_name"] == REPO
                    for k in ("repository", "head_repository")), "wrong producer")
    workflow = read(f"contents/{PRODUCER}?ref={c['source']}")["sha"]
    expected = REVIEWED_PRODUCERS.get(workflow, BLOBS)
    for file, blob in expected.items():
        actual = workflow if file == PRODUCER else read(f"contents/{file}?ref={c['source']}")["sha"]
        require(actual == blob, "unreviewed producer")
    page = read(path + "/jobs?per_page=100")
    require(len(page["jobs"]) == page["total_count"] <= 100, "incomplete jobs")
    for arch in c["receipts"]:
        # GitHub may omit the matrix suffix on single-variant jobs. The trusted
        # receipt step itself always names the architecture.
        pattern = r"build-sign-notarize(?:-blacksmith)?(?: \([a-z0-9_, ]+\))?"
        receipt_step = RECEIPT_STEP + arch
        job, = [j for j in page["jobs"] if re.fullmatch(pattern, j["name"]) and j["conclusion"] == "success"
                and any(s["name"] == receipt_step and s["conclusion"] == "success" for s in j["steps"])]
        require(job["run_id"] == run["id"] and job["run_attempt"] == run["run_attempt"]
                and job["head_sha"] == c["source"] and job["status"] == "completed", "wrong signing job")
        required = [*STEPS, receipt_step]
        if arch == ("arm64" if "arm64" in c["receipts"] else "universal"):
            required.append("Attest SSH daemon release assets")
        for step in required:
            require([s["conclusion"] for s in job["steps"] if s["name"] == step] == ["success"], "missing " + step)
    return run["head_branch"]


def artifact(c, branch, name, pin, read, limit):
    require(re.fullmatch("[1-9][0-9]{0,18}", pin["id"]) and re.fullmatch("sha256:[a-f0-9]{64}", pin["digest"]),
            "bad artifact pin")
    data = read("actions/artifacts/" + pin["id"])
    origin = data["workflow_run"]
    require(data["name"] == name and data["id"] == int(pin["id"]) and data["expired"] is False
            and data["digest"] == pin["digest"] and 0 < data["size_in_bytes"] <= limit
            and origin["head_sha"] == c["source"] and origin["id"] == int(c["run"])
            and origin["head_branch"] == branch and origin["repository_id"] == origin["head_repository_id"] == 1144115288,
            "different or expired artifact")
    return data


def download(meta, read, folder):
    archive = folder / f"{meta['id']}.zip"
    with archive.open("xb") as out:
        read(f"actions/artifacts/{meta['id']}/zip", out)
    file = publisher.Asset.read(archive)
    require(file.digest == meta["digest"] and file.size == meta["size_in_bytes"], "ZIP changed")
    return zipfile.ZipFile(archive)


def receipts(c, read, folder):
    branch = producer(c, read)
    records, assets, packages = {}, {}, {}
    for arch, pin in c["receipts"].items():
        meta = artifact(c, branch, f"cmux-release-receipt-{arch}-{c['attempt']}", pin, read, 1024**2)
        with download(meta, read, folder) as z:
            require(z.namelist() == ["release-receipt.json"] and z.infolist()[0].file_size <= 1024**2, "bad receipt")
            record = json.loads(z.read("release-receipt.json"))
        require(all(record[k] == c[k] for k in ("source", "tag", "run", "attempt", "build"))
                and record["draft"] in ("", c["draft"]) and record["arch"] == arch, "wrong candidate")
        require(type(record["verified_at"]) is int and 0 < record["verified_at"] <= time.time()
                and type(record["stage_seconds"]) in (float, int) and 0 <= record["stage_seconds"] < 86400,
                "invalid verification timing")
        package = {"id": record["artifact_id"], "digest": "sha256:" + record["artifact_digest"].removeprefix("sha256:")}
        packages[arch] = artifact(c, branch, "cmux-release-variant-" + arch, package, read, 2 * 1024**3)
        dmg = DMGS[arch]
        names = {dmg}
        if arch == ("arm64" if "arm64" in c["receipts"] else "universal"):
            names |= COMMON
        require(set(record["assets"]) == names, "unexpected assets")
        for name, asset in record["assets"].items():
            require(type(asset["size"]) is int and 0 < asset["size"] <= 2 * 1024**3
                    and re.fullmatch("sha256:[0-9a-f]{64}", asset["digest"]), "wrong asset pin")
            assets[name] = asset
        item, = ET.fromstring(record["feed"]).iter("item")
        enclosure, = item.iter("enclosure")
        requirements = [e.text for e in item.findall(feeds.SPARKLE + "hardwareRequirements")]
        require(requirements == (["arm64"] if arch == "arm64" else []), "wrong hardware requirement")
        require(item.findtext(feeds.SPARKLE + "version") == c["build"]
                and enclosure.get("url") == f"{feeds.RELEASES}download/{c['tag']}/{dmg}"
                and enclosure.get("length") == str(assets[dmg]["size"])
                and enclosure.get(feeds.SPARKLE + "edSignature"), "wrong enclosure")
        records[arch] = record
    manifest, = {r["manifest"] for r in records.values()}
    require(re.fullmatch("[a-f0-9]{64}", manifest), "missing daemon identity")
    return records, packages, assets


def compose(records):
    if set(records) == {"universal"}:
        return dict.fromkeys(feeds.NAMES, records["universal"]["feed"].encode())
    # The producer has already marked the ARM item. Add the requirement only once.
    arm = records["arm64"]["feed"].replace("<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>", "")
    intel = records["x86_64"]["feed"]
    legacy, arm = composer.compose(records["universal"]["feed"], arm, intel)
    return {name: data.encode() for name, data in zip(feeds.NAMES, (arm, intel, legacy))}


def pinned_release(client, c, read):
    release = finalizer.release(client, int(c["draft"]))
    finalizer.check_release(release, int(c["draft"]), c["tag"])
    require(release["target_commitish"] == c["source"], "different draft source")
    # Only an already authorized tag may be finalized. Never create or move one.
    require(read("commits/refs/tags/" + c["tag"])["sha"] == c["source"], "different tag target")
    return release


def latest_identity(read):
    latest = read("releases/latest")
    return latest["id"], latest["tag_name"]


def target(client, c, read):
    release = pinned_release(client, c, read)
    latest_id, latest_tag = latest_identity(read)
    if not release["draft"]:
        require((latest_id, latest_tag) == (release["id"], c["tag"]) and not release["prerelease"],
                "release is no longer latest")
    else:
        def version(tag):
            return tuple(map(int, tag[1:].split(".")))
        require(re.fullmatch(r"v[0-9]+(?:\.[0-9]+){2,3}", latest_tag)
                and version(c["tag"]) > version(latest_tag), "release downgrade")
    return release, (latest_id, latest_tag)


def missing_assets(existing, wanted):
    require(existing.keys() <= wanted.keys(), "unexpected release assets")
    for name, asset in existing.items():
        require(asset["state"] == "uploaded" and asset["digest"] == wanted[name]["digest"]
                and asset["size"] == wanted[name]["size"], "conflicting draft asset " + name)
    return wanted.keys() - existing.keys()


def retain_homebrew_receipt(env, receipt):
    # Only this step's positive output authorizes upload, even if a stale
    # destination cannot be removed or the runner cannot record the output.
    target = Path(env["HOMEBREW_RECEIPT"])
    try:
        target.unlink(missing_ok=True)
        with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
            staged = Path(tmp) / target.name
            staged.write_text(json.dumps(receipt))
            staged.replace(target)
        with open(env["GITHUB_OUTPUT"], "a") as output:
            print("homebrew_ready=true", file=output)
    except OSError as exc:
        print(f"::warning::Release published but Homebrew receipt unavailable: {exc}", file=sys.stderr)


def run(env, c, client, write, read=get):
    dispatch(env, c)
    started, start = time.time(), time.monotonic()
    times = {}
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        records, packages, assets = receipts(c, read, folder)
        data = compose(records)
        for name, xml in data.items():
            (folder / name).write_bytes(xml)
            assets[name] = dict(size=len(xml), digest="sha256:" + hashlib.sha256(xml).hexdigest())
        release, previous_latest = target(client, c, read)
        rid, draft = release["id"], release["draft"]
        ready = max(r["verified_at"] for r in records.values())
        missing = missing_assets(client.assets(rid), assets)
        require(release["draft"] or not missing, "incomplete published release")
        feeds.preflight(data, c["previous"], c["tag"], c["build"])
        checked = time.monotonic()
        times.update(ready_to_publisher_seconds=started-ready, preflight_seconds=checked-start,
                     reused=len(assets)-len(missing), upload_bytes=sum(assets[n]["size"] for n in missing),
                     fallback_packages=[a for a, r in records.items() if missing.intersection(r["assets"])],
                     missing=sorted(missing), preparation_staging={a: r["stage_seconds"] for a, r in records.items()})
        if not write:
            return times
        for arch, meta in packages.items():
            needed = missing.intersection(records[arch]["assets"])
            if not needed:
                continue
            with download(meta, read, folder) as z:
                for name in needed:
                    member, = [i for i in z.infolist() if i.filename in (name, "remote-daemon-assets/" + name)]
                    require(member.file_size == assets[name]["size"], "bad member size")
                    with z.open(member) as src, (folder/name).open("xb") as dst:
                        shutil.copyfileobj(src, dst)
                    require(publisher.Asset.read(folder/name).digest == assets[name]["digest"], "bad member digest")
        loaded = time.monotonic()
        for name in sorted(missing, key=lambda n: (n in data, n)):
            current, latest = target(client, c, read)
            require(current["draft"], "draft already published")
            require(latest == previous_latest, "latest changed while staging")
            client.upload(rid, publisher.Asset.read(folder/name))
        staged = time.monotonic()
        feeds.preflight(data, c["previous"], c["tag"], c["build"])
        current, latest = target(client, c, read)
        require(current["draft"] is draft, "release state changed")
        require(latest == previous_latest, "latest changed while staging")
        require(not missing_assets(client.assets(rid), assets), "incomplete draft")
        if draft:
            # Publishing defaults to Latest. Keep the previous release advertised until
            # the public tag and its DMGs resolve, even if GitHub detaches the draft.
            args = argparse.Namespace(release_id=rid, tag=c["tag"], expect_count=len(assets), expect_asset=list(assets),
                                      name=None, target_commitish=None, body_file=None, generate_notes=False,
                                      prerelease="false", make_latest="false")
            finalizer.publish(client, args)
            feeds.verify_downloads(data, c["tag"], c["build"])
            feeds.preflight(data, c["previous"], c["tag"], c["build"])
            require(not missing_assets(client.assets(rid), assets), "published assets changed")
            published = pinned_release(client, c, read)
            require(not published["draft"] and not published["prerelease"], "release state changed")
            require(latest_identity(read) == previous_latest, "latest changed during publication")
            finalizer.patch(client, rid, {"tag_name": c["tag"], "make_latest": "true"})
        # Check again after the Latest PATCH, including when resuming after a lost response.
        finalizer.verify_published_tag(client, rid, c["tag"], "false")
        finalized = time.monotonic()
        current, _ = target(client, c, read)
        require(not current["draft"], "draft still private")
        require(not missing_assets(client.assets(rid), assets), "published assets changed")
        times.update(feeds.publish(data, c["previous"], c["tag"], c["build"]))
        times.update(fallback_download_seconds=loaded-checked, upload_seconds=staged-loaded,
                     finalize_seconds=finalized-staged, total_seconds=time.monotonic()-start,
                     verified_to_public_seconds=time.time()-ready)
        times["under_five_minutes"] = times["verified_to_public_seconds"] < 300
        if env.get("HOMEBREW_RECEIPT"):
            receipt = dict(mode="publish", run=env["GITHUB_RUN_ID"], attempt=env["GITHUB_RUN_ATTEMPT"],
                           id=rid, tag=c["tag"], source=c["source"], assets=assets)
            retain_homebrew_receipt(env, receipt)
        return times


if __name__ == "__main__":
    result = run(os.environ, json.loads(os.environ["CANDIDATE"]), publisher.client_from_env(REPO),
                 os.environ["MODE"] == "publish")
    print(json.dumps(result, sort_keys=True))
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
        print("### Public release measurements\n\n```json\n" + json.dumps(result, indent=2) + "\n```", file=summary)
