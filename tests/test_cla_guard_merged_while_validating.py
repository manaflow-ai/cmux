#!/usr/bin/env python3
"""A pull request merged while the CLA policy guard validates it is moot, not a red.

The guard re-reads the pull request before validating. When the pull request
merged in the meantime, the old guard failed with "pull request metadata
changed while validating", leaving a red check on a merged commit. The merged
head was already admitted by the required checks, so there is nothing left to
gate. An unmerged closed pull request, or a merge of some other head, still fails.
"""

import json
import os
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VALIDATOR = ROOT / "scripts/ci/validate-cla-policy.rb"
BASE = "a" * 40
HEAD = "b" * 40

RUBY_DRIVER = r'''
require "json"
source = File.read(ARGV.fetch(0))
cut = source.rindex("\nbegin\n  run_yaml_regression_matrix!")
abort "validator main block not found" unless cut
eval(source[0...cut], TOPLEVEL_BINDING, ARGV.fetch(0))
$responses = JSON.parse(ENV.fetch("RESPONSES"))

# The regression matrices have their own tests; here they only stand in the way.
Object.private_instance_methods(false).grep(/\Arun_.*_regression_matrix!\z/).each do |name|
  Object.send(:define_method, name) { nil }
end

# The guard prints only fixed rule text; name every rule so a failure says which.
def fail!(message)
  warn "rule: #{message}"
  raise PolicyError, message
end

# The guard reads the pull request through GraphQL and maps it to a REST-shaped
# hash (state "open", "closed" or "merged"); the fake answers that read.
def api_pull_request(_repository, _number)
  body = $responses.shift
  raise "no fake pull request read left" unless body
  body
end

eval(source[cut..], TOPLEVEL_BINDING, ARGV.fetch(0))
'''


def pull(state, head=HEAD):
    """The pull request as api_pull_request returns it: GraphQL state, downcased."""
    repo = {"full_name": "manaflow-ai/cmux", "id": 7}
    return {
        "number": 5,
        "state": state,
        "base": {"ref": "main", "sha": BASE, "repo": repo},
        "head": {"ref": "lane/x", "sha": head, "repo": repo},
        "user": {"id": 9},
    }


@unittest.skipUnless(shutil.which("ruby"), "ruby is required")
class MergedWhileValidatingTests(unittest.TestCase):
    def run_guard(self, pr):
        env = {
            **os.environ,
            "GH_REPO": "manaflow-ai/cmux",
            "PR_NUMBER": "5",
            "BASE_SHA": BASE,
            "HEAD_SHA": HEAD,
            "GITHUB_REPOSITORY_ID": "7",
            "RESPONSES": json.dumps([pr]),
        }
        return subprocess.run(
            ["ruby", "-e", RUBY_DRIVER, str(VALIDATOR)],
            env=env, capture_output=True, text=True, timeout=120,
        )

    def test_a_pull_request_merged_at_the_validated_head_is_moot(self):
        result = self.run_guard(pull("merged"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("merged", result.stdout)
        self.assertNotIn("::error::", result.stderr)

    def test_a_closed_unmerged_pull_request_still_fails(self):
        result = self.run_guard(pull("closed"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("pull request metadata changed while validating", result.stderr)

    def test_a_merge_of_another_head_still_fails(self):
        result = self.run_guard(pull("merged", head="c" * 40))
        self.assertEqual(result.returncode, 1)
        self.assertIn("pull request metadata changed while validating", result.stderr)


if __name__ == "__main__":
    unittest.main()
