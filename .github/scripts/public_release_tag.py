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
from public_release_prepare import REPO, require  # noqa: E402

FEEDS = ("appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml")
_PREPARED_TITLE_PREFIXES = ("Prepare ONLY (unpublished)", "Prepare public")
TITLE = re.compile(
    r"^(?:"
    r"Prepare ONLY \(unpublished\) (?P<tag_new>v[0-9]+(?:\.[0-9]+){2,3}) draft (?P<draft_new>[1-9][0-9]*) \((?P<mode_new>all|universal)\)"
    r"|Prepare public (?P<tag_old>v[0-9]+(?:\.[0-9]+){2,3}) draft (?P<draft_old>[1-9][0-9]*) (?P<mode_old>all|universal)"
    r")$"
)
WORKFLOW = ".github/workflows/release.yml"
TITLE_ANY = re.compile(
    r"^(?:"
    r"Prepare ONLY \(unpublished\) (?P<tag_new>v[0-9]+(?:\.[0-9]+){2,3}) draft (?P<draft_new>[1-9][0-9]*) \((?P<mode_new>all|split|arm64|x86_64|universal)\)"
    r"|Prepare public (?P<tag_old>v[0-9]+(?:\.[0-9]+){2,3}) draft (?P<draft_old>[1-9][0-9]*) (?P<mode_old>all|split|arm64|x86_64|universal)"
    r")$"
)


def _match_prepared_title(pattern, title):
    match = pattern.fullmatch(title)
    if not match:
        return None
    if match.group("tag_new") is not None:
        return match.group("tag_new"), match.group("draft_new"), match.group("mode_new")
    return match.group("tag_old"), match.group("draft_old"), match.group("mode_old")


def _is_staged_title(title, tag):
    return any(title.startswith(f"{prefix} {tag} draft ") for prefix in _PREPARED_TITLE_PREFIXES)
ALL_VARIANTS = ("arm64", "x86_64", "universal")
DMG_FOR_ARCH = {"arm64": "cmux-macos-arm64.dmg", "x86_64": "cmux-macos-x86_64.dmg", "universal": "cmux-macos.dmg"}


def listing(page, key):
    require(len(page[key]) == page["total_count"] <= 100, "incomplete " + key)
    return page[key]


def _api_error_detail(error):
    """Return captured CLI output without hiding the response body."""
    parts = []
    for value in (getattr(error, "stderr", None), getattr(error, "output", None)):
        if value:
            if isinstance(value, bytes):
                value = value.decode("utf-8", "replace")
            value = value.strip()
            if value and value not in parts:
                parts.append(value)
    return "\n".join(parts)


def _api_status(detail):
    match = re.search(r"\bHTTP\s+(\d{3})\b|\bstatus(?:\s+code)?\s*[:=]\s*(\d{3})\b", detail,
                      flags=re.IGNORECASE)
    return match.group(1) or match.group(2) if match else "unknown"


def _run_gh_api(args, env):
    command = ["gh", "api", *args]
    result = subprocess.run(command, env=env, timeout=30, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        raise subprocess.CalledProcessError(
            result.returncode,
            command,
            output=result.stdout,
            stderr=result.stderr,
        )
    return result.stdout


def _report_api_failure(args, error):
    detail = _api_error_detail(error)
    status = _api_status(detail)
    path = next((arg for arg in args if isinstance(arg, str) and arg.startswith("repos/")), "<unknown>")
    print(f"gh api GET {path} failed: status={status} body={detail or '<empty>'}", file=sys.stderr)


def _gh_api(args, env=None):
    env = os.environ if env is None else env
    app_token = env.get("GH_APP_TOKEN", "")
    fallback_token = env.get("GH_TOKEN", "")
    if app_token and app_token != fallback_token:
        app_env = dict(env, GH_TOKEN=app_token)
        try:
            return _run_gh_api(args, app_env)
        except subprocess.CalledProcessError as error:
            if not fallback_token:
                _report_api_failure(args, error)
                raise
    try:
        return _run_gh_api(args, env)
    except subprocess.CalledProcessError as error:
        _report_api_failure(args, error)
        raise


def get(path):
    return json.loads(_gh_api(["--method", "GET", f"repos/{REPO}/{path}"]))


_DEFAULT_GET = get


def receipt_zip(ident):
    return _gh_api(["--method", "GET", f"repos/{REPO}/actions/artifacts/{ident}/zip"])


def ls_remote_tag(tag):
    out = subprocess.check_output(
        ["git", "ls-remote", f"https://github.com/{REPO}.git", f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}"],
        text=True,
        timeout=30,
    )
    refs = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2 and re.fullmatch("[0-9a-f]{40}", parts[0]):
            refs[parts[1]] = parts[0]
    return refs


def verify_tag_ref(ref, tag, event_after, sha, read, ls_remote=None):
    if ls_remote is not None or read is _DEFAULT_GET:
        remote_refs = (ls_remote or ls_remote_tag)(tag)
        require(isinstance(remote_refs, dict), "cannot read release tags")
        direct = remote_refs.get(ref)
        peeled = remote_refs.get(f"{ref}^{{}}")
        target = peeled or direct
        require(direct == event_after and target == sha, "tag moved")
        return
    current = read("git/ref/tags/" + tag)
    require(
        current["ref"] == ref
        and current["object"]["type"] in ("tag", "commit")
        and current["object"]["sha"] == event_after
        and read("commits/" + ref)["sha"] == sha,
        "tag moved",
    )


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
    parsed = _match_prepared_title(TITLE, run["display_title"])
    require(parsed and run["event"] == "workflow_dispatch" and run["workflow_id"] == 227907677
            and run["path"] == WORKFLOW and run["head_repository"]["id"] == 1144115288
            and (run["head_branch"] in ("main", "feat-cmux-next") or run["head_branch"].startswith("rc/"))
            and re.fullmatch("[0-9a-f]{40}", run["head_sha"]), "unexpected preparation")
    tag, draft, mode = parsed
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


def select(env, event, read=get, download=receipt_zip, ls_remote=None):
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
    verify_tag_ref(ref, tag, event["after"], sha, read, ls_remote=ls_remote)
    page = read(f"actions/workflows/227907677/runs?event=workflow_dispatch&head_sha={sha}&per_page=100")
    staged = [r for r in listing(page, "workflow_runs")
              if _is_staged_title(r["display_title"], tag)]
    if not staged:
        return None
    require(len(staged) == 1 and staged[0]["head_sha"] == sha, "ambiguous or mismatched staging")
    return candidate(staged[0], read, download)




def _verify_draft_release(draft_id, tag, sha, read):
    """Verify the pinned draft matches (id, tag, commit SHA) and index uploaded assets."""
    path = "releases/" + str(draft_id)
    try:
        release = read(path)
    except subprocess.CalledProcessError:
        # _gh_api has already emitted the HTTP status and response body. Keep this
        # context so a missing draft, auth failure, and proxy error are distinct.
        print(f"draft release GET failed for {path}", file=sys.stderr)
        raise
    require(
        release["id"] == int(draft_id)
        and release["draft"] is True
        and release["tag_name"] == tag
        and release["target_commitish"] == sha,
        "draft release does not match version tag and commit",
    )
    uploaded = {}
    for asset in release.get("assets", []):
        if asset.get("state") == "uploaded":
            uploaded[asset["name"]] = (asset.get("size"), asset.get("digest"))
    return uploaded


def _validate_prepared_variant(arch, rid, attempt, sha, tag, draft, jobs, artifacts, download, draft_assets):
    """Verify one prepared variant receipt, package pin, and signed+notarized DMG digest."""
    step = "Retain the prepared public release receipt for " + arch
    matched_jobs = [
        j for j in jobs
        if j.get("conclusion") == "success"
        and any(s.get("name") == step and s.get("conclusion") == "success" for s in j.get("steps", []))
    ]
    if not matched_jobs:
        return None
    require(len(matched_jobs) == 1, "ambiguous signing job for " + arch)
    job = matched_jobs[0]
    require(
        job["run_id"] == rid and job["run_attempt"] == attempt and job["head_sha"] == sha,
        "different signing job",
    )
    receipt_matches = [a for a in artifacts if a["name"] == f"cmux-release-receipt-{arch}-{attempt}"]
    require(len(receipt_matches) == 1, "missing or duplicate receipt for " + arch)
    meta = receipt_matches[0]
    require(
        meta["expired"] is False
        and re.fullmatch("sha256:[0-9a-f]{64}", meta["digest"])
        and type(meta["id"]) is int
        and meta["id"] > 0
        and 0 < meta["size_in_bytes"] <= 1024**2,
        "invalid or expired receipt for " + arch,
    )
    raw = download(meta["id"])
    require(
        len(raw) == meta["size_in_bytes"] and "sha256:" + hashlib.sha256(raw).hexdigest() == meta["digest"],
        "receipt ZIP changed",
    )
    with zipfile.ZipFile(io.BytesIO(raw)) as z:
        require(z.namelist() == ["release-receipt.json"] and z.infolist()[0].file_size <= 1024**2, "bad receipt")
        record = json.loads(z.read("release-receipt.json"))
    expected_pins = dict(run=str(rid), attempt=str(attempt), source=sha, tag=tag, draft=str(draft), arch=arch)
    require(
        all(record.get(k) == v for k, v in expected_pins.items())
        and re.fullmatch("[1-9][0-9]*", str(record.get("build", "")))
        and re.fullmatch("[0-9a-f]{64}", str(record.get("manifest", ""))),
        "different preparation",
    )
    pkg_matches = [a for a in artifacts if a["name"] == "cmux-release-variant-" + arch]
    require(len(pkg_matches) == 1, "missing package artifact for " + arch)
    package = pkg_matches[0]
    require(
        package["expired"] is False
        and str(package["id"]) == record["artifact_id"]
        and package["digest"] == "sha256:" + record["artifact_digest"].removeprefix("sha256:"),
        "different package",
    )
    assets = record.get("assets")
    dmg_name = DMG_FOR_ARCH[arch]
    require(isinstance(assets, dict) and dmg_name in assets, "missing signed DMG in receipt for " + arch)
    for name, info in assets.items():
        require(
            isinstance(info, dict)
            and type(info.get("size")) is int
            and info["size"] > 0
            and re.fullmatch("sha256:[0-9a-f]{64}", str(info.get("digest", ""))),
            "invalid asset fingerprint " + name,
        )
        if draft_assets is not None:
            require(name in draft_assets, "prepared asset missing from pinned draft: " + name)
            d_size, d_digest = draft_assets[name]
            require(d_size == info["size"] and d_digest == info["digest"], "draft asset digest mismatch: " + name)
    return {
        "arch": arch,
        "build": record["build"],
        "manifest": record["manifest"],
        "receipt": {"id": str(meta["id"]), "digest": meta["digest"]},
        "package": {"id": str(package["id"]), "digest": package["digest"]},
        "assets": assets,
    }


def plan_tag_reuse(env, event, read=None, download=None, required_variants=ALL_VARIANTS, ls_remote=None):
    """Evaluate a tag push for full or partial reuse of a verified version-bound prepared candidate.

    Returns a plan dict with:
      - route: 'prepared' (all required variants verified -> skip Mac builds, publish-only),
               'partial'  (verified subset ready -> build only missing thin slice(s)), or
               'build'    (no matching preparation -> normal full release build).
      - prepared_variants / missing_variants: ordered variant lists.
      - candidate: full publish-prepared-release.yml JSON on 'prepared'.
      - packages / draft / build / manifest / run / attempt: verified pins on 'partial'.
    Refuses reuse (raises ValueError) on tag/commit mismatch, tampered draft/DMG digests,
    conflicting daemon manifests, or ambiguous staging runs.
    """
    read = get if read is None else read
    download = receipt_zip if download is None else download
    ref, sha = env["GITHUB_REF"], env["GITHUB_SHA"]
    require(
        env["GITHUB_REPOSITORY"] == REPO
        and env["GITHUB_EVENT_NAME"] == "push"
        and ref == event["ref"]
        and ref.startswith("refs/tags/v")
        and env["GITHUB_WORKFLOW_REF"] == f"{REPO}/{WORKFLOW}@{ref}"
        and re.fullmatch("[a-f0-9]{40}", sha)
        and env["GITHUB_WORKFLOW_SHA"] == sha
        and event["created"] is True
        and event["deleted"] is False
        and event["forced"] is False
        and event["before"] == "0" * 40
        and event["repository"]["id"] == 1144115288,
        "expected a new version tag",
    )
    tag = ref.removeprefix("refs/tags/")
    if not re.fullmatch(r"v[0-9]+(?:\.[0-9]+){2,3}", tag):
        return {"route": "build", "prepared_variants": [], "missing_variants": list(required_variants)}
    require(env["GITHUB_REF_PROTECTED"] == "true", "unprotected version tag")
    verify_tag_ref(ref, tag, event["after"], sha, read, ls_remote=ls_remote)
    page = read(f"actions/workflows/227907677/runs?event=workflow_dispatch&head_sha={sha}&per_page=100")
    all_runs = listing(page, "workflow_runs")
    staged = [r for r in all_runs if _is_staged_title(r["display_title"], tag)]
    if not staged:
        return {"route": "build", "prepared_variants": [], "missing_variants": list(required_variants)}
    require(len(staged) == 1 and staged[0]["head_sha"] == sha, "ambiguous or mismatched staging")
    run = staged[0]
    parsed = _match_prepared_title(TITLE_ANY, run["display_title"])
    require(
        parsed
        and run["event"] == "workflow_dispatch"
        and run["workflow_id"] == 227907677
        and run["path"] == WORKFLOW
        and run["head_repository"]["id"] == 1144115288
        and (run["head_branch"] in ("main", "feat-cmux-next") or run["head_branch"].startswith("rc/"))
        and re.fullmatch("[0-9a-f]{40}", run["head_sha"])
        and run["head_sha"] == sha,
        "unexpected preparation",
    )
    run_tag, draft, mode = parsed
    require(run_tag == tag, "version tag mismatch")
    rid, attempt = run["id"], run["run_attempt"]
    draft_assets = _verify_draft_release(draft, tag, sha, read)
    base = f"actions/runs/{rid}"
    jobs = listing(read(f"{base}/attempts/{attempt}/jobs?per_page=100"), "jobs")
    artifacts = listing(read(f"{base}/artifacts?per_page=100"), "artifacts")

    target_variants = ["universal"] if mode == "universal" else list(required_variants)
    ready = {}
    missing = []
    builds = set()
    manifests = set()
    for arch in target_variants:
        verified = _validate_prepared_variant(arch, rid, attempt, sha, tag, draft, jobs, artifacts, download, draft_assets)
        if verified is None:
            missing.append(arch)
        else:
            ready[arch] = verified
            builds.add(verified["build"])
            manifests.add(verified["manifest"])

    require(len(builds) <= 1, "conflicting prepared build numbers")
    require(len(manifests) <= 1, "different daemon manifests")
    if not ready:
        require(False, "prepared run has no usable verified variants")

    build_num = builds.pop()
    manifest_sha = manifests.pop()
    if not missing:
        cand = {
            "run": str(rid),
            "attempt": str(attempt),
            "source": sha,
            "tag": tag,
            "draft": draft,
            "build": build_num,
            "receipts": {arch: info["receipt"] for arch, info in ready.items()},
            "previous": previous_pins(read),
        }
        return {
            "route": "prepared",
            "tag": tag,
            "source": sha,
            "run": str(rid),
            "attempt": str(attempt),
            "draft": draft,
            "build": build_num,
            "manifest": manifest_sha,
            "prepared_variants": list(ready.keys()),
            "missing_variants": [],
            "candidate": cand,
        }

    return {
        "route": "partial",
        "tag": tag,
        "source": sha,
        "run": str(rid),
        "attempt": str(attempt),
        "draft": draft,
        "build": build_num,
        "manifest": manifest_sha,
        "prepared_variants": list(ready.keys()),
        "missing_variants": missing,
        "packages": {
            arch: {
                "id": info["package"]["id"],
                "digest": info["package"]["digest"],
                "assets": info["assets"],
            }
            for arch, info in ready.items()
        },
    }


def restore_prepared_variants(plan, dest_dir, download=None):
    """Download, verify SHA-256 of ZIP + every signed asset, and unpack prepared variants into dest_dir."""
    download = receipt_zip if download is None else download
    dest = Path(dest_dir)
    dest.mkdir(parents=True, exist_ok=True)
    require(plan.get("route") == "partial" and isinstance(plan.get("packages"), dict), "invalid partial reuse plan")
    restored = []
    for arch, pkg in plan["packages"].items():
        require(arch in DMG_FOR_ARCH, "unsupported prepared variant " + str(arch))
        pkg_id = int(pkg["id"])
        expected_zip_digest = pkg["digest"]
        require(re.fullmatch("sha256:[0-9a-f]{64}", expected_zip_digest), "invalid package digest")
        raw = download(pkg_id)
        require("sha256:" + hashlib.sha256(raw).hexdigest() == expected_zip_digest, "prepared package ZIP digest mismatch")
        assets = pkg["assets"]
        extracted = {}
        with zipfile.ZipFile(io.BytesIO(raw)) as z:
            for member in z.infolist():
                if member.is_dir():
                    continue
                rel = Path(member.filename)
                require(not rel.is_absolute() and ".." not in rel.parts, "unsafe path in prepared package")
                mode = (member.external_attr >> 16) & 0o170000
                require(mode != 0o120000, "symlink in prepared package")
                data = z.read(member.filename)
                target = dest / rel
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(data)
                extracted[rel.name] = (len(data), "sha256:" + hashlib.sha256(data).hexdigest())
        for name, fp in assets.items():
            require(name in extracted, "missing prepared asset " + name)
            got_size, got_digest = extracted[name]
            require(got_size == fp["size"] and got_digest == fp["digest"], "prepared asset digest mismatch " + name)
        restored.append(arch)
    return restored


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--run", type=int)
    parser.add_argument("--attempt", type=int)
    parser.add_argument("--reuse-bridge", action="store_true",
                        help="Evaluate full or partial prepared candidate reuse for a version tag push")
    parser.add_argument("--restore-plan",
                        help="JSON partial reuse plan whose verified prepared variant bundles to unpack")
    parser.add_argument("--dest", type=Path, help="Destination directory for --restore-plan")
    args = parser.parse_args()
    if args.restore_plan is not None:
        require(args.dest is not None, "--dest is required with --restore-plan")
        restored = restore_prepared_variants(json.loads(args.restore_plan), args.dest, download=receipt_zip)
        print("Restored verified prepared variants:", " ".join(restored))
        return
    if args.run is not None or args.attempt is not None:
        require(args.run and args.attempt and min(args.run, args.attempt) > 0, "specify both run and attempt")
        run = get(f"actions/runs/{args.run}/attempts/{args.attempt}")
        require(run["id"] == args.run and run["run_attempt"] == args.attempt, "wrong attempt")
        print(json.dumps(candidate(run, get, receipt_zip), sort_keys=True))
        return
    if args.reuse_bridge:
        plan = plan_tag_reuse(os.environ, json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_bytes()))
        route = plan["route"]
        if route == "prepared":
            with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
                print("### Prepared release held for explicit publication\n\n"
                      "No Mac build or publication ran. Use the [protected main publisher]"
                      "(https://github.com/manaflow-ai/cmux/actions/workflows/publish-prepared-release.yml) "
                      "to check the live draft and publish with these pins.\n\n"
                      "```json\n" + json.dumps(plan["candidate"], sort_keys=True) + "\n```", file=summary)
        elif route == "partial":
            with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
                print(
                    f"### Partial prepared candidate reuse ({plan['tag']})\n\n"
                    f"- Verified prepared variants reused: `{' '.join(plan['prepared_variants'])}`\n"
                    f"- Missing thin slice(s) scheduled to build: `{' '.join(plan['missing_variants'])}`\n",
                    file=summary,
                )
        tag_route = "prepared" if route == "prepared" else "build"
        reuse_mode = "full" if route == "build" else route
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            print(f"route={tag_route}", file=output)
            print(f"reuse_mode={reuse_mode}", file=output)
            print(f"prepared_variants={' '.join(plan['prepared_variants'])}", file=output)
            print(f"missing_variants={' '.join(plan['missing_variants'])}", file=output)
            print(f"prepared_plan={json.dumps(plan, sort_keys=True, separators=(',', ':')) if route == 'partial' else ''}", file=output)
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
