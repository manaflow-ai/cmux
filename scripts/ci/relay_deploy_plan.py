#!/usr/bin/env python3
"""What a carrier relay run deploys, and the two rules that keep it safe (.github/workflows/cloudflare-relay.yml).

`plan` prints GitHub output lines (mode, sha, version, staging, production, journeys, migrations_changed).
`guard` runs in a deploy job right before it deploys, so a re-run of an old job is checked again. It fails
closed: a relay whose served commit is unknown at that moment is refused unless the run passed the
relay-migrations approval (the bootstrap of a relay with no /version yet).

Ordering: a deploy (push, or dispatch action=deploy) ships only a commit equal to, or a descendant of,
the commit each target relay serves (its GET /version). A re-run of an older push after a newer deploy
is refused. Only action=rollback may go back, and only to a commit on feat-cmux-next whose relay has
GET /version (an older one could never pass the deploy's check; roll back to its Worker version id).

Migrations: a Durable Object migration cannot be rolled back, so the run waits on relay-migrations
approval when the commit's [[migrations]] differ from what any target relay serves, and also whenever
that cannot be established (a relay reports no commit, or one this checkout lacks). Comparing with the
push's previous commit is not enough: a failed earlier push leaves its migrations unshipped behind it.

Served commits come in as arguments (the workflow reads /version), so the git rules are testable
(tests/test_ci_relay_deploy_plan.py).
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
import tomllib

SHA = re.compile(r"[0-9a-f]{40}")
VERSION_ID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
WRANGLER = "cmux-tui/relays/cloudflare-do/wrangler.toml"
SOURCE = ("cmux-tui/relays/cloudflare-do", "cmux-tui/crates/cmux-remote-protocol")
ROUTING = "cmux-tui/relays/cloudflare-do/src/routing.rs"
# The relay's GET /version route (#38564). A relay built before it cannot pass the deploy's /version check.
VERSION_ROUTE = 'path == "/version"'


class Refused(Exception):
    pass


def git(repo: str, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True)


_ORIG_GIT = git


def _batch_objects(repo: str, specs: list[str]) -> dict[str, tuple[str | None, bytes | None]]:
    """Resolve many git object specs in one `git cat-file --batch` fork -> {spec: (type, bytes) or (None, None)}."""
    unique = [s for s in dict.fromkeys(specs) if s and "\n" not in s and "\r" not in s]
    if not unique or git is not _ORIG_GIT:
        return {}
    proc = subprocess.run(
        ["git", "-C", repo, "cat-file", "--batch"],
        input="".join(f"{s}\n" for s in unique).encode("utf-8"),
        capture_output=True,
    )
    if proc.returncode != 0:
        return {}
    buf = proc.stdout
    pos = 0
    n = len(buf)
    out: dict[str, tuple[str | None, bytes | None]] = {}
    for spec in unique:
        if pos >= n:
            out[spec] = (None, None)
            continue
        nl = buf.find(b"\n", pos)
        if nl < 0:
            out[spec] = (None, None)
            pos = n
            continue
        parts = buf[pos:nl].split(b" ")
        pos = nl + 1
        if len(parts) == 3 and parts[1] in (b"blob", b"tree", b"commit", b"tag") and parts[2].isdigit():
            size = int(parts[2])
            out[spec] = (parts[1].decode("ascii"), buf[pos : pos + size])
            pos += size + 1
        else:
            out[spec] = (None, None)
    return out


def known(repo: str, rev: str) -> bool:
    return bool(SHA.fullmatch(rev or "")) and git(repo, "cat-file", "-e", f"{rev}^{{commit}}").returncode == 0


def ancestor(repo: str, older: str, newer: str) -> bool:
    return git(repo, "merge-base", "--is-ancestor", older, newer).returncode == 0


def _parse_migrations(text: str) -> str:
    return json.dumps(tomllib.loads(text).get("migrations", []), sort_keys=True)


def migrations(repo: str, rev: str) -> str | None:
    shown = git(repo, "show", f"{rev}:{WRANGLER}")
    if shown.returncode != 0:
        return None
    return _parse_migrations(shown.stdout)


def has_version_route(repo: str, rev: str) -> bool:
    shown = git(repo, "show", f"{rev}:{ROUTING}")
    return shown.returncode == 0 and VERSION_ROUTE in shown.stdout


def check_order(repo: str, worker: str, served: str, source: str, bootstrap_approved: bool = False) -> None:
    """A deploy never moves a relay to an older or unrelated commit.

    An unknown served commit (no /version, a failed fetch, a commit this checkout lacks) cannot be ordered,
    so it is refused unless the run carries the relay-migrations approval, which plan requires in that case.
    """
    if not known(repo, served):
        if bootstrap_approved:
            return
        raise Refused(
            f"{worker} reports no commit this checkout knows ({served or 'no /version answer'}), so {source} "
            "cannot be ordered against it; a deploy over an unknown relay needs the run's relay-migrations approval"
        )
    if not ancestor(repo, served, source):
        raise Refused(
            f"{worker} serves {served}, which {source} does not descend from: an older or unrelated source "
            "is refused (a re-run of an old push?); go back only with action=rollback"
        )


def plan(args: argparse.Namespace) -> dict[str, str]:
    repo, tip = args.repo, args.tip
    if args.ref != "refs/heads/feat-cmux-next":
        raise Refused(f"deploys and rollbacks run only from feat-cmux-next, not {args.ref}")
    targets = {"both": ("staging", "production"), "staging": ("staging",), "production": ("production",)}.get(args.target)
    if targets is None:
        raise Refused(f"unknown target {args.target!r}")
    served = {"staging": args.served_staging, "production": args.served_production}
    out = {"mode": "deploy", "sha": tip, "version": "", "journeys": "true", "migrations_changed": "false"}
    rollback = args.event == "workflow_dispatch" and args.action == "rollback"
    # Pre-resolve all candidate commit/blob checks in one `git cat-file --batch` fork.
    batch_specs: list[str] = []
    if rollback and SHA.fullmatch(args.rollback_to):
        batch_specs.extend((f"{args.rollback_to}^{{commit}}", f"{args.rollback_to}:{WRANGLER}", f"{args.rollback_to}:{ROUTING}"))
    elif not rollback:
        batch_specs.append(f"{tip}:{WRANGLER}")
    for rev in served.values():
        if SHA.fullmatch(rev or ""):
            batch_specs.extend((f"{rev}^{{commit}}", f"{rev}:{WRANGLER}"))
    objects = _batch_objects(repo, batch_specs)
    known_cache: dict[str, bool] = {}
    mig_cache: dict[str, str | None] = {}

    def is_known(rev: str) -> bool:
        if rev in known_cache:
            return known_cache[rev]
        if not SHA.fullmatch(rev or ""):
            known_cache[rev] = False
            return False
        spec = f"{rev}^{{commit}}"
        if spec in objects:
            ans = objects[spec][0] == "commit"
        else:
            ans = known(repo, rev)
        known_cache[rev] = ans
        return ans

    def get_migrations(rev: str) -> str | None:
        if rev in mig_cache:
            return mig_cache[rev]
        spec = f"{rev}:{WRANGLER}"
        if spec in objects:
            kind, raw = objects[spec]
            ans = _parse_migrations(raw.decode("utf-8")) if kind == "blob" and raw is not None else None
        else:
            ans = migrations(repo, rev)
        mig_cache[rev] = ans
        return ans

    def get_has_version_route(rev: str) -> bool:
        spec = f"{rev}:{ROUTING}"
        if spec in objects:
            kind, raw = objects[spec]
            return kind == "blob" and raw is not None and VERSION_ROUTE in raw.decode("utf-8", errors="replace")
        return has_version_route(repo, rev)

    if rollback:
        out["journeys"] = "false"
        if SHA.fullmatch(args.rollback_to):
            sha = args.rollback_to
            if not is_known(sha):
                raise Refused(f"commit {sha} is not in this repository")
            if not ancestor(repo, sha, tip):
                raise Refused(f"commit {sha} is not on feat-cmux-next")
            if get_migrations(sha) is None:
                raise Refused(f"commit {sha} has no relay")
            if not get_has_version_route(sha):
                raise Refused(
                    f"the relay at {sha} predates GET /version, so its deploy cannot be verified; roll back to the "
                    "Worker version that served it instead: rollback_to=<version id> (a deploy run's summary, or "
                    "`wrangler deployments list --name <worker>`) with target staging or production"
                )
            out.update(mode="sha", sha=sha)
        elif VERSION_ID.fullmatch(args.rollback_to):
            if args.target == "both":
                raise Refused("a version id names one Worker: pick target staging or production")
            out.update(mode="version", version=args.rollback_to)
        else:
            raise Refused(f"rollback_to must be a Worker version id or a 40-hex commit, got {args.rollback_to!r}")
    elif args.event == "workflow_dispatch" and args.action != "deploy":
        raise Refused(f"unknown action {args.action!r}")
    elif targets == ("production",):
        raise Refused("a deploy reaches production only through staging (target both); roll back with action=rollback")

    if out["mode"] == "deploy":
        known_targets = [env for env in targets if is_known(served[env])]
        if len(known_targets) > 1:
            with ThreadPoolExecutor(max_workers=len(known_targets)) as pool:
                anc_futs = {env: pool.submit(ancestor, repo, served[env], out["sha"]) for env in known_targets}
                for env in known_targets:
                    if not anc_futs[env].result():
                        raise Refused(
                            f"{env} serves {served[env]}, which {out['sha']} does not descend from: an older or unrelated source "
                            "is refused (a re-run of an old push?); go back only with action=rollback"
                        )
        else:
            for env in known_targets:
                if not ancestor(repo, served[env], out["sha"]):
                    raise Refused(
                        f"{env} serves {served[env]}, which {out['sha']} does not descend from: an older or unrelated source "
                        "is refused (a re-run of an old push?); go back only with action=rollback"
                    )
        if args.event == "push" and all(is_known(served[env]) for env in ("staging", "production")):
            unique_revs = list(dict.fromkeys((served["staging"], served["production"])))
            if len(unique_revs) > 1:
                with ThreadPoolExecutor(max_workers=2) as pool:
                    diff_futs = [pool.submit(git, repo, "diff", "--quiet", rev, out["sha"], "--", *SOURCE) for rev in unique_revs]
                    unchanged = all(f.result().returncode == 0 for f in diff_futs)
            else:
                unchanged = git(repo, "diff", "--quiet", unique_revs[0], out["sha"], "--", *SOURCE).returncode == 0
            if unchanged:
                print("both relays already serve this relay source; nothing to deploy", file=sys.stderr)
                out.update(mode="skip", journeys="false")
                targets = ()

    if out["mode"] in ("deploy", "sha") and targets:
        want = get_migrations(out["sha"])
        for env in targets:
            if not is_known(served[env]):
                print(f"relay migrations: {env} reports no known commit; approval required", file=sys.stderr)
                out["migrations_changed"] = "true"
            elif get_migrations(served[env]) != want:
                print(f"relay migrations: differ from {env}'s {served[env]}; approval required", file=sys.stderr)
                out["migrations_changed"] = "true"

    out["staging"] = "true" if "staging" in targets else "false"
    out["production"] = "true" if "production" in targets else "false"
    return out


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--repo", default=".")
    p.add_argument("--tip", required=True, help="the run's commit (github.sha), the feat-cmux-next tip")
    p.add_argument("--event", required=True)
    p.add_argument("--ref", required=True)
    p.add_argument("--action", default="deploy")
    p.add_argument("--target", default="both")
    p.add_argument("--rollback-to", default="")
    p.add_argument("--served-staging", default="")
    p.add_argument("--served-production", default="")
    g = sub.add_parser("guard")
    g.add_argument("--repo", default=".")
    g.add_argument("--worker", required=True)
    g.add_argument("--mode", required=True)
    g.add_argument("--source", required=True)
    g.add_argument("--served", default="")
    g.add_argument("--bootstrap-approved", action="store_true",
                   help="this run passed the relay-migrations approval, which admits an unknown served commit")
    args = parser.parse_args(argv)
    try:
        if args.command == "guard":
            if args.mode == "deploy":
                check_order(args.repo, args.worker, args.served, args.source, args.bootstrap_approved)
            print(f"{args.worker}: {args.mode} of {args.source or 'a version'} admitted (serving {args.served or 'unknown'})")
            return 0
        for key, value in plan(args).items():
            print(f"{key}={value}")
        return 0
    except Refused as refused:
        print(f"::error title=Cloudflare relay::{refused}")
        return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
