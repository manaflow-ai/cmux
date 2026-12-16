#!/usr/bin/env python3
"""The API call log names the calls it could not see, and the token hour each gh call drew on.

On 2026-11-21 the repository's self-hosted GITHUB_TOKEN hour ran dry about every hour (15:49, 16:12, 17:28,
18:46, 19:48 and 20:44Z), and the production promote gates read their staging runs from it. A 5-second sampler on
it (ci-token-budget-sampler.yml, run 44946812143) measured about 8,000 calls an hour, but the `gh-call` lines in
174 self-hosted job logs and 76 main gate logs of the same ten minutes named only a few dozen of them. The log
could not see:

- `python3 -I` / `python3 -E` scripts: isolated mode ignores PYTHONPATH, so sitecustomize.py never loaded;
- curl to api.github.com;
- which token hour a gh call drew on: the shim logs no rate-limit headers, and gh shows them only through
  flags that change what the step sees.

env.sh now wraps python3/python and curl in the step shell, and the gh shim reads GET /rate_limit (which costs
no quota) once per token, so every token's calls carry its hour's reset. None of it changes what a step sees.

Run: python3 tests/test_ci_api_call_log_blind_spots.py
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import re
import unittest
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LOG = ROOT / "scripts" / "ci" / "api_call_log"


def gh_calls(text: str) -> list[list[str]]:
    return [line.split("gh-call\t", 1)[1].split("\t") for line in text.splitlines() if "gh-call\t" in line]


class BlindSpots(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp(prefix="api-call-log-"))
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.temp = self.root / "runner-temp"
        self.temp.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        # A gh that answers `gh api rate_limit` like GitHub and anything else with "ok".
        self.write_exe("gh", """#!/bin/sh
            case "$*" in
              *rate_limit*) printf '4321\\t679\\t1795297923\\n' ;;
              *) echo ok ;;
            esac
            """)
        # A curl that writes GitHub's rate-limit headers where -D asks and prints a body.
        self.write_exe("curl", """#!/bin/sh
            out=""
            while [ $# -gt 0 ]; do
              case "$1" in -D) out=$2; shift ;; esac
              shift
            done
            if [ -n "$out" ]; then
              printf 'HTTP/2 200\\r\\nx-ratelimit-limit: 5000\\r\\nx-ratelimit-remaining: 680\\r\\nx-ratelimit-used: 4320\\r\\nx-ratelimit-reset: 1795297923\\r\\nx-ratelimit-resource: core\\r\\n\\r\\n' > "$out"
            fi
            echo '{"body":true}'
            """)

    def write_exe(self, name: str, text: str) -> None:
        path = self.bin / name
        path.write_text(textwrap.dedent(text))
        path.chmod(0o755)

    def step(self, script: str, *, extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess:
        """One `run:` step: bash -e with BASH_ENV at the checkout's env.sh, as the workflows set it. On a host with
        no /proc (macOS) the lines wait in pending.log, printed by the next bash step: this test reads both."""
        env = {k: v for k, v in os.environ.items() if not k.startswith(("API_CALL_LOG", "GITHUB_", "GH_", "PYTHON"))}
        env.update(PATH=f"{self.bin}:{os.environ['PATH']}", RUNNER_TEMP=str(self.temp),
                   RUNNER_OS="macOS" if sys.platform == "darwin" else "Linux", BASH_ENV=str(LOG / "env.sh"),
                   GITHUB_WORKFLOW="wf", GITHUB_JOB="job", GH_TOKEN="test-token-not-real")
        env.update(extra_env or {})
        # The runner writes each step to $RUNNER_TEMP/<guid>.sh and runs bash on that file.
        path = self.temp / f"{uuid.uuid4()}.sh"
        path.write_text(script + "\n")
        return subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", str(path)], cwd=self.root,
                              env=env, capture_output=True, text=True, timeout=60)

    def lines(self, done: subprocess.CompletedProcess) -> list[list[str]]:
        pending = self.temp / "api-call-log" / "pending.log"
        return gh_calls(done.stderr + (pending.read_text() if pending.exists() else ""))

    def test_step_bootstrap_survives_nounset_and_nested_shells(self) -> None:
        done = self.step("set -u; printf 'outer\\n'; bash -euo pipefail -c \"printf 'nested\\n'\"")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.splitlines(), ["outer", "nested"])

    def test_python_in_isolated_mode_gets_the_hook(self) -> None:
        script = self.root / "probe.py"
        script.write_text("import http.client, sys\n"
                          "print('hooked' if getattr(http.client, '_api_call_log_installed', False) else 'bare')\n"
                          "print('argv', sys.argv[1:])\n"
                          "print('main', __name__)\n")
        for flags in ("-I", "-E", "-IB"):
            with self.subTest(flags=flags):
                done = self.step(f"python3 {flags} {script} one 'two words'")
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertIn("hooked", done.stdout)
                self.assertIn("argv ['one', 'two words']", done.stdout)
                self.assertIn("main __main__", done.stdout)

    def test_isolated_python_keeps_its_exit_code_and_its_stdin(self) -> None:
        script = self.root / "exit.py"
        script.write_text("import sys\nsys.exit(int(sys.stdin.read().strip()))\n")
        done = self.step(f"echo 7 | python3 -I {script} || echo \"exit=$?\"")
        self.assertIn("exit=7", done.stdout)

    def test_isolated_python_module_and_command_modes_get_the_hook(self) -> None:
        done = self.step("python3 -I -c 'import http.client; print(getattr(http.client, \"_api_call_log_installed\", 0))'")
        self.assertEqual(done.stdout.strip(), "True", done.stderr)
        (self.root / "mod_probe.py").write_text("import http.client\nprint(getattr(http.client, '_api_call_log_installed', 0))\n")
        done = self.step(f"cd {self.root} && python3 -E -m mod_probe")
        self.assertEqual(done.stdout.strip(), "True", done.stderr)

    def test_curl_to_the_api_is_named_with_its_token_hour(self) -> None:
        done = self.step("curl -sS -H 'Authorization: Bearer test-token-not-real' "
                         "https://api.github.com/repos/o/r/actions/runs/123?per_page=1")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.strip(), '{"body":true}')
        (call,) = [c for c in self.lines(done) if "curl" in c[-1]]
        self.assertEqual(call[3:7], ["core", "4320", "680", "1795297923"])
        self.assertTrue(call[-1].startswith("GET /repos/o/r/actions/runs/{n} 200 [curl tok="), call)
        self.assertNotIn("test-token-not-real", done.stderr)

    def test_curl_that_dumps_its_own_headers_keeps_them(self) -> None:
        # The function adds -D only when the caller has none: curl keeps one -D, so theirs would be lost.
        done = self.step(f"curl -sS -D {self.root}/mine.txt https://api.github.com/rate_limit")
        self.assertEqual([c for c in self.lines(done) if "curl" in c[-1]], [])
        self.assertEqual(done.stdout.strip(), '{"body":true}')
        self.assertIn("x-ratelimit-used: 4320", (self.root / "mine.txt").read_text())

    def test_curl_elsewhere_is_not_named(self) -> None:
        done = self.step("curl -sS https://example.com/x")
        self.assertEqual(self.lines(done), [])

    def test_each_gh_token_names_its_hour_once(self) -> None:
        done = self.step("gh api repos/o/r/pulls/1 >/dev/null; gh pr view 1 >/dev/null")
        self.assertEqual(done.returncode, 0, done.stderr)
        calls = self.lines(done)
        buckets = [c for c in calls if "gh-bucket" in c[-1]]
        self.assertEqual(len(buckets), 1, calls)
        self.assertEqual(buckets[0][3:7], ["core", "4321", "679", "1795297923"])
        token = buckets[0][-1].split("tok=", 1)[1].rstrip("]")
        named = [c for c in calls if "gh-bucket" not in c[-1]]
        self.assertEqual(len(named), 2, calls)
        self.assertTrue(all(c[-1].endswith(f"tok={token}]") for c in named), calls)

    def test_gh_api_include_names_its_path(self) -> None:
        # `gh api -i` is --include, a flag with no value: the path after it (or after -H's value) is the endpoint.
        done = self.step("gh api -i -H 'If-None-Match: \"abc\"' repos/o/r/pulls/7/files >/dev/null; "
                         "gh api -i repos/o/r/pulls/7 >/dev/null; gh run watch -i 5 9 >/dev/null")
        self.assertEqual(done.returncode, 0, done.stderr)
        named = [c[-1].split(" [", 1)[0] for c in self.lines(done) if "gh-bucket" not in c[-1]]
        self.assertEqual(named[:2], ["GET /repos/o/r/pulls/{n}/files", "GET /repos/o/r/pulls/{n}"], named)
        self.assertTrue(named[2].startswith("GH run watch"), named)

    def spill_gh(self) -> None:
        """A gh whose hour depends on the token: the job token is on a 5,000 hour, pool-a has 9000 left, pool-b
        12000, pool-bad 11000 but answers every call 403. Anything else prints the token it ran with."""
        self.write_exe("gh", """#!/bin/sh
            case "$*" in
              *rate_limit*)
                case "$GH_TOKEN" in
                  job-token) printf '4990\\t10\\t1795297923\\n' ;;
                  pool-a) printf '3500\\t9000\\t1795297923\\n' ;;
                  pool-b) printf '500\\t12000\\t1795297923\\n' ;;
                  pool-bad) printf '1500\\t11000\\t1795297923\\n' ;;
                  *) printf '0\\t12500\\t1795297923\\n' ;;
                esac ;;
              *)
                if [ "$GH_TOKEN" = pool-bad ]; then echo "HTTP 403: Resource not accessible by integration" >&2; exit 1; fi
                echo "ran with $GH_TOKEN"
                echo "note on stderr" >&2 ;;
            esac
            """)

    def spill_step(self, script: str, pool: str = "pool-a pool-b", **extra_env: str) -> subprocess.CompletedProcess:
        return self.step(script, extra_env={"GH_TOKEN": "job-token", "GITHUB_REPOSITORY": "o/r",
                                            "CI_READ_POOL_TOKENS": pool, **extra_env})

    def test_a_read_on_the_job_token_spills_to_the_pool_token_with_most_left(self) -> None:
        self.spill_gh()
        commands = (
            "gh api repos/o/r/pulls/1 --jq .x",
            "gh pr view 1 --repo o/r",
            "gh pr diff -p 1 -R o/r",
            "gh pr checks --interval 5 1 -R o/r",
            "gh issue view --json number '#1' -R o/r",
            "gh run list -R o/r",
        )
        done = self.spill_step("; ".join(commands))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.splitlines(), ["ran with pool-b"] * len(commands))
        self.assertEqual(done.stderr.count("note on stderr"), len(commands), done.stderr)
        named = [c for c in self.lines(done) if "gh-bucket" not in c[-1]]
        self.assertEqual(len(named), len(commands), named)
        self.assertTrue(all(" spill=" in c[-1] for c in named), named)
        self.assertNotIn("pool-b", done.stderr.replace("ran with pool-b", ""))
        self.assertEqual(list((self.temp / "api-call-log").glob("pace-*")), [])

    def test_writes_other_repositories_and_unnamed_repos_stay_on_the_job_token(self) -> None:
        self.spill_gh()
        done = self.spill_step("gh api -X PATCH repos/o/r/pulls/1 -f title=t; gh api repos/o/r/issues/1/labels -f labels[]=x;"
                               " gh api repos/other/r/pulls/1; gh pr view 1; gh workflow run x.yml -R o/r;"
                               " gh api repos/o/r/pulls/1 --input - </dev/null; gh run download 5 -R o/r; gh api graphql -f query=q")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.splitlines(), ["ran with job-token"] * 8)
        self.assertFalse(any(" spill=" in c[-1] for c in self.lines(done)))

    def test_ambiguous_arguments_keep_the_job_token(self) -> None:
        self.spill_gh()
        commands = (
            "gh api repos/o/r/pulls/1 -XPATCH",
            "gh api repos/o/r/pulls/1 -ftitle=t",
            "gh api repos/o/r/pulls/1 -X GET -F payload=@- </dev/null",
            "gh api repos/o/r/pulls/1 -X GET --field=payload=@- </dev/null",
            "gh api repos/o/r/../different/pulls/1",
            "gh pr view -R o/r https://github.com/o/different/pull/1",
            "gh issue view -R o/r https://github.com/o/different/issues/1",
            "gh pr view -R o/r user:head-branch",
            "gh pr view -R o/r",
            "gh pr checks -R o/r --interval 10",
            "gh pr list -R o/r --search 'repo:o/another'",
            "gh issue list -R o/r -S 'repo:o/another'",
            "gh pr list -R o/r --search=repo:o/another",
            "gh pr checks -R o/r --interval 10 HTTPS://github.com/o/different/pull/1",
            "gh pr checks -R o/r 1 --interval HTTPS://github.com/o/different/pull/1",
            "GH_HOST=enterprise.example gh api repos/o/r/pulls/1",
        )
        done = self.spill_step("; ".join(commands))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.splitlines(), ["ran with job-token"] * len(commands))
        self.assertFalse(any(" spill=" in c[-1] for c in self.lines(done)))

    def test_a_job_token_on_a_bigger_hour_or_no_pool_never_spills(self) -> None:
        self.spill_gh()
        done = self.step("gh api repos/o/r/pulls/1", extra_env={"GH_TOKEN": "app-token", "GITHUB_REPOSITORY": "o/r",
                                                                 "CI_READ_POOL_TOKENS": "pool-a"})
        self.assertEqual(done.stdout.splitlines(), ["ran with app-token"])
        for pool in ("", "   "):
            done = self.spill_step("gh api repos/o/r/pulls/1", pool=pool)
            self.assertEqual(done.stdout.splitlines(), ["ran with job-token"], pool)
        done = self.step("gh api repos/o/r/pulls/1", extra_env={"GH_TOKEN": "job-token", "GITHUB_REPOSITORY": "o/r",
                                                                 "CI_READ_POOL_TOKENS": "pool-b",
                                                                 "API_CALL_LOG_READ_POOL": "off"})
        self.assertEqual(done.stdout.splitlines(), ["ran with job-token"])

    def test_a_pool_token_that_fails_runs_the_read_again_on_the_job_token(self) -> None:
        self.spill_gh()
        done = self.spill_step("gh api repos/o/r/pulls/1; echo status=$?", pool="pool-a pool-bad")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.splitlines(), ["ran with job-token", "status=0"])
        self.assertNotIn("403", done.stderr)
        calls = self.lines(done)
        (miss,) = [call[-1] for call in calls if call[-1].startswith("spill-miss")]
        (pace,) = list((self.temp / "api-call-log").glob("pace-*"))
        self.assertEqual(miss, f"spill-miss [gh tok={pace.name.removeprefix('pace-')}]")

    def test_the_superseded_build_prune_reads_a_deleted_run_as_gone_under_the_reserve(self) -> None:
        # Storage maintenance's prune (run 49156413956, 2026-12-13 20:00Z) reads the run of every nightly DMG and
        # takes a 404 as "the run was deleted". The pool token got the 404; the shim ran the read again on the job
        # token, whose shared hour was under the attest reserve's floor a few minutes before its reset, and the
        # reserve answered "API rate limit exceeded" before gh_budget_wait.sh could wait it out. The 404 branch never
        # ran: red whenever the hour was under 200 when that read came, green otherwise.
        import time
        import yaml

        workflow = ROOT / ".github" / "workflows" / "storage-maintenance.yml"
        document = yaml.load(workflow.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
        (step,) = [s for s in document["jobs"]["r2-binaries"]["steps"] if s.get("name") == "Trunk commits, pins and windows"]
        step_env = {k: v for k, v in step.get("env", {}).items() if k.startswith("API_CALL_LOG")}
        reset = int(time.time()) + 1800
        self.write_exe("gh", f"""#!/bin/sh
            case "$*" in
              *rate_limit*)
                case "$GH_TOKEN" in
                  job-token) printf '4850\\t150\\t{reset}\\n' ;;
                  *) printf '36\\t12464\\t{reset}\\n' ;;
                esac ;;
              *)
                echo '{{"message":"Not Found"}}'
                echo "gh: Not Found (HTTP 404)" >&2
                exit 1 ;;
            esac
            """)
        read = (step["run"].split("if head_sha=", 1)[1].split("\n", 1)[0])
        self.assertIn('gh api "repos/$REPOSITORY/actions/runs/', read)
        done = self.spill_step('if gh api repos/o/r/actions/runs/5 --jq .head_sha 2> err.txt; then echo found; '
                               'elif grep -q "HTTP 404" err.txt; then echo gone; else cat err.txt >&2; exit 1; fi',
                               pool="pool-a", API_CALL_LOG_PACE="off", **step_env)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.splitlines()[-1:], ["gone"])
        self.assertNotIn("API rate limit exceeded", done.stderr)

    def test_a_path_without_curl_or_python_still_has_neither(self) -> None:
        # workers/iroh-v2's deploy guard refuses when `command -v curl` fails; a wrapper function named curl made it
        # succeed on a PATH with no curl (PR #49486's iroh-v2 backend job, 2026-11-21). The child bash inherits the
        # step's BASH_ENV, as a test harness's does.
        bare = self.root / "bare"
        bare.mkdir()
        for tool in ("bash", "date", "mkdir", "cp", "chmod", "dirname", "cat", "rm", "readlink", "mktemp", "tr", "awk"):
            found = shutil.which(tool)
            if found:
                (bare / tool).symlink_to(found)
        check = 'for c in curl python3 python; do command -v "$c" >/dev/null && echo "has $c" || echo "no $c"; done'
        # A shell that drops them from its own PATH later keeps the functions, but running one is still "not found".
        later = 'for c in curl python3; do "$c" --version >/dev/null 2>&1 && r=0 || r=$?; echo "$c $r"; done'
        done = self.step(f"PATH={bare} bash -c '{check}'; PATH={bare}; {later}")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.splitlines(), ["no curl", "no python3", "no python", "curl 127", "python3 127"])

    def test_a_script_the_step_runs_still_finds_python3_and_curl_on_path(self) -> None:
        # scripts/install-git-hooks.sh refuses a python3 that `command -v` does not name as an absolute path, and
        # test helpers keep `real_curl=$(command -v curl)`: a function named python3 or curl in their shell broke both.
        nested = self.root / "nested.sh"
        nested.write_text("#!/usr/bin/env bash\nset -e\n"
                          "for c in python3 curl; do printf '%s %s\\n' \"$c\" \"$(command -v $c)\"; done\n"
                          "type -t python3 curl\n")
        nested.chmod(0o755)
        # Exporting the step wrappers models a runner that carries shell functions into a child shell. The child
        # must clear those wrappers before sourcing BASH_ENV, otherwise command -v reports the function name.
        done = self.step(f"export -f python3 curl; {nested}; bash -c 'command -v python3'")
        self.assertEqual(done.returncode, 0, done.stderr)
        out = done.stdout.splitlines()
        self.assertEqual(out[0], f"python3 {shutil.which('python3', path=f'{self.bin}:{os.environ['PATH']}')}")
        self.assertEqual(out[1], f"curl {self.bin / 'curl'}")
        self.assertEqual(out[2:4], ["file", "file"])
        self.assertTrue(out[4].startswith("/"), out)

    def test_the_log_stays_on_at_any_hour(self) -> None:
        # It used to switch itself off between windows (2026-11-23, 11-28 20:00 UTC); now only the repository
        # variable API_CALL_LOG=off, read by each workflow's BASH_ENV, turns it off.
        real_date = shutil.which("date")
        for hour in ("2026112213", "2026112300", "2026112820", "2027010100"):
            with self.subTest(hour=hour):
                self.write_exe("date", f"""#!/bin/sh
                    [ "$*" = "-u +%Y%m%d%H" ] && {{ echo {hour}; exit 0; }}
                    exec {real_date} "$@"
                    """)
                done = self.step("gh api repos/o/r/pulls/1 >/dev/null")
                self.assertTrue([c for c in self.lines(done) if "pulls" in c[-1]], done.stderr)
                shutil.rmtree(self.temp / "api-call-log", ignore_errors=True)


class ShimPace(unittest.TestCase):
    """The gh shim keeps the GITHUB_TOKEN hour on pace (github_token_pace.py's line): a plain `gh` spent the hour
    without asking, so it ran dry 16-39 minutes in (ci-token-budget-sampler.yml, 2026-11-30)."""

    def setUp(self) -> None:
        BlindSpots.setUp(self)  # type: ignore[arg-type]
        self.probes = self.root / "probes"
        self.slept = self.root / "slept"
        # rate_limit answers from $FAKE_POOL ("used remaining reset"); every read is counted.
        self.write_exe("gh", f"""#!/bin/sh
            case "$*" in
              *rate_limit*) echo x >> {self.probes}; set -- $FAKE_POOL; printf '%s\\t%s\\t%s\\n' "$1" "$2" "$3" ;;
              *) echo ok ;;
            esac
            """)
        self.write_exe("fakesleep", f"""#!/bin/sh
            echo "$1" >> {self.slept}
            """)

    write_exe = BlindSpots.write_exe
    step = BlindSpots.step

    def pool(self, used: int, opened_ago: int) -> dict[str, str]:
        import time
        reset = int(time.time()) - opened_ago + 3600
        # PACE_FROM=0: these tests are about the pace itself, from the job's first call.
        return {"FAKE_POOL": f"{used} {5000 - used} {reset}", "API_CALL_LOG_PACE_SLEEP": str(self.bin / "fakesleep"),
                "API_CALL_LOG_PACE_FROM": "0",
                # The attest reserve (ShimReserve) has its own tests; here the pace alone reads the hour.
                "API_CALL_LOG_RESERVE": "on"}

    def sleeps(self) -> list[int]:
        return [int(x) for x in self.slept.read_text().split()] if self.slept.exists() else []

    def test_ahead_of_pace_sleeps_to_the_line_and_says_so(self) -> None:
        # 10 minutes in, the line allows 5000 * (0.04 + 0.96 / 6) = 1000; 1100 used is 75 s ahead (80 a minute).
        done = self.step("gh api repos/o/r/pulls/1", extra_env=self.pool(1100, 600))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.strip(), "ok")
        (slept,) = self.sleeps()
        self.assertTrue(74 <= slept <= 120, slept)  # 75 s plus 0-30 s of jitter, at most 120
        pending = self.temp / "api-call-log" / "pending.log"
        text = done.stderr + (pending.read_text() if pending.exists() else "")
        self.assertIn("job-token-pace: gh-shim", text)
        # allowed is 1000 at exactly 10 minutes in, and the line rises 1.33 a second, so pin what the shim owes:
        # ahead is used - allowed (main ran 1001 once, 2026-11-30 18:24Z).
        m = re.search(r"used=1100 allowed=(\d+) ahead=(\d+) waited=\d+ workflow=wf job=job", text)
        self.assertIsNotNone(m, text)
        allowed, ahead = int(m.group(1)), int(m.group(2))
        self.assertTrue(990 <= allowed <= 1010, text)
        self.assertEqual(allowed + ahead, 1100, text)

    def test_far_ahead_of_pace_does_not_hold_the_runner(self) -> None:
        # 3000 used 10 minutes in is 25 minutes off the line: 120 s cannot reach it, so the call goes now
        # (12-01 09-12Z: resolve and post jobs slept 120 s per call 13-23 minutes off, then met the rate limit anyway).
        done = self.step("gh api repos/o/r/pulls/1", extra_env=self.pool(3000, 600))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.strip(), "ok")
        self.assertEqual(self.sleeps(), [])

    def test_the_reset_inside_120_s_is_waited_for(self) -> None:
        # Spent with the reset 60 s off: the wait reaches it, so the call does not meet a 403.
        env = self.pool(5000, 3540)
        self.step("gh api repos/o/r/pulls/1 >/dev/null", extra_env=env)
        (slept,) = self.sleeps()
        self.assertTrue(59 <= slept <= 91, slept)

    def test_on_pace_does_not_sleep(self) -> None:
        done = self.step("gh pr view 1", extra_env=self.pool(900, 600))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.sleeps(), [])

    def test_reads_the_hour_at_most_every_30_s(self) -> None:
        env = self.pool(900, 600)
        done = self.step("for i in 1 2 3 4 5; do gh api repos/o/r/pulls/$i >/dev/null; done", extra_env=env)
        self.assertEqual(done.returncode, 0, done.stderr)
        # One read names the token's hour (the log), one is the pace; calls 2-5 ask nothing.
        self.assertEqual(len(self.probes.read_text().split()), 2)

    def test_a_job_waits_600_s_at_most(self) -> None:
        env = self.pool(1100, 600)
        state = self.temp / "api-call-log"
        done = self.step("gh api repos/o/r/pulls/1 >/dev/null", extra_env=env)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(len(self.sleeps()), 1)
        mark = next(state.glob("pace-*"))
        mark.write_text("0 0 550\n")  # 550 s already spent: 50 s left cannot reach a line 75 s off
        self.step("gh api repos/o/r/pulls/2 >/dev/null", extra_env=env)
        self.assertEqual(len(self.sleeps()), 1)
        mark.write_text("0 0 600\n")
        self.step("gh api repos/o/r/pulls/3 >/dev/null", extra_env=env)
        self.assertEqual(len(self.sleeps()), 1)

    def test_graphql_and_off_do_not_ask(self) -> None:
        env = self.pool(4000, 600)
        self.step("gh api graphql -f query=q >/dev/null", extra_env=env)
        self.assertEqual(self.sleeps(), [])
        env["API_CALL_LOG_PACE"] = "off"
        self.step("gh api repos/o/r/pulls/1 >/dev/null", extra_env=env)
        self.assertEqual(self.sleeps(), [])

    def test_a_job_with_a_few_calls_never_sleeps_or_reads(self) -> None:
        # Risk evidence slept 120 s of a 162 s job for about ten calls (cmux#70814): a billed runner sleeping for a
        # handful of calls only moves them later in the same hour.
        env = self.pool(4000, 600)
        del env["API_CALL_LOG_PACE_FROM"]
        done = self.step("for i in $(seq 1 40); do gh api repos/o/r/pulls/$i >/dev/null; done", extra_env=env)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.sleeps(), [])
        # Only the log's one read of the token's hour; the pace asks nothing.
        self.assertEqual(len(self.probes.read_text().split()), 1)

    def test_a_bulk_caller_is_paced_from_its_41st_call(self) -> None:
        # 1100 used 10 minutes in is 75 s off the line: reachable, so the 41st call waits for it.
        env = self.pool(1100, 600)
        del env["API_CALL_LOG_PACE_FROM"]
        done = self.step("for i in $(seq 1 41); do gh api repos/o/r/pulls/$i >/dev/null; done", extra_env=env)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(len(self.sleeps()), 1)

    def test_a_pre_threshold_state_file_still_reads(self) -> None:
        # A job mid-run when the shim changes has the old three-field mark: it counts from zero, never breaks.
        env = self.pool(4000, 600)
        del env["API_CALL_LOG_PACE_FROM"]
        self.step("gh api repos/o/r/pulls/1 >/dev/null", extra_env=env)
        mark = next((self.temp / "api-call-log").glob("pace-*"))
        mark.write_text("0 0 0\n")
        done = self.step("gh api repos/o/r/pulls/2 >/dev/null", extra_env=env)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.sleeps(), [])
        self.assertEqual(mark.read_text().split()[3], "1")

    def test_the_line_is_github_token_pace_line(self) -> None:
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import github_token_pace
        shim = (LOG / "gh").read_text()
        self.assertEqual(github_token_pace.BURST_SHARE, 0.04)
        self.assertEqual(github_token_pace.HOUR, 3600)
        self.assertEqual(github_token_pace.JITTER, 30)
        self.assertIn("0.04 + 0.96 * share", shim)
        self.assertIn("rand() * 30", shim)


READ_POOL_ENV = "CI_READ_POOL_TOKENS"
READ_POOL_VALUE = " ".join(f"${{{{ secrets.CI_READ_POOL_TOKEN_{i} }}}}" for i in range(1, 4))
JOB_TOKEN = re.compile(r"\b(?:github\s*\.\s*token|secrets\s*\.\s*github_token)\b", re.IGNORECASE)


def read_pool_jobs(document: dict) -> set[str]:
    import yaml
    from test_ci_fork_runner_routing import SECRET_MARKER

    events = document.get("on") or {}
    triggers = {events} if isinstance(events, str) else set(events)
    if triggers & {"pull_request", "pull_request_target", "workflow_call"}:
        return set()

    shared_env = document.get("env", {})
    jobs = set()
    for name, job in document.get("jobs", {}).items():
        if "runs-on" not in job:
            continue
        job_env = job.get("env", {}).copy()
        job_env.pop(READ_POOL_ENV, None)
        logger = job_env.get("BASH_ENV", shared_env.get("BASH_ENV", ""))
        body = yaml.safe_dump([shared_env, dict(job, env=job_env)], sort_keys=False, width=100000)
        if "api-call-log" in logger and SECRET_MARKER.search(body) and JOB_TOKEN.search(body):
            jobs.add(name)
    return jobs


class ReadSpillWiring(unittest.TestCase):
    def test_read_pool_is_scoped_to_existing_secret_jobs_that_log_job_token_calls(self) -> None:
        import yaml

        missing, leaked = [], []
        for path in sorted((ROOT / ".github" / "workflows").glob("*.y*ml")):
            text = path.read_text(encoding="utf-8")
            document = yaml.load(text, Loader=yaml.BaseLoader) or {}
            eligible = read_pool_jobs(document)
            placed = 0
            for name in sorted(eligible):
                job = document["jobs"][name]
                if job.get("env", {}).get(READ_POOL_ENV) == READ_POOL_VALUE:
                    placed += 1
                else:
                    missing.append(f"{path.name}:{name}")

            # A wired job has one env key and three secret references. Any extra
            # reference could pass the pool into a reusable workflow or another job.
            if len(re.findall(r"\bCI_READ_POOL_TOKEN(?:S|_[0-9]+)\b", text, re.IGNORECASE)) != placed * 4:
                leaked.append(path.name)

        self.assertEqual(leaked, [], "read pool references belong only in eligible job env blocks")
        self.assertEqual(missing, [], "add the read pool env to the existing secret jobs listed")


class ShimReserve(unittest.TestCase):
    """The attest reserve: NIGHTLY's attest can spend only the job token, so routine gh calls stop at the hour's last
    API_CALL_LOG_RESERVE_FLOOR (200) calls and NIGHTLY (API_CALL_LOG_RESERVE=on) spends them ("we need to route our
    tokens better")."""

    setUp = ShimPace.setUp
    write_exe = BlindSpots.write_exe
    step = BlindSpots.step

    def hour(self, remaining: int, **extra: str) -> dict[str, str]:
        import time
        reset = int(time.time()) + 1800
        env = {"FAKE_POOL": f"{5000 - remaining} {remaining} {reset}", "API_CALL_LOG_PACE": "off"}
        env.update(extra)
        return env

    def held(self, done: subprocess.CompletedProcess) -> list[str]:
        pending = self.temp / "api-call-log" / "pending.log"
        text = done.stderr + (pending.read_text() if pending.exists() else "")
        return [line for line in text.splitlines() if line.startswith("job-token-reserve:")]

    def test_a_routine_call_under_the_floor_fails_as_rate_limited_and_says_so(self) -> None:
        done = self.step("gh api repos/o/r/pulls/1", extra_env=self.hour(150))
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertNotIn("ok", done.stdout)
        self.assertIn("API rate limit exceeded", done.stderr)
        self.assertEqual(len(self.held(done)), 1, done.stderr)
        self.assertIn("left=150 floor=200", self.held(done)[0])

    def test_nightly_spends_the_reserve(self) -> None:
        done = self.step("gh api repos/o/r/pulls/1", extra_env=self.hour(150, API_CALL_LOG_RESERVE="on"))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.strip(), "ok")
        self.assertEqual(self.held(done), [])

    def test_over_the_floor_runs_and_reads_the_hour_once_per_15_s(self) -> None:
        done = self.step("for i in 1 2 3 4 5; do gh api repos/o/r/pulls/$i; done", extra_env=self.hour(201))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.split(), ["ok"] * 5)
        # One read seeds the job (the bucket line) and the reserve reuses it inside 15 s.
        self.assertEqual(len(self.probes.read_text().split()), 1)

    def test_the_floor_is_tunable_and_zero_turns_it_off(self) -> None:
        for floor, code in (("100", 0), ("0", 0), ("500", 1)):
            with self.subTest(floor=floor):
                shutil.rmtree(self.temp / "api-call-log", ignore_errors=True)
                done = self.step("gh api repos/o/r/pulls/1",
                                 extra_env=self.hour(150, API_CALL_LOG_RESERVE_FLOOR=floor))
                self.assertEqual(done.returncode, code, done.stderr)

    def test_graphql_rate_limit_and_local_commands_are_never_held(self) -> None:
        for script in ("gh api graphql -f query=x", "gh api rate_limit", "gh auth status", "gh --version"):
            with self.subTest(script=script):
                done = self.step(script, extra_env=self.hour(10))
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertEqual(self.held(done), [])

    def test_a_failed_read_holds_nothing(self) -> None:
        env = self.hour(10)
        env["FAKE_POOL"] = "garbage"
        done = self.step("gh api repos/o/r/pulls/1", extra_env=env)
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_nightly_marks_itself_and_no_other_workflow_does(self) -> None:
        workflows = Path(__file__).resolve().parents[1] / ".github" / "workflows"
        marked = sorted(p.name for p in workflows.glob("*.y*ml") if "API_CALL_LOG_RESERVE: \"on\"" in p.read_text())
        # The reserve is for publishing: nightly's attest and publish, the nightly-next tick's promotion (run
        # 49834298705 was refused with the hour at 0) and release-build's attestation verify (run 49763534014).
        # Every other workflow stays outside it.
        self.assertIn("nightly.yml", marked)
        self.assertLessEqual(set(marked), {"nightly.yml", "nightly-next-tick.yml", "ci-macos.yml"})


if __name__ == "__main__":
    unittest.main()
