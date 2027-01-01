#!/usr/bin/env python3
"""Take a Cloud machine build back: the payload that puts it on the machine channel's `revoked` list.

`rollback` (scripts/ci/cmux-machine-channel.py) moves the channel to an older build, but a machine that already runs
the bad one waits for that build's rollout share like any other, which starts again near 0. `revoked` does not wait:
a machine on a listed build leaves it for the channel's build at its next check, once no turn runs, whatever the share and even when that build is older (cmux-tui/crates/cmux-host/src/updater/mod.rs decide()).

  revoke  the channel names a good build (--to), lists the bad ones (--bad), and offers the good build to nobody else:
          both rings at 0, so only machines on a listed build move. The file is `held`: until `lift`, neither a new
          build nor the ring gate replaces it (web-ota-pointer.py newer), because the next merge's build would drop
          the list within minutes, often with the same fault still in it.
  lift    the same file without the hold: the next build moves the channel again, from the first share. Never a build
          that was taken back: the file is dated past the newest of them, and `newer` refuses a listed commit or its
          bytes under a later commit, so a heal (cmux-machine-channel.yml) cannot bring one back.

--to is the channel's current build, the proven one (--proven, cloud-machine-proven.json) or any earlier commit with a
signed cmux-tui/<commit>/release.json. Every source is a file CI signed: nothing is taken from the bucket on trust.
The list holds each bad build's commit and the sha256 of its cmux-tui (the shipped copy and the channel's machine/
copy), so a machine whose image brought the build, which records no commit, is found by its bytes. cmux-tui-hook is
left out: it is often the same bytes in good builds.

  ahead   a published build goes on the channel now, past the one still on its way to the customers, with the reason
          in the file. Otherwise a later build waits (web-ota-pointer.py waits_for).

Run by .github/workflows/cloud-machine-take-back.yml; docs/cloud-guest-upgrades.md.
"""
import argparse
import concurrent.futures
import glob
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request

POINTER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "web-ota-pointer.py")
PURPOSE, CHANNEL, RELEASE = "cmux-cloud-machine-update", "cloud-machine", "cmux-linux-release"
FILES = "https://files.cmux.com/cmux-tui"
TARGETS = ("x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl")
NAMES = ("cmux-tui", "cmux-tui-hook")
LIFETIME = 30 * 24 * 3600  # scripts/ci/cmux-machine-channel.py LIFETIME
MAX_REVOKED = 200          # a channel file is at most 64 KiB (updater/channel.rs CHANNEL_MAX_BYTES)
COMMIT = re.compile(r"[0-9a-f]{40}")


def fail(message):
    print(f"cloud-machine-revoke: {message}", file=sys.stderr)
    raise SystemExit(1)


def verified(path, keys, purpose=PURPOSE):
    """The payload of the signed file at PATH, or a refusal."""
    argv = [sys.executable, POINTER, "verify", "--pointer", path, "--keys", keys, "--purpose", purpose, "--allow-expired"]
    if purpose == PURPOSE:
        argv += ["--channel", CHANNEL]
    r = subprocess.run(argv, capture_output=True, text=True)
    if r.returncode != 0:
        fail(f"{path} does not verify: {r.stderr.strip()}")
    return json.loads(r.stdout)


def get(url, path):
    """Download URL to PATH; False when it is not published (404)."""
    try:
        # The CDN refuses Python's default User-Agent with a 403.
        request = urllib.request.Request(f"{url}?revoke={int(time.time())}", headers={"User-Agent": "cmux-ci"})
        with urllib.request.urlopen(request, timeout=600) as answer, open(path, "wb") as out:
            while chunk := answer.read(1 << 20):
                out.write(chunk)
        return True
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return False
        fail(f"{url} answered HTTP {error.code}")


def release_of(commit, args):
    """COMMIT's signed Linux release payload, or None when it published none."""
    path = os.path.join(args.work, f"release-{commit}.json")
    if not get(f"{FILES}/{commit}/release.json", path):
        return None
    value = verified(path, args.keys, RELEASE)
    if value["commit"] != commit:
        fail(f"cmux-tui/{commit}/release.json names {value['commit']}")
    return value


def good_build(args, known):
    """(targets, key) of --to: a channel file's own, else its signed release's bytes at the commit's own URLs."""
    if args.to in known:
        return known[args.to]["targets"], known[args.to]["key"]
    release = release_of(args.to, args)
    if release is None:
        fail(f"{args.to[:12]} has no signed release file: name the channel's build, the proven one or a published commit")
    targets = {}
    for target in TARGETS:
        files = release["targets"].get(target)
        if files:
            targets[target] = {n: {"url": f"{FILES}/{args.to}/{n}-{target}", "sha256": files[n]["sha256"],
                                   "size": files[n]["size"]} for n in NAMES}
    if not targets:
        fail(f"{args.to[:12]} published no Linux machine build")
    lines = sorted(f"{n}-{t}:{b['sha256']}" for t, files in targets.items() for n, b in files.items())
    return targets, hashlib.sha256("\n".join(lines).encode()).hexdigest()


def builds_of(commit, args, known):
    """The sha256 of every cmux-tui a machine may run of COMMIT, and the signed files that name them."""
    found = set()
    if commit in known:
        found |= {files["cmux-tui"]["sha256"] for files in known[commit]["targets"].values()}
    release = release_of(commit, args)
    if release:
        found |= {files["cmux-tui"]["sha256"] for target, files in release["targets"].items() if target in TARGETS}
    for target in TARGETS:
        if commit in known and target in known[commit]["targets"]:
            continue  # the channel file names the machine/ copy already
        path = os.path.join(args.work, "machine-copy")
        if get(f"{FILES}/{commit}/machine/cmux-tui-{target}", path):
            digest = hashlib.sha256()
            with open(path, "rb") as f:
                for chunk in iter(lambda: f.read(1 << 20), b""):
                    digest.update(chunk)
            found.add(digest.hexdigest())
            os.remove(path)
    if not found:
        fail(f"{commit[:12]} published no Linux build: a machine cannot run it")
    return found, [f for f in (known.get(commit), release) if f]


def write(args, value, committed_at):
    """VALUE as the channel's next file, at COMMITTED_AT: the one order the channel and the machines keep. A take-back
    is past every file it takes back, a lift past the take-back, and a build put ahead at its own commit's time."""
    now = int(time.time())
    value |= {"schema": 1, "purpose": PURPOSE, "channel": CHANNEL, "committed_at": committed_at,
              "published_at": now, "expires_at": now + LIFETIME}
    with open(args.out, "wb") as out:
        out.write(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())


def revoke(args):
    for commit in [args.to, *args.bad]:
        if not COMMIT.fullmatch(commit):
            fail(f"{commit!r} is not a full commit")
    if args.to in args.bad:
        fail(f"{args.to[:12]} cannot be both the build to take back and the one to go to")
    current = verified(args.current, args.keys)
    known = {current["commit"]: current}
    if args.proven:
        proven = verified(args.proven, args.keys)
        known.setdefault(proven["commit"], proven)
    if args.to in (current.get("revoked") or []):
        fail(f"{args.to[:12]} is on the list already")
    os.makedirs(args.work, exist_ok=True)
    targets, key = good_build(args, known)
    listed, over = list(current.get("revoked") or []), [current]
    for commit in args.bad:
        found, files = builds_of(commit, args, known)
        listed += [commit, *sorted(found)]
        over += files
    listed = list(dict.fromkeys(listed))
    # The machine refuses a file that lists its own build (updater/channel.rs), for every machine at once.
    own = {b["sha256"] for files in targets.values() for b in files.values()}
    if own & set(listed):
        fail(f"{args.to[:12]} is the same build as one on the list")
    if len(listed) > MAX_REVOKED:
        fail(f"{len(listed)} entries on the list, over {MAX_REVOKED}")
    write(args, {"commit": args.to, "key": key, "targets": targets, "revoked": listed, "held": True,
                 "rollout": {"pct": 0, "rings": {"internal": {"pct": 0}}}}, max(int(o["committed_at"]) for o in over) + 1)
    print(f"the channel goes to {args.to[:12]} for machines on {', '.join(c[:12] for c in args.bad)} only; "
          f"{len(listed)} entries on the list; held until lift")


def images(args):
    """The builds machine images brought that are newer than the one a take-back names and not on its list. A machine
    from such an image keeps its build: a take-back moves only the machines of the builds it lists."""
    with open(args.payload, encoding="utf-8") as f:
        payload = json.load(f)
    os.makedirs(args.work, exist_ok=True)
    release = release_of(payload["commit"], args)
    if release is None:
        fail(f"{payload['commit'][:12]} has no signed release file, so newer images cannot be told from older ones")
    good_at, listed, shipped = release["committed_at"], set(payload["revoked"]), set()
    since = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(good_at))  # an image is rolled after its build's commit
    for path in glob.glob(os.path.join(args.rolls, "*.json")):
        with open(path, encoding="utf-8") as f:
            roll = json.load(f)
        if (roll.get("promotion") or {}).get("result") == "pushed" and roll.get("recorded_at", "") >= since \
                and COMMIT.fullmatch(roll.get("cmux_tui") or ""):
            shipped.add(roll["cmux_tui"])

    def committed_at(commit):
        try:
            value = release_of(commit, args)
        except SystemExit:  # one unreadable file must not hide the others
            value = None
        return value["committed_at"] if value else None
    left = sorted(shipped - listed)
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        times = dict(zip(left, pool.map(committed_at, left)))
    newer = sorted((c for c in left if times[c] is None or times[c] > good_at), key=lambda c: (times[c] or 0, c))
    if not newer:
        print(f"every machine image newer than {payload['commit'][:12]} is on the list")
        return
    print(f"NOT on the list: {len(newer)} newer builds that machine images brought. Machines on them stay where they "
          f"are. If they have the fault too, run this again with them, oldest first:\n\n    -f revoke=\"{' '.join(newer)}\"")
    unread = [c[:12] for c in newer if times[c] is None]
    if unread:
        print(f"\nNo readable release file, so maybe not newer: {', '.join(unread)}")


def ahead(args):
    """A published build put on the channel now, past the one that is still on its way to the customers
    (web-ota-pointer.py waits_for). It starts at the first shares like any other build."""
    if not COMMIT.fullmatch(args.to):
        fail(f"{args.to!r} is not a full commit")
    if not args.reason.strip():
        fail("say why this build goes ahead (--reason)")
    current = verified(args.current, args.keys)
    if current.get("held") is True:
        fail(f"the channel ({current['commit'][:12]}) is held by a take-back; lift that first")
    os.makedirs(args.work, exist_ok=True)
    release = release_of(args.to, args)
    if release is None:
        fail(f"{args.to[:12]} has no signed release file")
    if release["committed_at"] <= current["committed_at"]:
        fail(f"{args.to[:12]} is not newer than the channel's {current['commit'][:12]}; to go back, use revoke")
    targets, key = good_build(args, {})
    write(args, {"commit": args.to, "key": key, "targets": targets, "urgent": args.reason.strip(),
                 "rollout": {"pct": args.first_pct, "rings": {"internal": {"pct": args.internal_pct}}}},
          release["committed_at"])
    print(f"{args.to[:12]} goes ahead of {current['commit'][:12]} at {args.first_pct}% of customers "
          f"(internal {args.internal_pct}%): {args.reason.strip()}")


def lift(args):
    current = verified(args.current, args.keys)
    if current.get("held") is not True:
        fail(f"the channel ({current['commit'][:12]}) is not held")
    write(args, current | {"held": False}, int(current["committed_at"]) + 1)
    print(f"the channel ({current['commit'][:12]}) takes new builds again")


def main(argv):
    p = argparse.ArgumentParser(prog=argv[0])
    sub = p.add_subparsers(dest="command", required=True)
    for name, run in (("revoke", revoke), ("lift", lift), ("ahead", ahead)):
        c = sub.add_parser(name)
        c.set_defaults(run=run)
        for flag in ("--current", "--keys", "--out"):
            c.add_argument(flag, required=True)
        if name == "revoke":
            c.add_argument("--bad", action="append", required=True, help="a build to take back: its full commit")
            c.add_argument("--to", required=True, help="the build its machines go to: a full commit")
            c.add_argument("--proven", help="cloud-machine-proven.json")
            c.add_argument("--work", required=True, help="a scratch directory for downloads")
        if name == "ahead":
            c.add_argument("--to", required=True, help="the build to put on the channel now: a full commit")
            c.add_argument("--reason", required=True)
            c.add_argument("--first-pct", type=int, default=0)
            c.add_argument("--internal-pct", type=int, default=10)
            c.add_argument("--work", required=True, help="a scratch directory for downloads")
    c = sub.add_parser("images")
    c.set_defaults(run=images)
    c.add_argument("--payload", required=True, help="the file `revoke` wrote")
    c.add_argument("--rolls", required=True, help="the rolls/ directory of the cloud-image-rolls branch")
    c.add_argument("--keys", required=True)
    c.add_argument("--work", required=True, help="a scratch directory for downloads")
    args = p.parse_args(argv[1:])
    args.run(args)


if __name__ == "__main__":
    main(sys.argv)
