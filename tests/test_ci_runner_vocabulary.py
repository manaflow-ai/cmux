#!/usr/bin/env python3
"""Runner sizes are a measured, derived vocabulary, not hand-picked shapes.

Leo, 2026-12-08: "ok but why are we so arbitrary with all these / do we have normalized labels etc that jobs expect or
at least have good sizing for each" (an overflow had picked Namespace 4 CPU / 16 GB by hand), then "i mean you know
math / we can just have sets/unions/etc".

The detector for the class (scripts/ci/runner_vocabulary.py, .github/runner-vocabulary.json):
- every overflow_linux_<class> pool in .github/runners.json is exactly what the vocabulary derives (the smallest
  Namespace then Blacksmith shape whose set holds the class), so nobody hand-edits a shape into it;
- a job that reads an overflow class pool reads its measured class's (.github/job-size-classes.json): a job measured
  bigger than its class is refused (it would be killed or slow on the vendor), and so is one measured smaller (it
  would hold a shape it does not use);
- the vocabulary is sets: sizes nest (a carrier holding a size holds every smaller one), and every carrier's shapes
  carry only traits the carrier has.
"""
from __future__ import annotations

import json
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import runner_vocabulary as rv  # noqa: E402

POOL_READ = re.compile(r"fromJSON\(vars\.RUNNER_POOLS\)\.overflow_linux_([a-z0-9]+)")


def job_reads(root: Path = ROOT) -> list[tuple[str, str, str]]:
    """(workflow path, job display name, class read) for each job whose runs-on reads an overflow class pool."""
    out = []
    for f in sorted((root / ".github" / "workflows").glob("*.yml")):
        path = f".github/workflows/{f.name}"
        job = name = None
        in_jobs = False
        for line in f.read_text(encoding="utf-8").splitlines():
            if re.match(r"^jobs:\s*$", line):
                in_jobs = True
                continue
            if in_jobs and re.match(r"^\S", line):
                in_jobs = False
            if not in_jobs:
                continue
            if m := re.match(r"^  ([A-Za-z0-9_-]+):\s*(#.*)?$", line):
                job, name = m.group(1), None
            elif (m := re.match(r"^    name:\s*(.+?)\s*$", line)) and job:
                value = m.group(1)
                name = value[1:-1] if value[:1] in "'\"" and value[-1:] == value[:1] else value
            elif line.startswith("    runs-on:") and job:
                out += [(path, name or job, c) for c in POOL_READ.findall(line)]
    return out


class RunnerVocabulary(unittest.TestCase):
    vocab = rv.load()

    def test_overflow_pools_are_derived_never_hand_picked(self):
        pools = json.loads((ROOT / ".github" / "runners.json").read_text(encoding="utf-8"))["pools"]
        for key, want in rv.pools(self.vocab).items():
            self.assertEqual(pools.get(key, {}).get("members"), want["members"],
                             f"{key}: regenerate with `scripts/ci/runner_vocabulary.py pools`, never edit a shape in")

    def test_every_class_read_names_a_class(self):
        keys = {s["key"] for s in self.vocab["sizes"]}
        bad = [r for r in job_reads() if r[2] not in keys]
        self.assertEqual(bad, [], "overflow_linux_<class> takes a size key of .github/runner-vocabulary.json")

    def test_a_job_reads_its_measured_class(self):
        jobs = json.loads(rv.JOB_CLASSES.read_text(encoding="utf-8"))["jobs"]
        wrong = [f"{path} {name}: reads {c}, measured {jobs[f'{path}|{name}']['class']} "
                 f"({jobs[f'{path}|{name}']['cores']} cores, {jobs[f'{path}|{name}']['mem_gib']} GiB)"
                 for path, name, c in job_reads()
                 if f"{path}|{name}" in jobs and jobs[f"{path}|{name}"]["class"] not in (None, c)]
        self.assertEqual(wrong, [], "a job's overflow class is its measured class: rerun "
                                    "`scripts/ci/runner_vocabulary.py measure` and take the class it prints")

    def test_sizes_nest_and_shapes_hold_their_class(self):
        sizes = rv.sizes(self.vocab)
        for small, big in zip(sizes, sizes[1:]):
            self.assertLessEqual(small["cores"], big["cores"])
            self.assertLessEqual(small["mem_gib"], big["mem_gib"])
        for s in sizes:
            for carrier in ("namespace", "blacksmith"):
                label = rv.shape_for(self.vocab, carrier, s["key"])
                if label is None:
                    continue
                shape = next(x for x in self.vocab["carriers"][carrier]["shapes"] if x["label"] == label)
                self.assertGreaterEqual(shape["cores"], s["cores"], label)
                self.assertGreaterEqual(shape["mem_gib"], s["mem_gib"], label)

    def test_down_set_and_superset_match(self):
        self.assertEqual(rv.down_set(self.vocab, 16, 64), {"cmux-s", "cmux-m", "cmux-l", "cmux-xl"})
        self.assertEqual(rv.down_set(self.vocab, 4, 14), {"cmux-s"})  # a std Mac grant (4c/14G) carries s only
        self.assertEqual(rv.class_for(self.vocab, 1.2, 1.1, 2), "s")
        self.assertEqual(rv.class_for(self.vocab, 3, 20), "l")  # RAM decides when it is the larger need
        self.assertIsNone(rv.class_for(self.vocab, 64, 8))
        # A secret job's shape must carry the secret trait: only a carrier with a fresh VM per job does.
        self.assertIsNone(rv.shape_for(self.vocab, "blacksmith", "m", {"cmux-secret"}))
        self.assertEqual(rv.shape_for(self.vocab, "namespace", "m", {"cmux-secret"}), "nscloud-ubuntu-24.04-amd64-4x16")
        self.assertEqual(rv.overflow_members(self.vocab, "m", "secret"), ["nscloud-ubuntu-24.04-amd64-4x16"])

    def test_vocabulary_words_are_cmux_words(self):
        self.assertTrue(all(w.startswith("cmux-") for w in rv.words(self.vocab)),
                        "a bare word (linux, s) also matches vendor and GitHub-given runner labels")


if __name__ == "__main__":
    unittest.main()
