#!/usr/bin/env python3
"""A landing head still tests the workspaces that read a file it changes, under the post-merge tier.

The post-merge tier (scripts/ci/head_tier.py, CI_POST_MERGE_TIER_PR) gives rust-workspaces `none` on a feat-cmux-next
pull request head, and plan then planned nothing, not even the `--reads-only` workspaces the reads job exists for.
#63394, #63368 and #64613 changed cmux-tui/spec/sdk-schema.json and acpmux-protocol.json, never ran
cmux-mobile-host's phone_api_contract test (which reads both) and left feat-cmux-next red until #65473.

This checks:
- plan keeps planning --reads-only when the tier is the post-merge tier's none (other none tiers still plan nothing);
- no run workspace reads the whole tree (a CARGO_MANIFEST_DIR root join needs a `// affected-reads:` list), so
  that plan stays a few workspaces, not every one on every landing head;
- the two specs plan every workspace whose sources list them in `// affected-reads:` (the phone contract test was
  one; #73277 took the phone's host back to 2026-11-22, which has no `api` module, so its phone_api_contract
  test went with it), and the phone contract test, while it exists, is one of those readers.

Run: python3 tests/test_ci_rust_workspaces_reads_past_post_merge.py
"""

from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

from functools import lru_cache

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "rust-workspaces.yml"


def planner():
    spec = importlib.util.spec_from_file_location("rust_workspaces", ROOT / ".github" / "scripts" / "rust-workspaces.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


@lru_cache(maxsize=1)
def _workflow_jobs() -> dict:
    return yaml.load(WORKFLOW.read_text(), Loader=_YAML_SAFE_LOADER)["jobs"]


def step(job: str, step_id: str) -> dict:
    jobs = _workflow_jobs()
    return next(s for s in jobs[job]["steps"] if s.get("id") == step_id)


class ReadsPastPostMergeTier(unittest.TestCase):
    def test_tier_step_writes_its_reason(self):
        run = step("plan", "tier")["run"]
        self.assertIn("scripts/ci/head_tier.py\n", run + "\n", "the tier step must write reason= (head_tier.py, no argument)")
        self.assertNotIn("head_tier.py tier)", run)

    def test_post_merge_none_still_plans_reads_only(self):
        plan = step("plan", "plan")
        self.assertEqual(plan["env"].get("TIER_REASON"), "${{ steps.tier.outputs.reason }}")
        run = plan["run"]
        branch = run.index('"$TIER_REASON" == "post-merge tier"*')
        self.assertLess(branch, run.index('elif [[ "$TIER" == none ]]'), "the post-merge branch must come first")
        self.assertIn('"$OWN_ONLY" == --reads-only', run[branch:branch + 200])

    def test_no_workspace_reads_the_whole_tree(self):
        module = planner()
        tree = module.Tree(ROOT)
        whole = []
        for entry in module.load_list(ROOT):
            # An entry with `shards` plans by its changed packages, and leaves out the ones that walk a tree.
            if entry.get("run") is not True or entry.get("shards"):
                continue
            own = tree.members(entry["root"]) | {entry["root"]}
            broad = {p for p in tree.read_paths(own) if p == "." or p in ("cmux-tui", "cmux-next-ios", "cmux-tui/crates")}
            if broad:
                whole.append(f"{entry['root']}: {sorted(broad)}")
        self.assertEqual(whole, [], "list the files a root join reads in a `// affected-reads:` comment")

    def test_phone_contract_inputs_plan_the_ios_workspace(self):
        module = planner()
        tree = module.Tree(ROOT)
        specs = ("cmux-tui/spec/sdk-schema.json", "cmux-tui/crates/acpmux/spec/acpmux-protocol.json")
        # The readers come from the tree, not a fixed root: the workspace whose own sources name the spec in a
        # `// affected-reads:` list. A reader that names it must be planned when it changes.
        readers: dict[str, set[str]] = {spec: set() for spec in specs}
        for entry in module.load_list(ROOT):
            # An entry with `shards` plans by its changed packages, and leaves out the ones that walk a tree.
            if entry.get("run") is not True or entry.get("shards"):
                continue
            own = tree.members(entry["root"]) | {entry["root"]}
            for source in tree.sources:
                if not any(tree.owns(d, source) for d in own) or not (ROOT / source).is_file():
                    continue
                listed = " ".join(module.AFFECTED_READS.findall((ROOT / source).read_text(errors="replace"))).split()
                for spec in specs:
                    # The file itself or a directory above it (cmux-api-compat's registry test lists cmux-tui).
                    if any(spec == path or spec.startswith(path.rstrip("/") + "/") for path in listed):
                        readers[spec].add(entry["root"])
        # The reference resolves: the phone contract test, where it exists, lists both specs and is found above.
        contract = ROOT / "cmux-next-ios/rust/crates/cmux-mobile-host/tests/phone_api_contract.rs"
        if contract.is_file():
            for spec in specs:
                self.assertIn("cmux-next-ios/rust", readers[spec], f"{contract.name} reads {spec} but is not found")
        for spec in specs:
            roots = [job["root"] for job in module.plan_paths(ROOT, [spec], reads_only=True)]
            # Exactly the readers: none missed, and none planned that no source says it reads.
            self.assertEqual(sorted(set(roots)), sorted(readers[spec]), spec)


if __name__ == "__main__":
    unittest.main()
