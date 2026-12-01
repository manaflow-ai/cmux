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

    def spill_step(self, script: str, pool: str = "pool-a pool-b") -> subprocess.CompletedProcess:
        return self.step(script, extra_env={"GH_TOKEN": "job-token", "GITHUB_REPOSITORY": "o/r",
                                            "CI_READ_POOL_TOKENS": pool})

    def test_a_read_on_the_job_token_spills_to_the_pool_token_with_most_left(self) -> None:
        self.spill_gh()
        done = self.spill_step("gh api repos/o/r/pulls/1 --jq .x; gh pr view 1 --repo o/r; gh run list -R o/r")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.splitlines(), ["ran with pool-b"] * 3)
        self.assertEqual(done.stderr.count("note on stderr"), 3, done.stderr)
        named = [c for c in self.lines(done) if "gh-bucket" not in c[-1]]
        self.assertEqual(len(named), 3, named)
        self.assertTrue(all(" spill=" in c[-1] for c in named), named)
        self.assertNotIn("pool-b", done.stderr.replace("ran with pool-b", ""))

    def test_writes_other_repositories_and_unnamed_repos_stay_on_the_job_token(self) -> None:
        self.spill_gh()
        done = self.spill_step("gh api -X PATCH repos/o/r/pulls/1 -f title=t; gh api repos/o/r/issues/1/labels -f labels[]=x;"
                               " gh api repos/other/r/pulls/1; gh pr view 1; gh workflow run x.yml -R o/r;"
                               " gh api repos/o/r/pulls/1 --input - </dev/null; gh run download 5 -R o/r; gh api graphql -f query=q")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.splitlines(), ["ran with job-token"] * 8)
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
        self.assertTrue(any(c[-1].startswith("spill-miss") for c in self.lines(done)), self.lines(done))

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
        done = self.step(f"{nested}; bash -c 'command -v python3'")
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



class ReadSpillWiring(unittest.TestCase):
    """Every workflow that spends the job token and loads the log hands the shim the CI read pool; a
    pull_request_target workflow never does (it may run a fork's code with this repository's secrets)."""

    def test_job_token_workflows_set_the_read_pool_and_pull_request_target_ones_never(self) -> None:
        import re
        import yaml  # noqa: PLC0415

        missing, leaked = [], []
        for path in sorted((ROOT / ".github" / "workflows").glob("*.y*ml")):
            text = path.read_text()
            doc = yaml.load(text, Loader=yaml.BaseLoader) or {}
            on = doc.get("on") or {}
            triggers = [on] if isinstance(on, str) else list(on)
            env = doc.get("env") if isinstance(doc.get("env"), dict) else {}
            if "pull_request_target" in triggers:
                if "CI_READ_POOL_TOKEN" in text:
                    leaked.append(path.name)
            elif "BASH_ENV" in env and re.search(r"github\.token|secrets\.GITHUB_TOKEN", text) and \
                    "CI_READ_POOL_TOKENS" not in env:
                missing.append(path.name)
        self.assertEqual(leaked, [], "a pull_request_target workflow must not get CI_READ_POOL_TOKEN_*")
        self.assertEqual(missing, [], "set the top-level CI_READ_POOL_TOKENS the others set (copy it from ci.yml)")

if __name__ == "__main__":
    unittest.main()
