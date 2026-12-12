#!/usr/bin/env python3
"""Routing shares one lazy immutable step-table read; all uncertain cases still route checks."""
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pr_router as router


class RoutingTableTest(unittest.TestCase):
    def test_one_load_and_one_route_per_tier_and_paths(self):
        files = ["Sources/a.rs"]
        step = SimpleNamespace(job="linux", inputs=("Sources/**",))
        table = SimpleNamespace(steps={"gate": step})
        config = {"table_jobs": ["linux"]}
        with patch.object(router.ci_steps, "load", return_value=table) as load, \
             patch.object(router.ci_steps, "route", return_value={"linux": ["gate"]}) as route, \
             patch.object(router.ci_steps, "nightly_gate_steps", return_value=["gate"]):
            snapshot = router.RoutingTable()
            self.assertEqual(load.call_count, 0)
            self.assertEqual(router.table_steps(config, files, snapshot, tier="pr"), ["gate"])
            self.assertEqual(router.table_jobs_routed({"pipe": config}, files, snapshot, tier="pr"), ["linux"])
            self.assertEqual(router.nightly_gates(config, files, snapshot), ["gate"])
            self.assertEqual(router.table_error(snapshot), "")
            self.assertEqual(load.call_count, 1)
            self.assertEqual(route.call_count, 1)
            router.table_jobs_routed({"pipe": config}, files, snapshot, tier="full")
            router.table_jobs_routed({"pipe": config}, ["other"], snapshot, tier="pr")
            self.assertEqual(route.call_count, 3)
            # A different invocation must read the policy again.
            router.table_jobs_routed({"pipe": config}, files, router.RoutingTable(), tier="pr")
            self.assertEqual(load.call_count, 2)

    def test_broken_table_runs_checks_and_is_read_only_once(self):
        config = {"table_jobs": ["linux"]}
        files = ["Sources/a.rs"]
        with patch.object(router.ci_steps, "load", side_effect=ValueError("broken table")) as load:
            snapshot = router.RoutingTable()
            self.assertIsNone(router.table_steps(config, files, snapshot))
            self.assertEqual(router.table_jobs_routed({"pipe": config}, files, snapshot), ["linux"])
            self.assertEqual(router.nightly_gates(config, files, snapshot), [])
            gates, why = router.landing_gates(config, files, snapshot)
            self.assertIn("phone-speed-icount", gates)
            self.assertIn("broken table", why)
            self.assertEqual(router.table_error(snapshot), "broken table")
            self.assertEqual(load.call_count, 1)
        with patch.object(router.ci_steps, "load", return_value=SimpleNamespace(steps={})) as load:
            self.assertEqual(router.table_error(router.RoutingTable()), "")
            self.assertEqual(load.call_count, 1)

    def test_unknown_paths_route_every_allowed_job_without_loading(self):
        with patch.object(router.ci_steps, "load") as load:
            snapshot = router.RoutingTable()
            self.assertEqual(router.table_jobs_routed({"pipe": {"table_jobs": ["linux", "mac"]}},
                                                       None, snapshot), ["linux", "mac"])
            load.assert_not_called()


class RoutingAreasTest(unittest.TestCase):
    def test_selection_output_and_report_share_path_hits(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "map.toml"
            path.write_text('[[area]]\nname = "Source"\npaths = ["src/**"]\n')
            files = ["src/a.rs", "other/a.rs"]
            areas = router.RoutingAreas(path)
            self.assertTrue(router.reaches({"areas": ["Source"]}, files, areas))
            self.assertFalse(router.reaches({"areas": ["Elsewhere"]}, files, areas))
            self.assertEqual(router.change_areas(files, areas), ["Source", "default:other"])
            self.assertEqual(router.areas_output(files, areas), '["Source","default:other"]')
            report, notes = router.area_report(files, areas)
            self.assertIn("| `src/a.rs` | Source |", "\n".join(report))
            self.assertEqual(len(notes), 1)
            self.assertIn("other/a.rs", notes[0])
            self.assertEqual(areas.index.match.cache_info().misses, len(files))
            self.assertGreater(areas.index.match.cache_info().hits, 0)
            # A new route reads the new policy; the old snapshot stays internally consistent.
            path.write_text('[[area]]\nname = "New"\npaths = ["src/**"]\n')
            self.assertEqual(router.change_areas(files, router.RoutingAreas(path)),
                             ["New", "default:other"])
            self.assertEqual(router.change_areas(files, areas), ["Source", "default:other"])

    def test_missing_map_stays_conservative_and_unknown_paths_do_not_load(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "missing.toml"
            areas = router.RoutingAreas(path)
            self.assertEqual(router.areas_output(None, areas), "all")
            self.assertNotIn("index", vars(areas))
            self.assertTrue(router.reaches({"areas": ["Source"]}, ["src/a.rs"], areas))
            self.assertEqual(router.areas_output(["src/a.rs"], areas), "all")
            path.write_text('[[area]]\nname = "Source"\npaths = ["src/**"]\n')
            self.assertEqual(router.areas_output(["src/a.rs"], areas), "all")
            self.assertEqual(router.areas_output(["src/a.rs"], router.RoutingAreas(path)),
                             '["Source"]')


if __name__ == "__main__":
    unittest.main()
