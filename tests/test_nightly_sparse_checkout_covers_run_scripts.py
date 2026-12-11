"""Every script a nightly step runs is in that job's sparse checkout.

Until #79754 the cmux-infra overlay downloaded the whole scripts/ci tree into every checkout, which hid sparse lists that
left out the scripts their own steps run. After it, the overlay only copies the local tree, so decide's sparse checkout
lacked scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh and every nightly-next run died in "Read the Node pins"
with exit 127 (runs 48679416459 through 48687136422, 2026-12-11).
"""
from __future__ import annotations

import fnmatch
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows/nightly.yml"
SCRIPT_RE = re.compile(r"(?<![\w$}./-])(?:\./)?((?:scripts|\.github)/[\w./-]+\.(?:sh|py|cjs|js|mjs))")


def is_root_checkout(step: dict) -> bool:
    uses = str(step.get("uses", ""))
    return "actions/checkout" in uses and not (step.get("with") or {}).get("path")


def covered(path: str, patterns: list[str]) -> bool:
    hit = False
    for raw in patterns:
        neg = raw.startswith("!")
        pat = raw[1:] if neg else raw
        pat = pat.lstrip("/")
        if pat.endswith("/"):
            match = path.startswith(pat)
        elif any(c in pat for c in "*?["):
            match = fnmatch.fnmatch(path, pat) or fnmatch.fnmatch(path, pat.rstrip("*") + "*")
        else:
            match = path == pat or path.startswith(pat + "/")
        if match:
            hit = not neg
    return hit


def missing_scripts() -> dict[str, list[str]]:
    doc = yaml.safe_load(WF.read_text(encoding="utf-8"))
    out: dict[str, list[str]] = {}
    for job_name, job in doc["jobs"].items():
        sparse: list[str] | None = None
        for step in job.get("steps", []) or []:
            if not isinstance(step, dict):
                continue
            if is_root_checkout(step):
                spec = (step.get("with") or {}).get("sparse-checkout")
                sparse = [l.strip() for l in str(spec).splitlines() if l.strip()] if spec else None
                continue
            if sparse is None or step.get("working-directory"):
                continue
            for path in SCRIPT_RE.findall(str(step.get("run", ""))):
                if (ROOT / path).is_file() and not covered(path, sparse):
                    out.setdefault(f"{job_name} / {step.get('name', '?')}", []).append(path)
    return out


class SparseCheckoutCoversRunScripts(unittest.TestCase):
    def test_every_run_script_is_in_the_sparse_checkout(self) -> None:
        self.assertEqual(missing_scripts(), {}, "add these scripts to the job's sparse-checkout list")

    def test_decide_reads_its_node_pins_script(self) -> None:
        self.assertTrue(covered("scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh",
                                ["/scripts/ci/nightly-steps/decide.cjs",
                                 "/scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh"]))
        self.assertFalse(covered("scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh",
                                 ["/scripts/ci/nightly-steps/decide.cjs"]))
        self.assertTrue(covered("scripts/ci/x.sh", ["/*", "!/cmux-next-ios/verify/"]))
        self.assertFalse(covered("cmux-next-ios/verify/x.sh", ["/*", "!/cmux-next-ios/verify/"]))


if __name__ == "__main__":
    unittest.main()
