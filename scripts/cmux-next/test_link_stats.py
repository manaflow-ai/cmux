#!/usr/bin/env python3
"""Tests for link-stats.py: python3 scripts/cmux-next/test_link_stats.py"""
import importlib.util
import json
import pathlib
import unittest

HERE = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("link_stats", HERE / "link-stats.py")
ls = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ls)


def line(**over):
    j = {"event": "link_stat", "v": 1, "kind": "phone", "transport": "wireguard", "path": "turn-tls", "reason": "first",
         "pings": 10, "lost": 1, "setupMs": 800, "rttN": 10, "rttP50": 40, "rttP95": 90, "rttMax": 120,
         "ingressColo": "SJC", "country": "US", "continent": "NA", "hubColo": "LAX"}
    j.update(over)
    return j


def event(j, where="source"):
    if where == "source":
        return {"source": j, "$metadata": {"id": "x"}}
    return {"$metadata": {"id": "x", "message": json.dumps(j)}}


class StatOf(unittest.TestCase):
    def test_reads_parsed_source_and_message_text(self):
        self.assertEqual(ls.stat_of(event(line()))["path"], "turn-tls")
        self.assertEqual(ls.stat_of(event(line(), "message"))["rttP50"], 40)

    def test_direct_through_a_mapped_port_is_its_own_path(self):
        self.assertEqual(ls.stat_of(event(line(path="direct", portmapBy="pcp", portmapUsed=True)))["path"], "direct-mapped")
        self.assertEqual(ls.stat_of(event(line(path="direct", portmapBy="pcp", portmapUsed=False)))["path"], "direct")
        self.assertEqual(ls.stat_of(event(line(path="turn", portmapUsed=True)))["path"], "turn")

    def test_skips_other_lines_and_malformed_stats(self):
        self.assertIsNone(ls.stat_of(event({"event": "placement"})))
        self.assertIsNone(ls.stat_of({"$metadata": {"message": "not json"}}))
        for bad in ({"path": "carrier"}, {"transport": "x"}, {"reason": "y"}, {"pings": -1}, {"lost": "a"}, {"pings": True}):
            self.assertIsNone(ls.stat_of(event(line(**bad))), bad)

    def test_clamps_and_cleans(self):
        s = ls.stat_of(event(line(rttP95=1e12, country="united states", hubColo=None)))
        self.assertEqual(s["rttP95"], 600_000)
        self.assertEqual(s["country"], "?")
        self.assertEqual(s["hubColo"], "?")
        # Setup only from a first stat.
        self.assertIsNone(ls.stat_of(event(line(reason="periodic")))["setupMs"])


    def test_reads_every_transport_and_path_the_service_logs(self):
        # A stat on the relay, the hop or a tailnet was dropped before: the paths the fixes are about.
        for transport, path in (("wireguard", "https-relay"), ("wireguard", "hop"), ("tailnet", "direct"), ("webrtc", "turn")):
            got = ls.stat_of(event(line(transport=transport, path=path)))
            self.assertEqual((got["transport"], got["path"]), (transport, path))

    def test_reads_what_a_build_changed_and_only_in_fixed_shapes(self):
        s = ls.stat_of(event(line(**PROOF)))
        self.assertEqual((s["sha"], s["app"], s["cfg"], s["lib"]), ("1d31410dac94", "1.2.0+812", "TestFlight", "0.1.0"))
        self.assertEqual((s["busyRttN"], s["busyRttP50"], s["busyRttP95"], s["movedMax"]), (12, 110, 480, 81))
        self.assertEqual((s["probesN"], s["probesLate"], s["probesLane"], s["probesLost"]), (24, 3, 2, 1))
        self.assertEqual((s["heldMs"], s["heldKib"], s["upPeakKib"], s["repairOn"]), (14_800, 32_768, 2_246, 2))
        # An older phone's line: every new field reads as absent, never as zero.
        old = ls.stat_of(event(line()))
        for key in ("sha", "app", "cfg", "busyRttN", "movedN", "probesN", "repairOn", "heldMs", "upPeakKib", "endBusy"):
            self.assertIsNone(old[key], key)
        bad = ls.stat_of(event(line(sha="../../etc", app="Alice's build", cfg="Nightly", lib="a b", heldKib=1e15)))
        self.assertEqual((bad["sha"], bad["app"], bad["cfg"], bad["lib"]), (None, None, None, None))
        self.assertEqual(bad["heldKib"], ls.MAX_KIB)
        # What the link was doing when it closed is read from an end stat only.
        end = ls.stat_of(event(line(reason="end", end="transport", endBusy=True, endProbe=False)))
        self.assertEqual((end["end"], end["endBusy"], end["endProbe"]), ("transport", True, False))
        mid = ls.stat_of(event(line(reason="periodic", end="transport", endBusy=True)))
        self.assertEqual((mid["end"], mid["endBusy"]), (None, None))


PROOF = dict(sha="1d31410dac94", app="1.2.0+812", cfg="TestFlight", lib="0.1.0",
             busyRttN=12, busyRttP50=110, busyRttP95=480, busyRttMax=900,
             movedN=1, movedP50=81, movedP95=81, movedMax=81,
             probesN=24, probesLate=3, probesLane=2, probesLost=1, repairOn=2, repairRebuilt=40,
             heldMs=14_800, heldKib=32_768, upPeakKib=2_246, downPeakKib=9_100)


class Proof(unittest.TestCase):
    """What a build changed: the numbers, the fold of small groups, and the before / after verdict."""

    OLD = dict(PROOF, sha="0193498fd850", app="1.1.0+790", busyRttP50=900, busyRttP95=4_000, movedP50=5_200,
               movedMax=5_200, probesLate=12, probesLost=6, heldMs=60_000, heldKib=4_096)

    def stats(self, n, **over):
        return [ls.stat_of(event(line(**over))) for _ in range(n)]

    def build(self, proof, links=6, windows=30, path="https-relay"):
        return self.stats(links, path=path, **proof) + self.stats(windows, path=path, reason="periodic", **proof)

    def test_measures_each_number_with_its_samples(self):
        ends = (self.stats(3, reason="end", end="transport", endBusy=True, endProbe=True, sha="1d31410dac94")
                + self.stats(1, reason="end", end="app", endBusy=False, endProbe=False, sha="1d31410dac94"))
        got = ls.measure(self.build(PROOF, links=8, windows=2) + ends)
        self.assertEqual(got["busy_rtt_p50"], (110, 120))
        self.assertEqual(got["busy_rtt_p95"], (480, 120))
        self.assertEqual(got["moved_max"], (81, 10))
        self.assertEqual(got["probe_late"], (0.125, 240))
        self.assertEqual(got["probe_lane"], (round(2 / 24, 4), 240))
        self.assertEqual(got["probe_lost"], (round(1 / 24, 4), 240))
        # 32768 KiB in 14.8 s of a backed-up stream.
        self.assertEqual(got["held_kibps"], (2214, 10))
        self.assertEqual(got["up_peak_kib"], (2_246, 10))
        self.assertEqual(got["repair_on_per_100"], (250.0, 8))
        # Three of the eight links dropped; of the four closes that say, three had a transfer in flight.
        self.assertEqual(got["drops_per_100"], (37.5, 8))
        self.assertEqual(got["end_busy"], (0.75, 4))
        self.assertEqual(got["end_probe"], (0.75, 4))

    def test_an_older_phone_has_no_number_rather_than_a_zero(self):
        got = ls.measure(self.stats(6))
        for name in ("busy_rtt_p50", "moved_p50", "probe_late", "held_kibps", "up_peak_kib", "repair_on_per_100", "end_busy"):
            self.assertIsNone(got[name][0], name)
        self.assertEqual(got["rtt_p50"], (40, 60))

    def test_verdicts(self):
        v = ls.verdict
        self.assertEqual(v((900, 50), (110, 50), -1, 10, 20), "better")
        self.assertEqual(v((110, 50), (900, 50), -1, 10, 20), "worse")
        # Under a tenth of the before value, or under the floor: no change.
        self.assertEqual(v((500, 50), (460, 50), -1, 10, 20), "no change")
        self.assertEqual(v((20, 50), (12, 50), -1, 10, 20), "no change")
        self.assertEqual(v((68, 50), (2214, 50), 1, 16, 20), "better")
        self.assertEqual(v((2214, 50), (68, 50), 1, 16, 20), "worse")
        self.assertEqual(v((900, 19), (110, 50), -1, 10, 20), "too few")
        self.assertEqual(v((None, 0), (110, 50), -1, 10, 20), "too few")
        self.assertEqual(v((0.2, 50), (0.9, 50), 0, 0, 20), "-")

    def test_compares_two_builds_per_path_and_overall(self):
        stats = self.build(self.OLD) + self.build(PROOF) + self.build(PROOF, links=2, windows=2, path="direct")
        rows = ls.compare_rows(stats, "sha", "0193498f", "1d31410dac94")
        got = {(r["path"], r["metric"]): r for r in rows}
        self.assertEqual({r["path"] for r in rows}, {"all", "wireguard https-relay"})
        relay = "wireguard https-relay"
        self.assertEqual((got[relay, "busy_rtt_p50"]["before"], got[relay, "busy_rtt_p50"]["after"]), (900, 110))
        self.assertEqual(got[relay, "busy_rtt_p50"]["verdict"], "better")
        self.assertEqual(got[relay, "moved_p50"]["verdict"], "better")
        self.assertEqual(got[relay, "probe_late"]["verdict"], "better")
        self.assertEqual(got[relay, "held_kibps"]["verdict"], "better")
        self.assertEqual((got[relay, "held_kibps"]["before"], got[relay, "held_kibps"]["after"]), (68, 2214))
        self.assertEqual(got[relay, "rtt_p50"]["verdict"], "no change")
        self.assertEqual(got[relay, "up_peak_kib"]["verdict"], "-")
        # No close in the window on either side: no row rather than an empty one.
        self.assertNotIn((relay, "end_busy"), got)
        # The same two the other way round read as a regression.
        back = {(r["path"], r["metric"]): r["verdict"] for r in ls.compare_rows(stats, "sha", "1d31410dac94", "0193498f")}
        self.assertEqual((back[relay, "busy_rtt_p50"], back[relay, "held_kibps"]), ("worse", "worse"))
        # A build against itself: nothing moved.
        same = ls.compare_rows(stats, "sha", "1d31410dac94", "1d31410dac94")
        self.assertEqual({r["verdict"] for r in same} - {"-", "too few"}, {"no change"})

    def test_a_side_with_too_few_links_prints_nothing(self):
        stats = self.build(self.OLD) + self.build(PROOF, links=4)
        self.assertEqual(ls.compare_rows(stats, "sha", "0193498fd850", "1d31410dac94"), [])
        self.assertEqual(ls.compare_rows(stats, "sha", "0193498fd850", "ffffffffffff"), [])

    def test_rows_per_build_fold_the_small_ones(self):
        stats = self.build(self.OLD) + self.build(PROOF) + self.build(dict(PROOF, sha="abcdef012345"), links=1, windows=3)
        rows = ls.proof_rows(stats, "sha")
        self.assertEqual([(r["sha"], r["path"], r["links"]) for r in rows],
                         [("0193498fd850", "https-relay", 6), ("1d31410dac94", "https-relay", 6)])
        self.assertNotIn("abcdef012345", json.dumps(rows))
        # With an older phone's lines in the window, those and the small build fold into "*" once they are enough.
        rows = ls.proof_rows(stats + self.stats(4, path="https-relay"), "sha")
        star = [r for r in rows if r["sha"] == "*"]
        self.assertEqual([(r["links"], r["busy_rtt_p50"]) for r in star], [(5, 110)])
        self.assertEqual({r["app"] for r in ls.proof_rows(stats, "app")}, {"1.1.0+790", "1.2.0+812"})

    def test_tables(self):
        stats = self.build(self.OLD) + self.build(PROOF)
        out = ls.table(ls.compare_rows(stats, "sha", "0193498fd850", "1d31410dac94"), ls.COMPARE_COLUMNS)
        self.assertTrue(out.startswith("| path | metric | unit | before | after | samples | verdict |"))
        self.assertIn("| all | busy_rtt_p50 | ms | 900 | 110 | 432 / 432 | better |", out)
        self.assertIn("| all | probe_late | share | 50.00% | 12.50% | 864 / 864 | better |", out)
        columns = ["sha", "transport", "path", "stats", "links"] + [name for name, *_ in ls.METRICS]
        out = ls.table(ls.proof_rows(stats, "sha"), columns)
        self.assertEqual(len(out.splitlines()), 4)
        self.assertIn("| 1d31410dac94 | wireguard | https-relay | 36 | 6 |", out)


class Percentile(unittest.TestCase):
    def test_weighted_nearest_rank(self):
        self.assertIsNone(ls.percentile([], 50))
        self.assertEqual(ls.percentile([(10, 1), (20, 1), (30, 1), (40, 1)], 50), 20)
        self.assertEqual(ls.percentile([(10, 1), (1000, 99)], 50), 1000)
        self.assertEqual(ls.percentile([(10, 99), (1000, 1)], 99), 10)
        self.assertEqual(ls.percentile([(10, 99), (1000, 1)], 100), 1000)
        self.assertEqual(ls.percentile([(None, 5), (7, 0), (3, 1)], 50), 3)


class Aggregate(unittest.TestCase):
    def stats(self, n, **over):
        return [ls.stat_of(event(line(**over))) for _ in range(n)]

    def test_overall_row_and_group_numbers(self):
        stats = self.stats(5) + self.stats(5, reason="periodic", rttP50=60, lost=0, pings=10)
        rows = ls.aggregate(stats, 5)
        overall, group = rows
        self.assertEqual((overall["continent"], overall["country"], overall["hubColo"]), ("all", "all", "all"))
        self.assertEqual((group["continent"], group["country"], group["hubColo"]), ("NA", "*", "LAX"))
        self.assertEqual(group["stats"], 10)
        self.assertEqual(group["links"], 5)
        self.assertEqual(group["share"], 1.0)
        self.assertEqual(group["loss"], 0.05)
        self.assertEqual(group["rtt_p50"], 40)
        self.assertEqual(group["rtt_p95"], 60)
        self.assertEqual(group["setup_p50"], 800)

    def test_keystroke_round_trips(self):
        keys = dict(echoN=100, echoP50=45, echoP95=140, echoP99=1900, ackN=100, ackP50=38, ackP95=120, ackP99=1880,
                    spikeCount=3)
        group = ls.aggregate(self.stats(5, **keys) + self.stats(5), 5)[1]
        self.assertEqual((group["keys"], group["echo_p50"], group["echo_tail_p99"], group["ack_p50"]), (500, 45, 1900, 38))
        self.assertEqual(group["spikes_per_1k_keys"], 30.0)
        self.assertIsNone(ls.aggregate(self.stats(5), 5)[1]["spikes_per_1k_keys"])

    def test_share_across_paths(self):
        rows = ls.aggregate(self.stats(6) + self.stats(2, path="direct"), 1)
        share = {r["path"]: r["share"] for r in rows if r["continent"] == "all"}
        self.assertEqual(share, {"turn-tls": 0.75, "direct": 0.25})

    def test_small_groups_fold_and_print_no_row(self):
        stats = self.stats(5, country="US") + self.stats(1, country="NZ", continent="OC")
        rows = ls.aggregate(stats, 5, by_country=True)
        places = [(r["continent"], r["country"]) for r in rows]
        self.assertIn(("NA", "US"), places)
        self.assertNotIn(("OC", "NZ"), places)
        self.assertNotIn(("OC", "*"), places)
        self.assertNotIn("NZ", json.dumps(rows))
        # The overall row still counts the folded link.
        self.assertEqual(rows[0]["links"], 6)

    def test_countries_only_when_asked(self):
        rows = ls.aggregate(self.stats(5), 5)
        self.assertNotIn("US", json.dumps(rows))

    def test_render_is_a_markdown_table(self):
        out = ls.render(ls.aggregate(self.stats(5), 5))
        self.assertTrue(out.startswith("| transport | path |"))
        self.assertIn("10.00%", out)
        self.assertEqual(len(out.splitlines()), 4)


class Main(unittest.TestCase):
    def test_reads_a_saved_result(self):
        import contextlib
        import io
        import tempfile
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump({"result": {"events": {"events": [event(line()) for _ in range(5)]}}}, f)
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            self.assertEqual(ls.main(["--events", f.name, "--json"]), 0)
        pathlib.Path(f.name).unlink()
        head, *rows = [json.loads(x) for x in buf.getvalue().splitlines()]
        self.assertEqual(head["link_stats"], 5)
        self.assertEqual(len(rows), 2)

    def run_main(self, events, *argv):
        import contextlib
        import io
        import tempfile
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump(events, f)
        buf, err = io.StringIO(), io.StringIO()
        try:
            with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(err):
                code = ls.main(["--events", f.name, *argv])
        except SystemExit as e:
            code = e.code
        finally:
            pathlib.Path(f.name).unlink()
        return code, buf.getvalue().splitlines()

    def test_by_and_compare(self):
        old = dict(PROOF, sha="0193498fd850", busyRttP50=900)
        events = ([event(line(path="https-relay", **PROOF)) for _ in range(6)]
                  + [event(line(path="https-relay", **old)) for _ in range(6)])
        code, out = self.run_main(events, "--by", "sha", "--json")
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out[0])["by"], "sha")
        self.assertEqual([json.loads(x)["sha"] for x in out[1:]], ["0193498fd850", "1d31410dac94"])
        code, out = self.run_main(events, "--by", "sha", "--before", "0193498fd850", "--after", "1d31410dac94")
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out[0])["after"], "1d31410dac94")
        self.assertIn("| all | busy_rtt_p50 | ms | 900 | 110 | 72 / 72 | better |", out)
        # Too few links on one side: a note, no numbers.
        code, out = self.run_main(events[:8], "--by", "sha", "--before", "0193498fd850", "--after", "1d31410dac94")
        self.assertEqual(code, 0)
        self.assertIn("nothing to compare", json.loads(out[0])["note"])
        self.assertEqual(len(out), 3)

    def test_refuses_a_value_that_is_not_the_shape_it_compares(self):
        for argv in (["--by", "sha", "--before", "main", "--after", "1d31410dac94"],
                     ["--before", "1d31410dac94", "--after", "0193498fd850"],
                     ["--by", "sha", "--before", "1d31410dac94"],
                     ["--by", "cfg", "--before", "Debug", "--after", "Nightly"]):
            code, out = self.run_main([], *argv)
            self.assertEqual((code, out), (2, []), argv)


if __name__ == "__main__":
    unittest.main()
