#!/usr/bin/env python3
"""NIGHTLY is a pointer, shadow: the feed for the newest landed commit with a notarized build (RFD 0217 parts 5-6).

Run by app-pointer-shadow.yml on every feat-cmux-next landing, woken by the push (the merge event), not by a
nightly run, a tick or a slot. It walks the newest DEPTH first-parent commits of the landed head, computes each
one's app-input digest (app_input_digest.py, git objects only) and picks the newest commit whose digest has a
notarized build manifest in one of the stores, read over public HTTPS with no credential:

  nightly   https://files-next.cmux.com/nightly-next/builds/app/<digest>/manifest.json
            (app_build_manifest.py, written once by the real nightly after a notarized publish)
  pointer   https://files.cmux.com/cmux-next-pointer-shadow/builds/app/<digest>/manifest.json
            (part 5's write-once store; this script writes it from a per-commit build it keys)
  commit    https://files.cmux.com/cmux-next-pointer-shadow/builds/commit/<sha>/manifest.json
            (a notarized build of one commit, written by its builder, cmux-next-dev-daily.yml's tip-dmg job on
            main; digests are computed here only, so builder and publisher can never disagree on a key)

A commit whose build failed has no manifest, so the pick passes over it to the newest one that has: a broken commit
is skipped, it never holds the feed. A landing that changes no app input has its parent's digest, so its pick is
itself the moment it lands.

It writes, in bucket cmux-binaries under cmux-next-pointer-shadow/ (https://files.cmux.com/...):

  appcast-arm64.xml        the pick's item. No app reads this prefix.
  rows/<head>.json         this landing's row: at, head, head digest, pick, the real feed's newest build
  days/<YYYY-MM-DD>.json   that day's rows in order (compare-and-swap on the ETag), what the harness reads
  latest.json              the newest row whose pick moved the pointer

The pointer never moves back: a run that finishes after a newer one (its pick is an ancestor of the published
pick) writes its row and leaves the feed. Every error is logged and the exit code is 0: nothing waits on this.

Environment: AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, R2_ENDPOINT (writes); POINTER_HEAD (default HEAD),
POINTER_DEPTH (default 60), RUN_ID. Usage: app_pointer_publisher.py [--dry-run]  (prints the row, writes nothing)
"""
from __future__ import annotations

import argparse
import atexit
import datetime as dt
import importlib.util
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Callable, Optional

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import deadline_http  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

_ORIG_DEADLINE_REQUEST = deadline_http.request
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=16)
atexit.register(_HTTP_POOL.close)

UPLOADER = HERE / "upload-r2-object.py"
TIMEOUT = 20
FETCH_TRIES = 3  # a public 404 sometimes takes 14 s or more; one slow read must not drop the whole row
FETCH_WORKERS = 16  # a 200-commit walk is about 600 reads; serial they took 150 s
BUCKET = "cmux-binaries"
PREFIX = "cmux-next-pointer-shadow/"
PUBLIC = "https://files.cmux.com/"
STORES = {
    "nightly": "https://files-next.cmux.com/nightly-next/builds/app/{digest}/manifest.json",
    "pointer": PUBLIC + PREFIX + "builds/app/{digest}/manifest.json",
}
COMMIT_STORE = PUBLIC + PREFIX + "builds/commit/{commit}/manifest.json"
REAL_FEED = "https://files-next.cmux.com/nightly-next/appcast-arm64.xml"
FEED_NAME = "appcast-arm64.xml"
ITEM = re.compile(rb"<item\b.*?</item>", re.S)
ITEM_VERSION = re.compile(rb"<sparkle:version>\s*(\d+)\s*</sparkle:version>")
SHA = re.compile(r"[0-9a-f]{40}")
DIGEST = re.compile(r"[0-9a-f]{64}")
CAS_TRIES = 6
# The manifest fetches are waits and fan out. 2026-12-10 measured one serial run at 213 s: 84 s of digests and 492
# fetches one after another for the rest; the step had needed 9-14 minutes on a loaded runner.
WORKERS = 6

Fetch = Callable[[str], Optional[bytes]]


def log(message: str) -> None:
    print(f"app-pointer: {message}", flush=True)


def usable(manifest: dict, digest: str) -> bool:
    """A manifest names this digest, a commit and a bundle hash; the nightly store's are written only after notarization."""
    return (manifest.get("app_input_digest") == digest and bool(SHA.fullmatch(str(manifest.get("commit", ""))))
            and bool(DIGEST.fullmatch(str(manifest.get("bundle_sha256", "")))))


def read_manifest(fetch: Fetch, digest: str) -> tuple[str, dict] | None:
    for store, url in STORES.items():
        body = fetch(url.format(digest=digest))
        if body is None:
            continue
        try:
            manifest = json.loads(body)
        except ValueError:
            continue
        if isinstance(manifest, dict) and usable(manifest, digest):
            return store, manifest
    return None


def read_commit_manifest(fetch: Fetch, commit: str) -> dict | None:
    """A per-commit build (builds/commit/<sha>/, the DEV tip builder's), which names no digest: this script keys it."""
    body = fetch(COMMIT_STORE.format(commit=commit))
    if body is None:
        return None
    try:
        manifest = json.loads(body)
    except ValueError:
        return None
    ok = (isinstance(manifest, dict) and manifest.get("commit") == commit
          and DIGEST.fullmatch(str(manifest.get("bundle_sha256", ""))) and manifest.get("notarized") is True)
    return manifest if ok else None


def pick(commits: list[str], digest_of: Callable[[str], Optional[str]], fetch: Fetch) -> tuple[dict | None, list]:
    """The newest commit (commits newest first) whose digest has a usable build, and the commits passed over.

    A digest's build is its manifest in a digest store, else a per-commit build of any walked commit with that digest
    (a landing that changed no app input reuses its parent's build)."""
    with ThreadPoolExecutor(max_workers=FETCH_WORKERS) as pool:
        digests = {commit: digest_of(commit) for commit in commits}  # CPU in Python: threads would only queue
        # Phase 1: each distinct digest's manifest in the digest stores, all at once.
        distinct = list(dict.fromkeys(d for d in digests.values() if d is not None))
        builds: dict[str, tuple[str, dict] | None] = dict(zip(distinct, pool.map(lambda d: read_manifest(fetch, d), distinct)))
        # Phase 2: only check per-commit builds for digests that appear BEFORE the first Phase-1 hit
        # (oldest first, so the first build of a digest wins). When HEAD already hits Phase 1, skip all
        # per-commit fetches altogether.
        first_hit = next(
            (i for i, c in enumerate(commits) if digests[c] is not None and builds[digests[c]] is not None),
            len(commits),
        )
        better_digests = {
            digests[c] for c in commits[:first_hit] if digests[c] is not None and builds[digests[c]] is None
        }
        want = [c for c in reversed(commits) if digests[c] in better_digests]
        built_by = dict(zip(want, pool.map(lambda c: read_commit_manifest(fetch, c), want))) if want else {}
    for commit in want:
        digest = digests[commit]
        if builds[digest] is None and built_by[commit] is not None:
            builds[digest] = ("commit", {**built_by[commit], "app_input_digest": digest})
    passed = []
    for behind, commit in enumerate(commits):
        digest = digests[commit]
        if digest is None:
            passed.append({"commit": commit, "why": "no digest"})
            continue
        found = builds.get(digest)
        if found is None:
            passed.append({"commit": commit, "digest": digest, "why": "no notarized build"})
            continue
        store, manifest = found
        return ({"commit": commit, "behind": behind, "digest": digest, "store": store,
                 "built_commit": manifest["commit"], "bundle_sha256": manifest["bundle_sha256"],
                 "bundle_name": manifest.get("bundle_name"), "identity": manifest.get("identity"),
                 "notarization_submission_id": manifest.get("notarization_submission_id"),
                 "built_at": manifest.get("built_at"), "reused_build": manifest["commit"] != commit}, passed)
    return None, passed


def digest_manifest(chosen: dict) -> dict:
    """The write-once builds/app/<digest>/manifest.json for a per-commit build the pick keyed (RFD 0217 part 5)."""
    return {"schema": 1, "app_input_digest": chosen["digest"], "commit": chosen["built_commit"],
            "bundle_sha256": chosen["bundle_sha256"], "bundle_name": chosen["bundle_name"],
            "identity": chosen["identity"], "notarization_submission_id": chosen["notarization_submission_id"],
            "built_at": chosen["built_at"], "source": "builds/commit"}


def newest_build(feed: bytes | None) -> int | None:
    builds = [int(m.group(1)) for item in ITEM.findall(feed or b"") for m in [ITEM_VERSION.search(item)] if m]
    return max(builds) if builds else None


def feed_item(chosen: dict, real_feed: bytes | None) -> bytes:
    """The real feed's own signed item when it lists the picked build; else a stub naming the build."""
    name = chosen.get("bundle_name") or ""
    for item in ITEM.findall(real_feed or b""):
        if name and name.encode() in item:
            return item
    return (f"<item><title>pointer {chosen['commit'][:12]}</title>"
            f"<cmux:sourceCommit>{chosen['commit']}</cmux:sourceCommit>"
            f"<cmux:builtCommit>{chosen['built_commit']}</cmux:builtCommit>"
            f"<cmux:bundle>{name}</cmux:bundle></item>").encode()


def feed(chosen: dict, real_feed: bytes | None) -> bytes:
    head = (f"<!-- RFD 0217 pointer shadow: no app reads this. pick {chosen['commit']} digest {chosen['digest']} "
            f"bundle {chosen['bundle_sha256']} store {chosen['store']} -->\n").encode()
    return (b'<?xml version="1.0" encoding="utf-8"?>\n' + head +
            b'<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" '
            b'xmlns:cmux="https://cmux.com/xml-namespaces/cmux"><channel><title>cmux NEXT pointer shadow</title>\n'
            + feed_item(chosen, real_feed) + b"\n</channel></rss>\n")


def moves(previous: dict | None, chosen: dict | None, is_ancestor: Callable[[str, str], bool]) -> bool:
    """Whether CHOSEN moves the pointer forward from PREVIOUS (never back, never sideways)."""
    if chosen is None:
        return False
    before = ((previous or {}).get("pick") or {}).get("commit")
    if not before:
        return True
    return before != chosen["commit"] and is_ancestor(before, chosen["commit"])


def append_row(day: list, row: dict) -> list:
    """The day's rows with ROW in, once (a retried run replaces its own row), in `at` order."""
    kept = [r for r in day if not (r.get("head") == row["head"] and r.get("run_id") == row["run_id"])]
    return sorted(kept + [row], key=lambda r: (r.get("at", ""), r.get("head", "")))


# ---- git, HTTPS and R2 (thin wrappers) ----

def git(*args: str) -> str:
    return run_bounded(["git", *args], check=True, capture_output=True, text=True, timeout=120).stdout


def first_parent(head: str, depth: int) -> list[str]:
    return git("rev-list", "--first-parent", f"--max-count={depth}", head).split()


def is_ancestor(older: str, newer: str) -> bool:
    return run_bounded(["git", "merge-base", "--is-ancestor", older, newer], capture_output=True,
                          timeout=60).returncode == 0


def digest_or_none(commit: str) -> str | None:
    import app_input_digest  # imported here: tests of the pure parts need no repository
    try:
        return app_input_digest.digest_for(commit)
    except subprocess.CalledProcessError:
        return None


def http_get(url: str, tries: int = FETCH_TRIES) -> bytes | None:
    """The body, None on a 404. A timeout or a connection error is tried again, up to tries in all."""
    for attempt in range(1, tries + 1):
        request = urllib.request.Request(url, headers={"Cache-Control": "no-cache", "User-Agent": "cmux-app-pointer"})
        try:
            if deadline_http.request is _ORIG_DEADLINE_REQUEST:
                return _HTTP_POOL.request(request, TIMEOUT, raise_errors=True)[1]
            return deadline_http.request(request, TIMEOUT, raise_errors=True)[1]
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return None
            # The edge answered 409 to a few of 492 fetches (2026-12-10); a 429 is as transient as a 5xx.
            if (error.code < 500 and error.code not in (409, 429)) or attempt == tries:
                raise
        except (TimeoutError, urllib.error.URLError, ConnectionError):
            if attempt == tries:
                raise
    raise AssertionError("unreachable")


def prefetch(urls: list[str], fetch: Fetch = http_get, workers: int = FETCH_WORKERS) -> Fetch:
    """Every url read once, in parallel; the returned fetch answers from those reads, else reads the url."""
    unique = list(dict.fromkeys(urls))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        got = dict(zip(unique, pool.map(fetch, unique)))
    return lambda url: got[url] if url in got else fetch(url)


def store_urls(commits: list[str], digests: dict) -> list[str]:
    """The manifest reads pick() can make for these commits: each digest's stores and each commit's record."""
    urls = [url.format(digest=d) for d in dict.fromkeys(d for d in digests.values() if d) for url in STORES.values()]
    return urls + [COMMIT_STORE.format(commit=c) for c in commits if digests.get(c)]


def _r2():
    spec = importlib.util.spec_from_file_location("upload_r2_object", UPLOADER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Store:
    """Signed R2 reads and writes in BUCKET under PREFIX only."""

    def __init__(self, environ):
        self.endpoint = environ["R2_ENDPOINT"]
        self.module = _r2()

    def _request(self, key: str, body: bytes, method: str, headers: dict, content_type: str):
        if not key.startswith(PREFIX) or ".." in key.split("/"):
            raise ValueError(f"refusing key {key!r} outside {PREFIX}")
        args = argparse.Namespace(endpoint_url=self.endpoint, bucket=BUCKET, key=key, cache_control="no-cache",
                                  content_type=content_type)
        amz_date = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        request = self.module._build_signed_request(args, body, amz_date, method=method, extra_headers=headers)
        return self.module._open_signed_request(request, timeout=TIMEOUT)

    def get(self, key: str) -> tuple[bytes | None, str | None]:
        try:
            with self._request(key, b"", "GET", {}, "application/octet-stream") as response:
                return response.read(), response.headers.get("ETag")
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return None, None
            raise

    def put(self, key: str, body: bytes, content_type: str, *, if_match: str | None = None,
            if_absent: bool = False) -> bool:
        """Write KEY; False when the condition failed (412), so the caller rereads and retries."""
        headers = {"if-match": if_match} if if_match else {"if-none-match": "*"} if if_absent else {}
        try:
            with self._request(key, body, "PUT", headers, content_type):
                return True
        except urllib.error.HTTPError as error:
            if error.code == 412:
                return False
            raise


def record_day(store: Store, row: dict) -> None:
    key = f"{PREFIX}days/{row['at'][:10]}.json"
    for _ in range(CAS_TRIES):
        body, etag = store.get(key)
        day = json.loads(body) if body else []
        new = (json.dumps(append_row(day, row), indent=1, sort_keys=True) + "\n").encode()
        if store.put(key, new, "application/json", if_match=etag, if_absent=etag is None):
            return
    raise RuntimeError(f"{key}: {CAS_TRIES} compare-and-swap tries lost")


def digests_for_commits(commits: list[str]) -> dict[str, str | None]:
    """Compute app-input digests for COMMITS, prefetching git ls-tree entries in parallel."""
    import app_input_digest  # imported here: tests of the pure parts need no repository

    def _safe_entries(commit: str):
        try:
            return app_input_digest.tree_entries(commit)
        except subprocess.CalledProcessError:
            return None

    if len(commits) > 2:
        workers = min(8, os.cpu_count() or 4, len(commits))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            trees = dict(zip(commits, pool.map(_safe_entries, commits)))
    else:
        trees = {c: _safe_entries(c) for c in commits}

    digests: dict[str, str | None] = {}
    for commit in commits:
        entries = trees.get(commit)
        if entries is None:
            digests[commit] = None
            continue
        try:
            digests[commit] = app_input_digest.digest_for(commit, entries=entries)
        except subprocess.CalledProcessError:
            digests[commit] = None
    return digests


def run(environ, dry_run: bool) -> dict:
    head = git("rev-parse", environ.get("POINTER_HEAD", "HEAD")).strip()
    commits = first_parent(head, int(environ.get("POINTER_DEPTH", "60")))
    # Overlap the two independent public feed/latest reads with parallel git ls-tree + digest computation.
    with ThreadPoolExecutor(max_workers=2) as pool:
        real_feed_fut = pool.submit(http_get, REAL_FEED)
        latest_fut = pool.submit(http_get, PUBLIC + PREFIX + "latest.json")
        digests = digests_for_commits(commits)
        chosen, passed = pick(commits, digests.get, http_get)
        real_feed = real_feed_fut.result()
        latest = latest_fut.result()
    previous = json.loads(latest) if latest else None
    now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    head_digest = digests[head] if head in digests else digest_or_none(head)
    row = {"schema": 1, "at": now, "run_id": environ.get("RUN_ID", "") or "local", "head": head,
           "head_digest": head_digest, "pick": chosen, "passed_over": len(passed),
           "passed": passed[:10], "real_build": newest_build(real_feed),
           "moved": moves(previous, chosen, is_ancestor)}
    log(json.dumps(row, sort_keys=True))
    if dry_run:
        return row
    store = Store(environ)
    body = (json.dumps(row, indent=2, sort_keys=True) + "\n").encode()
    write_tasks: list[Callable[[], object]] = [
        lambda: store.put(f"{PREFIX}rows/{head}.json", body, "application/json"),
        lambda: record_day(store, row),
    ]
    if chosen and chosen["store"] == "commit":
        manifest_body = (json.dumps(digest_manifest(chosen), indent=2, sort_keys=True) + "\n").encode()
        manifest_key = f"{PREFIX}builds/app/{chosen['digest']}/manifest.json"
        write_tasks.append(lambda: store.put(manifest_key, manifest_body, "application/json", if_absent=True))
    with ThreadPoolExecutor(max_workers=len(write_tasks)) as pool:
        for fut in [pool.submit(task) for task in write_tasks]:
            fut.result()
    if row["moved"]:
        store.put(f"{PREFIX}{FEED_NAME}", feed(chosen, real_feed), "application/xml")
        store.put(f"{PREFIX}latest.json", body, "application/json")
        log(f"pointer -> {chosen['commit']} ({chosen['store']} store, {chosen['behind']} behind the head)")
    else:
        log("pointer unchanged" if chosen else "no landed commit in reach has a notarized build")
    return row


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args(argv)
    try:
        run(os.environ, args.dry_run)
    except BaseException as error:  # shadow only: never fail the run
        log(f"skipped: {type(error).__name__}: {error}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
