#!/usr/bin/env python3
"""Cut and publish cmux-next release candidates (docs/cmux-next/release-candidates.md).

A cmux-next release candidate is the production-identity app (com.cmuxterm.app, "cmux.app", the
stable Sparkle key) built by release.yml's dry run from a feat-cmux-next commit, with a build number
above classic stable and every earlier RC, published to the handoff TEST feed:

    https://github.com/manaflow-ai/cmux-next-handoff-test/releases/latest/download/appcast.xml

No shipped build reads that feed. A tester points one classic install at it with
scripts/cmux-next/classic-handoff-rc.sh, or installs the DMG from the release directly.

  plan    [--sha SHA] [--build B]
      Print what `cut` would do: the RC number, build number and source commit. Changes nothing.
  cut     [--sha SHA] [--build B] [--yes]
      1. Fetch feat-cmux-next (or SHA, which must be on feat-cmux-next).
      2. Make one commit on top of it that sets CFBundleVersion in Resources/Info.plist to the build
         number (git plumbing in a temporary index: no working tree is touched). Its message carries
         `[skip ci]`, so the push does not start nightly.yml's classic RC channel or any other push CI.
      3. Push it as rc/cmux-next-rc-<N> (the `rc branches: admin only` ruleset: a repo admin runs this).
      4. Dispatch release.yml on that branch. Off a tag, release.yml is a dry run: it signs, notarizes
         and staples the DMG, signs the appcast with the stable Sparkle key, uploads the artifact
         cmux-release-dry-run, and publishes nothing.
      Prints the run URL and the `publish` command.
  publish --run RUN_ID [--notes TEXT]
      Once the run's signing job is green: download cmux-release-dry-run, check the DMG (build number,
      CMUXCommit, bundle id, Developer ID team, Gatekeeper), point the appcast at the test release
      (classic-handoff-test-feed.py) and create release rc<N>-b<B> in the test repository as Latest,
      with the DMG and appcast.xml. Every classic install switched to the test feed is offered it.
  list
      The RCs published to the test repository, newest first, and the rc/ branches behind them.

Version numbering: RC numbers continue from every earlier rc/cmux-next-*-<N> branch and rc<N>-b<B>
release (the hand-made RCs 7 to 9 were rc/cmux-next-handoff-dry-<N>). The build number is the
largest of: the last RC's build + 1, classic stable's build + 1 (files.cmux.com/stable/appcast.xml),
and the source commit's CURRENT_PROJECT_VERSION. Each RC is therefore an update for every earlier
RC and for classic.
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

REPO = "manaflow-ai/cmux"
TEST_REPO = "manaflow-ai/cmux-next-handoff-test"
SOURCE_BRANCH = "feat-cmux-next"
BRANCH_PREFIX = "rc/cmux-next-rc-"
WORKFLOW = "release.yml"
ARTIFACT = "cmux-release-dry-run"
CLASSIC_STABLE_APPCAST = "https://files.cmux.com/stable/appcast.xml"
TEST_FEED = f"https://github.com/{TEST_REPO}/releases/latest/download/appcast.xml"
BUNDLE_ID = "com.cmuxterm.app"
TEAM_ID = "7WLXT3NR37"
PLIST_PATH = "Resources/Info.plist"
PBXPROJ_PATH = "cmux.xcodeproj/project.pbxproj"
HERE = Path(__file__).resolve().parent

# Every RC branch, hand-made or cut by this tool: rc/cmux-next-handoff-dry-9, rc/cmux-next-dry-1,
# rc/cmux-next-rc-10. Not rc/cmux-next-ios-appstore-100 (an iOS build number, not an RC).
RC_BRANCH = re.compile(r"^rc/cmux-next-(?:rc|dry|handoff-dry)-(\d+)$")
RC_TAG = re.compile(r"^rc(\d+)-b(\d+)$")
PLIST_VERSION = re.compile(r"(<key>CFBundleVersion</key>\s*<string>)([^<]*)(</string>)")
SPARKLE_VERSION = re.compile(r"<sparkle:version>\s*(\d+)\s*</sparkle:version>")
PBX_VERSION = re.compile(r"CURRENT_PROJECT_VERSION = (\d+);")
MESSAGE = re.compile(r"^cmux-next RC (\d+): build (\d+) from feat-cmux-next ([0-9a-f]{40})")


class Refused(Exception):
    pass


# pure logic (tests/test_cmux_next_release_candidate.py) -----------------------------------------

def next_rc_number(branches: list[str], tags: list[str]) -> int:
    seen = [int(m.group(1)) for b in branches if (m := RC_BRANCH.match(b))]
    seen += [int(m.group(1)) for t in tags if (m := RC_TAG.match(t))]
    return max(seen, default=0) + 1


def last_rc_build(tags: list[str]) -> int:
    return max((int(m.group(2)) for t in tags if (m := RC_TAG.match(t))), default=0)


def next_build(last_rc: int, classic_stable: int, project_version: int) -> int:
    return max(last_rc + 1, classic_stable + 1, project_version)


def classic_build(appcast: str) -> int:
    builds = [int(v) for v in SPARKLE_VERSION.findall(appcast)]
    if not builds:
        raise Refused("the classic stable appcast has no sparkle:version")
    return max(builds)


def project_version(pbxproj: str) -> int:
    versions = {int(v) for v in PBX_VERSION.findall(pbxproj)}
    if len(versions) != 1:
        raise Refused(f"expected one CURRENT_PROJECT_VERSION in {PBXPROJ_PATH}, found {sorted(versions)}")
    return versions.pop()


def pin_build(plist: str, build: int) -> str:
    found = PLIST_VERSION.findall(plist)
    if len(found) != 1:
        raise Refused(f"expected one CFBundleVersion in {PLIST_PATH}, found {len(found)}")
    return PLIST_VERSION.sub(lambda m: f"{m.group(1)}{build}{m.group(3)}", plist)


def commit_message(rc: int, build: int, sha: str) -> str:
    return (f"cmux-next RC {rc}: build {build} from feat-cmux-next {sha} [skip ci]\n\n"
            f"Made by scripts/cmux-next/release_candidate.py cut. Only {PLIST_PATH} differs from\n"
            f"{sha}: CFBundleVersion is {build}. See docs/cmux-next/release-candidates.md.\n")


def parse_message(message: str) -> tuple[int, int, str]:
    found = MESSAGE.match(message)
    if not found:
        raise Refused("the run's head commit was not made by release_candidate.py cut")
    return int(found.group(1)), int(found.group(2)), found.group(3)


def release_tag(rc: int, build: int) -> str:
    return f"rc{rc}-b{build}"


# shell helpers ------------------------------------------------------------------------------------

def run(*args: str, env: dict | None = None, input: str | None = None) -> str:
    done = subprocess.run(args, check=False, capture_output=True, text=True, input=input,
                          env={**os.environ, **env} if env else None)
    if done.returncode != 0:
        raise Refused(f"{' '.join(args)} failed ({done.returncode}): {done.stderr.strip() or done.stdout.strip()}")
    return done.stdout


def gh_json(*args: str):
    return json.loads(run("gh", *args) or "null")


def remote_rc_branches() -> list[str]:
    out = run("git", "ls-remote", "--heads", f"https://github.com/{REPO}.git", "refs/heads/rc/cmux-next-*")
    return [line.split("refs/heads/", 1)[1] for line in out.splitlines() if "refs/heads/" in line]


def test_release_tags() -> list[str]:
    return [r["tagName"] for r in gh_json("release", "list", "-R", TEST_REPO, "-L", "200", "--json", "tagName")]


def fetch_classic_build() -> int:
    request = urllib.request.Request(CLASSIC_STABLE_APPCAST, headers={"User-Agent": "cmux-release-candidate/1"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return classic_build(response.read().decode("utf-8"))


def resolve_source(sha: str | None) -> str:
    run("git", "fetch", "--quiet", "origin", SOURCE_BRANCH)
    tip = run("git", "rev-parse", "FETCH_HEAD").strip()
    if not sha:
        return tip
    full = run("git", "rev-parse", "--verify", f"{sha}^{{commit}}").strip()
    if subprocess.run(["git", "merge-base", "--is-ancestor", full, tip]).returncode != 0:
        raise Refused(f"{full} is not on origin/{SOURCE_BRANCH}; an RC is cut only from landed commits")
    return full


def make_plan(sha: str | None, build: int | None) -> dict:
    source = resolve_source(sha)
    tags = test_release_tags()
    rc = next_rc_number(remote_rc_branches(), tags)
    last = last_rc_build(tags)
    classic = fetch_classic_build()
    project = project_version(run("git", "show", f"{source}:{PBXPROJ_PATH}"))
    floor = next_build(last, classic, project)
    if build is not None and build < floor:
        raise Refused(f"build {build} is below {floor} (last RC {last}, classic stable {classic}, "
                      f"CURRENT_PROJECT_VERSION {project}); installs would not take it")
    chosen = build if build is not None else floor
    return {"rc": rc, "build": chosen, "source": source, "branch": f"{BRANCH_PREFIX}{rc}",
            "tag": release_tag(rc, chosen), "last_rc_build": last, "classic_build": classic,
            "project_version": project}


def show_plan(plan: dict) -> None:
    print(f"RC {plan['rc']}: build {plan['build']} from {SOURCE_BRANCH} {plan['source']}")
    print(f"  branch  {plan['branch']}")
    print(f"  release {TEST_REPO} {plan['tag']}")
    print(f"  (last RC build {plan['last_rc_build']}, classic stable build {plan['classic_build']}, "
          f"CURRENT_PROJECT_VERSION {plan['project_version']})")


# commands -----------------------------------------------------------------------------------------

def cmd_plan(args) -> int:
    show_plan(make_plan(args.sha, args.build))
    return 0


def cmd_cut(args) -> int:
    plan = make_plan(args.sha, args.build)
    show_plan(plan)
    if not args.yes:
        if not sys.stdin.isatty():
            raise Refused("pass --yes to cut without a prompt")
        if input("Push the branch and start the release.yml dry run? [y/N] ").strip().lower() != "y":
            print("nothing done")
            return 1

    source, build = plan["source"], plan["build"]
    plist = pin_build(run("git", "show", f"{source}:{PLIST_PATH}"), build)
    blob = run("git", "hash-object", "-w", "--stdin", input=plist).strip()
    with tempfile.TemporaryDirectory() as tmp:
        index = {"GIT_INDEX_FILE": str(Path(tmp) / "index")}
        run("git", "read-tree", source, env=index)
        run("git", "update-index", "--cacheinfo", f"100644,{blob},{PLIST_PATH}", env=index)
        tree = run("git", "write-tree", env=index).strip()
    commit = run("git", "commit-tree", tree, "-p", source,
                 input=commit_message(plan["rc"], build, source)).strip()
    changed = run("git", "diff", "--name-only", source, commit).split()
    if changed != [PLIST_PATH]:
        raise Refused(f"the RC commit changes {changed}, not only {PLIST_PATH}")

    # A new branch only: --force-with-lease against an empty ref refuses an existing one.
    run("git", "push", f"--force-with-lease=refs/heads/{plan['branch']}:", f"https://github.com/{REPO}.git",
        f"{commit}:refs/heads/{plan['branch']}")
    print(f"pushed {commit} as {plan['branch']}")

    started = gh_json("api", "-X", "POST", f"repos/{REPO}/actions/workflows/{WORKFLOW}/dispatches",
                      "-f", f"ref={plan['branch']}", "-F", "return_run_details=true")
    run_id = (started or {}).get("workflow_run_id")
    if not run_id:
        run_id = find_run(plan["branch"])
    print(f"release.yml dry run: https://github.com/{REPO}/actions/runs/{run_id}")
    print(f"when its build-sign-notarize job is green (about an hour): {sys.argv[0]} publish --run {run_id}")
    return 0


def find_run(branch: str) -> int:
    for _ in range(12):
        runs = gh_json("run", "list", "-R", REPO, "-w", WORKFLOW, "-b", branch, "-L", "1", "--json", "databaseId")
        if runs:
            return runs[0]["databaseId"]
        time.sleep(5)
    raise Refused(f"no {WORKFLOW} run showed up for {branch}")


def signing_state(run_id: int) -> tuple[str, dict]:
    """('pending'|'success'|'failure', run). Only the signing job decides: the iOS screenshot job
    may fail a release run without touching the DMG (release.yml generate-ios-screenshots)."""
    info = gh_json("run", "view", str(run_id), "-R", REPO, "--json", "status,headBranch,headSha,workflowName,jobs,url")
    jobs = [j for j in info["jobs"] if j["name"].startswith("build-sign-notarize")]
    if any(j["conclusion"] == "success" for j in jobs):
        return "success", info
    if info["status"] != "completed":
        return "pending", info
    return "failure", info


def verify_dmg(dmg: Path, build: int, built_commit: str) -> str:
    """Check the DMG's app; return its CFBundleShortVersionString."""
    mount = Path(tempfile.mkdtemp())
    run("hdiutil", "attach", str(dmg), "-nobrowse", "-readonly", "-mountpoint", str(mount), "-quiet")
    try:
        app = mount / "cmux.app"
        if not app.is_dir():
            raise Refused("the DMG has no cmux.app")
        with open(app / "Contents/Info.plist", "rb") as handle:
            info = plistlib.load(handle)
        checks = {
            "CFBundleIdentifier": (info.get("CFBundleIdentifier"), BUNDLE_ID),
            "CFBundleVersion": (info.get("CFBundleVersion"), str(build)),
        }
        for key, (have, want) in checks.items():
            if have != want:
                raise Refused(f"{key} is {have!r}, expected {want!r}")
        commit = str(info.get("CMUXCommit", ""))
        # CMUXCommit is the commit release.yml built: the RC commit (the run's head), one above the source.
        if not re.fullmatch(r"[0-9a-f]{7,40}", commit) or not built_commit.startswith(commit):
            raise Refused(f"CMUXCommit is {commit!r}, not the run's head {built_commit}")
        details = subprocess.run(["codesign", "-dv", str(app)], capture_output=True, text=True).stderr
        if f"TeamIdentifier={TEAM_ID}" not in details:
            raise Refused(f"cmux.app is not signed by team {TEAM_ID}")
        run("codesign", "--verify", "--deep", "--strict", str(app))
        run("spctl", "--assess", "--type", "execute", str(app))
        return str(info.get("CFBundleShortVersionString", "?"))
    finally:
        subprocess.run(["hdiutil", "detach", str(mount), "-quiet"], check=False)
        shutil.rmtree(mount, ignore_errors=True)


def cmd_publish(args) -> int:
    if sys.platform != "darwin":
        raise Refused("publish checks the DMG with hdiutil, codesign and spctl: run it on a Mac")
    state, info = signing_state(args.run)
    if info["workflowName"] != "Release macOS app" or not info["headBranch"].startswith(BRANCH_PREFIX):
        raise Refused(f"run {args.run} is not a release.yml run on an {BRANCH_PREFIX}<N> branch")
    if state == "pending":
        raise Refused(f"the signing job of {info['url']} has not finished; run publish again once it is green")
    if state != "success":
        raise Refused(f"the signing job of {info['url']} failed; rerun its failed jobs, or cut a new RC")

    message = gh_json("api", f"repos/{REPO}/commits/{info['headSha']}", "--jq", "{m: .commit.message}")["m"]
    rc, build, source = parse_message(message)
    if info["headBranch"] != f"{BRANCH_PREFIX}{rc}":
        raise Refused(f"branch {info['headBranch']} does not match RC {rc}")
    tag = release_tag(rc, build)
    if tag in test_release_tags():
        raise Refused(f"{TEST_REPO} already has {tag}")

    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        run("gh", "run", "download", str(args.run), "-R", REPO, "-n", ARTIFACT, "-D", str(work / "dry"))
        dmg = work / "dry/cmux-macos.dmg"
        short = verify_dmg(dmg, build, info["headSha"])
        dmg_url = f"https://github.com/{TEST_REPO}/releases/download/{tag}/cmux-macos.dmg"
        appcast = work / "appcast.xml"
        run(sys.executable, "-I", str(HERE / "classic-handoff-test-feed.py"), "--appcast", str(work / "dry/appcast.xml"),
            "--dmg-url", dmg_url, "--out", str(appcast),
            "--title", f"cmux-next {short} ({build}) release candidate {rc} (TEST FEED)")
        notes = (f"cmux-next {short} build {build}, release candidate {rc}. TEST ONLY: no shipped build reads this feed.\n\n"
                 f"- Source: https://github.com/{REPO}/commit/{source} ({SOURCE_BRANCH})\n"
                 f"- Build: {info['url']} (release.yml dry run on `{info['headBranch']}`)\n"
                 f"- Developer ID {TEAM_ID}, notarized, Gatekeeper accepted. Apple silicon only.\n"
                 f"- Try it: docs/cmux-next/classic-handoff-test.md, or install the DMG.\n")
        if args.notes:
            notes += f"\n{args.notes}\n"
        run("gh", "release", "create", tag, "-R", TEST_REPO, "--target", "main", "--latest",
            "--title", f"cmux-next {short} ({build}) RC {rc}", "--notes", notes, str(dmg), str(appcast))
    print(f"published https://github.com/{TEST_REPO}/releases/tag/{tag}")
    print(f"test feed: {TEST_FEED}")
    return 0


def cmd_list(args) -> int:
    releases = gh_json("release", "list", "-R", TEST_REPO, "-L", "50", "--json", "tagName,name,isLatest,publishedAt")
    for r in releases:
        print(f"{r['tagName']:<12} {r['publishedAt'][:10]}  {r['name']}{'  (Latest)' if r['isLatest'] else ''}")
    branches = sorted(remote_rc_branches(), key=lambda b: int(m.group(1)) if (m := RC_BRANCH.match(b)) else -1)
    print("branches: " + ", ".join(b for b in branches if RC_BRANCH.match(b)))
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("plan", "cut"):
        p = sub.add_parser(name)
        p.add_argument("--sha", help=f"a commit on {SOURCE_BRANCH} (default: its tip)")
        p.add_argument("--build", type=int, help="the build number (default: the smallest that every install takes)")
        if name == "cut":
            p.add_argument("--yes", action="store_true", help="do not ask before pushing")
    p = sub.add_parser("publish")
    p.add_argument("--run", type=int, required=True, help="the release.yml run id `cut` printed")
    p.add_argument("--notes", help="extra release notes (what to test)")
    sub.add_parser("list")
    args = parser.parse_args(argv)
    try:
        return {"plan": cmd_plan, "cut": cmd_cut, "publish": cmd_publish, "list": cmd_list}[args.command](args)
    except Refused as error:
        print(f"release_candidate: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
