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
import datetime as dt
import importlib.util
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Callable, Optional

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import deadline_http  # noqa: E402

UPLOADER = HERE / "upload-r2-object.py"
TIMEOUT = 20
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
# Manifest reads in flight at once. One at a time, 200 commits' reads (each a new TLS connection, a stall waits out
# its 20 s deadline) ran the step past its 9 minute bound (run 48594447043).
FETCH_WORKERS = 16
# Seconds the digest walk may take before the commits it has not reached are passed over ("out of time"), so the
# row is written inside the workflow step's 9 minutes; the reads and writes after it take well under a minute.
DIGEST_BUDGET = 330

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


def fetch_all(fetch: Fetch, urls, failed: list | None = None) -> Fetch:
    """Read URLS FETCH_WORKERS at a time; the answer is a fetch over what was read. A read that raised (a stall past
    its deadline, a 5xx) is a miss, listed in FAILED: one bad read passes a commit over, it never aborts the row."""
    def one(url):
        try:
            return url, fetch(url), None
        except Exception as error:  # noqa: BLE001 - any failed read is a miss
            return url, None, f"{type(error).__name__}: {error}"
    bodies = {}
    with ThreadPoolExecutor(max_workers=FETCH_WORKERS) as pool:
        for url, body, error in pool.map(one, list(dict.fromkeys(urls))):
            bodies[url] = body
            if error is not None and failed is not None:
                failed.append({"url": url, "error": error})
    return bodies.get


def pick(commits: list[str], digest_of: Callable[[str], Optional[str]], fetch: Fetch, *,
         failed: list | None = None, deadline: float | None = None) -> tuple[dict | None, list]:
    """The newest commit (commits newest first) whose digest has a usable build, and the commits passed over.

    A digest's build is its manifest in a digest store, else a per-commit build of any walked commit with that digest
    (a landing that changed no app input reuses its parent's build). Digests are computed newest first until DEADLINE
    (time.monotonic()); older commits are passed over "out of time". Reads run in parallel (fetch_all); FAILED gets
    the reads that raised."""
    digests: dict[str, str | None] = {}
    late = set()
    for commit in commits:
        if deadline is not None and time.monotonic() >= deadline:
            late.add(commit)
            digests[commit] = None
        else:
            digests[commit] = digest_of(commit)
    distinct = [d for d in dict.fromkeys(digests[c] for c in reversed(commits)) if d is not None]
    stores = fetch_all(fetch, [url.format(digest=d) for d in distinct for url in STORES.values()], failed)
    builds: dict[str, tuple[str, dict] | None] = {d: read_manifest(stores, d) for d in distinct}
    unbuilt = [c for c in reversed(commits) if digests[c] is not None and builds[digests[c]] is None]
    per_commit = fetch_all(fetch, [COMMIT_STORE.format(commit=c) for c in unbuilt], failed)
    for commit in unbuilt:  # oldest first: the first build of a digest is the one kept
        digest = digests[commit]
        if builds[digest] is None:
            built = read_commit_manifest(per_commit, commit)
            if built is not None:
                builds[digest] = ("commit", {**built, "app_input_digest": digest})
    passed = []
    for behind, commit in enumerate(commits):
        digest = digests[commit]
        if digest is None:
            passed.append({"commit": commit, "why": "out of time" if commit in late else "no digest"})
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
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True, timeout=120).stdout


def first_parent(head: str, depth: int) -> list[str]:
    return git("rev-list", "--first-parent", f"--max-count={depth}", head).split()


def is_ancestor(older: str, newer: str) -> bool:
    return subprocess.run(["git", "merge-base", "--is-ancestor", older, newer], capture_output=True,
                          timeout=60).returncode == 0


def digest_or_none(commit: str) -> str | None:
    import app_input_digest  # imported here: tests of the pure parts need no repository
    try:
        return app_input_digest.digest_for(commit)
    except subprocess.CalledProcessError:
        return None


def http_get(url: str) -> bytes | None:
    request = urllib.request.Request(url, headers={"Cache-Control": "no-cache", "User-Agent": "cmux-app-pointer"})
    try:
        return deadline_http.request(request, TIMEOUT, raise_errors=True)[1]
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        raise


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


def run(environ, dry_run: bool) -> dict:
    head = git("rev-parse", environ.get("POINTER_HEAD", "HEAD")).strip()
    commits = first_parent(head, int(environ.get("POINTER_DEPTH", "60")))
    started = time.monotonic()
    failed: list = []
    head_digest = digest_or_none(head)
    chosen, passed = pick(commits, digest_or_none, http_get, failed=failed,
                          deadline=started + float(environ.get("POINTER_DIGEST_BUDGET", DIGEST_BUDGET)))
    log(f"picked in {time.monotonic() - started:.0f} s; {len(failed)} reads failed")
    real_feed = http_get(REAL_FEED)
    previous = None
    latest = http_get(PUBLIC + PREFIX + "latest.json")
    if latest:
        previous = json.loads(latest)
    now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    row = {"schema": 1, "at": now, "run_id": environ.get("RUN_ID", "") or "local", "head": head,
           "head_digest": head_digest, "pick": chosen, "passed_over": len(passed),
           "passed": passed[:10], "failed_reads": len(failed), "failed": failed[:5],
           "out_of_time": sum(p["why"] == "out of time" for p in passed), "real_build": newest_build(real_feed),
           "moved": moves(previous, chosen, is_ancestor)}
    log(json.dumps(row, sort_keys=True))
    if dry_run:
        return row
    store = Store(environ)
    body = (json.dumps(row, indent=2, sort_keys=True) + "\n").encode()
    store.put(f"{PREFIX}rows/{head}.json", body, "application/json")
    record_day(store, row)
    if chosen and chosen["store"] == "commit":
        store.put(f"{PREFIX}builds/app/{chosen['digest']}/manifest.json",
                  (json.dumps(digest_manifest(chosen), indent=2, sort_keys=True) + "\n").encode(),
                  "application/json", if_absent=True)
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
