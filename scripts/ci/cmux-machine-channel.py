#!/usr/bin/env python3
"""Make the payload of the Cloud machine channel or of a Linux release file, both signed by CI.

Cloud machines update their cmux-tui and cmux-tui-hook from this channel by themselves
(`cmux host update`, cmux-tui/crates/cmux-host/src/updater). CI points it at every
feat-cmux-next push whose commit-addressed cmux-tui build is published and read back
(point-machine-channel in .github/workflows/cmux-tui-artifacts.yml).

The payload names, per Linux target, each binary's immutable URL, sha256 and size. The
sha256 comes from the commit's published manifest (--manifest), or, before the manifest is
published, from this run's own build of the binary (--binaries-dir: point-machine-channel-early
uploads the Linux binaries ahead of publish). Either way it is checked again here against a
download of every binary from its URL, which also gives its size. With --machine-path the URLs are
the commit's machine copy, cmux-tui/<commit>/machine/<name>-<target>: the Cloud machine channel's
thin-LTO build, which the early job uploads there (scripts/ci/cmux-machine-linux-bytes.sh) so it
never stands in for the shipped fat cmux-tui/<commit>/<name>-<target>. The updater accepts exactly
these two URLs for the payload's commit (cmux-tui/crates/cmux-host/src/updater/channel.rs):

  {"schema": 1, "purpose": "cmux-cloud-machine-update", "channel": "cloud-machine",
   "key": "<sha256 over the binaries>", "commit": "<sha>", "committed_at": T,
   "published_at": T, "expires_at": T,
   "targets": {"x86_64-unknown-linux-musl": {"cmux-tui": {"url", "sha256", "size"},
                                              "cmux-tui-hook": {...}}, ...}}

scripts/cmux-next/web-ota-pointer.py signs, verifies and orders it: the same envelope and
ed25519 key as the web update pointers. The machine checks `purpose` and `channel`, and the
app's web updater refuses any channel but its own, so neither file stands in for the other.

With --purpose linux-release it makes the payload of the Linux release files instead
(cmuxterm-hq docs/design/linux-signed-packages.md): cmux-tui/<commit>/release.json, written once,
and the channel pointer cmux-tui/channels/linux-<channel>.json, both the same signed payload
(scripts/ci/cmux-machine-channel-point.sh). It names every Linux file an installer fetches for every
target the build publishes (musl, and the glibc-named copies of the same binaries; LINUX_RELEASE_NAMES),
`sequence`, the publish order (the publish time as UTC YYYYMMDDHHMMSS, raised to --min-sequence, one more
than the channel's current sequence, when the clock would not exceed it), and a version that sorts by it:

  {"schema": 1, "purpose": "cmux-linux-release", "channel": "feat-cmux-next",
   "version": "<cmux-tui Cargo version>+<sequence>.<commit[:12]>", "sequence": 20261122110500,
   "commit": "<sha>", "committed_at": T, "published_at": T, "expires_at": T,
   "targets": {"x86_64-unknown-linux-gnu": {"cmux-tui": {"url", "sha256", "size"},
                                             "cmux-tui-hook": {...}, "cmux-tui-acpmux": {...},
                                             "cmux-tui-app-host": {...}}, ...}}

With --purpose mac-live it makes the Mac live update file instead (cmuxterm-hq
docs/design/nightly-live-updates.md): cmux-tui/<commit>/mac-live.json, written once, which `cmux app try`
reads, and cmux-tui/channels/mac-live.json, forward only. It names the commit's aarch64-apple-darwin daemon
binaries the app's bin/ holds (cmux-tui and its companions, from the commit's manifest, each downloaded and
checked like the Cloud machine channel's) and `live_from`, every app commit that can take them live
(`hot-apply.py live-from`, --live-from), and `daemon_from`, the wider list of app commits that can run
them beside their own Swift (the daemon ABI floor only), which the nightly-live channel follows:

  {"schema": 1, "purpose": "cmux-mac-live-update", "channel": "nightly-live", "commit": "<sha>",
   "committed_at": T, "published_at": T, "expires_at": T, "live_from": ["<sha>", "<parent>", ...],
   "daemon_from": ["<sha>", "<parent>", ..., "<grandparent>", ...],
   "targets": {"aarch64-apple-darwin": {"cmux-tui": {"url", "sha256", "size"},
                                        "cmux-tui-app-host": {...}, ...}}}

With --purpose mac-live --machine-path the payload names cmux-tui/<commit>/machine/<name>-aarch64-apple-darwin,
the other url every `cmux app try` takes (cmux-host updater::channel::allowed_urls): a PR try build
(cmux-tui-artifacts.yml publish-try-mac-live, inputs.mac_live_only) builds only the darwin leg and writes no
commit manifest, so its files never take the names a full build of the same commit publishes.
try-upload puts those files there (write-once; a file already there is kept and its bytes named) and writes
the manifest of what it put, {"commit", "binaries"}, for --manifest.

With --screen-sharing-helper F (mac-live only; F is the helper record of the commit's helper source key,
scripts/ci/screen_sharing_helper_release.py) it also names the NIGHTLY's signed Screen Sharing helper, the zip
cmux-tui/<commit>/cmux-screen-sharing-helper-aarch64-apple-darwin.zip, downloaded and checked like the binaries,
under a NEW top-level key, never inside `targets` (a new name there makes every older `cmux app try` refuse
the file; a new top-level key is ignored by it):

   "screen_sharing_helper": {"url", "sha256", "size", "bundle_id", "team", "designated_requirement"}

With --tree-key K the Linux release payload names the tree's copies instead,
https://files.cmux.com/cmux-tui/tree/<K>/<name>-<target> (scripts/ci/publish-cmux-tui-tree.py publishes them,
RELEASE_NAMES), and carries "tree_key": K. It is the payload of cmux-tui/tree/<K>/release.json, which the run that
publishes the tree signs, and of that commit's release.json and the channel pointer, which then names the tree.
The bytes are still checked against this run's own build (--binaries-dir): a tree another run published (other
bytes) is not this run's to sign.

`alias` makes the payload of cmux-tui/<commit>/release.json for a commit that shares a published tree and built
nothing of its own (mark-tree-commits signs it): from the tree's verified release.json (--tree-release), whose
tree_key must be the one the caller computed for the commit (--tree-key), the same channel, tree_key and targets,
this commit and its commit time, and a fresh sequence, version, published_at and expires_at.

With --purpose mac-app it makes the payload of cmux-tui/<commit>/mac-app.json, the full Mac app build `cmux app try`
installs in place with no GitHub token (reload-build.yml publish-mac-app), written once and never a channel pointer.
It names the app zip reload-build made (--zip, its sha256 and size) at its URL (--url, which must be
https://files.cmux.com/cmux-tui/<commit>/mac-app-release.zip) and the run (--run-id). Nothing is downloaded and
no time field is signed, so two signings of one build are the same bytes:

  {"schema": 1, "purpose": "cmux-mac-app-build", "commit": "<sha>", "configuration": "release", "arch": "arm64",
   "app": {"url", "sha256", "size"}, "run_id": "<github run id>"}

`payload --rollout-pct N` (cloud-machine only) signs the build's staged rollout share, `"rollout": {"pct": N}`
(cmuxterm-hq RFD 0224 phase 3): a machine takes the build when its bucket, hash(host id, commit) mod 100, is below N
(cmux-tui/crates/cmux-rollout); without the flag the field is left out and every machine takes it, as before.

`payload --internal-pct N` (with --rollout-pct) adds the internal-first ring, `"rollout": {"pct": C, "rings":
{"internal": {"pct": N}}}`: a host whose /etc/cmux/rollout-ring reads `internal` (our team's machines and fleet
agents, written by the platform at create) gates on N, every other host on C, the customer ring. N is never below C
(a smaller N signs as C). Without the flag there is one ring and every host gates on `rollout.pct`, as before.

`step` is the ring gate between those shares (RFD 0224: "Cloud steps 1 / 10 / 50 / 100, each step only after the
inventory shows no `update-failed` from the step before"): from the channel's verified current file (--current) and
the version inventory of its commit (--inventory, JSON {"commit", "updated", "update_failed"}), it writes the same
build at the next share of ROLLOUT_STEPS, re-signed with a fresh published_at, or holds (exit 3, the reason on
stderr) when the inventory names another commit, shows an `update-failed`, has fewer than --min-updated machines on
the build, or the current share is younger than --min-seconds. web-ota-pointer.py newer takes the wider file of the
same build (widens) and nothing narrower; the kill switch stays `revoked` and `rollback`, never a smaller share.
With the internal ring, `step` widens the internal share along ROLLOUT_STEPS first; the customer share leaves its
place only once the internal one is at 100 with --min-updated internal machines on the build, then steps the same
way, every step held on an `update-failed` in either ring. The inventory may count each ring
(`"rings": {"internal": {"updated", "update_failed"}, "customer": {...}}`); without it the totals stand in for both.

`first-pct` is the fast-head rule: the channel moves on every merge, so a new commit starts at the share its
predecessor reached (never under --first) when the predecessor's inventory shows machines on it and no
`update-failed`, else at --first; the same commit keeps its own share. With the internal ring on, only the internal
share inherits (and not from a one-ring file); the customer share of a new commit starts at --first
(--internal-ring), so customers wait for each build's internal 100%. .github/workflows/cmux-machine-channel.yml
asks it only when vars.CLOUD_MACHINE_FIRST_PCT is set (unset: no rollout field, every machine, as before), and
.github/workflows/cloud-machine-rollout-step.yml runs `step` on a schedule behind the same variable.

An installer holds the channel pointer to expires_at; the per-commit file carries the same field,
but an installer that asks for a version by name does not enforce it.

Usage:
  cmux-machine-channel.py payload (--manifest M | --binaries-dir B [--machine-path]) --commit SHA
      --committed-at T --download-dir D --out P [--purpose linux-release --channel C [--cargo-version V] [--min-sequence N]]
      [--tree-key K] [--purpose mac-live --live-from F [--screen-sharing-helper R] [--machine-path]]
  cmux-machine-channel.py try-upload --binaries-dir B --commit SHA --out M
  cmux-machine-channel.py payload --purpose mac-app --commit SHA --zip APP.ZIP --url URL --run-id ID --out P
  cmux-machine-channel.py step --current F --keys KEYS --inventory J --out P [--min-seconds S] [--min-updated N]
  cmux-machine-channel.py alias --tree-release R --keys KEYS --tree-key K --channel C --commit SHA
      --committed-at T --out P [--min-sequence N]
"""
import argparse
import concurrent.futures
import hashlib
import json
import os
import re
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nightly_version  # noqa: E402
import screen_sharing_helper_release as helper_release  # noqa: E402

SCHEMA = 1
PURPOSE = "cmux-cloud-machine-update"
CHANNEL = "cloud-machine"
FILES = "https://files.cmux.com/cmux-tui"
TARGETS = ("x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl")
NAMES = ("cmux-tui", "cmux-tui-hook")
# A machine refuses a channel file older than this: CI re-signs on every push that builds.
LIFETIME = 30 * 24 * 3600
# The Cloud staged rollout's shares (RFD 0224), in order; `step` moves the channel's build to the next one.
ROLLOUT_STEPS = (1, 10, 50, 100)
# `step` holds a share at least this long, so the inventory has seen the machines it let in.
ROLLOUT_STEP_MIN_SECONDS = 30 * 60
# `step` exit code for a hold: web-ota-pointer.py SKIP, "nothing to publish".
HOLD = 3
ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
POINTER = os.path.join(ROOT, "scripts", "cmux-next", "web-ota-pointer.py")

LINUX_RELEASE_PURPOSE = "cmux-linux-release"
# The channels a Linux release pointer may name (cmux-tui/channels/linux-<channel>.json).
LINUX_RELEASE_CHANNELS = ("stable", "nightly", "feat-cmux-next")
# Every Linux target a cmux-tui build publishes: the musl builds and their glibc-named copies
# (compatibility_target in .github/workflows/cmux-tui-build-package.yml).
LINUX_RELEASE_TARGETS = ("x86_64-unknown-linux-gnu", "aarch64-unknown-linux-gnu",
                         "x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl")
# Every file an installer fetches (cmuxterm-hq docs/design/linux-signed-packages.md section 2): the CLI and
# daemon, the hook, acpmux (machine join installs it as acpmux), the app host, and on the musl targets the
# agent screen detector (cmux-tui-build-package.yml "Stage binary" requires it there; its glibc-named copy
# goes in when the build has it).
LINUX_RELEASE_NAMES = ("cmux-tui", "cmux-tui-hook", "cmux-tui-acpmux", "cmux-tui-app-host",
                       "cmux-tui-agent-screen-detection")
LINUX_RELEASE_MUSL_ONLY = ("cmux-tui-agent-screen-detection",)


MAC_LIVE_PURPOSE = "cmux-mac-live-update"
MAC_LIVE_CHANNEL = "nightly-live"
MAC_LIVE_TARGET = "aarch64-apple-darwin"
# The names `cmux app try` places in the app's bin/ (cmux-tui/crates/cmux-tui/src/cli/app/try_cmd/live.rs FILES);
# it refuses a file naming any other. cmux-tui is required, the rest go in when the build has them.
MAC_LIVE_NAMES = ("cmux-tui", "cmux-tui-app-host", "cmux-tui-cloud-server", "cmux-tui-browser-host",
                  "cmux-tui-host", "cmux-tui-holder", "cmux-tui-agent-screen-detection")
MAC_LIVE_FROM_MAX = 400
# The full Mac app build `cmux app try` installs in place (try_cmd, reload-build.yml publish-mac-app).
MAC_APP_PURPOSE = "cmux-mac-app-build"
MAC_APP_ZIP = "mac-app-release.zip"
# A pull request head's DEV (Debug) try build, made for every push with no request (pr-try-publish.yml); `cmux app
# try N` reads its mac-app-dev.json before mac-app.json. Same purpose and keys, configuration "debug".
MAC_APP_DEV_ZIP = "mac-app-dev.zip"
# The top-level key of the signed Screen Sharing helper (try_cmd/helper.rs KEY).
MAC_LIVE_HELPER_KEY = "screen_sharing_helper"


def fail(message):
    print(f"cmux-machine-channel: {message}", file=sys.stderr)
    sys.exit(1)


_HAS_FILE_DIGEST = hasattr(hashlib, "file_digest")


def sha256_file(path):
    with open(path, "rb") as f:
        if _HAS_FILE_DIGEST:
            return hashlib.file_digest(f, "sha256").hexdigest()
        digest = hashlib.sha256()
        for chunk in iter(lambda: f.read(1 << 20), b""):
            digest.update(chunk)
        return digest.hexdigest()


def expected_sha256(args):
    """The sha256 of each published name, from the manifest or from the binaries in --binaries-dir."""
    if args.manifest:
        manifest = json.load(open(args.manifest))
        if manifest.get("commit") != args.commit:
            fail(f"{args.manifest} is the manifest of {manifest.get('commit')!r}, not {args.commit}")
        return manifest.get("binaries") or {}
    present = []
    for target in args.targets:
        for name in args.names:
            published = f"{name}-{target}"
            path = os.path.join(args.binaries_dir, published)
            if os.path.isfile(path):
                present.append((published, path))
    if len(present) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(present))) as pool:
            digests = list(pool.map(lambda item: sha256_file(item[1]), present))
        return {published: digest for (published, _), digest in zip(present, digests)}
    return {published: sha256_file(path) for published, path in present}


def stamp(seconds):
    """UTC YYYYMMDDHHMMSS as an integer."""
    return int(time.strftime("%Y%m%d%H%M%S", time.gmtime(seconds)))


def release_sequence(now, committed_at, min_sequence):
    """The publish order of a Linux release file: the publish time as YYYYMMDDHHMMSS, raised to
    min_sequence (one more than the channel's current sequence) when the clock would not exceed it.
    Never below the commit time's stamp, which is what a phase-1 file (no `sequence`) is ordered by."""
    return max(stamp(now), stamp(committed_at), min_sequence)


def release_version(cargo_version, commit, sequence):
    """`<cargo version>+<sequence>.<commit[:12]>`: dpkg and rpm compare the part after `+` digit run by
    digit run, so builds sort in publish order and two never tie. Phase 1 put the commit time's stamp
    there, the same 14-digit form, and a publish never precedes its commit: versions keep rising."""
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", cargo_version):
        fail(f"cargo version {cargo_version!r} is not MAJOR.MINOR.PATCH")
    return f"{cargo_version}+{sequence}.{commit[:12]}"


def commit_list(args, key, commits):
    """One of --live-from's lists: the commit first, at most MAC_LIVE_FROM_MAX full shas, each once."""
    if not isinstance(commits, list) or not commits or commits[0] != args.commit:
        fail(f"{args.live_from} {key} does not start at {args.commit}")
    if len(commits) > MAC_LIVE_FROM_MAX or len(set(commits)) != len(commits):
        fail(f"{args.live_from} {key} names {len(commits)} commits (at most {MAC_LIVE_FROM_MAX}, each once)")
    if not all(isinstance(c, str) and re.fullmatch(r"[0-9a-f]{40}", c) for c in commits):
        fail(f"{args.live_from} {key} names something that is not a full commit sha")
    return commits


def live_from(args):
    """--live-from's lists (hot-apply.py live-from's JSON): live_from (whole app) and daemon_from (daemon
    compatibility only, which the nightly-live channel reads). live_from is a prefix of daemon_from; a file
    from an older hot-apply.py without daemon_from signs live_from alone."""
    value = json.load(open(args.live_from))
    if not isinstance(value, dict):
        fail(f"{args.live_from} is not a JSON object")
    commits = commit_list(args, "live_from", value.get("live_from"))
    if "daemon_from" not in value:
        return commits, None
    daemon = commit_list(args, "daemon_from", value.get("daemon_from"))
    if daemon[:len(commits)] != commits:
        fail(f"{args.live_from} live_from is not a prefix of daemon_from")
    return commits, daemon


def mac_live(args):
    """The Mac live update payload of a commit manifest (--manifest only: the darwin build is not this job's)."""
    if not args.manifest or not args.live_from or args.channel or args.cargo_version:
        fail("--purpose mac-live takes --manifest and --live-from only")
    if args.tree_key and not re.fullmatch(r"[0-9a-f]{40}", args.tree_key):
        fail(f"bad tree key {args.tree_key!r}")
    binaries = expected_sha256(args)
    commits, daemon = live_from(args)
    os.makedirs(args.download_dir, exist_ok=True)
    planned = []
    for name in MAC_LIVE_NAMES:
        published = f"{name}-{MAC_LIVE_TARGET}"
        sha = binaries.get(published)
        if sha is None and name != "cmux-tui":
            continue  # a companion this build does not have: `app try` removes the app's, as hot-apply does
        if not re.fullmatch(r"[0-9a-f]{64}", str(sha or "")):
            fail(f"no sha256 for {published} ({args.manifest})")
        url = f"{FILES}/{args.commit}/{'machine/' if args.machine_path else ''}{published}"
        planned.append((name, published, sha, url))

    def _download_verify(item):
        name, published, sha, url = item
        path = os.path.join(args.download_dir, published)
        try:
            subprocess.run(["curl", "-fsS", "--retry", "3", "--max-time", "600", "-o", path, f"{url}?channel=1"],
                           check=True)
            if sha256_file(path) != sha:
                fail(f"{url} does not have the expected sha256 {sha}")
            return name, {"url": url, "sha256": sha, "size": os.path.getsize(path)}
        finally:
            if os.path.exists(path):
                os.remove(path)

    helper_value = None
    total_jobs = len(planned) + (1 if args.screen_sharing_helper else 0)
    if total_jobs > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, total_jobs)) as pool:
            helper_fut = pool.submit(screen_sharing_helper, args) if args.screen_sharing_helper else None
            results = list(pool.map(_download_verify, planned))
            if helper_fut is not None:
                helper_value = helper_fut.result()
    else:
        results = [_download_verify(item) for item in planned]
        if args.screen_sharing_helper:
            helper_value = screen_sharing_helper(args)
    files = {name: info for name, info in results}
    now = int(time.time())
    value = {"schema": SCHEMA, "purpose": MAC_LIVE_PURPOSE, "channel": MAC_LIVE_CHANNEL, "commit": args.commit,
             "committed_at": int(args.committed_at), "published_at": now, "expires_at": now + LIFETIME,
             "live_from": commits, "targets": {MAC_LIVE_TARGET: files}} | ({"daemon_from": daemon} if daemon else {})
    # The commit's cmux-tui tree: a Team-signed app (a NIGHTLY) takes its daemon from the tree's Team-signed
    # set (cmux-tui/tree/<key>/team-signed/, cmux-tui-team-signed.yml), each file bound to the unsigned
    # sha256 named here; the ad-hoc bytes above would leave its Cloud unverified (cmuxterm-hq#11364).
    if args.tree_key:
        value["tree_key"] = args.tree_key
    if helper_value is not None:
        value[MAC_LIVE_HELPER_KEY] = helper_value
    return value


def screen_sharing_helper(args):
    """The signed helper of --screen-sharing-helper's record, as the commit's own copy serves it."""
    try:
        record = helper_release.verify_value(json.load(open(args.screen_sharing_helper)))
    except (helper_release.Refused, ValueError) as error:
        fail(f"{args.screen_sharing_helper}: {error}")
    url = f"{FILES}/{args.commit}/{helper_release.ZIP}"
    path = os.path.join(args.download_dir, helper_release.ZIP)
    subprocess.run(["curl", "-fsS", "--retry", "3", "--max-time", "600", "-o", path, f"{url}?channel=1"],
                   check=True)
    size = os.path.getsize(path)
    if sha256_file(path) != record["sha256"] or size != record["size"]:
        fail(f"{url} is not the helper zip {args.screen_sharing_helper} names")
    os.remove(path)
    return {"url": url, "sha256": record["sha256"], "size": size, "bundle_id": record["bundle_id"],
            "team": record["team"], "designated_requirement": record["designated_requirement"]}


def mac_app(args):
    """The Mac app build payload of --zip: reload-build's app.zip (or with --purpose mac-app-dev, a PR head's DEV try
    build), published at the commit's own URL."""
    dev = args.purpose == "mac-app-dev"
    if not (args.zip and args.url and args.run_id):
        fail(f"--purpose {args.purpose} needs --zip, --url and --run-id")
    if (args.manifest or args.binaries_dir or args.live_from or args.screen_sharing_helper or args.machine_path
            or args.channel or args.cargo_version or args.min_sequence or args.tree_key):
        fail(f"--purpose {args.purpose} takes --commit, --zip, --url, --run-id and --out only")
    if not re.fullmatch(r"[0-9]{1,20}", args.run_id):
        fail(f"bad run id {args.run_id!r}")
    url = f"{FILES}/{args.commit}/{MAC_APP_DEV_ZIP if dev else MAC_APP_ZIP}"
    if args.url != url:
        fail(f"--url must be {url}")
    if not os.path.isfile(args.zip):
        fail(f"{args.zip} is not a file")
    return {"schema": SCHEMA, "purpose": MAC_APP_PURPOSE, "commit": args.commit,
            "configuration": "debug" if dev else "release",
            "arch": "arm64", "app": {"url": url, "sha256": sha256_file(args.zip), "size": os.path.getsize(args.zip)},
            "run_id": args.run_id}


def payload(args):
    if not re.fullmatch(r"[0-9a-f]{40}", args.commit):
        fail(f"bad commit {args.commit!r}")
    if args.purpose in ("mac-app", "mac-app-dev"):
        with open(args.out, "wb") as out:
            out.write(json.dumps(mac_app(args), sort_keys=True, separators=(",", ":")).encode())
        return
    if args.zip or args.url or args.run_id:
        fail("--zip, --url and --run-id are for --purpose mac-app or mac-app-dev")
    if not (args.manifest or args.binaries_dir) or not args.committed_at or not args.download_dir:
        fail("payload needs --manifest or --binaries-dir, --committed-at and --download-dir")
    if args.purpose == "mac-live":
        value = mac_live(args)
        with open(args.out, "wb") as out:
            out.write(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())
        return
    if args.live_from or args.screen_sharing_helper:
        fail("--live-from and --screen-sharing-helper are for --purpose mac-live")
    release = args.purpose == "linux-release"
    if release and args.channel not in LINUX_RELEASE_CHANNELS:
        fail(f"--purpose linux-release needs --channel, one of {', '.join(LINUX_RELEASE_CHANNELS)}")
    if not release and (args.channel or args.cargo_version or args.min_sequence):
        fail("--channel, --cargo-version and --min-sequence are for --purpose linux-release")
    if args.tree_key and not release:
        fail("--tree-key is for --purpose linux-release")
    if args.rollout_pct is not None and (release or not 0 <= args.rollout_pct <= 100):
        fail("--rollout-pct is a share from 0 to 100 of the cloud-machine payload")
    if args.internal_pct is not None and (args.rollout_pct is None or not 0 <= args.internal_pct <= 100):
        fail("--internal-pct is a share from 0 to 100 beside --rollout-pct")
    if args.tree_key and not re.fullmatch(r"[0-9a-f]{40}", args.tree_key):
        fail(f"bad tree key {args.tree_key!r}")
    if release and not args.binaries_dir:
        # Everything in the bucket, the manifest included, is what a bucket writer controls, and publish
        # adopts (and attests) whatever Linux bytes the prefix already serves. Only this run's own build
        # artifacts are outside the bucket: sign only bytes equal to them.
        fail("--purpose linux-release needs --binaries-dir, this run's own build of the binaries; "
             "a checksum from the bucket proves nothing about who built the bytes")
    if args.machine_path and (release or not args.binaries_dir):
        # The machine copy is the Cloud machine channel's own build: never a Linux release, and only
        # this run's build of it names its checksums.
        fail("--machine-path is for the cloud-machine payload of --binaries-dir")
    if args.target and release:
        fail("--target is for the cloud-machine payload: a Linux release names every target")
    if args.target and set(args.target) - set(TARGETS):
        fail(f"--target names {sorted(set(args.target) - set(TARGETS))}, not one of {list(TARGETS)}")
    # --target: a payload of some targets only. point-machine-channel-early points the channel from
    # the x86_64 build alone, and a second point of the same commit adds aarch64
    # (web-ota-pointer.py newer's completes rule).
    args.targets = LINUX_RELEASE_TARGETS if release else tuple(t for t in TARGETS if not args.target or t in args.target)
    args.names = LINUX_RELEASE_NAMES if release else NAMES
    binaries = expected_sha256(args)
    os.makedirs(args.download_dir, exist_ok=True)
    planned = []
    for target in args.targets:
        for name in args.names:
            published = f"{name}-{target}"
            sha = binaries.get(published)
            if sha is None and name in LINUX_RELEASE_MUSL_ONLY and not target.endswith("-musl"):
                continue
            if not re.fullmatch(r"[0-9a-f]{64}", str(sha or "")):
                fail(f"no sha256 for {published} ({args.manifest or args.binaries_dir})")
            if args.tree_key:
                url = f"{FILES}/tree/{args.tree_key}/{published}"
            else:
                url = f"{FILES}/{args.commit}/{'machine/' if args.machine_path else ''}{published}"
            planned.append((target, name, published, sha, url))

    def _download_one(item):
        target, name, published, sha, url = item
        path = os.path.join(args.download_dir, published)
        try:
            subprocess.run(["curl", "-fsS", "--retry", "3", "--max-time", "600", "-o", path, f"{url}?channel=1"],
                           check=True)
            if sha256_file(path) != sha:
                fail(f"{url} does not have the expected sha256 {sha}")
            return target, name, published, sha, {"url": url, "sha256": sha, "size": os.path.getsize(path)}
        finally:
            if os.path.exists(path):
                os.remove(path)

    if len(planned) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(planned))) as pool:
            downloaded = list(pool.map(_download_one, planned))
    else:
        downloaded = [_download_one(item) for item in planned]
    targets = {}
    lines = []
    for target, name, published, sha, entry in downloaded:
        targets.setdefault(target, {})[name] = entry
        lines.append(f"{published}:{sha}")
    now = int(time.time())
    committed_at = int(args.committed_at)
    if release:
        try:
            cargo_version = args.cargo_version or nightly_version.next_base(ROOT)
        except nightly_version.Refused as error:
            fail(str(error))
        sequence = release_sequence(now, committed_at, args.min_sequence or 0)
        value = {
            "schema": SCHEMA, "purpose": LINUX_RELEASE_PURPOSE, "channel": args.channel,
            "version": release_version(cargo_version, args.commit, sequence), "sequence": sequence,
            "commit": args.commit, "committed_at": committed_at,
            "published_at": now, "expires_at": now + LIFETIME, "targets": targets,
        } | ({"tree_key": args.tree_key} if args.tree_key else {})
    else:
        value = {
            "schema": SCHEMA, "purpose": PURPOSE, "channel": CHANNEL,
            "key": hashlib.sha256("\n".join(sorted(lines)).encode()).hexdigest(),
            "commit": args.commit, "committed_at": committed_at,
            "published_at": now, "expires_at": now + LIFETIME, "targets": targets,
        } | ({"rollout": rollout_field(args.rollout_pct, args.internal_pct)} if args.rollout_pct is not None else {})
    with open(args.out, "wb") as out:
        out.write(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())


def alias(args):
    """The payload of cmux-tui/<commit>/release.json for a commit that shares a published tree: the tree's
    verified release.json, retold for this commit. Nothing is downloaded: the tree file's signature covers
    its targets, and the caller computed --tree-key for this commit from the source (cmux_tui_tree_key.py),
    never from an unsigned marker in the bucket."""
    for name, value in (("commit", args.commit), ("tree key", args.tree_key)):
        if not re.fullmatch(r"[0-9a-f]{40}", value):
            fail(f"bad {name} {value!r}")
    if args.channel not in LINUX_RELEASE_CHANNELS:
        fail(f"--channel must be one of {', '.join(LINUX_RELEASE_CHANNELS)}")
    verified = subprocess.run(
        [sys.executable, POINTER, "verify", "--pointer", args.tree_release, "--keys", args.keys,
         "--purpose", LINUX_RELEASE_PURPOSE, "--channel", args.channel, "--allow-expired"],
        capture_output=True, text=True)
    if verified.returncode != 0:
        fail(f"{args.tree_release} does not verify: {verified.stderr.strip()}")
    tree = json.loads(verified.stdout)
    if tree.get("tree_key") != args.tree_key:
        fail(f"{args.tree_release} is the release file of tree {tree.get('tree_key')!r}, not {args.tree_key}")
    now = int(time.time())
    committed_at = int(args.committed_at)
    sequence = release_sequence(now, committed_at, args.min_sequence or 0)
    value = {
        "schema": SCHEMA, "purpose": LINUX_RELEASE_PURPOSE, "channel": args.channel,
        "version": release_version(tree["version"].split("+", 1)[0], args.commit, sequence), "sequence": sequence,
        "commit": args.commit, "committed_at": committed_at, "tree_key": args.tree_key,
        "published_at": now, "expires_at": now + LIFETIME, "targets": tree["targets"],
    }
    with open(args.out, "wb") as out:
        out.write(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())


def rollback(args):
    """The Cloud machine channel payload that moves it back to an earlier, proven build: the proven build's
    verified channel file, retold with committed_at one second past the build it replaces (`--over`, the
    channel's verified current file). The channel and every machine's updater move forward only by
    committed_at (web-ota-pointer.py newer, cmux-host updater decide()), so a plain re-point at the older
    commit would be refused by both. Nothing is downloaded: the proven file's signature covers its targets,
    and the commit and URLs stay the proven build's own (cmux-host updater/channel.rs takes only those)."""
    def verified(path):
        r = subprocess.run([sys.executable, POINTER, "verify", "--pointer", path, "--keys", args.keys,
                            "--purpose", PURPOSE, "--channel", CHANNEL, "--allow-expired"],
                           capture_output=True, text=True)
        if r.returncode != 0:
            fail(f"{path} does not verify: {r.stderr.strip()}")
        return json.loads(r.stdout)
    proven, over = verified(args.proven), verified(args.over)
    if proven["commit"] == over["commit"] or proven.get("key") == over.get("key"):
        fail(f"{args.proven} is the build it would replace ({over['commit'][:12]})")
    now = int(time.time())
    value = proven | {"committed_at": int(over["committed_at"]) + 1, "published_at": now, "expires_at": now + LIFETIME}
    with open(args.out, "wb") as out:
        out.write(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())


def is_share(value):
    return isinstance(value, int) and not isinstance(value, bool) and 0 <= value <= 100


def rollout_pct(value):
    rollout = value.get("rollout")
    pct = rollout.get("pct") if isinstance(rollout, dict) else None
    return pct if is_share(pct) else 100


def internal_pct(value):
    """The internal ring's share (rollout.rings.internal.pct), or None when the file has one ring. Never below the
    customer share: the internal ring is the one that goes first."""
    rollout = value.get("rollout")
    rings = rollout.get("rings") if isinstance(rollout, dict) else None
    internal = rings.get("internal") if isinstance(rings, dict) else None
    pct = internal.get("pct") if isinstance(internal, dict) else None
    return max(pct, rollout_pct(value)) if is_share(pct) else None


def rollout_field(customer, internal):
    return {"pct": customer} | ({"rings": {"internal": {"pct": max(internal, customer)}}} if internal is not None else {})


def is_count(value):
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


def ring_counts(inventory, ring):
    """RING's {"updated", "update_failed"} from the inventory's per-ring counts, else its totals."""
    rings = inventory.get("rings")
    counts = rings.get(ring) if isinstance(rings, dict) else None
    if isinstance(counts, dict) and all(is_count(counts.get(k)) for k in ("updated", "update_failed")):
        return {k: counts[k] for k in ("updated", "update_failed")}
    return {k: inventory.get(k) for k in ("updated", "update_failed")}


def any_ring_failed(inventory):
    rings = inventory.get("rings")
    if not isinstance(rings, dict):
        return 0
    return sum(c.get("update_failed") for c in rings.values()
               if isinstance(c, dict) and is_count(c.get("update_failed")))


def turns_lost(inventory):
    """The turns the commit's swaps cut (cmux-platform census rollout `turns_lost`, from each machine's updater
    `swapped.turns_lost`); 0 when the inventory names none (a census from before the field). A graceful update cuts
    none, so any is held like an update-failed: the build does not widen past the machines it already cut."""
    value = inventory.get("turns_lost")
    return value if is_count(value) else 0


def hold(reason):
    print(f"cmux-machine-channel: step holds: {reason}", file=sys.stderr)
    return HOLD


def step(args):
    """The ring gate's next share of the channel's current build, or a hold (HOLD) and why."""
    r = subprocess.run([sys.executable, POINTER, "verify", "--pointer", args.current, "--keys", args.keys,
                        "--purpose", PURPOSE, "--channel", CHANNEL, "--allow-expired"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        fail(f"{args.current} does not verify: {r.stderr.strip()}")
    current = json.loads(r.stdout)
    pct, internal = rollout_pct(current), internal_pct(current)
    if internal is not None:
        return step_rings(args, current, pct, internal)
    later = [s for s in ROLLOUT_STEPS if s > pct]
    if not later:
        return hold(f"{current['commit'][:12]} is at {pct}%, every machine")
    try:
        with open(args.inventory) as f:
            inventory = json.load(f)
    except (OSError, ValueError) as error:
        return hold(f"no inventory to gate on ({error})")
    counts = {k: inventory.get(k) for k in ("updated", "update_failed")}
    if inventory.get("commit") != current["commit"]:
        return hold(f"the inventory is of {str(inventory.get('commit'))[:12]}, not the channel's {current['commit'][:12]}")
    if not all(isinstance(v, int) and not isinstance(v, bool) and v >= 0 for v in counts.values()):
        return hold(f"the inventory's counts are not counts: {counts}")
    if counts["update_failed"]:
        return hold(f"{counts['update_failed']} update-failed on {current['commit'][:12]} at {pct}%")
    if turns_lost(inventory):
        return hold(f"{turns_lost(inventory)} turns lost to the update to {current['commit'][:12]} at {pct}%")
    if counts["updated"] < args.min_updated:
        return hold(f"{counts['updated']} of the {args.min_updated} machines needed run {current['commit'][:12]} at {pct}%")
    now = int(args.now if args.now is not None else time.time())
    age = now - int(current["published_at"])
    if age < args.min_seconds:
        return hold(f"{pct}% is {age} s old, under {args.min_seconds} s")
    value = current | {"rollout": {"pct": later[0]}, "published_at": now, "expires_at": now + LIFETIME}
    with open(args.out, "wb") as out:
        out.write(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())
    print(f"cmux-machine-channel: step {current['commit'][:12]} {pct}% -> {later[0]}% "
          f"({counts['updated']} updated, 0 update-failed)", file=sys.stderr)
    return 0


def step_rings(args, current, customer, internal):
    """`step` for a file with the internal ring: internal first, customer only after internal is at 100."""
    commit = current["commit"][:12]
    ring, pct = ("internal", internal) if internal < 100 else ("customer", customer)
    later = [s for s in ROLLOUT_STEPS if s > pct]
    if not later:
        return hold(f"{commit} is at {internal}% internal and {customer}% customer, every machine")
    try:
        with open(args.inventory) as f:
            inventory = json.load(f)
    except (OSError, ValueError) as error:
        return hold(f"no inventory to gate on ({error})")
    if inventory.get("commit") != current["commit"]:
        return hold(f"the inventory is of {str(inventory.get('commit'))[:12]}, not the channel's {commit}")
    totals = {k: inventory.get(k) for k in ("updated", "update_failed")}
    if not all(is_count(v) for v in totals.values()):
        return hold(f"the inventory's counts are not counts: {totals}")
    failed = max(totals["update_failed"], any_ring_failed(inventory))
    if failed:
        return hold(f"{failed} update-failed on {commit} at {internal}% internal, {customer}% customer")
    if turns_lost(inventory):
        return hold(f"{turns_lost(inventory)} turns lost to the update to {commit} at {internal}% internal, "
                    f"{customer}% customer")
    # The customer ring leaves 0 on the internal ring's evidence; past 0 it gates on its own machines.
    gate = "internal" if ring == "internal" or customer == 0 else "customer"
    updated = ring_counts(inventory, gate)["updated"]
    if updated < args.min_updated:
        return hold(f"{updated} of the {args.min_updated} {gate} machines needed run {commit} "
                    f"at {internal}% internal, {customer}% customer")
    now = int(args.now if args.now is not None else time.time())
    age = now - int(current["published_at"])
    if age < args.min_seconds:
        return hold(f"{pct}% {ring} is {age} s old, under {args.min_seconds} s")
    internal_next, customer_next = (later[0], customer) if ring == "internal" else (internal, later[0])
    value = current | {"rollout": rollout_field(customer_next, internal_next),
                       "published_at": now, "expires_at": now + LIFETIME}
    with open(args.out, "wb") as out:
        out.write(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())
    print(f"cmux-machine-channel: step {commit} {ring} {pct}% -> {later[0]}% "
          f"({updated} {gate} updated, 0 update-failed)", file=sys.stderr)
    return 0


def first_pct(args):
    """The share a new build of the channel starts at (--rollout-pct), printed on stdout: the fast-head rule.

    The channel moves on every feat-cmux-next merge, often before a share has stood ROLLOUT_STEP_MIN_SECONDS, so a
    build that always started at --first would hold most machines on whatever build last reached 100%. A new
    commit inherits the share its predecessor (the channel's verified current build) reached, never less than
    --first, when the predecessor's inventory shows machines on it and no update-failed: that is the evidence the
    ring gate would have stepped on, and the code between two adjacent merges is the same update path. Without it
    (no current file, an unverified one, an inventory of another commit, any update-failed, fewer than
    --min-updated machines) the build starts at --first. The same commit (point-linux adding aarch64 after
    point-x86_64) keeps its own share, so the wider file is not refused as a narrowing."""
    first = args.first
    if not 0 <= first <= 100:
        fail("--first is a share from 0 to 100")
    pct, why = first, "no current build"
    if args.current and os.path.exists(args.current):
        r = subprocess.run([sys.executable, POINTER, "verify", "--pointer", args.current, "--keys", args.keys,
                            "--purpose", PURPOSE, "--channel", CHANNEL, "--allow-expired"],
                           capture_output=True, text=True)
        if r.returncode != 0:
            why = "the current file does not verify"
        else:
            current = json.loads(r.stdout)
            reached = rollout_pct(current)
            if args.ring == "internal" and internal_pct(current) is not None:
                reached = internal_pct(current)
            inventory = {}
            try:
                with open(args.inventory or "") as f:
                    inventory = json.load(f)
            except (OSError, ValueError):
                pass
            counts = [inventory.get(k) for k in ("updated", "update_failed")]
            counted = all(is_count(v) for v in counts)
            if counted:
                ring = ring_counts(inventory, args.ring)
                counts = [ring["updated"], max(counts[1], any_ring_failed(inventory))]
            if current.get("commit") == args.commit:
                pct, why = reached, "this build's own share"
            elif args.ring == "customer" and args.internal_ring:
                # Internal-first: customers take a build only after the internal ring reached 100% on it (step).
                why = "with the internal ring, customers wait for each build's internal 100%"
            elif args.ring == "internal" and internal_pct(current) is None:
                # A one-ring file's share is no evidence for the internal ring: it starts at its first share.
                why = f"{str(current.get('commit'))[:12]} has no internal ring"
            elif inventory.get("commit") != current.get("commit") or not counted:
                why = f"no inventory of {str(current.get('commit'))[:12]}"
            elif counts[1]:
                why = f"{counts[1]} update-failed on {current['commit'][:12]}"
            elif turns_lost(inventory):
                why = f"{turns_lost(inventory)} turns lost to the update to {current['commit'][:12]}"
            elif counts[0] < args.min_updated:
                why = f"{counts[0]} of the {args.min_updated} machines needed run {current['commit'][:12]}"
            else:
                pct, why = max(first, reached), f"inherited from {current['commit'][:12]} at {reached}%"
    print(f"cmux-machine-channel: first {args.ring} share {pct}% ({why})", file=sys.stderr)
    print(pct)
    return 0


def repoint(args):
    """The payload of another channel's pointer (linux-nightly, linux-stable) at a commit's published
    cmux-tui/<commit>/release.json: its verified build (commit, commit time, tree, targets) re-signed for
    --channel with a sequence above that channel's. The channel follows a build another channel already
    shipped (the NEXT NIGHTLY's commit), so nothing is downloaded and no per-commit file is written."""
    if args.channel not in LINUX_RELEASE_CHANNELS:
        fail(f"--channel must be one of {', '.join(LINUX_RELEASE_CHANNELS)}")
    verified = subprocess.run(
        [sys.executable, POINTER, "verify", "--pointer", args.release, "--keys", args.keys,
         "--purpose", LINUX_RELEASE_PURPOSE, "--allow-expired"],
        capture_output=True, text=True)
    if verified.returncode != 0:
        fail(f"{args.release} does not verify: {verified.stderr.strip()}")
    build = json.loads(verified.stdout)
    if args.commit and build.get("commit") != args.commit:
        fail(f"{args.release} is the release file of {build.get('commit')!r}, not {args.commit}")
    now = int(time.time())
    committed_at = int(build["committed_at"])
    sequence = release_sequence(now, committed_at, args.min_sequence or 0)
    value = {
        "schema": SCHEMA, "purpose": LINUX_RELEASE_PURPOSE, "channel": args.channel,
        "version": release_version(build["version"].split("+", 1)[0], build["commit"], sequence),
        "sequence": sequence, "commit": build["commit"], "committed_at": committed_at,
        "published_at": now, "expires_at": now + LIFETIME, "targets": build["targets"],
    }
    if build.get("tree_key"):
        value["tree_key"] = build["tree_key"]
    with open(args.out, "wb") as out:
        out.write(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())


def try_upload(args):
    """A try build's darwin bin files to cmux-tui/<commit>/machine/, write-once, and the manifest of their bytes."""
    if not re.fullmatch(r"[0-9a-f]{40}", args.commit):
        fail(f"bad commit {args.commit!r}")
    endpoint = os.environ.get("R2_ENDPOINT")
    if not endpoint:
        fail("try-upload needs R2_ENDPOINT and the R2 credentials")
    upload = os.path.join(os.path.dirname(os.path.abspath(__file__)), "upload-r2-object.py")
    planned = []
    for name in MAC_LIVE_NAMES:
        published = f"{name}-{MAC_LIVE_TARGET}"
        path = os.path.join(args.binaries_dir, published)
        if not os.path.isfile(path):
            if name == "cmux-tui":
                fail(f"{args.binaries_dir} has no {published}")
            continue
        planned.append((published, path))

    def _upload_one(item):
        published, path = item
        key = f"cmux-tui/{args.commit}/machine/{published}"
        r2 = [sys.executable, upload, "--endpoint-url", endpoint, "--bucket", "cmux-binaries", "--key", key]
        done = subprocess.run(r2 + ["--file", path, "--write-once", "--conflict-exit-code", "75",
                                    "--cache-control", "public, max-age=31536000, immutable"])
        if done.returncode == 75:
            # Another attempt of this commit wrote it first: name the bytes the prefix serves.
            kept = path + ".kept"
            if subprocess.run(r2 + ["--download-to", kept]).returncode != 0 or not os.path.getsize(kept):
                fail(f"{key} holds other bytes and could not be read")
            os.replace(kept, path)
            print(f"kept the bytes {key} already serves")
        elif done.returncode != 0:
            fail(f"uploading {key} failed (exit {done.returncode})")
        return published, sha256_file(path)

    if len(planned) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(planned))) as pool:
            uploaded = list(pool.map(_upload_one, planned))
    else:
        uploaded = [_upload_one(item) for item in planned]
    binaries = {published: digest for published, digest in uploaded}
    with open(args.out, "w") as out:
        json.dump({"commit": args.commit, "binaries": binaries}, out, indent=2, sort_keys=True)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("payload")
    source = p.add_mutually_exclusive_group()
    source.add_argument("--manifest")
    source.add_argument("--binaries-dir")
    for name in ("--commit", "--out"):
        p.add_argument(name, required=True)
    for name in ("--committed-at", "--download-dir"):
        p.add_argument(name, help="every purpose but mac-app")
    p.add_argument("--purpose", choices=("cloud-machine", "linux-release", "mac-live", "mac-app", "mac-app-dev"), default="cloud-machine")
    p.add_argument("--zip", help="--purpose mac-app: reload-build's app.zip")
    p.add_argument("--url", help="--purpose mac-app: where the zip is published")
    p.add_argument("--run-id", help="--purpose mac-app: the GitHub run that built it")
    p.add_argument("--live-from", help="--purpose mac-live: `hot-apply.py live-from SHA`'s JSON")
    p.add_argument("--screen-sharing-helper",
                   help="--purpose mac-live: the commit's signed helper record (screen_sharing_helper_release.py)")
    p.add_argument("--channel", help="--purpose linux-release: the channel this build publishes to")
    p.add_argument("--cargo-version", help="--purpose linux-release: default cmux-tui/Cargo.toml's version")
    p.add_argument("--min-sequence", type=int, default=0,
                   help="--purpose linux-release: the lowest sequence to sign (the channel's current one + 1)")
    p.add_argument("--target", action="append", choices=TARGETS,
                   help="--purpose cloud-machine: sign only this target (repeat for more); default every target")
    p.add_argument("--machine-path", action="store_true",
                   help="name the commit's machine copy, cmux-tui/<commit>/machine/<name>-<target>")
    p.add_argument("--tree-key", help="--purpose linux-release: name the tree's copies, cmux-tui/tree/<key>/")
    p.add_argument("--rollout-pct", type=int,
                   help="--purpose cloud-machine: sign the staged rollout share (rollout.pct); default every machine")
    p.add_argument("--internal-pct", type=int,
                   help="with --rollout-pct: the internal ring's share (rollout.rings.internal.pct); default one ring")
    tu = sub.add_parser("try-upload", help="a try build's darwin bin files to cmux-tui/<commit>/machine/")
    for name in ("--binaries-dir", "--commit", "--out"):
        tu.add_argument(name, required=True)
    st = sub.add_parser("step", help="the Cloud machine channel's next staged rollout share, gated on the inventory")
    for name in ("--current", "--keys", "--inventory", "--out"):
        st.add_argument(name, required=True)
    st.add_argument("--min-seconds", type=int, default=ROLLOUT_STEP_MIN_SECONDS,
                    help="hold a share at least this long")
    st.add_argument("--min-updated", type=int, default=1,
                    help="machines that must run the build, with no update-failed, before the next share")
    st.add_argument("--now", type=int, help=argparse.SUPPRESS)
    fp = sub.add_parser("first-pct", help="the share a new build starts at: --first, or its predecessor's (fast head)")
    fp.add_argument("--first", type=int, required=True)
    fp.add_argument("--commit", required=True)
    fp.add_argument("--keys", required=True)
    fp.add_argument("--current", help="the channel's current signed file; missing starts at --first")
    fp.add_argument("--inventory", help="the version inventory of the current file's commit")
    fp.add_argument("--min-updated", type=int, default=1)
    fp.add_argument("--internal-ring", action="store_true",
                    help="--ring customer with the internal ring on: a new build starts at --first, never inherited")
    fp.add_argument("--ring", choices=("customer", "internal"), default="customer",
                    help="the ring whose share to inherit (internal: rollout.rings.internal.pct)")
    a = sub.add_parser("alias", help="the release.json payload of a commit that shares a published tree")
    for name in ("--tree-release", "--keys", "--tree-key", "--channel", "--commit", "--committed-at", "--out"):
        a.add_argument(name, required=True)
    a.add_argument("--min-sequence", type=int, default=0,
                   help="the lowest sequence to sign (the channel's current one + 1)")
    r = sub.add_parser("rollback", help="the Cloud machine payload that moves the channel back to a proven build")
    for name in ("--proven", "--over", "--keys", "--out"):
        r.add_argument(name, required=True)
    rp = sub.add_parser("repoint", help="another channel's payload for a commit's published release.json")
    for name in ("--release", "--keys", "--channel", "--out"):
        rp.add_argument(name, required=True)
    rp.add_argument("--commit", help="refuse a release file of any other commit")
    rp.add_argument("--min-sequence", type=int, default=0,
                    help="the lowest sequence to sign (the channel's current one + 1)")
    args = parser.parse_args(argv[1:])
    if args.command == "alias":
        alias(args)
    elif args.command == "rollback":
        rollback(args)
    elif args.command == "repoint":
        repoint(args)
    elif args.command == "step":
        return step(args)
    elif args.command == "first-pct":
        return first_pct(args)
    elif args.command == "try-upload":
        try_upload(args)
    else:
        payload(args)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
