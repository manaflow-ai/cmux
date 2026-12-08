#!/usr/bin/env python3
"""RFD 0166 row W1: replay the last N published web OTA bundles through cmux-cas.

Downloads the `cmux-next-web-bundles` artifact (manifest.json plus web-bundles-<sha>.tar.gz,
kept 3 days) of the last N successful `cmux-next web bundle publish` runs on feat-cmux-next,
unpacks each archive, runs `cas-replay --behind 1 --behind 20` over them oldest first and
writes the rows (JSONL) and a summary: today every merge moves the whole archive; cas/1 moves
the Range-GET bytes of the chunks the client lacks.

Usage: cas-replay-web.py CAS_REPLAY_BIN WORKDIR [N]   (needs gh with GH_TOKEN, actions: read)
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
import io, json, os, statistics, subprocess, sys, tarfile, time, zipfile

REPO = os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux")


RATE_WAIT_MAX = 90  # seconds: wait out a reset this close; past it, skip the row instead of red


def rate_reset_in():
    # Seconds until the token's core quota resets (the rate_limit read itself is free).
    proc = subprocess.run(["gh", "api", "rate_limit", "--jq", ".resources.core.reset"], capture_output=True, text=True)
    try:
        return max(0, int(proc.stdout.strip()) - int(time.time()))
    except ValueError:
        return None


def skip_drained(path, reset_in):
    # The job's token shares the repo installation's hourly quota; when other jobs drained it,
    # that says nothing about cas/1, so the row is skipped as neutral, not failed.
    when = f"resets in {reset_in} s" if reset_in is not None else "reset unknown"
    msg = f"W1 replay skipped: GitHub API quota for this installation is drained ({when}) at {path}"
    print(f"::warning::{msg}")
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
            f.write(f"## RFD 0166 W1\n\n{msg}; the next run measures it.\n")
    sys.exit(0)


def gh(path, raw=False):
    # Three tries: a GitHub 5xx or secondary rate limit on one page should not fail the row.
    # A drained primary quota (HTTP 403 "API rate limit exceeded") outlasts any short retry:
    # wait out a reset under RATE_WAIT_MAX, else skip the row (skip_drained).
    # On the last failure, print gh's stderr so the job log names the cause.
    waited = False
    for attempt in range(3):
        proc = subprocess.run(["gh", "api", path], capture_output=True)
        if proc.returncode == 0:
            return proc.stdout if raw else json.loads(proc.stdout)
        err = proc.stderr.decode(errors="replace").strip()
        print(f"gh api {path}: exit {proc.returncode} (try {attempt + 1}/3): {err}", file=sys.stderr)
        if "API rate limit exceeded" in err:
            reset_in = rate_reset_in()
            if waited or reset_in is None or reset_in > RATE_WAIT_MAX:
                skip_drained(path, reset_in)
            waited = True
            job_deadline.sleep(reset_in + 2, "GitHub read (rate limit)")
            continue
        time.sleep(5 * (attempt + 1))
    sys.exit(f"gh api {path} failed 3 times; last error above")


def main():
    binary, work = sys.argv[1], sys.argv[2]
    want = int(sys.argv[3]) if len(sys.argv) > 3 else 100
    os.makedirs(work, exist_ok=True)
    got, page = [], 1
    while len(got) < want and page <= 10:
        runs = gh(f"repos/{REPO}/actions/workflows/cmux-next-web-bundle-publish.yml/runs"
                  f"?branch=feat-cmux-next&status=success&per_page=100&page={page}")["workflow_runs"]
        if not runs:
            break
        for run in runs:
            if len(got) >= want:
                break
            arts = gh(f"repos/{REPO}/actions/runs/{run['id']}/artifacts")["artifacts"]
            art = next((a for a in arts if a["name"] == "cmux-next-web-bundles" and not a["expired"]), None)
            if art is None:
                continue  # the key was already published: no new archive this merge
            z = zipfile.ZipFile(io.BytesIO(gh(f"repos/{REPO}/actions/artifacts/{art['id']}/zip", raw=True)))
            man = json.loads(z.read("manifest.json"))
            blob = z.read(man["archive"])
            dest = os.path.join(work, f"{run['created_at']}-{man['commit'][:10]}")
            os.makedirs(dest, exist_ok=True)
            with tarfile.open(fileobj=io.BytesIO(blob), mode="r:gz") as t:
                t.extractall(dest, filter="data")
            got.append((run["created_at"], dest, len(blob)))
        page += 1
    got.sort()
    if len(got) < 2:
        sys.exit(f"only {len(got)} archives still held")
    argv = [binary, "--behind", "1", "--behind", "20"]
    for _, _, size in got:
        argv += ["--archive-bytes", str(size)]
    argv += [d for _, d, _ in got]
    rows = [json.loads(l) for l in subprocess.run(argv, capture_output=True, text=True, check=True).stdout.splitlines()]
    with open(os.path.join(work, "rows.jsonl"), "w") as f:
        f.writelines(json.dumps(r) + "\n" for r in rows)
    summary = {"archives": len(got)}
    for k in sorted({r["behind"] for r in rows}):
        rs = [r for r in rows if r["behind"] == k]
        pct = sorted(r["pct_of_full"] for r in rs)
        summary[f"behind_{k}"] = {
            "pairs": len(rs), "p50_pct": round(statistics.median(pct), 2),
            "p90_pct": round(pct[int(0.9 * (len(pct) - 1))], 2),
            "full_bytes": sum(r["full"] for r in rs), "range_bytes": sum(r["range_bytes"] for r in rs),
            "ms_p50": statistics.median(r["ms"] for r in rs)}
    json.dump(summary, open(os.path.join(work, "summary.json"), "w"), indent=1)
    print(json.dumps(summary, indent=1))
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
            f.write("## RFD 0166 W1: web OTA bytes per merge, cas/1 vs the whole archive\n\n")
            f.write("| behind | pairs | p50 % of archive | p90 % | archive bytes | cas/1 bytes |\n|---|---|---|---|---|---|\n")
            for k, v in summary.items():
                if k.startswith("behind_"):
                    f.write(f"| {k[7:]} | {v['pairs']} | {v['p50_pct']} | {v['p90_pct']} | {v['full_bytes']} | {v['range_bytes']} |\n")


if __name__ == "__main__":
    main()
