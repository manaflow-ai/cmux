#!/usr/bin/env python3
"""Push -> feed table for nightly.yml runs on nightly-next: each job's queue wait and run time.

Usage: scripts/ci/nightly_path_table.py [--runs N] [--run ID ...] [--workflow nightly.yml] [--repo manaflow-ai/cmux]
                             [--branch nightly-next] [--signer nightly-next-one] [--workflow-file PATH] [--json]

One harness for before and after (2026-12-06, nightly push -> feed). It reads the Actions REST API through
`gh` (or GH_CMD, e.g. GH_CMD="ssh user@host gh"). For each run, every attempt's jobs that did not skip:
queue wait (created_at -> started_at), run time, start minutes from the push (the run's created_at), runner,
labels, and whether the job is one the signer transitively `needs` (from --workflow-file, a local nightly.yml).
Then one row per run: push -> signer start, signer queue, signer run, push -> signer end, and whether the
signer left the slot (it finished with no Build/Sign/Notarize/Upload step that succeeded).
"""
import argparse, concurrent.futures, json, os, shlex, subprocess, sys
from datetime import datetime

def gh(args):
    cmd = shlex.split(os.environ.get("GH_CMD", "gh"))
    if cmd[0] == "ssh":  # quote for the remote shell
        cmd = cmd + [" ".join(shlex.quote(a) for a in args)]
    else:
        cmd = cmd + args
    return json.loads(subprocess.run(cmd, check=True, capture_output=True, text=True).stdout or "null")

def t(v):
    if not v or v.startswith("0001"):
        return None
    return datetime.fromisoformat(v.replace("Z", "+00:00"))

def mins(a, b):
    return None if a is None or b is None else round((b - a).total_seconds() / 60, 1)

def fmt(v):
    return "-" if v is None else f"{v:.1f}"

def needs_closure(path, job):
    try:
        import yaml
    except ImportError:
        return set()
    with open(path) as f:
        wf = yaml.load(f, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
    jobs = wf.get("jobs", {})
    seen, todo = set(), [job]
    while todo:
        j = todo.pop()
        n = jobs.get(j, {}).get("needs", [])
        for d in [n] if isinstance(n, str) else n:
            if d not in seen:
                seen.add(d); todo.append(d)
    names = {}
    for k, v in jobs.items():
        names[k] = str(v.get("name", k))
    return {names.get(k, k) for k in seen} | seen

def main():
    p = argparse.ArgumentParser()
    p.add_argument("--repo", default="manaflow-ai/cmux")
    p.add_argument("--workflow", default="nightly.yml")
    p.add_argument("--branch", default="nightly-next")
    p.add_argument("--runs", type=int, default=10)
    p.add_argument("--run", action="append", default=[])
    p.add_argument("--signer", default="nightly-next-one")
    p.add_argument("--workflow-file", default="")
    p.add_argument("--json", action="store_true")
    a = p.parse_args()
    if a.run:
        if len(a.run) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(a.run))) as pool:
                runs = [fut.result() for fut in [pool.submit(gh, ["api", f"repos/{a.repo}/actions/runs/{r}"]) for r in a.run]]
        else:
            runs = [gh(["api", f"repos/{a.repo}/actions/runs/{a.run[0]}"])]
    else:
        runs = gh(["api", f"repos/{a.repo}/actions/workflows/{a.workflow}/runs?branch={a.branch}&per_page={a.runs}"])["workflow_runs"][: a.runs]
    on_path = needs_closure(a.workflow_file, a.signer) if a.workflow_file else set()
    attempt_tasks = [
        (r["id"], att)
        for r in runs
        for att in range(1, (r.get("run_attempt") or 1) + 1)
    ]
    attempt_jobs: dict[tuple[object, int], list] = {}
    if len(attempt_tasks) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(attempt_tasks))) as pool:
            futs = {
                task: pool.submit(gh, ["api", f"repos/{a.repo}/actions/runs/{task[0]}/attempts/{task[1]}/jobs?per_page=100"])
                for task in attempt_tasks
            }
            for task in attempt_tasks:
                attempt_jobs[task] = futs[task].result()["jobs"]
    else:
        for task in attempt_tasks:
            attempt_jobs[task] = gh(["api", f"repos/{a.repo}/actions/runs/{task[0]}/attempts/{task[1]}/jobs?per_page=100"])["jobs"]
    out = []
    for r in runs:
        jobs, seen_ids = [], set()
        for att in range(1, (r.get("run_attempt") or 1) + 1):
            for j in attempt_jobs[(r["id"], att)]:
                if j["id"] in seen_ids:  # a rerun's attempt lists the jobs it carried over from the last one
                    continue
                seen_ids.add(j["id"])
                if att > 1:
                    j["name"] = f"{j['name']} (attempt {att})"
                jobs.append(j)
        # Push time: the run's creation (a rerun's run_started_at would hide the first attempt).
        t0 = t(r["created_at"])
        rows = []
        for j in jobs:
            s, c, e = t(j.get("started_at")), t(j.get("created_at")), t(j.get("completed_at"))
            if j.get("conclusion") == "skipped":
                continue
            rows.append({"job": j["name"], "queue_min": mins(c, s), "run_min": mins(s, e) if e else None,
                         "from_push_min": mins(t0, s), "status": j["status"], "conclusion": j.get("conclusion"),
                         "runner": j.get("runner_name"), "labels": ",".join(j.get("labels") or []),
                         "on_path": j["name"].split(" (attempt")[0] in on_path or j["name"].split(" (attempt")[0] == a.signer})
        # The signer attempt that last ran (a rerun's job carries " (attempt N)").
        signer = next((j for j in reversed(jobs) if j["name"].split(" (attempt")[0] == a.signer and j.get("started_at")), None)
        left = None
        if signer:
            st = next((s for s in signer.get("steps", []) if s["name"].startswith("Leave the push slot")), None)
            built = [s for s in signer.get("steps", []) if s["name"].startswith(("Build", "Sign", "Notarize", "Upload")) and s.get("conclusion") == "success"]
            left = bool(st) and not built and signer.get("status") == "completed"
        def step_min(prefix):  # minutes the signer spent in its first step named prefix...
            st = next((x for x in (signer or {}).get("steps", []) if x["name"].startswith(prefix)), None)
            return mins(t(st.get("started_at")), t(st.get("completed_at"))) if st else None
        summary = {"run": r["id"], "event": r["event"], "sha": r["head_sha"][:9], "created": r["created_at"],
                   "status": r["status"], "conclusion": r.get("conclusion"),
                   "signer_from_push_min": mins(t0, t(signer.get("started_at"))) if signer else None,
                   "signer_queue_min": mins(t(signer.get("created_at")), t(signer.get("started_at"))) if signer else None,
                   "signer_run_min": mins(t(signer.get("started_at")), t(signer.get("completed_at"))) if signer else None,
                   "push_to_signer_end_min": mins(t0, t(signer.get("completed_at"))) if signer else None,
                   "signer_runner": signer.get("runner_name") if signer else None,
                   "signer_left_slot": left,
                   # The glaeda hook's whole-Mac claim waits inside "Set up runner" for the Mac to drain.
                   "signer_setup_min": step_min("Set up runner"),
                   "signer_tree_wait_min": step_min("Wait for the build commit's tree-commit marker"),
                   "jobs": rows}
        out.append(summary)
    if a.json:
        json.dump(out, sys.stdout, indent=1); print(); return
    for s in out:
        print(f"\n## run {s['run']} {s['event']} {s['sha']} created {s['created']} {s['status']}/{s['conclusion']}")
        print(f"push->signer start {fmt(s['signer_from_push_min'])} min | signer queue {fmt(s['signer_queue_min'])} | "
              f"signer run {fmt(s['signer_run_min'])} | push->signer end {fmt(s['push_to_signer_end_min'])} | "
              f"runner {s['signer_runner']} | set up runner {fmt(s['signer_setup_min'])} | "
              f"tree-marker wait {fmt(s['signer_tree_wait_min'])} | left slot without building: {s['signer_left_slot']}")
        print("| job | on path | queue min | run min | start from push | runner | labels | result |")
        print("|---|---|---|---|---|---|---|---|")
        for j in sorted(s["jobs"], key=lambda j: (j["from_push_min"] is None, j["from_push_min"] or 0)):
            print(f"| {j['job'][:60]} | {'yes' if j['on_path'] else ''} | {fmt(j['queue_min'])} | {fmt(j['run_min'])} | "
                  f"{fmt(j['from_push_min'])} | {j['runner'] or ''} | {j['labels']} | {j['conclusion'] or j['status']} |")
    print("\n## summary")
    print("| run | event | sha | push->signer start | signer queue | set up runner | tree wait | signer run | push->signer end | left slot |")
    print("|---|---|---|---|---|---|---|---|---|---|")
    for s in out:
        print(f"| {s['run']} | {s['event']} | {s['sha']} | {fmt(s['signer_from_push_min'])} | {fmt(s['signer_queue_min'])} | "
              f"{fmt(s['signer_setup_min'])} | {fmt(s['signer_tree_wait_min'])} | "
              f"{fmt(s['signer_run_min'])} | {fmt(s['push_to_signer_end_min'])} | {s['signer_left_slot']} |")

if __name__ == "__main__":
    main()
