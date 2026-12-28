#!/usr/bin/env python3
"""RFD 0166 row W1 by replay: what `cas/1` moves for an in-app web update, per merge.

Today every web update downloads the whole web bundle archive (about 17 MB). Under `cas/1` a
client holding the previous bundle tree fetches only the FastCDC chunks it lacks. This script
replays that over the real feat-cmux-next publishes, with no network beyond fetching them:

  1. fetch: the newest N `cmux-next-web-bundles` artifacts from feat-cmux-next runs of
     cmux-next-web-bundle-publish.yml (archive plus manifest.json; kept 3 days), named by one
     artifacts list call, then one download each.
  2. unpack each archive with scripts/cmux-next/web-bundle-archive.py unpack.
  3. run `cas-replay --archive-bytes SIZE... DIR...` (cmux-tui/crates/cmux-cas), oldest first:
     one JSON row per consecutive pair (1 merge behind) and one for oldest to newest.
  4. per consecutive pair, the per-file `zstd -19 --long=27 --patch-from` bytes (patch_bytes,
     patch_pct): RFD 0166's candidate PATCH lever for large minified bundles (--no-patch-from skips).
  5. print the W1 summary (p50 and p90 of range_bytes / archive bytes, 1 behind, and the same
     for patch-from) as JSON and, under GitHub Actions, a table in the step summary.

Usage:
  web_ota_replay.py --cas-replay BIN [--count N] [--work DIR] [--from-dir DIR] [--max-p50 PCT]

--from-dir reads already-fetched runs (DIR/<run>/web-bundles-*.tar.gz, as `fetch` leaves them)
instead of the API. --max-p50 exits 1 when the 1-behind p50 is above PCT (RFD 0166's target is
10); unset, the script only reports. Needs GH_TOKEN (actions: read) and GITHUB_REPOSITORY to fetch.
"""
import os as _jd_os, sys as _jd_sys  # noqa: E402
_jd_sys.path.append(_jd_os.path.join(_jd_os.path.dirname(_jd_os.path.abspath(__file__)), '../ci'))
try:  # JOB_END_EPOCH: no rate-limit wait sleeps past the job's deadline
    import job_deadline  # noqa: E402
except ImportError:  # a sparse or one-file checkout without the sibling: the same check, inline
    class job_deadline:  # noqa: N801
        _real = __import__("time").sleep

        @staticmethod
        def sleep(want, what="a GitHub API call", *, reset_at=None, sleep=None, **_kw):
            import time as t
            fn = sleep or t.sleep
            end = int(float(_jd_os.environ.get("JOB_END_EPOCH") or 0))
            if fn is job_deadline._real and end and t.time() + want > end - 90:
                until = t.strftime("%H:%MZ", t.gmtime(reset_at or t.time() + want))
                print(f"::error title=GitHub rate limit::{what}: rate-limited until {until}; not waiting {int(want)}s: "
                      f"the job ends first (JOB_END_EPOCH). Rerun after {until}.", flush=True)
                raise SystemExit(1)
            fn(want)
import argparse
import concurrent.futures
import filecmp
import glob
import io
import json
import os
import statistics
import subprocess
import sys
import time
import urllib.error
import urllib.request
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
ARTIFACT = "cmux-next-web-bundles"
# Seconds a run waits in total for the API budget to reset before it skips the report.
WAIT_BUDGET = 180
# HTTP codes a GET retries with backoff inside the same budget (GitHub or its blob store busy).
TRANSIENT = (500, 502, 503, 504)


class RateLimited(Exception):
    """The token's API budget is spent, or GitHub stays busy, past what this report waits for."""


def api(path, token, raw=False, budget=None):
    """GET one GitHub API path. The token goes only to GitHub, never to the blob storage an
    artifact download redirects to (it rejects a Bearer header with 401). A rate-limit 403/429
    waits for its reset, and a 5xx (blob storage's 503 ServerBusy) backs off, while `budget`
    (seconds of total waiting, shared across calls) lasts, then raises RateLimited; any other
    HTTP error exits with GitHub's message."""
    budget = budget if budget is not None else [WAIT_BUDGET]
    url = path if "://" in path else f"https://api.github.com/{path}"
    req = urllib.request.Request(url, headers={
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
    })
    req.add_unredirected_header("Authorization", f"Bearer {token}")
    for attempt in range(8):
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                body = r.read()
            return body if raw else json.loads(body)
        except urllib.error.HTTPError as e:
            msg = e.read()[:500].decode("utf-8", "replace")
            h = e.headers
            limited = e.code == 429 or (e.code == 403 and (
                h.get("retry-after") or h.get("x-ratelimit-remaining") == "0" or "rate limit" in msg))
            # A 5xx is the service, not the request: the artifact blob store answers 503 ServerBusy
            # ("Egress is over the account limit") under load and serves the same URL seconds later.
            busy = e.code in TRANSIENT
            if not (limited or busy):
                raise SystemExit(f"GET {url}: HTTP {e.code}: {msg}")
            if limited:
                wait = int(h.get("retry-after") or 0) or max(5, int(h.get("x-ratelimit-reset") or 0) - int(time.time()))
            else:
                wait = int(h.get("retry-after") or 0) or min(60, 5 * 2 ** attempt)
            why = "rate limited" if limited else "server busy"
            if wait > budget[0]:
                raise RateLimited(f"GET {url}: {why} (HTTP {e.code}), retry in {wait}s past the wait budget: {msg[:200]}")
            budget[0] -= wait
            print(f"GET {url}: {why} (HTTP {e.code}), retrying in {wait}s", file=sys.stderr)
            job_deadline.sleep(wait, f"GitHub read ({why})")
    raise RateLimited(f"GET {url}: still rate limited or busy after 8 tries")


def _find_bundle_archives(d):
    try:
        with os.scandir(d) as it:
            return [e.path for e in it if e.name.startswith("web-bundles-") and e.name.endswith(".tar.gz")]
    except OSError:
        return []


def fetch(repo, token, count, work):
    """Download the newest `count` feat-cmux-next bundle artifacts; return their run dirs, oldest
    first. One list call names them all (a run whose key was already published uploads none)."""
    budget = [WAIT_BUDGET]
    arts = api(f"repos/{repo}/actions/artifacts?name={ARTIFACT}&per_page=100", token, budget=budget)["artifacts"]
    arts = [a for a in arts if not a["expired"] and (a.get("workflow_run") or {}).get("head_branch") == "feat-cmux-next"]
    arts.sort(key=lambda a: a["created_at"], reverse=True)
    got = []
    for art in arts[:count]:
        d = os.path.join(work, "runs", f"{art['created_at']}-{art['workflow_run']['id']}")
        if not _find_bundle_archives(d):
            os.makedirs(d, exist_ok=True)
            raw_zip = api(art["archive_download_url"], token, raw=True, budget=budget)
            with zipfile.ZipFile(io.BytesIO(raw_zip)) as zf:
                zf.extractall(d)
        got.append(d)
    return sorted(got)


def unpack(run_dirs, work):
    items = []
    for d in run_dirs:
        archives = _find_bundle_archives(d)
        if len(archives) != 1:
            raise SystemExit(f"{d}: want one web-bundles-*.tar.gz, found {len(archives)}")
        tree = os.path.join(work, "trees", os.path.basename(d.rstrip("/")))
        items.append((archives[0], tree))

    unpacker = os.path.join(ROOT, "scripts/cmux-next/web-bundle-archive.py")
    to_unpack = [(arc, tree) for arc, tree in items if not os.path.isdir(tree)]
    if len(to_unpack) > 1:
        def _run_unpack(pair):
            subprocess.run([sys.executable, unpacker, "unpack", pair[0], pair[1]], check=True)
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(len(to_unpack), os.cpu_count() or 4)) as pool:
            list(pool.map(_run_unpack, to_unpack))
    else:
        for arc, tree in to_unpack:
            subprocess.run([sys.executable, unpacker, "unpack", arc, tree], check=True)

    trees = [tree for _, tree in items]
    sizes = [os.path.getsize(arc) for arc, _ in items]
    return trees, sizes


def _tree_files_sized(root):
    """Single-pass os.scandir returning {rel: (full_path, st_size)} without os.path.relpath."""
    out = {}
    stack = [(root, "")]
    while stack:
        cur, rel_prefix = stack.pop()
        with os.scandir(cur) as it:
            for entry in it:
                name = entry.name
                rel = f"{rel_prefix}/{name}" if rel_prefix else name
                if entry.is_dir(follow_symlinks=False):
                    stack.append((entry.path, rel))
                else:
                    out[rel] = (entry.path, entry.stat(follow_symlinks=False).st_size)
    return out


def tree_files(root):
    return {rel: full for rel, (full, _sz) in _tree_files_sized(root).items()}


def _files_equal_raw(path_a, path_b, size):
    """Raw-fd byte equality for two same-sized files (zero filecmp stat/ioctl/lseek overhead)."""
    if size == 0:
        return True
    fd_a = os.open(path_a, os.O_RDONLY)
    try:
        fd_b = os.open(path_b, os.O_RDONLY)
        try:
            rem = size
            while rem > 0:
                chunk = min(rem, 65536)
                ba = os.read(fd_a, chunk)
                bb = os.read(fd_b, chunk)
                if ba != bb:
                    return False
                if not ba:
                    break
                rem -= len(ba)
            return True
        finally:
            os.close(fd_b)
    finally:
        os.close(fd_a)


def zstd_size(new, old=None):
    """Bytes of `zstd -19 --long=27` of new, as a patch from old when given."""
    cmd = ["zstd", "-q", "-c", "-19", "--long=27"]
    if old:
        cmd.append(f"--patch-from={old}")
    total = 0
    buf = bytearray(1 << 20)
    mv = memoryview(buf)
    with subprocess.Popen(cmd + [new], stdout=subprocess.PIPE) as p:
        assert p.stdout is not None
        while True:
            n = p.stdout.readinto(mv)
            if not n:
                break
            total += n
    if p.returncode:
        raise SystemExit(f"zstd failed on {new}")
    return total


def patch_from_bytes(old_root, new_root, pool, _old_sized=None, _new_sized=None):
    """What a client holding old_root downloads under per-file zstd patch-from: 0 for an
    unchanged path, a patch for a changed one, the whole file (zstd) for a new path."""
    old = _old_sized if _old_sized is not None else _tree_files_sized(old_root)
    new = _new_sized if _new_sized is not None else _tree_files_sized(new_root)
    jobs = []
    for rel, (path, sz) in new.items():
        prev_entry = old.get(rel)
        if prev_entry is not None:
            prev, prev_sz = prev_entry
            if prev_sz == sz and _files_equal_raw(prev, path, sz):
                continue
        else:
            prev = None
        jobs.append(pool.submit(zstd_size, path, prev))
    return sum(j.result() for j in jobs)


def add_patch_from(rows, trees, sizes, jobs):
    """Fill patch_bytes and patch_pct on the 1-behind rows (rows[i] is trees[i] -> trees[i+1])."""
    tree_maps = [_tree_files_sized(t) for t in trees]
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        pair_futures = []
        for i in range(len(trees) - 1):
            old, new = tree_maps[i], tree_maps[i + 1]
            futs = []
            for rel, (path, sz) in new.items():
                prev_entry = old.get(rel)
                if prev_entry is not None:
                    prev, prev_sz = prev_entry
                    if prev_sz == sz and _files_equal_raw(prev, path, sz):
                        continue
                else:
                    prev = None
                futs.append(pool.submit(zstd_size, path, prev))
            pair_futures.append(futs)
        for i, r in enumerate(rows[:len(trees) - 1]):
            r["patch_bytes"] = sum(f.result() for f in pair_futures[i])
            r["patch_pct"] = round(100.0 * r["patch_bytes"] / sizes[i + 1], 2)


def pct(values, q):
    s = sorted(values)
    return s[min(len(s) - 1, int(round(q * (len(s) - 1))))]


def summarize(rows):
    one = rows[:-1] if len(rows) > 1 else rows
    span = rows[-1] if len(rows) > 1 else None
    p = [r["pct_of_full"] for r in one]
    out = {
        "row": "W1", "pairs": len(one),
        "full_bytes_p50": statistics.median(r["full"] for r in one),
        "range_bytes_p50": statistics.median(r["range_bytes"] for r in one),
        "pct_p50": round(statistics.median(p), 2), "pct_p90": round(pct(p, 0.9), 2),
        "pct_max": round(max(p), 2),
        "span": None if span is None else {
            "behind": len(rows) - 1, "full": span["full"], "range_bytes": span["range_bytes"],
            "pct": round(span["pct_of_full"], 2)},
        "target_pct_p50": 10,
    }
    if one and all("patch_pct" in r for r in one):
        pp = [r["patch_pct"] for r in one]
        out["patch_bytes_p50"] = statistics.median(r["patch_bytes"] for r in one)
        out["patch_pct_p50"] = round(statistics.median(pp), 2)
        out["patch_pct_p90"] = round(pct(pp, 0.9), 2)
        out["patch_pct_max"] = round(max(pp), 2)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cas-replay", required=True)
    ap.add_argument("--count", type=int, default=30)
    ap.add_argument("--work", default="cas-replay-w1")
    ap.add_argument("--from-dir")
    ap.add_argument("--max-p50", type=float)
    ap.add_argument("--no-patch-from", action="store_true")
    ap.add_argument("--jobs", type=int, default=os.cpu_count() or 4)
    a = ap.parse_args()
    os.makedirs(a.work, exist_ok=True)
    if a.from_dir:
        with os.scandir(a.from_dir) as it:
            run_dirs = sorted(e.path for e in it if not e.name.startswith(".") and e.is_dir())
    else:
        try:
            run_dirs = fetch(os.environ["GITHUB_REPOSITORY"], os.environ["GH_TOKEN"], a.count, a.work)
        except RateLimited as e:
            # The repo's GITHUB_TOKEN budget (1000/h, shared by every job) is spent, or GitHub stayed
            # busy (5xx) past the wait budget: this run has no row, which is a gap in a report, not a
            # failure of the code under test.
            print(f"::warning::W1 replay skipped: {e}", file=sys.stderr)
            summary = os.environ.get("GITHUB_STEP_SUMMARY")
            if summary:
                with open(summary, "a") as f:
                    f.write(f"### RFD 0166 W1: skipped\n\nGitHub refused past the wait budget: {e}\n")
            print(json.dumps({"row": "W1", "skipped": str(e)}))
            return 0
    if len(run_dirs) < 2:
        raise SystemExit(f"need two bundle publishes to replay, found {len(run_dirs)}")
    trees, sizes = unpack(run_dirs, a.work)
    cmd = [a.cas_replay]
    for s in sizes:
        cmd += ["--archive-bytes", str(s)]
    out = subprocess.run(cmd + trees, check=True, capture_output=True, text=True).stdout
    rows = [json.loads(line) for line in out.splitlines() if line.strip()]
    if not a.no_patch_from:
        add_patch_from(rows, trees, sizes, a.jobs)
    with open(os.path.join(a.work, "rows.jsonl"), "w") as f:
        f.writelines(json.dumps(r) + "\n" for r in rows)
    s = summarize(rows)
    print(json.dumps(s))
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as f:
            f.write("### RFD 0166 W1: web update bytes per merge under cas/1 (replay)\n\n"
                    "| pairs | archive p50 | cas/1 Range GET p50 | % p50 | % p90 | % max | target |\n"
                    "| --- | --- | --- | --- | --- | --- | --- |\n"
                    f"| {s['pairs']} | {s['full_bytes_p50'] / 1e6:.2f} MB | {s['range_bytes_p50'] / 1e6:.2f} MB"
                    f" | {s['pct_p50']} | {s['pct_p90']} | {s['pct_max']} | <= 10 at p50 |\n")
            if s["span"]:
                f.write(f"\nOldest to newest ({s['span']['behind']} behind): {s['span']['range_bytes'] / 1e6:.2f} MB"
                        f" of {s['span']['full'] / 1e6:.2f} MB ({s['span']['pct']}%).\n")
            if "patch_pct_p50" in s:
                f.write(f"\nPer-file `zstd -19 --long=27 --patch-from` (1 behind): {s['patch_bytes_p50'] / 1e6:.2f} MB"
                        f" at p50 ({s['patch_pct_p50']}%), p90 {s['patch_pct_p90']}%, max {s['patch_pct_max']}%.\n")
    if a.max_p50 is not None and s["pct_p50"] > a.max_p50:
        print(f"W1 p50 {s['pct_p50']}% is above {a.max_p50}%", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
