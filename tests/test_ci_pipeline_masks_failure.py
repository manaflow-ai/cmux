#!/usr/bin/env python3
"""Tests for the pipeline-masks-failure lint (LINT_PATH below).

Leo, 2026-12-15: "accelerate our checks to fail fast and loud". cmux#84498: the hourly ui-proof stale
sweep crashed for a week behind `python3 ... | tee -a "$GITHUB_STEP_SUMMARY"` under GitHub's default
`bash -e {0}`, which has no pipefail.

Run: python3 -I TEST_PATH (no dependencies).
"""

from __future__ import annotations

import hashlib
import importlib.util
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
LINT_PATH = os.path.join(ROOT, "scripts/lint-pipeline-masks-failure.py")


def load():
    spec = importlib.util.spec_from_file_location("pipeline_masks_failure", LINT_PATH)
    mod = importlib.util.module_from_spec(spec)
    sys.modules["pipeline_masks_failure"] = mod
    spec.loader.exec_module(mod)
    return mod


lint = load()


def wf(body: str) -> str:
    return textwrap.dedent(body).lstrip("\n")


def kinds(path: str, text: str) -> list[tuple[int, str]]:
    return [(f.line, f.kind) for f in lint.scan_text(path, text)]


SWEEP = wf("""
    name: sweep
    on:
      schedule:
        - cron: "17 * * * *"
    jobs:
      sweep:
        runs-on: ubuntu-latest
        steps:
          - name: Turn stale pending into failure
            run: python3 -I scripts/ci/ui_proof_verdict.py sweep --hours "$HOURS" | tee -a "$GITHUB_STEP_SUMMARY"
    """)


class Workflows(unittest.TestCase):
    def test_the_ui_proof_sweep_shape_is_flagged(self):
        # cmux#84498's step: the default shell has no pipefail, so the crash read as tee's 0.
        self.assertEqual(kinds(".github/workflows/sweep.yml", SWEEP), [(10, "pipe")])

    def test_shell_bash_on_the_step_is_pipefail(self):
        text = SWEEP.replace("      - name: Turn stale pending into failure\n",
                             "      - name: Turn stale pending into failure\n        shell: bash\n")
        self.assertNotEqual(text, SWEEP)
        self.assertEqual(kinds(".github/workflows/sweep.yml", text), [])

    def test_job_or_workflow_defaults_shell_bash_is_pipefail(self):
        self.assertIn("    runs-on: ubuntu-latest\n", SWEEP)
        job = SWEEP.replace("    runs-on: ubuntu-latest\n",
                            "    runs-on: ubuntu-latest\n    defaults:\n      run:\n        shell: bash\n")
        self.assertEqual(kinds(".github/workflows/sweep.yml", job), [])
        top = SWEEP.replace("jobs:\n", "defaults:\n  run:\n    shell: bash\njobs:\n")
        self.assertEqual(kinds(".github/workflows/sweep.yml", top), [])

    def test_a_custom_shell_without_pipefail_is_not(self):
        text = SWEEP.replace("      - name: Turn stale pending into failure\n",
                             "      - name: Turn stale pending into failure\n        shell: bash -e {0}\n")
        self.assertNotEqual(text, SWEEP)
        self.assertEqual(kinds(".github/workflows/sweep.yml", text), [(11, "pipe")])

    def test_set_o_pipefail_before_the_pipe_protects_it(self):
        text = wf("""
            jobs:
              a:
                runs-on: ubuntu-latest
                steps:
                  - run: |
                      set -euo pipefail
                      cargo test 2>&1 | tee log
                  - run: |
                      cargo test 2>&1 | tail -40
            """)
        self.assertEqual(kinds(".github/workflows/x.yml", text), [(9, "pipe")])

    def test_a_filter_on_a_value_or_a_local_read_is_not_a_finding(self):
        text = wf("""
            jobs:
              a:
                runs-on: ubuntu-latest
                steps:
                  - run: |
                      echo "$X" | jq -r .a
                      printf '%s' "$Y" | base64 -d > y
                      sha=$(git rev-parse HEAD | cut -c1-12)
                      n=$(grep -c x f | tr -d ' ')
                      cat <<EOF | tee -a "$GITHUB_STEP_SUMMARY"
                      a | b
                      EOF
                      grep -q 'a|b' f
                      case "$x" in a|b) echo y ;; esac
                      [[ "$x" =~ a|b ]] && echo z
            """)
        self.assertEqual(kinds(".github/workflows/x.yml", text), [])

    def test_pipestatus_or_an_ok_to_fail_note_is_not_a_finding(self):
        text = wf("""
            jobs:
              a:
                runs-on: ubuntu-latest
                steps:
                  - run: |
                      cargo test | tee log; rc=${PIPESTATUS[0]}
                      # ok-to-fail: a probe; an empty answer falls back below
                      rl=$(curl -fsS https://example.invalid | tr -d ' ')
                      gh api x | jq .y  # ok-to-fail: report only
            """)
        self.assertEqual(kinds(".github/workflows/x.yml", text), [])

    def test_a_continued_pipeline_is_one_finding_on_its_first_line(self):
        text = wf("""
            jobs:
              a:
                runs-on: ubuntu-latest
                steps:
                  - run: |
                      python3 tools/x.py \\
                        --flag \\
                        | tee -a "$GITHUB_STEP_SUMMARY"
            """)
        self.assertEqual(kinds(".github/workflows/x.yml", text), [(6, "pipe")])

    def test_a_yaml_anchor_on_run_is_read(self):
        text = wf("""
            jobs:
              a:
                runs-on: ubuntu-latest
                steps:
                  - run: &pick |
                      ./scripts/x.sh | tee out
            """)
        self.assertEqual(kinds(".github/workflows/x.yml", text), [(6, "pipe")])


class Scripts(unittest.TestCase):
    def test_a_script_without_pipefail_is_flagged_and_with_it_is_not(self):
        bad = "#!/bin/bash\nset -eu\n./scripts/build.sh | tee build.log\n"
        self.assertEqual(kinds("tools/cron-job.sh", bad), [(3, "pipe")])
        good = "#!/bin/bash\nset -euo pipefail\n./scripts/build.sh | tee build.log\n"
        self.assertEqual(kinds("tools/cron-job.sh", good), [])
        late = "#!/bin/bash\n./scripts/build.sh | tee build.log\nset -o pipefail\n"
        self.assertEqual(kinds("tools/cron-job.sh", late), [(2, "pipe")])

    def test_an_extensionless_bash_script_is_read_and_a_python_polyglot_is_not(self):
        self.assertEqual(kinds("tools/runner", "#!/usr/bin/env bash\ncurl -fsS u | sh\n"), [(2, "pipe")])
        poly = '#!/bin/sh\n"""exec" python3 -I "$0" "$@"\nx | y\n"""\n'
        self.assertEqual(kinds("tools/poly", poly), [])

    def test_a_heredoc_body_is_not_shell(self):
        text = "#!/bin/bash\npython3 - <<'PY'\nimport a | b\nprint(1 or True)\nPY\n"
        self.assertEqual(kinds("x.sh", text), [])


class OrTrue(unittest.TestCase):
    def test_real_work_or_true_is_flagged_cleanup_is_not(self):
        text = textwrap.dedent("""\
            #!/bin/bash
            set -o pipefail
            python3 scripts/publish.py || true
            rm -rf "$tmp" || true
            kill "$pid" 2>/dev/null || :
            xcrun simctl shutdown "$d" >/dev/null 2>&1 || true
            gh api repos/o/r/pulls/1 --jq .state || true
            gh pr merge 1 --squash || true
            git push origin HEAD || true
            git config --unset x || true
            cargo test || :
            python3 scripts/summary.py || true  # ok-to-fail: summary only
            """)
        self.assertEqual(kinds("x.sh", text), [(3, "or-true"), (8, "or-true"), (9, "or-true"), (11, "or-true")])


class Ratchet(unittest.TestCase):
    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, check=True, capture_output=True, text=True).stdout

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = self.tmp.name
        self.git("init", "-q")
        self.git("config", "user.email", "t@example.invalid")
        self.git("config", "user.name", "t")
        os.makedirs(os.path.join(self.repo, ".github/workflows"))
        with open(os.path.join(self.repo, ".github/workflows/sweep.yml"), "w") as fh:
            fh.write(SWEEP)
        self.git("add", "-A")
        self.git("commit", "-qm", "base")
        self.base = self.git("rev-parse", "HEAD").strip()

    def tearDown(self):
        self.tmp.cleanup()

    def run_base(self):
        return subprocess.run([sys.executable, "-I", LINT_PATH, "--base", self.base], cwd=self.repo,
                              capture_output=True, text=True)

    def test_the_existing_backlog_never_fails_a_change(self):
        with open(os.path.join(self.repo, ".github/workflows/sweep.yml"), "a") as fh:
            fh.write("          - run: echo unrelated\n")
        self.git("commit", "-qam", "touch")
        r = self.run_base()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_a_new_unprotected_pipeline_fails_and_names_the_line(self):
        with open(os.path.join(self.repo, ".github/workflows/sweep.yml"), "a") as fh:
            fh.write("          - run: python3 tools/other.py | tee -a \"$GITHUB_STEP_SUMMARY\"\n")
        self.git("commit", "-qam", "add")
        r = self.run_base()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("sweep.yml:11: pipeline-masks-failure[pipe]", r.stdout)
        self.assertNotIn("sweep.yml:10:", r.stdout)

    def test_a_new_script_with_an_unannotated_or_true_fails(self):
        with open(os.path.join(self.repo, "job.sh"), "w") as fh:
            fh.write("#!/bin/bash\nset -euo pipefail\nbash scripts/publish.sh || true\n")
        self.git("add", "job.sh")
        self.git("commit", "-qm", "add")
        r = self.run_base()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("job.sh:3: pipeline-masks-failure[or-true]", r.stdout)


    def test_a_served_installer_copy_is_skipped_only_while_it_is_the_file_it_names(self):
        body = "#!/bin/sh\nmake build | sed 's/x/y/'\n"
        folder = "web/public/tui/install-static"
        named = f"{folder}/{hashlib.sha256(body.encode()).hexdigest()}.sh"
        for name, text, code in ((named, body, 0), (named, body + "# edited\n", 1), (f"{folder}.sh", body, 1)):
            with self.subTest(name=name, code=code):
                os.makedirs(os.path.join(self.repo, folder), exist_ok=True)
                with open(os.path.join(self.repo, name), "w") as fh:
                    fh.write(text)
                self.git("add", "-A")
                self.git("commit", "-qm", "copy")
                r = self.run_base()
                self.assertEqual(r.returncode, code, r.stdout + r.stderr)
                self.git("rm", "-q", name)
                self.git("commit", "-qm", "gone")


class ThisRepo(unittest.TestCase):
    """The scheduled workflows this repo runs carry no unprotected pipeline or unannotated `|| true`."""

    def test_scheduled_workflows_hide_no_failure(self):
        wf_dir = os.path.join(ROOT, ".github/workflows")
        if not os.path.isdir(wf_dir):
            self.skipTest("no workflows in this checkout")
        bad = []
        for name in sorted(os.listdir(wf_dir)):
            if not name.endswith((".yml", ".yaml")):
                continue
            path = os.path.join(wf_dir, name)
            with open(path, encoding="utf-8") as fh:
                text = fh.read()
            if "schedule:" not in text:
                continue
            bad += [f.render() for f in lint.scan_text(f".github/workflows/{name}", text)]
        self.assertEqual(bad, [], "\n".join(bad))


if __name__ == "__main__":
    unittest.main()
