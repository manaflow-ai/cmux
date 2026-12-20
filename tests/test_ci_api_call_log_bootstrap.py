#!/usr/bin/env python3
"""The API call log loads in a job whose checkout has no copy of it, and leaves a job alone when it cannot load.

On 2026-11-21 the repository's GITHUB_TOKEN hour spent about 8,800 calls an hour (ci-token-budget-sampler.yml, 5-s
samples), and the `gh-call` lines of every job that finished in 22:15-22:30Z named a few hundred. Of the 512 jobs in
those 294 runs, 307 set BASH_ENV to ${GITHUB_WORKSPACE}/scripts/ci/api_call_log/env.sh, but 149 checked out a sparse
tree without that file and 46 checked out nothing, so bash read no file and their calls went unnamed (only 112 jobs,
22%, could log). Every workflow now sets BASH_ENV to one command substitution, which bash expands when each step's
shell starts: the checkout's env.sh when it is there; else the same files, fetched once a job from raw.githubusercontent.com at cmux's
ci-infra/stable branch (RFD 0284: the published cmux-infra tree, which a cmux commit no longer carries; the job's own
commit, GITHUB_SHA, is the older form, accepted until every workflow carries the branch; no API call, no token); else
a file that unsets BASH_ENV, so a step that appends to
"$BASH_ENV" (scripts/install-rust-ci.sh) skips it, as it does when env.sh switches off.

This test runs each distinct BASH_ENV value the workflows set, in bash -e steps, with a fake curl that serves the
checkout's files. GitHub replaces `${{ vars.API_CALL_LOG }}` before the runner sees the value; `step` does the same.
Every workflow must set it (ask-2289d6af54: ci.yml, cmux-next.yml and a review check logged no calls on 2026-11-28).

Run: python3 tests/test_ci_api_call_log_bootstrap.py
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

import yaml

_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
_ORIG_SAFE_LOAD = yaml.safe_load

ROOT = Path(__file__).resolve().parents[1]
LOG = ROOT / "scripts" / "ci" / "api_call_log"
WORKFLOWS = ROOT / ".github" / "workflows"

# Workflows whose shape a security guard pins, so they keep the form it allows: nightly-sign.yml's env may hold no
# `${{ }}` expression and fetch only at a pinned commit (tests/test_nightly_sign_shadow_workflow.py), and
OWN_FORM = {"nightly-sign.yml"}


# language-boundaries.yml fails its own check unless Leo approves it (leo-approved-port; scripts/ci/one_linux_label.py
# LEO_GATED), so its BASH_ENV moves in a PR of its own; the rest move together.
LEO_GATED = {"language-boundaries.yml"}

# Where a job with no copy fetches the log: cmux's ci-infra/stable branch (RFD 0284), or, until every workflow carries
# that, the job's own commit (the GITHUB_SHA step() sets).
FETCH_REFS = ("refs/heads/ci-infra/stable", "0123456789abcdef0123456789abcdef01234567")

# The files a job with no copy fetches, before fetch_hook.cjs joined them.
FILES = ["env.sh", "gh", "sitecustomize.py", "isolated.py"]


def bootstrap_inventory(root: Path) -> tuple[dict[str, list[str]], list[str]]:
    """Read each workflow once; retain only the distinct values and missing-log findings."""
    values: dict[str, list[str]] = {}
    missing = []
    use_fast = yaml.safe_load is _ORIG_SAFE_LOAD
    for path in sorted(root.glob("*.y*ml")):
        if path.name in OWN_FORM or path.name in LEO_GATED:
            continue
        raw = path.read_text(encoding="utf-8")
        doc = yaml.load(raw, Loader=_YAML_LOADER) if use_fast else yaml.safe_load(raw)
        value = ((doc or {}).get("env") or {}).get("BASH_ENV") if isinstance(doc, dict) else None
        # Preserve the original behavior: .yml values are driven, while both extensions
        # are checked for missing bootstrap declarations.
        if path.suffix == ".yml" and value:
            values.setdefault(str(value), []).append(path.name)
        if not value and pull_request_target(doc):
            continue
        if not value or "scripts/ci/api_call_log/env.sh" not in str(value):
            missing.append(path.name)
    return values, missing


def bash_env_values() -> dict[str, list[str]]:
    """Each distinct top-level BASH_ENV value of the workflows, with the files that set it."""
    return bootstrap_inventory(WORKFLOWS)[0]


def expand(value: str, api_call_log: str = "") -> str:
    """The value as the runner gets it: GitHub has already replaced the repository variable's expression."""
    return value.replace("${{ vars.API_CALL_LOG }}", api_call_log)


def gh_calls(text: str) -> list[list[str]]:
    return [line.split("gh-call\t", 1)[1].split("\t") for line in text.splitlines() if "gh-call\t" in line]




def pull_request_target(doc: object) -> bool:
    on = (doc.get(True, doc.get("on")) if isinstance(doc, dict) else None) or {}
    return "pull_request_target" in ([on] if isinstance(on, str) else list(on))

class Bootstrap(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.inventory_values, cls.inventory_missing = bootstrap_inventory(WORKFLOWS)

    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp(prefix="api-call-log-boot-"))
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.workspace = self.root / "work"
        self.workspace.mkdir()
        self.temp = self.root / "runner-temp"
        self.temp.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.curl_log = self.root / "curl.log"
        self.write_exe("gh", """#!/bin/sh
            case "$*" in
              *rate_limit*) printf '4321\\t679\\t1795297923\\n' ;;
              *) echo ok ;;
            esac
            """)
        # Serves raw.githubusercontent.com/manaflow-ai/cmux/<sha>/scripts/ci/api_call_log/<file> from this checkout,
        # logs each fetch, and fails every fetch while $CURL_FAIL is set.
        self.write_exe("curl", f"""#!/bin/sh
            out=""; url=""
            while [ $# -gt 0 ]; do
              case "$1" in -o) out=$2; shift ;; https://*) url=$1 ;; esac
              shift
            done
            echo "$url" >> {self.curl_log}
            [ -z "${{CURL_FAIL:-}}" ] || exit 22
            [ -z "${{CURL_MISSING:-}}" ] || [ "${{url##*/}}" != "$CURL_MISSING" ] || exit 22
            case "$url" in
              https://raw.githubusercontent.com/manaflow-ai/cmux/*/scripts/ci/api_call_log/*) ;;
              *) exit 22 ;;
            esac
            cp "{LOG}/${{url##*/}}" "$out"
            """)
        self.assertTrue(self.inventory_values, "no workflow sets BASH_ENV")
        self.values = {value: list(paths) for value, paths in self.inventory_values.items()}

    def write_exe(self, name: str, text: str) -> None:
        path = self.bin / name
        path.write_text(textwrap.dedent(text))
        path.chmod(0o755)

    def step(self, value: str, script: str, *, bash: str = "bash", extra_env: dict[str, str] | None = None,
             api_call_log: str = "") -> subprocess.CompletedProcess:
        """One `run:` step as the runner starts it: bash -e with the workflow's BASH_ENV, before any expansion."""
        # NODE_OPTIONS too: an elastic runner's job env carries its own --require=/opt/cmux-elastic/api-call-log.cjs,
        # and this step must see only what BASH_ENV sets (cmux#84421, job 152608869829, read the runner's as the step's).
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("API_CALL_LOG", "GITHUB_", "GH_", "PYTHON", "NODE_OPTIONS"))}
        env.update(PATH=f"{self.bin}:{os.environ['PATH']}", RUNNER_TEMP=str(self.temp),
                   RUNNER_OS="macOS" if sys.platform == "darwin" else "Linux", BASH_ENV=expand(value, api_call_log),
                   GITHUB_WORKSPACE=str(self.workspace), GITHUB_WORKFLOW="wf", GITHUB_JOB="job",
                   GITHUB_SHA="0123456789abcdef0123456789abcdef01234567",
                   GH_TOKEN="test-token-not-real")
        env.update(extra_env or {})
        return subprocess.run([bash, "--noprofile", "--norc", "-eo", "pipefail", "-c", script], cwd=self.workspace,
                              env=env, capture_output=True, text=True, timeout=60)

    def lines(self, *done: subprocess.CompletedProcess) -> list[list[str]]:
        pending = self.temp / "api-call-log" / "pending.log"
        return gh_calls("".join(d.stderr for d in done) + (pending.read_text() if pending.exists() else ""))

    def fetches(self) -> list[str]:
        return self.curl_log.read_text().splitlines() if self.curl_log.exists() else []

    def reset(self) -> None:
        for path in list(self.temp.iterdir()) + list(self.workspace.iterdir()):
            shutil.rmtree(path) if path.is_dir() else path.unlink()
        self.curl_log.unlink(missing_ok=True)

    def each_value(self, check) -> None:
        """Runs check(value) for each distinct BASH_ENV value, from a clean runner temp and workspace."""
        for value, files in self.values.items():
            with self.subTest(files=files[:3], count=len(files)):
                self.reset()
                check(value)

    def test_a_sparse_checkout_fetches_the_log_once_and_names_every_call(self) -> None:
        def check(value: str) -> None:
            first = self.step(value, "gh api repos/o/r/pulls/1 >/dev/null")
            second = self.step(value, "gh pr view 1 >/dev/null")
            self.assertEqual((first.returncode, second.returncode), (0, 0), first.stderr + second.stderr)
            named = [c for c in self.lines(first, second) if "gh-bucket" not in c[-1]]
            self.assertEqual(len(named), 2, first.stderr + second.stderr)
            # Each file the value lists, once: the four bash, Python and gh files, and fetch_hook.cjs (Node and Bun
            # calls) once the workflows carry it.
            listed = value.split("for x in ", 1)[1].split(";", 1)[0].split()
            self.assertIn(listed, [FILES, FILES + ["fetch_hook.cjs"]])
            self.assertEqual([url.rsplit("/", 1)[1] for url in self.fetches()], listed, self.fetches())
            if "fetch_hook.cjs" in listed:
                # Where each workflow's NODE_OPTIONS loader looks for it; the step's own NODE_OPTIONS names nothing.
                opts = self.step(value, 'printf "%s\\n" "$NODE_OPTIONS"; ls "$RUNNER_TEMP/api-call-log/js"')
                self.assertNotIn("--require", opts.stdout, opts.stderr)
                self.assertIn("fetch_hook.cjs", opts.stdout, opts.stderr)
            self.assertTrue(all(any(f"/manaflow-ai/cmux/{ref}/scripts/ci/api_call_log/" in url for ref in FETCH_REFS)
                                for url in self.fetches()), self.fetches())
        self.each_value(check)

    def test_a_ci_stable_without_fetch_hook_still_bootstraps(self) -> None:
        # cmux#81676 lists fetch_hook.cjs in every workflow's download; a ci-stable that does not carry the file yet
        # (curl -f gets a 404 for it) must not cost a job its API call log: the hook is last in the list, the four
        # files before it are already in place, so the bootstrap keeps them and the step goes on.
        def check(value: str) -> None:
            done = self.step(value, "gh api repos/o/r/pulls/1 >/dev/null", extra_env={"CURL_MISSING": "fetch_hook.cjs"})
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual(len([c for c in self.lines(done) if "pulls" in c[-1]]), 1, done.stderr)
        self.each_value(check)

    def test_a_full_checkout_uses_its_own_copy_and_fetches_nothing(self) -> None:
        def check(value: str) -> None:
            shutil.copytree(LOG, self.workspace / "scripts" / "ci" / "api_call_log")
            done = self.step(value, "gh api repos/o/r/pulls/1 >/dev/null")
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual(len([c for c in self.lines(done) if "pulls" in c[-1]]), 1, done.stderr)
            self.assertEqual(self.fetches(), [])
        self.each_value(check)

    def test_a_failed_fetch_tries_once_and_leaves_the_steps_as_they_were(self) -> None:
        script = 'echo out; [ -z "${BASH_ENV:-}" ] && echo "no BASH_ENV"; gh api repos/o/r/pulls/1'
        def check(value: str) -> None:
            first = self.step(value, script, extra_env={"CURL_FAIL": "1"})
            second = self.step(value, script, extra_env={"CURL_FAIL": "1"})
            for done in (first, second):
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertEqual(done.stdout.splitlines(), ["out", "no BASH_ENV", "ok"])
                self.assertEqual(done.stderr, "")
            self.assertEqual(len(self.fetches()), 1, self.fetches())
        self.each_value(check)

    def test_the_repository_variable_off_loads_nothing_and_fetches_nothing(self) -> None:
        def check(value: str) -> None:
            for full in (False, True):
                self.reset()
                if full:
                    shutil.copytree(LOG, self.workspace / "scripts" / "ci" / "api_call_log")
                done = self.step(value, '[ -z "${BASH_ENV:-}" ] && echo "no BASH_ENV"; gh api repos/o/r/pulls/1',
                                 api_call_log="off")
                self.assertEqual(done.stdout.splitlines(), ["no BASH_ENV", "ok"], done.stderr)
                self.assertEqual(self.fetches(), [])
                self.assertEqual(self.lines(done), [])
        self.each_value(check)

    def test_every_workflow_loads_the_log(self) -> None:
        missing = self.inventory_missing
        self.assertEqual(missing, [], "these workflows' jobs never load the API call log: set the top-level "
                         "BASH_ENV the others set (copy the value from ci.yml)")
        self.assertEqual(len(self.values), 1, "one BASH_ENV value, so a fix to it reaches every workflow")

    def test_macos_system_bash_reads_it_without_a_word(self) -> None:
        # The Mac minis' /bin/bash is 3.2, which cannot parse a `case` inside $( ).
        if not Path("/bin/bash").exists():
            self.skipTest("no /bin/bash")
        def check(value: str) -> None:
            done = self.step(value, "gh api repos/o/r/pulls/1 >/dev/null; echo done", bash="/bin/bash")
            self.assertEqual((done.returncode, done.stdout.strip()), (0, "done"), done.stderr)
            self.assertNotIn("syntax error", done.stderr)
            self.assertEqual(len([c for c in self.lines(done) if "pulls" in c[-1]]), 1, done.stderr)
        self.each_value(check)


class InventoryTests(unittest.TestCase):
    def test_each_workflow_is_parsed_once_and_exemptions_still_apply(self):
        from unittest.mock import patch

        value = "scripts/ci/api_call_log/env.sh"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workflows = {
                "a.yml": f"env: {{BASH_ENV: {value}}}\n",
                "b.yml": f"env: {{BASH_ENV: {value}}}\n",
                "c.yaml": "env: {BASH_ENV: different}\n",
                "target.yml": "on: pull_request_target\n",
                "missing.yml": "on: push\n",
                "nightly-sign.yml": "not: [valid",
                "language-boundaries.yml": "not: [valid",
            }
            for name, body in workflows.items():
                (root / name).write_text(body)
            with patch.object(yaml, "safe_load", wraps=yaml.safe_load) as parse:
                values, missing = bootstrap_inventory(root)
            self.assertEqual(parse.call_count, 5)
            self.assertEqual(values, {value: ["a.yml", "b.yml"]})
            self.assertEqual(missing, ["c.yaml", "missing.yml"])
            (root / "missing.yml").write_text(f"env: {{BASH_ENV: {value}}}\n")
            self.assertEqual(bootstrap_inventory(root), ({value: ["a.yml", "b.yml", "missing.yml"]}, ["c.yaml"]))


if __name__ == "__main__":
    unittest.main()
