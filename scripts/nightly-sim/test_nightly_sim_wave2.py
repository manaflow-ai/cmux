#!/usr/bin/env python3
"""Parity and regression tests for scripts/nightly-sim Wave 2 Finale optimizations."""
from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import expr  # noqa: E402
import hazards  # noqa: E402
import rc_dry  # noqa: E402
import release_inventory  # noqa: E402
import routing_sim  # noqa: E402
import sim  # noqa: E402


class ExprWave2Tests(unittest.TestCase):
    def test_tokenize_all_token_kinds(self):
        toks = expr.tokenize(
            "a.b == 'it''s' && 0x1A != 0x2b || -3.5e2 <= true && FALSE != Null"
        )
        self.assertEqual(
            toks,
            [
                ("ident", "a"),
                ("op", "."),
                ("ident", "b"),
                ("op", "=="),
                ("str", "it's"),
                ("op", "&&"),
                ("num", 26),
                ("op", "!="),
                ("num", 43),
                ("op", "||"),
                ("num", -350.0),
                ("op", "<="),
                ("lit", True),
                ("op", "&&"),
                ("lit", False),
                ("op", "!="),
                ("lit", None),
                ("end", None),
            ],
        )

    def test_tokenize_invalid_raises(self):
        with self.assertRaises(expr.ExprError):
            expr.tokenize("foo @ bar")

    def test_uses_status_function_cached_and_nested(self):
        expr._STATUS_CACHE.clear()
        self.assertTrue(expr.uses_status_function("always() && inputs.dry_run != 'true'"))
        self.assertTrue(expr.uses_status_function("always() && inputs.dry_run != 'true'"))
        self.assertTrue(expr.uses_status_function("contains(format('{0}', failure()), 'true')"))
        self.assertFalse(expr.uses_status_function("github.ref == 'refs/heads/main'"))
        self.assertFalse(expr.uses_status_function("github.ref == 'refs/heads/main'"))

    def test_format_escaped_braces_and_errors(self):
        self.assertEqual(expr._format("plain text"), "plain text")
        self.assertEqual(expr._format("a-{0}-{1}", "x", 2), "a-x-2")
        self.assertEqual(expr._format("{{literal}} {{{0}}} {1}}}", "v", "w"), "{literal} {v} w}")
        with self.assertRaises(ValueError):
            expr._format("unterminated {0", "x")

    def test_pieces_quotes_escaped_and_render(self):
        ev = expr.Evaluator({"inputs": {"flag": True, "name": "cmux"}})
        self.assertEqual(expr.render("no-expression-here", ev), "no-expression-here")
        self.assertIs(expr.render("${{ inputs.flag }}", ev), True)
        self.assertEqual(
            expr.render("pre-${{ 'a''}}b' }}-${{ inputs.name }}", ev),
            "pre-a'}}b-cmux",
        )
        self.assertEqual(expr.condition_text("github.ref == 'main'"), "github.ref == 'main'")
        self.assertEqual(expr.condition_text("${{ inputs.flag }}"), "inputs.flag")
        with self.assertRaises(expr.ExprError):
            expr._pieces("${{ 'unterminated")
        with self.assertRaises(expr.ExprError):
            expr._pieces("${{ inputs.flag")


class RcDryWave2Tests(unittest.TestCase):
    def test_fast_workflow_name_raw_fd_cases(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            p1 = root / "plain.yml"
            p1.write_text("name: Nightly Build\non: push\n", encoding="utf-8")
            p2 = root / "quoted.yml"
            p2.write_text("# comment\nname: 'RC: Intel Dry Run' # trailing\n", encoding="utf-8")
            p3 = root / "dquoted.yml"
            p3.write_text('name: "Workflow A" # comment\n', encoding="utf-8")
            p4 = root / "missing.yml"
            p5 = root / "long_header.yml"
            p5.write_text(("# header comment\n" * 400) + "name: Deep Header WF\non: push\n", encoding="utf-8")
            p6 = root / "nameless.yml"
            p6.write_text("on: push\njobs:\n  a:\n    runs-on: ubuntu-latest\n", encoding="utf-8")

            self.assertEqual(rc_dry._fast_workflow_name(p1), "Nightly Build")
            self.assertEqual(rc_dry._fast_workflow_name(p2), "RC: Intel Dry Run")
            self.assertEqual(rc_dry._fast_workflow_name(p3), "Workflow A")
            self.assertIsNone(rc_dry._fast_workflow_name(p4))
            self.assertEqual(rc_dry._fast_workflow_name(p5), "Deep Header WF")
            self.assertIsNone(rc_dry._fast_workflow_name(p6))

    def test_workflow_name_index_scans_yml_and_yaml(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            wf_dir = root / ".github" / "workflows"
            wf_dir.mkdir(parents=True)
            (wf_dir / "a.yml").write_text("name: Alpha\non: push\n", encoding="utf-8")
            (wf_dir / "b.yaml").write_text("name: Beta\non: push\n", encoding="utf-8")
            (wf_dir / "README.md").write_text("name: Ignored\n", encoding="utf-8")
            idx = rc_dry._workflow_name_index(root)
            self.assertEqual(idx.get("Alpha"), wf_dir / "a.yml")
            self.assertEqual(idx.get("Beta"), wf_dir / "b.yaml")
            self.assertNotIn("Ignored", idx)


class HazardsWave2Tests(unittest.TestCase):
    def test_scan_sh_dir_and_hazard_detection_with_missing_script_cache(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            signer_dir = root / "scripts" / "ci" / "release-signer"
            signer_dir.mkdir(parents=True)
            (signer_dir / "sign.sh").write_text(
                "#!/usr/bin/env bash\nsecurity cms -D -i foo.provisionprofile\n",
                encoding="utf-8",
            )
            (signer_dir / "safe.sh").write_text(
                "#!/usr/bin/env bash\nsecurity cms -D -k build.keychain -i foo.provisionprofile\n",
                encoding="utf-8",
            )
            (signer_dir / "notes.txt").write_text("security cms -D -i ignored\n", encoding="utf-8")

            wf = {
                "jobs": {
                    "build": {
                        "steps": [
                            {
                                "name": "missing script twice",
                                "run": "bash scripts/ci/does-not-exist.sh\nbash scripts/ci/does-not-exist.sh\n",
                            },
                            {
                                "name": "unbounded fetch",
                                "run": "git fetch origin main\n",
                            },
                            {
                                "name": "bounded fetch",
                                "timeout-minutes": 10,
                                "run": "git fetch origin main\n",
                            },
                            {
                                "name": "commented cms",
                                "run": "# security cms -D -i comment.mobileprovision\necho ok\n",
                            },
                        ]
                    }
                }
            }
            findings = hazards.hazards(wf, root)
            rules = [(f["rule"], f["job"]) for f in findings]
            self.assertIn(("cms-default-keychain", "(scripts)"), rules)
            self.assertIn(("git-net-unbounded", "build"), rules)
            self.assertEqual(len(findings), 2)


class ReleaseInventoryWave2Tests(unittest.TestCase):
    def test_inventory_fingerprints_exact_parity_with_digest(self):
        wf = {
            "name": "Sample",
            "on": {"workflow_dispatch": {"inputs": {"mode": {"default": "rc"}}}},
            "env": {"FOO": "bar"},
            "jobs": {
                "build": {
                    "name": "Build App",
                    "runs-on": "macos-15",
                    "steps": [
                        {"id": "s1", "name": "Checkout", "uses": "actions/checkout@v4"},
                        {"name": "Compile", "run": "echo compile"},
                    ],
                },
                "reusable": {
                    "uses": "./.github/workflows/sub.yml",
                    "with": {"ref": "${{ github.sha }}"},
                },
                "matrix_job": {
                    "name": "Test (${{ matrix.os }})",
                    "strategy": {"matrix": {"os": ["linux", "macos"]}},
                    "steps": [{"name": "Run tests", "run": "pytest"}],
                },
            },
        }
        rows = release_inventory.inventory(".github/workflows/sample.yml", wf)
        context = {k: v for k, v in wf.items() if k != "jobs"}
        self.assertEqual(len(rows), 4)
        for row in rows:
            job = wf["jobs"][row["job"]]
            job_context = {k: v for k, v in job.items() if k != "steps"}
            if row["kind"] == "job":
                op = job_context
            else:
                op = next(s for s in job["steps"] if (s.get("name") or s.get("id") or s.get("uses")) == row["name"])
            expected = release_inventory.digest([context, job_context, op])
            self.assertEqual(row["fingerprint"], expected)

        # Matrix job and reusable job must not be timing_eligible; plain steps must be
        by_job = {r["key"]: r["timing_eligible"] for r in rows}
        self.assertTrue(by_job[".github/workflows/sample.yml:build:step:s1#1"])
        self.assertTrue(by_job[".github/workflows/sample.yml:build:step:Compile#1"])
        self.assertFalse(by_job[".github/workflows/sample.yml:reusable:job:./.github/workflows/sub.yml#1"])
        self.assertFalse(by_job[".github/workflows/sample.yml:matrix_job:step:Run tests#1"])

    def test_load_workflow_does_not_grow_sys_path(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "wf.yml"
            p.write_text("name: Test\non: push\njobs: {}\n", encoding="utf-8")
            release_inventory.load_workflow(p)
            n1 = len(sys.path)
            release_inventory.load_workflow(p)
            self.assertEqual(len(sys.path), n1)

    def test_report_rejects_bad_fingerprint(self):
        rows = [
            {
                "key": "k1",
                "workflow": "w",
                "job": "j",
                "kind": "step",
                "name": "s",
                "job_name": "j",
                "timing_eligible": True,
                "fingerprint": "a" * 64,
            }
        ]
        with self.assertRaises(ValueError):
            release_inventory.report(
                rows,
                {"k1": {"classification": "simulatable", "fingerprint": "not-hex", "reason": "ok"}},
            )


class SimAndRoutingWave2Tests(unittest.TestCase):
    def test_scripts_invoked_fast_path_and_matches(self):
        self.assertEqual(list(sim.scripts_invoked("echo hello\ncargo test\n")), [])
        found = list(
            sim.scripts_invoked(
                "# scripts/ignored.sh\n"
                "bash scripts/ci/check.sh\n"
                'python3 "$PUBLISH_TOOLING/run.py"\n'
                "echo 'scripts/quoted.sh'\n"
            )
        )
        paths = [p for p, _code, _guarded in found]
        self.assertEqual(paths, ["scripts/ci/check.sh", "$PUBLISH_TOOLING/run.py"])

    def test_parse_kv_plain_and_heredoc(self):
        parsed = sim.parse_kv("A=1\nB<<EOF\nline1\nline2\nEOF\nC=3\n")
        self.assertEqual(parsed, {"A": "1", "B": "line1\nline2", "C": "3"})

    def test_routing_sim_replay_all_pool_kinds(self):
        runners = [
            {
                "name": "lin-1",
                "online": True,
                "busy": True,
                "labels": frozenset({"self-hosted", "linux", "x64"}),
            },
            {
                "name": "lin-2",
                "online": True,
                "busy": False,
                "labels": frozenset({"self-hosted", "linux", "x64"}),
            },
        ]
        jobs = [
            routing_sim.Job(workflow="ci.yml", job="build", labels=("linux", "self-hosted", "x64"), weight=1.0),
            routing_sim.Job(workflow="ci.yml", job="hosted", labels=("ubuntu-latest",), weight=1.0),
            routing_sim.Job(workflow="ci.yml", job="orphan", labels=("nonexistent", "self-hosted"), weight=0.5),
        ]
        res1 = routing_sim.replay(jobs, runners, {"ci.yml|build": 120.0}, push_rate=4.0, hours=6.0, seed=11)
        res2 = routing_sim.replay(jobs, runners, {"ci.yml|build": 120.0}, push_rate=4.0, hours=6.0, seed=11)
        self.assertEqual(res1, res2)
        self.assertGreater(res1["linux self-hosted x64"]["jobs"], 0)
        self.assertEqual(res1["ubuntu-latest"]["p95_wait_s"], round(routing_sim.ELASTIC_BOOT_S, 1))
        self.assertGreaterEqual(res1["nonexistent self-hosted"]["max_depth"], 0)


if __name__ == "__main__":
    unittest.main()
