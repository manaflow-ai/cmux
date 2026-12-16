#!/usr/bin/env python3
"""glaeda-* runner labels only shrink: no workflow job's `runs-on` may name a glaeda-* label outside BASELINE.

Leo, 2026-12-13: "we should deprecate the galeda naming things". cmuxterm-hq RFD 0185 section 5 names the words a job
asks for (.github/runner-vocabulary.json: cmux-mac, cmux-linux, cmux-s/m/l/xl, cmux-gui, ...). The cutover goes
alongside: runners carry the new word next to the old one, workflows move, then the old word is retired. This test is
the ratchet for the workflow side. A new runs-on uses a vocabulary word, never a new glaeda-* name. A move that drops
the last use of a BASELINE label must also drop it here, so the list only shrinks. Every BASELINE label stays in
.github/live-runner-labels.txt until then, so tests/test_ci_runs_on_live_set.py still holds it to a live runner.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ci_label_has_provider as providers  # noqa: E402
import test_ci_runs_on_live_set as live  # noqa: E402

GUARD = "[deterministic guard]"
PREFIX = "glaeda-"

# The glaeda-* labels workflow runs-on still names on 2026-12-13 (feat-cmux-next). Remove an entry in the PR that
# moves its last job onto the RFD 0185 words; never add one.
BASELINE: frozenset[str] = frozenset({
    "glaeda-nightly-only-m4pro",  # nightly.yml fallback when vars.CI_NIGHTLY_ONLY_RUNNER is unset
    "glaeda-trusted-next-signing",  # nightly.yml nightly-next signer pool
})


def glaeda_labels(labels: dict[str, set[str]]) -> dict[str, set[str]]:
    return {l: s for l, s in labels.items() if l.startswith(PREFIX)}


def new_glaeda(labels: dict[str, set[str]], baseline: frozenset[str] = BASELINE) -> dict[str, list[str]]:
    return {l: sorted(s) for l, s in glaeda_labels(labels).items() if l not in baseline}


def stale_baseline(labels: dict[str, set[str]], baseline: frozenset[str] = BASELINE) -> list[str]:
    return sorted(baseline - set(glaeda_labels(labels)))


class GlaedaLabelRatchet(unittest.TestCase):
    def test_no_new_glaeda_label_in_runs_on(self):
        for label, sources in sorted(new_glaeda(providers._runs_on_labels()).items()):
            with self.subTest(label=label):
                self.fail(f"{GUARD} {', '.join(sources)} names {label!r}, a new glaeda-* runner label; ask for the "
                          "RFD 0185 words in .github/runner-vocabulary.json instead (cmux-mac/cmux-linux + a size "
                          "+ traits)")

    def test_baseline_only_shrinks(self):
        stale = stale_baseline(providers._runs_on_labels())
        self.assertEqual(stale, [], f"{GUARD} no runs-on names {stale} any more: drop them from BASELINE (and from "
                                    ".github/live-runner-labels.txt once no runner needs them)")

    def test_every_baseline_label_is_in_the_live_set(self):
        missing = sorted(BASELINE - live.live_set())
        self.assertEqual(missing, [], f"{GUARD} {missing}: a runs-on label with no live runner behind it")

    def test_no_glaeda_label_in_workflow_dispatch_choices(self):
        import yaml
        workflows = Path(__file__).resolve().parents[1] / ".github" / "workflows"
        hits = []
        for wf in sorted(workflows.glob("*.y*ml")):
            doc = yaml.safe_load(wf.read_text(encoding="utf-8")) or {}
            on_block = doc.get("on") or doc.get(True) or {}
            if not isinstance(on_block, dict):
                continue
            dispatch = on_block.get("workflow_dispatch")
            if not isinstance(dispatch, dict):
                continue
            for inp_name, spec in (dispatch.get("inputs") or {}).items():
                if not isinstance(spec, dict):
                    continue
                for opt in spec.get("options") or []:
                    if isinstance(opt, str) and opt.startswith(PREFIX):
                        hits.append(f"{wf.name} input {inp_name}: {opt!r}")
        self.assertEqual(hits, [], f"{GUARD} workflow_dispatch choice names retired glaeda-* label(s): {hits}")

    def test_no_glaeda_side_or_nightly_prefix_routing_in_workflows(self):
        workflows = Path(__file__).resolve().parents[1] / ".github" / "workflows"
        hits = []
        for wf in sorted(workflows.glob("*.y*ml")):
            for idx, line in enumerate(wf.read_text(encoding="utf-8").splitlines(), 1):
                stripped = line.lstrip()
                if stripped.startswith("#"):
                    continue
                if "startsWith(" in line and ("'glaeda-side-'" in line or "'glaeda-nightly-'" in line):
                    hits.append(f"{wf.name}:{idx}")
        self.assertEqual(hits, [], f"{GUARD} workflow expression still routes on retired glaeda-side-/glaeda-nightly- prefix: {hits}")

    def test_the_ratchet_catches_a_new_name_and_a_moved_job(self):
        base = frozenset({"glaeda-old"})
        found = {"glaeda-old": {"a.yml j runs-on"}, "glaeda-new": {"b.yml k runs-on"}, "cmux-mac": {"c.yml m runs-on"}}
        self.assertEqual(new_glaeda(found, base), {"glaeda-new": ["b.yml k runs-on"]})
        self.assertEqual(stale_baseline({"cmux-mac": {"c.yml m runs-on"}}, base), ["glaeda-old"])
        self.assertEqual(stale_baseline(found, base), [])


if __name__ == "__main__":
    unittest.main()
