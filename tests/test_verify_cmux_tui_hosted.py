#!/usr/bin/env python3
"""scripts/verify-cmux-tui-hosted.sh never cancels its hosted run when the wait ends.

Run 42503576472 (2026-11-08) was cancelled by its own wrapper 5 minutes into a
6-hour wait: ci-owned-pool-rescue cancelled attempt 1 and re-ran it, cmux-gh
wait ruled on the cancelled attempt, and the wrapper read the re-run as "queued"
and ran `gh run cancel`. This drives the real script against stub gh, cmux-gh
and git ls-remote (no network) and checks what it does to the run:

- at the deadline it does not cancel, prints how to keep waiting, and exits 3;
- a waiter that returns before the run is done is started again;
- a run cancelled by someone else and re-run within the rescue window is followed,
  and a deadline inside that window is "still running", not a failure;
- cmux-gh down (exit 3) gives one round of gh run watch, then cmux-gh again;
- rounds are spaced, so a waiter that returns at once does not spin on the API;
- --cancel-on-timeout cancels at the deadline;
- Ctrl-C (SIGINT to the process group) cancels; SIGTERM or SIGHUP to the script does not;
- a dispatch that gets HTTP 5xx is tried again (3 tries), a run GitHub created anyway is adopted,
  and when every try fails the script says no run was created;
- a refusal that names when it can be retried ("retry after 18:40Z (reset)") is waited out, bounded, instead
  of spending every try inside the window the refusal already named (2026-11-22: two verifies lost this way);
- a 404 or 500 on the first read of the new run is not a failure: the script names the run,
  waits on it with cmux-gh, and checks its revision before it accepts an artifact;
- a run state the script cannot read is never "still running": it reads only fields gh has, and after a few
  unreadable reads in a row it exits 5 naming the error and the run (cmuxterm-hq#10604);
- one open run per commit, mode and filter: while a run this script dispatched for the same
  commit and filter is still open, it does not dispatch, names that run and exits 4; an open
  run of another filter or another commit, or a finished run, does not stop a dispatch.
  About 37 cmux-tui runs queued on 2026-11-09, often several for one commit.
"""

from __future__ import annotations

import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

sys.path.insert(0, str(Path(__file__).resolve().parent))
from real_git import real_git as resolve_real_git, run_bounded  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "verify-cmux-tui-hosted.sh"
RUN_ID = "4242"

GH_STUB = r"""#!/usr/bin/env bash
echo "gh $*" >> "$STUB_DIR/calls.log"
case "$*" in
  api*)
    # FAKE_DISPATCH_FAILS: how many dispatches answer HTTP 502 (FAKE_DISPATCH_CODE) first.
    n=$(cat "$STUB_DIR/dispatches" 2>/dev/null || echo 0)
    echo $((n + 1)) > "$STUB_DIR/dispatches"
    if (( n < ${FAKE_DISPATCH_FAILS:-0} )); then
      # FAKE_DISPATCH_REFUSAL_IN: answer like the gh-quota shim with a spent REST bucket, naming the
      # reset instant that many seconds from now (no HTTP code: the script may try again).
      if [[ -n "${FAKE_DISPATCH_REFUSAL_IN:-}" ]]; then
        at="$(date -u -d "+${FAKE_DISPATCH_REFUSAL_IN} seconds" +%H:%M:%S 2>/dev/null \
          || date -u -v+"${FAKE_DISPATCH_REFUSAL_IN}"S +%H:%M:%S)"
        echo "gh-quota: refused: GitHub's REST rate limit is spent for login until ${at}Z (reset); next: retry after ${at}Z (reset); nothing is sent to GitHub before then (why: guard-why)" >&2
        exit 1
      fi
      echo "gh: Server Error (HTTP ${FAKE_DISPATCH_CODE:-502})" >&2
      exit 1
    fi
    echo __RUN_ID__ ;;
  "run list"*--commit*)
    # The open-run lookup: one run per line, "id<TAB>status<TAB>title<TAB>url" (the
    # script's --jq asks for @tsv). The test writes the lines to $STUB_DIR/open-runs.
    if [[ "${FAKE_OPEN_LIST_FAILS:-0}" == 1 ]]; then echo "gh: Server Error (HTTP 503)" >&2; exit 1; fi
    cat "$STUB_DIR/open-runs" 2>/dev/null || true ;;
  "run list"*)
    if [[ "${FAKE_LIST_FAILS:-0}" == 1 ]]; then echo "gh: Server Error (HTTP 503)" >&2; exit 1; fi
    # FAKE_LIST_FINDS=1: GitHub created the run despite the error, and lists it.
    if [[ "${FAKE_LIST_FINDS:-0}" == 1 ]]; then echo __RUN_ID__; fi ;;
  *headSha*)
    # FAKE_IDENTITY_FAILS: how many identity reads fail first (FAKE_IDENTITY_CODE, default 404:
    # GitHub answers 404 or 500 for a few seconds after it creates a run). FAKE_IDENTITY_SHA
    # answers another commit (a run of another revision).
    n=$(cat "$STUB_DIR/identity-reads" 2>/dev/null || echo 0)
    echo $((n + 1)) > "$STUB_DIR/identity-reads"
    if (( n < ${FAKE_IDENTITY_FAILS:-0} )); then
      echo "failed to get run: HTTP ${FAKE_IDENTITY_CODE:-404}: Not Found (https://api.github.com/repos/manaflow-ai/cmux/actions/runs/__RUN_ID__)" >&2
      exit 1
    fi
    printf '%s\t%s\tworkflow_dispatch\n' "${FAKE_IDENTITY_SHA:-$(cat "$STUB_DIR/head")}" "$(cat "$STUB_DIR/branch")" ;;
  *"--json jobs"*)
    # The fail-fast read: one "name<TAB>url" line per job whose "Fail fast (cancel the run)"
    # step cancelled the run (fail_fast_filter_names_the_job runs the real filter).
    if [[ "${FAKE_FAIL_FAST:-0}" == 1 ]]; then
      printf 'Rust MSRV (1.91)\thttps://github.com/manaflow-ai/cmux/actions/runs/__RUN_ID__/job/7\n'
    fi ;;
  *status,conclusion*)
    # Like the installed gh: a --json field it does not have is refused, and the read fails.
    if [[ "${FAKE_GH_FIELDS:-}" == old && "$*" == *attempt* ]]; then
      printf 'Unknown JSON field: "attempt"\nAvailable fields:\n  conclusion\n  status\n' >&2
      exit 1
    fi
    # FAKE_VIEW_FAILS: how many state reads fail first (a 502, a dropped connection).
    f=$(cat "$STUB_DIR/view-reads" 2>/dev/null || echo 0)
    echo $((f + 1)) > "$STUB_DIR/view-reads"
    if (( f < ${FAKE_VIEW_FAILS:-0} )); then
      echo "gh: Server Error (HTTP 502)" >&2
      exit 1
    fi
    n=$(cat "$STUB_DIR/views" 2>/dev/null || echo 0)
    echo $((n + 1)) > "$STUB_DIR/views"
    IFS=';' read -ra states <<< "$FAKE_STATES"
    (( n >= ${#states[@]} )) && n=$((${#states[@]} - 1))
    state="${states[$n]}"
    # Answer the way the --jq the script passed would: @tsv is tab separated.
    if [[ "$*" == *'@tsv'* ]]; then printf '%s\n' "$state" | tr '|' '\t'; else printf '%s\n' "$state"; fi ;;
  "run cancel"*) exit 0 ;;
  "run watch"*) exit 0 ;;
  "run download"*) exit 9 ;;
  *log-failed*) echo "(failed log)" ;;
esac
""".replace("__RUN_ID__", RUN_ID)

CMUX_GH_STUB = r"""#!/usr/bin/env bash
# Like cmux-gh wait: exit 2 once --timeout passes (FAKE_WAITER_SLEEP is how
# long the run takes to look decided), else FAKE_WAITER_STATUS (default 1).
echo "cmux-gh $*" >> "$STUB_DIR/calls.log"
timeout=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--timeout" ]]; then timeout="$2"; fi
  shift
done
wait_for="${FAKE_WAITER_SLEEP:-0}"
if [[ -n "$timeout" && "$wait_for" -ge "$timeout" ]]; then
  sleep "$timeout"
  echo "run: timeout (stub)"
  exit 2
fi
if [[ "$wait_for" -gt 0 ]]; then sleep "$wait_for"; fi
echo "run: FAILURE (stub)"
exit "${FAKE_WAITER_STATUS:-1}"
"""

GIT_STUB = r"""#!/usr/bin/env bash
if [[ " $* " == *" ls-remote "* ]]; then
  printf '%s\trefs/heads/%s\n' "$(cat "$STUB_DIR/head")" "$(cat "$STUB_DIR/branch")"
  exit 0
fi
exec "$REAL_GIT" "$@"
"""


class Sandbox:
    """A clean checkout holding the script, with stubs first on PATH."""

    def __init__(self) -> None:
        self.dir = Path(tempfile.mkdtemp(prefix="verify-hosted-test."))
        self.groups: list[int] = []
        self.repo = self.dir / "repo"
        self.bin = self.dir / "bin"
        (self.repo / "scripts").mkdir(parents=True)
        self.bin.mkdir()
        shutil.copy2(SCRIPT, self.repo / "scripts" / SCRIPT.name)
        # The git binary, never a wrapper on PATH that would exec GIT_STUB again (tests/real_git.py).
        real_git = resolve_real_git()
        self.env = git_fixture_env.fixture_env({
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": str(self.dir),
            "TMPDIR": str(self.dir),
            "STUB_DIR": str(self.dir),
            "REAL_GIT": real_git,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com",
        })
        for name, body in (("gh", GH_STUB), ("cmux-gh", CMUX_GH_STUB), ("git", GIT_STUB)):
            path = self.bin / name
            path.write_text(body, encoding="utf-8")
            path.chmod(0o755)
        # If both clients exist, every round should use the primary command.
        alias = self.bin / "glaeda-gh"
        alias.write_text("#!/bin/sh\necho legacy-client >> \"$STUB_DIR/calls.log\"\nexit 3\n", encoding="utf-8")
        alias.chmod(0o755)
        git = [real_git, "-C", str(self.repo)]
        run_bounded(git + ["init", "-q", "-b", "verify-test"], check=True, env=self.env, timeout=60)
        run_bounded(git + ["add", "-A"], check=True, env=self.env, timeout=60)
        run_bounded(git + ["commit", "-q", "-m", "fixture"], check=True, env=self.env, timeout=60)
        run_bounded(git + ["remote", "add", "origin", "https://github.com/manaflow-ai/cmux"], check=True, env=self.env, timeout=60)
        head = run_bounded(git + ["rev-parse", "HEAD"], check=True, env=self.env,
                              capture_output=True, text=True).stdout.strip()
        (self.dir / "head").write_text(head, encoding="utf-8")
        (self.dir / "branch").write_text("verify-test", encoding="utf-8")

    def start(self, args: list[str], **env: str) -> subprocess.Popen[str]:
        # Fast defaults a case may override.
        full_env = {**self.env, "CMUX_TUI_HOSTED_ROUND_SECONDS": "1", "CMUX_TUI_HOSTED_DISPATCH_BACKOFF_SECONDS": "1",
                    "CMUX_TUI_HOSTED_RESCUE_WINDOW_SECONDS": "5", **env}
        process = subprocess.Popen(["bash", f"scripts/{SCRIPT.name}", *args], cwd=self.repo, env=full_env,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                   start_new_session=True)
        self.groups.append(process.pid)
        return process

    def run(self, args: list[str], **env: str) -> tuple[int, str]:
        process = self.start(args, **env)
        try:
            output, _ = process.communicate(timeout=90)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            output, _ = process.communicate()
            return -1, output + "\n(test: the script did not end within 90 s)"
        return process.returncode, output

    def calls(self) -> list[str]:
        log = self.dir / "calls.log"
        return log.read_text(encoding="utf-8").splitlines() if log.exists() else []

    def count(self, prefix: str) -> int:
        return sum(1 for line in self.calls() if line.startswith(prefix))

    def head(self) -> str:
        return (self.dir / "head").read_text(encoding="utf-8").strip()

    def dispatched_request_id(self, args: list[str]) -> str:
        """Run the script once and return the request_id it dispatched, then forget the calls."""
        self.run(args, FAKE_STATES="completed|success|1", CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
        found = [part.split("=", 1)[1] for line in self.calls() for part in line.split()
                 if part.startswith("inputs[request_id]=")]
        assert len(found) == 1, self.calls()
        for name in ("calls.log", "dispatches", "views"):
            (self.dir / name).unlink(missing_ok=True)
        return found[0]

    def open_runs(self, *runs: tuple[str, str, str]) -> None:
        """Runs of this commit that the run list shows: (id, status, title) each."""
        lines = [f"{run_id}\t{status}\t{title}\thttps://github.com/manaflow-ai/cmux/actions/runs/{run_id}\n"
                 for run_id, status, title in runs]
        (self.dir / "open-runs").write_text("".join(lines), encoding="utf-8")

    def close(self) -> None:
        for group in self.groups:  # stub sleeps a killed waiter left behind
            try:
                os.killpg(group, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        shutil.rmtree(self.dir, ignore_errors=True)


def check(failures: list[str], name: str, ok: bool, box: Sandbox, output: str) -> None:
    if not ok:
        failures.append(f"{name}\n--- output ---\n{output}\n--- calls ---\n" + "\n".join(box.calls()))


def scenario(failures: list[str], name: str, test) -> None:
    box = Sandbox()
    try:
        test(failures, name, box)
    finally:
        box.close()


def dispatch_server_error_is_retried(failures: list[str], name: str, box: Sandbox) -> None:
    code, out = box.run(["--full"], FAKE_STATES="completed|success|1", FAKE_DISPATCH_FAILS="2",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, box.count("gh api -X POST") == 3 and box.count("gh run download") >= 1
          and "HTTP 502" in out, box, out)


def dispatch_server_errors_give_up_and_say_no_run(failures: list[str], name: str, box: Sandbox) -> None:
    code, out = box.run(["--full"], FAKE_STATES="completed|success|1", FAKE_DISPATCH_FAILS="9",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, code == 1 and box.count("gh api -X POST") == 3 and "no run was created" in out
          and box.count("cmux-gh wait run") == 0, box, out)


def dispatch_error_with_a_created_run_adopts_it(failures: list[str], name: str, box: Sandbox) -> None:
    # A 5xx can come after GitHub created the run: it is found by its request id, never dispatched twice.
    code, out = box.run(["--full"], FAKE_STATES="completed|success|1", FAKE_DISPATCH_FAILS="1", FAKE_LIST_FINDS="1",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, box.count("gh api -X POST") == 1 and box.count("gh run download") >= 1, box, out)


def dispatch_lookup_failure_does_not_dispatch_again(failures: list[str], name: str, box: Sandbox) -> None:
    # The run list fails in the same incident: the run may exist, so no second dispatch, and say how to check.
    code, out = box.run(["--full"], FAKE_STATES="completed|success|1", FAKE_DISPATCH_FAILS="9", FAKE_LIST_FAILS="1",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, code == 1 and box.count("gh api -X POST") == 1 and "gh run list --repo" in out
          and "HTTP 503" in out, box, out)


def dispatch_client_error_is_not_retried(failures: list[str], name: str, box: Sandbox) -> None:
    code, out = box.run(["--full"], FAKE_STATES="completed|success|1", FAKE_DISPATCH_FAILS="9",
                        FAKE_DISPATCH_CODE="422", CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, code == 1 and box.count("gh api -X POST") == 1 and "HTTP 422" in out, box, out)


def deadline_does_not_cancel(failures: list[str], name: str, box: Sandbox) -> None:
    code, out = box.run(["--full"], FAKE_STATES="queued||1", FAKE_WAITER_SLEEP="30",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="3")
    check(failures, name, code == 3 and box.count("gh run cancel") == 0
          and f"cmux-gh wait run manaflow-ai/cmux/{RUN_ID}" in out, box, out)


def early_waiter_return_waits_again(failures: list[str], name: str, box: Sandbox) -> None:
    code, out = box.run(["--full"], FAKE_STATES="queued||1;in_progress||1;completed|success|1",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, box.count("gh run cancel") == 0 and box.count("cmux-gh wait run") == 3
          and box.count("gh run download") >= 1 and "exited 1" in out, box, out)


def rescue_rerun_is_followed(failures: list[str], name: str, box: Sandbox) -> None:
    code, out = box.run(["--full"], FAKE_STATES="completed|cancelled|1;queued||2;completed|success|2",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, box.count("gh run cancel") == 0 and box.count("cmux-gh wait run") == 3
          and "waiting up to 5s for a re-run" in out and box.count("gh run download") >= 1, box, out)


def deadline_inside_rescue_window_is_still_running(failures: list[str], name: str, box: Sandbox) -> None:
    code, out = box.run(["--full"], FAKE_STATES="completed|cancelled|1", CMUX_TUI_HOSTED_TIMEOUT_SECONDS="3",
                        CMUX_TUI_HOSTED_RESCUE_WINDOW_SECONDS="60")
    check(failures, name, code == 3 and box.count("gh run cancel") == 0
          and box.count("gh run download") == 0, box, out)


def daemon_down_falls_back_for_one_round(failures: list[str], name: str, box: Sandbox) -> None:
    code, out = box.run(["--full"], FAKE_STATES="queued||1;queued||1;completed|success|1", FAKE_WAITER_STATUS="3",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, box.count("gh run cancel") == 0 and box.count("gh run watch") == 1
          and box.count("cmux-gh wait run") == 2 and box.count("gh run download") >= 1, box, out)


def cancelled_without_rerun_fails(failures: list[str], name: str, box: Sandbox) -> None:
    code, out = box.run(["--full"], FAKE_STATES="completed|cancelled|1", CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    # Rounds are CMUX_TUI_HOSTED_ROUND_SECONDS (1 s) apart over the 5 s window:
    # a dozen reads at most, not a spin on the API.
    views = box.count(f"gh run view --repo manaflow-ai/cmux {RUN_ID} --json status")
    check(failures, name, code == 1 and box.count("gh run cancel") == 0
          and box.count("gh run download") == 0 and 2 <= views <= 12, box, out)


def run_that_failed_fast_fails_at_once(failures: list[str], name: str, box: Sandbox) -> None:
    # A job failed and its fail-fast step cancelled the run: no rescue re-runs that,
    # so the script reports the failure now instead of waiting out the rescue window.
    code, out = box.run(["--full"], FAKE_STATES="completed|cancelled|1", FAKE_FAIL_FAST="1",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60", CMUX_TUI_HOSTED_RESCUE_WINDOW_SECONDS="600")
    check(failures, name, code == 1 and "fail fast" in out and "waiting up to" not in out
          and "Failed job: Rust MSRV (1.91) https://" in out
          and box.count("gh run cancel") == 0 and box.count("gh run download") == 0
          and box.count(f"gh run view --repo manaflow-ai/cmux {RUN_ID} --json jobs") == 1, box, out)


def focused_run_that_failed_fast_fails_at_once(failures: list[str], name: str, box: Sandbox) -> None:
    # Focused runs fail fast too: an MSRV or lint red at minute 15 no longer waits out a 60-minute
    # dogfood build, and the script reads that cancel as a failure, not a rescue.
    code, out = box.run(["--filter", "chatmux_relay"], FAKE_STATES="completed|cancelled|1", FAKE_FAIL_FAST="1",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60", CMUX_TUI_HOSTED_RESCUE_WINDOW_SECONDS="600")
    check(failures, name, code == 1 and "fail fast" in out and "waiting up to" not in out
          and box.count("gh run cancel") == 0, box, out)


def dispatch_names_fail_fast_only_to_opt_out(failures: list[str], name: str, box: Sandbox) -> None:
    code, out = box.run(["--full"], FAKE_STATES="completed|failure|1", CMUX_TUI_HOSTED_TIMEOUT_SECONDS="5")
    default_ok = code == 1 and not any("fail_fast" in c for c in box.calls())
    box2 = Sandbox()
    try:
        code2, out2 = box2.run(["--full", "--no-fail-fast"], FAKE_STATES="completed|failure|1",
                               CMUX_TUI_HOSTED_TIMEOUT_SECONDS="5")
        opt_out_ok = code2 == 1 and sum("inputs[fail_fast]=false" in c for c in box2.calls()) == 1
    finally:
        box2.close()
    check(failures, name, default_ok and opt_out_ok, box, out + "\n--- --no-fail-fast ---\n" + out2)


def workflow_jobs_fail_fast(failures: list[str]) -> None:
    """Each test job of cmux-tui.yml ends with the step the script reads by name."""
    import yaml
    doc = yaml.safe_load((ROOT / ".github" / "workflows" / "cmux-tui.yml").read_text())
    exempt = {"validate-inputs", "build-artifacts", "hosted-verification"}
    bad = []
    for job_name, job in doc["jobs"].items():
        if job_name in exempt:
            continue
        last = (job.get("steps") or [{}])[-1]
        if (last.get("name") != "Fail fast (cancel the run)" or "failure()" not in str(last.get("if"))
                or "inputs.fail_fast != false" not in str(last.get("if"))
                # Both modes fail fast: a focused run's red is as final as a full run's.
                or "inputs.mode" in str(last.get("if"))
                # The cancel is the job's own write, never the workflow's
                # (tests/test_ci_workflow_permissions_are_job_scoped.py).
                or (job.get("permissions") or {}).get("actions") != "write"):
            bad.append(job_name)
    if bad or "fail_fast" not in doc[True]["workflow_dispatch"]["inputs"]:
        failures.append(f"cmux-tui.yml fail fast: jobs without the last step or a job-level actions: write: {bad}")


def fail_fast_filter_names_the_job(failures: list[str]) -> None:
    """The script's jq filter, run on the jobs of fail-fast run 46534332673 (2026-11-30).

    The job whose fail-fast step cancels the run ends "cancelled" itself, so a filter on
    conclusion "failure" matched nothing and the run waited out the rescue window as
    "cancelled outside this script". The filter picks the job by its step instead.
    """
    import json
    import subprocess
    script = (ROOT / "scripts" / "verify-cmux-tui-hosted.sh").read_text()
    match = re.search(r"^fail_fast_jobs_jq='(.*)'$", script, re.M)
    if not match:
        failures.append("fail fast filter: no fail_fast_jobs_jq='...' line in verify-cmux-tui-hosted.sh")
        return
    fixture = ROOT / "tests" / "fixtures" / "cmux_tui_fail_fast_run_46534332673_jobs.json"
    out = subprocess.run(["jq", "-r", match.group(1)], input=fixture.read_text(),
                         capture_output=True, text=True, check=False)
    want = "Rust MSRV (1.91)\thttps://github.com/manaflow-ai/cmux/actions/runs/46534332673/job/142256298882\n"
    if out.returncode != 0 or out.stdout != want:
        failures.append(f"fail fast filter on run 46534332673: got {out.stdout!r} {out.stderr!r}, want {want!r}")
    if '"conclusion": "cancelled"' not in json.dumps(json.loads(fixture.read_text())["jobs"][0]):
        failures.append("fail fast fixture: the failing job must keep its real conclusion, cancelled")


def cancel_on_timeout_flag_cancels(failures: list[str], name: str, box: Sandbox) -> None:
    code, out = box.run(["--cancel-on-timeout", "--full"], FAKE_STATES="queued||1", FAKE_WAITER_SLEEP="30",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="3")
    check(failures, name, code == 1 and box.count("gh run cancel") == 1, box, out)


def open_run_of_same_commit_and_filter_refuses(status: str):
    def test(failures: list[str], name: str, box: Sandbox) -> None:
        request_id = box.dispatched_request_id(["--filter", "alpha_test"])
        box.open_runs(("9001", status, f"cmux-tui focused {request_id} @ {box.head()}"))
        code, out = box.run(["--filter", "alpha_test"], FAKE_STATES="completed|success|1",
                            CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
        check(failures, name, code == 4 and box.count("gh api -X POST") == 0
              and "https://github.com/manaflow-ai/cmux/actions/runs/9001" in out
              and box.count("cmux-gh wait run") == 0, box, out)
    return test


def open_full_run_of_same_commit_refuses(failures: list[str], name: str, box: Sandbox) -> None:
    request_id = box.dispatched_request_id(["--full"])
    box.open_runs(("9002", "queued", f"cmux-tui full {request_id} @ {box.head()}"))
    code, out = box.run(["--full"], FAKE_STATES="completed|success|1", CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, code == 4 and box.count("gh api -X POST") == 0
          and "https://github.com/manaflow-ai/cmux/actions/runs/9002" in out, box, out)


def open_run_of_another_filter_dispatches(failures: list[str], name: str, box: Sandbox) -> None:
    other = box.dispatched_request_id(["--filter", "beta_test"])
    box.open_runs(("9003", "queued", f"cmux-tui focused {other} @ {box.head()}"))
    code, out = box.run(["--filter", "alpha_test"], FAKE_STATES="completed|success|1",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, box.count("gh api -X POST") == 1 and "runs/9003" not in out, box, out)


def open_run_of_another_mode_dispatches(failures: list[str], name: str, box: Sandbox) -> None:
    other = box.dispatched_request_id(["--full"])
    box.open_runs(("9004", "queued", f"cmux-tui full {other} @ {box.head()}"))
    code, out = box.run(["--filter", "alpha_test"], FAKE_STATES="completed|success|1",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, box.count("gh api -X POST") == 1, box, out)


def open_run_of_another_commit_dispatches(failures: list[str], name: str, box: Sandbox) -> None:
    request_id = box.dispatched_request_id(["--filter", "alpha_test"])
    other_sha = "0" * 40 if box.head() != "0" * 40 else "1" * 40
    box.open_runs(("9005", "queued", f"cmux-tui focused {request_id} @ {other_sha}"))
    code, out = box.run(["--filter", "alpha_test"], FAKE_STATES="completed|success|1",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, box.count("gh api -X POST") == 1, box, out)


def finished_run_of_same_commit_and_filter_dispatches(failures: list[str], name: str, box: Sandbox) -> None:
    request_id = box.dispatched_request_id(["--filter", "alpha_test"])
    box.open_runs(("9006", "completed", f"cmux-tui focused {request_id} @ {box.head()}"))
    code, out = box.run(["--filter", "alpha_test"], FAKE_STATES="completed|success|1",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, box.count("gh api -X POST") == 1, box, out)


def open_run_lookup_failure_still_dispatches(failures: list[str], name: str, box: Sandbox) -> None:
    # The lookup only saves Mac time; a failed list must not block verification.
    code, out = box.run(["--filter", "alpha_test"], FAKE_STATES="completed|success|1", FAKE_OPEN_LIST_FAILS="1",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, box.count("gh api -X POST") == 1, box, out)


def state_read_gh_cannot_answer_is_not_still_running(failures: list[str], name: str, box: Sandbox) -> None:
    """cmuxterm-hq#10604 (2026-11-14): the state read asked gh for `attempt`, which the installed gh does not have.
    Every read failed, the run read as "unknown", and "unknown" counted as not done: after cmux-gh said the run
    had succeeded, the script polled every round for its whole 2-hour wait and then exited 3, "still running".
    With a gh that refuses the field, a finished run is read and its result used."""
    started = time.monotonic()
    code, out = box.run(["--full"], FAKE_STATES="completed|success|1", FAKE_GH_FIELDS="old",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="45")
    check(failures, name, code != 3 and box.count("gh run download") >= 1 and box.count("gh run cancel") == 0
          and time.monotonic() - started < 30, box, out)


def unreadable_state_ends_the_wait_and_says_so(failures: list[str], name: str, box: Sandbox) -> None:
    """A state that cannot be read is not "still running": after a few failed reads in a row the script stops
    waiting, names the read's error and the run, exits 5, and leaves the run alone."""
    started = time.monotonic()
    code, out = box.run(["--full"], FAKE_STATES="completed|success|1", FAKE_VIEW_FAILS="99",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="45")
    check(failures, name, code == 5 and "HTTP 502" in out and f"actions/runs/{RUN_ID}" in out
          and box.count("gh run download") == 0 and box.count("gh run cancel") == 0
          and time.monotonic() - started < 30, box, out)


def one_failed_state_read_waits_again(failures: list[str], name: str, box: Sandbox) -> None:
    code, out = box.run(["--full"], FAKE_STATES="completed|success|1", FAKE_VIEW_FAILS="1",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="45")
    check(failures, name, box.count("gh run download") >= 1 and box.count("gh run cancel") == 0, box, out)


def first_run_read_failure_waits_on_the_run(code_name: str):
    """Run 42688604218 (2026-11-09): the dispatch created the run, the first read of it
    answered HTTP 404, and the script exited 1 with the run still going. Run 42688525295
    (#39820) got HTTP 500 the same way. The script now names the run, hands the wait to
    cmux-gh wait run, and checks the run's revision once it can read it."""
    def test(failures: list[str], name: str, box: Sandbox) -> None:
        code, out = box.run(["--full"], FAKE_STATES="completed|success|1", FAKE_IDENTITY_FAILS="1",
                            FAKE_IDENTITY_CODE=code_name, CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
        check(failures, name, box.count("gh api -X POST") == 1
              and box.count(f"cmux-gh wait run manaflow-ai/cmux/{RUN_ID}") >= 1
              and box.count("gh run download") >= 1 and box.count("gh run cancel") == 0
              and f"actions/runs/{RUN_ID}" in out, box, out)
    return test


def unreadable_run_is_refused_before_download(failures: list[str], name: str, box: Sandbox) -> None:
    # The revision is never confirmed: no artifact from that run is accepted.
    code, out = box.run(["--full"], FAKE_STATES="completed|success|1", FAKE_IDENTITY_FAILS="99",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, code == 1 and box.count("cmux-gh wait run") >= 1
          and box.count("gh run download") == 0 and box.count("gh run cancel") == 0
          and f"actions/runs/{RUN_ID}" in out, box, out)


def late_read_of_another_revision_is_refused(failures: list[str], name: str, box: Sandbox) -> None:
    code, out = box.run(["--full"], FAKE_STATES="completed|success|1", FAKE_IDENTITY_FAILS="1",
                        FAKE_IDENTITY_SHA="f" * 40, CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, code == 1 and box.count("gh run download") == 0
          and "is not this revision" in out, box, out)


def signal_case(signum: int, whole_group: bool, want_cancels: int, want_code: int):
    def test(failures: list[str], name: str, box: Sandbox) -> None:
        process = box.start(["--full"], FAKE_STATES="queued||1", FAKE_WAITER_SLEEP="60",
                            CMUX_TUI_HOSTED_TIMEOUT_SECONDS="120")
        deadline = time.monotonic() + 30
        while box.count("cmux-gh wait run") == 0 and time.monotonic() < deadline:
            if process.poll() is not None:
                break
            time.sleep(0.1)  # the waiter stub has not started yet; bounded by the deadline above
        if whole_group:
            os.killpg(process.pid, signum)  # what Ctrl-C does: the whole foreground group
        else:
            os.kill(process.pid, signum)  # what a harness that ends the command does
        try:
            output, _ = process.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            output, _ = process.communicate()
        check(failures, name, process.returncode == want_code and box.count("gh run cancel") == want_cancels,
              box, output)
    return test


def dispatch_waits_out_a_named_reset(failures: list[str], name: str, box: Sandbox) -> None:
    """Both of 2026-11-22's verifies died with "no run was created": three dispatch tries spent in
    two seconds against a gh-quota refusal that said "retry after 18:40Z (reset)". With the backoff
    at 0, any pause here is the time the refusal named."""
    started = time.monotonic()
    code, out = box.run(["--full"], FAKE_STATES="completed|success|1", FAKE_DISPATCH_FAILS="1",
                        FAKE_DISPATCH_REFUSAL_IN="3", CMUX_TUI_HOSTED_DISPATCH_BACKOFF_SECONDS="0",
                        CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    took = time.monotonic() - started
    check(failures, name, box.count("gh api -X POST") == 2 and "for the time the refusal names" in out
          and took >= 2 and box.count("gh run download") >= 1, box, out + f"\n(took {took:.1f} s)")


def named_reset_wait_is_bounded(failures: list[str], name: str, box: Sandbox) -> None:
    """A refusal naming an hour away may not park the dispatch for an hour: the wait is capped by
    CMUX_TUI_HOSTED_DISPATCH_RESET_WAIT_SECONDS, and a cap of 0 falls back to the backoff."""
    code, out = box.run(["--full"], FAKE_STATES="completed|success|1", FAKE_DISPATCH_FAILS="1",
                        FAKE_DISPATCH_REFUSAL_IN="3600", CMUX_TUI_HOSTED_DISPATCH_BACKOFF_SECONDS="1",
                        CMUX_TUI_HOSTED_DISPATCH_RESET_WAIT_SECONDS="2", CMUX_TUI_HOSTED_TIMEOUT_SECONDS="60")
    check(failures, name, box.count("gh api -X POST") == 2 and "waiting 2 s for the time the refusal names" in out
          and box.count("gh run download") >= 1, box, out)


def named_retry_time_is_read_the_way_refusals_write_it(failures: list[str], name: str, box: Sandbox) -> None:
    """The parser itself, against the forms a refusal uses: a bare HH:MM(:SS)Z, a full instant, a
    time already gone, and text that names none."""
    body = SCRIPT.read_text(encoding="utf-8")
    if "seconds_until_named_retry() {" not in body:
        check(failures, name, False, box, "the script reads no retry time a refusal names")
        return
    start = body.index("seconds_until_named_retry() {")
    end = body.index("\n}\n", start) + len("\n}\n")
    helper = body[start:end]
    now = time.time()

    def stamp(offset: float, form: str) -> str:
        return time.strftime(form, time.gmtime(now + offset))

    cases = [
        ("a spent REST bucket", "gh-quota: refused: GitHub's REST rate limit is spent for login until "
         + stamp(180, "%H:%M") + "Z (reset); next: retry after " + stamp(180, "%H:%M")
         + "Z (reset); nothing is sent to GitHub before then", range(1, 181)),
        ("seconds in the named time", "next: retry after " + stamp(200, "%H:%M:%S") + "Z", range(150, 201)),
        ("a full instant, over the cap", "retry after " + stamp(7200, "%Y-%m-%dT%H:%M:%SZ"), range(900, 901)),
        ("a time already gone", "retry after " + stamp(-60, "%H:%M:%S") + "Z", range(0, 1)),
        ("no time named", "gh: Server Error (HTTP 502)", range(0, 1)),
        ("a word that is not a time", "retry after the reset", range(0, 1)),
    ]
    program = helper + "\ndispatch_reset_wait=900\nseconds_until_named_retry \"$1\"\n"
    bad = []
    for case, text, want in cases:
        done = subprocess.run(["bash", "-c", program, "bash", text], capture_output=True, text=True)
        if done.returncode != 0 or not done.stdout.strip().isdigit() or int(done.stdout) not in want:
            bad.append(f"{case}: {text!r} -> {done.stdout!r} {done.stderr!r}, wanted {want}")
    check(failures, name, not bad, box, "\n".join(bad))


def main() -> int:
    if not shutil.which("bash") or not shutil.which("git"):
        print("bash and git are required", file=sys.stderr)
        return 1
    failures: list[str] = []
    for name, test in [
        ("a dispatch that gets HTTP 5xx is tried again", dispatch_server_error_is_retried),
        ("three 5xx dispatches give up and say no run was created", dispatch_server_errors_give_up_and_say_no_run),
        ("a 5xx dispatch whose run GitHub did create is adopted, not dispatched twice",
         dispatch_error_with_a_created_run_adopts_it),
        ("a failed run lookup after a 5xx does not dispatch again", dispatch_lookup_failure_does_not_dispatch_again),
        ("a refusal naming a retry time is waited out, not spent against", dispatch_waits_out_a_named_reset),
        ("the wait for a named retry time is bounded", named_reset_wait_is_bounded),
        ("the named retry time is read the way refusals write it",
         named_retry_time_is_read_the_way_refusals_write_it),
        ("a 4xx dispatch is not tried again", dispatch_client_error_is_not_retried),
        ("at the deadline the run is not cancelled and the script exits 3", deadline_does_not_cancel),
        ("a waiter that returns before the run is done is started again", early_waiter_return_waits_again),
        ("a run cancelled by the CI rescue and re-run is followed", rescue_rerun_is_followed),
        ("a run cancelled by someone else and not re-run fails without a cancel", cancelled_without_rerun_fails),
        ("a deadline inside the rescue window is still running (exit 3)", deadline_inside_rescue_window_is_still_running),
        ("cmux-gh down: one round of gh run watch, then cmux-gh again", daemon_down_falls_back_for_one_round),
        ("--cancel-on-timeout cancels at the deadline", cancel_on_timeout_flag_cancels),
        ("a run a job cancelled (fail fast) fails at once, no rescue wait", run_that_failed_fast_fails_at_once),
        ("a focused run a job cancelled (fail fast) fails at once", focused_run_that_failed_fast_fails_at_once),
        ("the dispatch names fail_fast only for --no-fail-fast", dispatch_names_fail_fast_only_to_opt_out),
        ("Ctrl-C cancels the run", signal_case(signal.SIGINT, True, 1, 130)),
        ("SIGTERM does not cancel the run", signal_case(signal.SIGTERM, False, 0, 143)),
        ("SIGHUP does not cancel the run", signal_case(signal.SIGHUP, False, 0, 129)),
        ("a queued run of the same commit and filter: no dispatch, exit 4",
         open_run_of_same_commit_and_filter_refuses("queued")),
        ("an in-progress run of the same commit and filter: no dispatch, exit 4",
         open_run_of_same_commit_and_filter_refuses("in_progress")),
        ("a waiting run of the same commit and filter: no dispatch, exit 4",
         open_run_of_same_commit_and_filter_refuses("waiting")),
        ("an open full run of the same commit: no second full dispatch, exit 4", open_full_run_of_same_commit_refuses),
        ("an open run of another filter does not stop a dispatch", open_run_of_another_filter_dispatches),
        ("an open full run does not stop a focused dispatch", open_run_of_another_mode_dispatches),
        ("an open run of another commit does not stop a dispatch", open_run_of_another_commit_dispatches),
        ("a finished run of the same commit and filter does not stop a dispatch",
         finished_run_of_same_commit_and_filter_dispatches),
        ("a failed open-run lookup still dispatches", open_run_lookup_failure_still_dispatches),
        ("a 404 on the first read of the new run: wait on it, do not exit 1",
         first_run_read_failure_waits_on_the_run("404")),
        ("a 500 on the first read of the new run: wait on it, do not exit 1",
         first_run_read_failure_waits_on_the_run("500")),
        ("a run whose revision is never read is refused before download", unreadable_run_is_refused_before_download),
        ("a late read that shows another revision is refused", late_read_of_another_revision_is_refused),
        ("a state read gh cannot answer is not \"still running\" (cmuxterm-hq#10604)",
         state_read_gh_cannot_answer_is_not_still_running),
        ("a state that stays unreadable ends the wait with exit 5, run untouched", unreadable_state_ends_the_wait_and_says_so),
        ("one failed state read waits again", one_failed_state_read_waits_again),
    ]:
        scenario(failures, name, test)
    workflow_jobs_fail_fast(failures)
    fail_fast_filter_names_the_job(failures)
    if failures:
        print("\n\n".join(f"FAIL: {f}" for f in failures), file=sys.stderr)
        return 1
    print("ok: verify-cmux-tui-hosted.sh leaves its run alone unless Ctrl-C or --cancel-on-timeout says otherwise,"
          " and keeps one open run per commit, mode and filter")
    return 0


if __name__ == "__main__":
    sys.exit(main())
