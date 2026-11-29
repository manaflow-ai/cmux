#!/usr/bin/env python3
"""cmux-next.yml request-cmux-next-dev-publish: "Record source queue and handoff receipt".

Writes the exact-SHA handoff receipt (queue and compile times, runner evidence) from the run's jobs and run JSON.
Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py).
Usage: cmux-next-dev-handoff-receipt.py JOBS_JSON RUN_JSON RUN_ID SOURCE_SHA STEP_SUMMARY RECEIPT_OUT
"""
import datetime as dt, json, pathlib, sys
jobs = json.loads(pathlib.Path(sys.argv[1]).read_text())["jobs"]
run = json.loads(pathlib.Path(sys.argv[2]).read_text())
run_id, source_sha, summary, receipt_path = sys.argv[3:]
candidates = [j for j in jobs if j.get("name") == "cmux NEXT DEV Release compile"]
if len(candidates) != 1 or candidates[0].get("conclusion") != "success":
    raise SystemExit(f"DEV Release compile receipt invalid: {candidates}")
job = candidates[0]
parse = lambda value: dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
run_started, compile_started, completed = map(parse, (run["created_at"], job["started_at"], job["completed_at"]))
receipt = {
    "schema": "cmux-next-dev-handoff-v1", "source_run_id": int(run_id), "source_sha": source_sha,
    "source_run_started_at": run_started.isoformat(), "compile_started_at": compile_started.isoformat(),
    "compile_completed_at": completed.isoformat(), "handoff_requested_at": dt.datetime.now(dt.timezone.utc).isoformat(),
    "queue_ms": max(0, int((compile_started - run_started).total_seconds() * 1000)),
    "compile_ms": max(0, int((completed - compile_started).total_seconds() * 1000)),
    "runner_name": job.get("runner_name"), "runner_labels": job.get("labels", []),
}
out = pathlib.Path(receipt_path)
out.write_text(json.dumps(receipt, indent=2) + "\n")
pathlib.Path(summary).write_text("## cmux NEXT DEV handoff\n" + "\n".join(f"- {k}: `{receipt[k]}`" for k in ("source_run_id", "source_sha", "queue_ms", "compile_ms", "runner_name")) + "\n")
print(json.dumps(receipt, sort_keys=True))
