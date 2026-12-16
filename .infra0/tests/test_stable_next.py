#!/usr/bin/env python3
"""scripts/ci/stable_next.py: candidate pick, night window, feed merge and rollback."""
from __future__ import annotations

import datetime as dt
import importlib.util
import json
import re
import tempfile
import textwrap
import unittest
import xml.etree.ElementTree as ET
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("stable_next", ROOT / "scripts/ci/stable_next.py")
stable_next = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stable_next)


def item(build: int, channel: str | None = "cmux-next", date: str = "Fri, 30 Oct 2026 00:34:42 +0000") -> str:
    tag = f"<sparkle:channel>{channel}</sparkle:channel>\n            " if channel else ""
    return (f"        <item>\n            {tag}<title>1.0.0-nightly.{build}</title>\n"
            f"            <pubDate>{date}</pubDate>\n"
            f"            <sparkle:version>{build}</sparkle:version>\n"
            f"            <sparkle:shortVersionString>1.0.0-nightly.{build}</sparkle:shortVersionString>\n"
            f"            <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>\n"
            f'            <enclosure url="https://files-next.cmux.com/x/cmux-{build}.dmg" length="42" '
            f'type="application/octet-stream" sparkle:edSignature="sig"/>\n        </item>\n')


def feed(*bodies: str) -> str:
    return ('<?xml version="1.0" encoding="utf-8"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" '
            'version="2.0">\n    <channel>\n        <title>cmux NEXT</title>\n' + "".join(bodies) + "    </channel>\n</rss>\n")


class Publication(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.feed = Path(tmp.name) / "appcast-arm64.xml"
        self.feed.write_text(feed(item(101), item(99)))
        self.store = {"nightly-next/next/pulled.json": b"[]"}
        self.r2 = stable_next._r2_module()
        self.r2.guard_key = mock.Mock()
        self.r2.read_live = mock.Mock(side_effect=self.store.get)
        self.r2.env = mock.Mock(return_value="nightly-next/stable/")
        self.r2.uploader_args = mock.Mock(return_value=["mock-upload"])
        patcher = mock.patch.object(stable_next, "_r2_module", return_value=self.r2)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_retry_reuses_timestamp_but_never_other_bytes(self):
        archive = self.feed.with_name("cmux-101.dmg")
        archive.write_bytes(b"a" * 42)
        out = archive.with_name(archive.name + ".signature.json")
        key = "nightly-next/stable/" + out.name
        with mock.patch.object(self.r2.time, "time", return_value=1000):
            self.assertEqual(stable_next.stable_signature(self.feed, archive), 0)
        self.store[key] = out.read_bytes()
        self.assertEqual(json.loads(self.store[key])["signedAt"], 1000)
        with mock.patch.object(self.r2.time, "time", return_value=2000):
            self.assertEqual(stable_next.stable_signature(self.feed, archive), 0)
        self.assertEqual(out.read_bytes(), self.store[key])
        archive.write_bytes(b"b" * 42)
        with self.assertRaisesRegex(stable_next.Refused, "does not match"):
            stable_next.stable_signature(self.feed, archive)
        self.store[key] = b'{"signedAt": true}'
        with self.assertRaisesRegex(stable_next.Refused, "timestamp"):
            stable_next.stable_signature(self.feed, archive)

    def test_refuse_invalid_or_pulled_ledgers_before_cas(self):
        for scope in ("next", "stable"):
            for raw in (b"", b" ", b"{}", b"{", b"null", b"[null]", b"[{}]", b'[{"build":"bad"}]',
                        b'[{"build":true}]', b'[{"build":101}]', b'[{"build":"101"}]'):
                with self.subTest(scope=scope, raw=raw), mock.patch.dict(
                        self.store, {f"nightly-next/{scope}/pulled.json": raw}):
                    with self.assertRaises(stable_next.Refused):
                        stable_next.write_feed(self.feed, "absent", 101)
        self.store.clear()
        with self.assertRaises(stable_next.Refused):
            stable_next.write_feed(self.feed, "absent", 101)
        self.r2.uploader_args.assert_not_called()

    def test_final_verdict_and_build_must_match(self):
        key = "nightly-next/next/verdicts/101.json"
        for body in ({}, {"build": "101", "verdict": "fail"}, {"build": "101", "verdict": "other"},
                     {"build": "99", "verdict": "pass"}):
            self.store[key] = json.dumps(body).encode()
            with self.assertRaises(stable_next.Refused):
                stable_next.write_feed(self.feed, "absent", 101)
        with self.assertRaises(stable_next.Refused):
            stable_next.write_feed(self.feed, "absent", 99)
        self.r2.uploader_args.assert_not_called()

    def test_check_after_feed_read_and_before_conditional_write(self):
        for verdict in (None, b'{"build":"101","verdict":"pass"}'):
            self.store["nightly-next/next/verdicts/101.json"] = verdict
            self.r2.read_live.reset_mock()
            with mock.patch.object(stable_next.subprocess, "run", return_value=mock.Mock(returncode=0)) as run:
                self.assertEqual(stable_next.write_feed(self.feed, "absent", 101), 0)
                run.assert_called_once_with(["mock-upload", "--write-once"])
            self.assertEqual([call.args[0] for call in self.r2.read_live.call_args_list],
                             ["nightly-next/stable/appcast-arm64.xml", "nightly-next/next/pulled.json",
                              "nightly-next/stable/pulled.json", "nightly-next/next/verdicts/101.json"])
        script = (ROOT / "scripts/ci/stable-next-publish.sh").read_text()
        self.assertLess(script.index("stable_next.py stable-signature"), script.index("scripts/ci/publish-nightly-next-r2.py upload"))
        self.assertLess(script.index("scripts/ci/publish-nightly-next-r2.py upload"),
                        script.index('stable_next.py write-feed --publish-build "$BUILD"'))

    def test_rollback_writes_do_not_run_promotion_checks(self):
        self.store.clear()
        with mock.patch.object(stable_next.subprocess, "run", return_value=mock.Mock(returncode=0)):
            self.assertEqual(stable_next.write_feed(self.feed, "absent"), 0)
        self.r2.read_live.assert_called_once_with("nightly-next/stable/appcast-arm64.xml")


class Window(unittest.TestCase):
    def at(self, iso: str) -> dict:
        return stable_next.window(dt.datetime.fromisoformat(iso))

    def test_opens_at_nine_pm_pacific_in_daylight_time(self):
        self.assertEqual(self.at("2026-10-30T03:59:00+00:00")["open"], "false")  # 20:59 PDT
        self.assertEqual(self.at("2026-10-30T04:00:00+00:00")["open"], "true")   # 21:00 PDT
        self.assertEqual(self.at("2026-10-30T04:00:00+00:00")["night_start"], "2026-10-30T04:00:00Z")

    def test_follows_standard_time_after_the_change(self):
        self.assertEqual(self.at("2026-11-03T04:30:00+00:00")["open"], "false")  # 20:30 PST
        self.assertEqual(self.at("2026-11-03T05:00:00+00:00")["open"], "true")   # 21:00 PST

    def test_after_midnight_counts_from_the_previous_evening(self):
        result = self.at("2026-10-30T12:30:00+00:00")  # 05:30 PDT
        self.assertEqual(result["open"], "true")
        self.assertEqual(result["night_start"], "2026-10-30T04:00:00Z")
        self.assertEqual(self.at("2026-10-30T14:00:00+00:00")["open"], "false")  # 07:00 PDT


class Pick(unittest.TestCase):
    def test_takes_the_newest_nightly_build_and_skips_dev_items(self):
        result = stable_next.pick(feed(item(300, "cmux-next-dev"), item(200), item(100)), None, set(), lambda b: None, None)
        self.assertEqual(result["build"], "200")
        self.assertEqual(result["run_id"], "2")
        self.assertEqual(result["skip"], "false")
        self.assertEqual(result["verdict"], "none")

    def test_reports_when_the_build_was_published(self):
        """A feed that stopped moving re-tested one build every night (11-06 to 11-10); the plan warns on its age."""
        result = stable_next.pick(feed(item(200, date="Tue, 10 Nov 2026 12:44:29 -0800")), None, set(), lambda b: None, None)
        self.assertEqual(result["published_at"], "2026-11-10T20:44:29Z")
        undated = feed(item(200)).replace("<pubDate>Fri, 30 Oct 2026 00:34:42 +0000</pubDate>", "")
        self.assertEqual(stable_next.pick(undated, None, set(), lambda b: None, None)["published_at"], "")

    def test_untagged_items_count_as_nightly(self):
        self.assertEqual(stable_next.pick(feed(item(500, None)), None, set(), lambda b: None, None)["build"], "500")

    def test_refuses_a_failed_verdict_and_a_pulled_build(self):
        with self.assertRaises(stable_next.Refused):
            stable_next.pick(feed(item(200)), None, set(), lambda b: "fail", None)
        with self.assertRaises(stable_next.Refused):
            stable_next.pick(feed(item(200)), None, {200}, lambda b: "pass", None)
        with self.assertRaises(stable_next.Refused):
            stable_next.pick(feed(item(300), item(200)), None, set(), {300: "fail"}.get, 300)
        with self.assertRaises(stable_next.Refused):
            stable_next.pick(feed(item(300), item(200)), None, {300}, lambda b: None, 300)

    def test_passes_over_a_newer_failed_or_pulled_build(self):
        """Build 4745175953701 had a fail verdict: plan refused every tick of 2026-12-05 (run 47503262052)."""
        result = stable_next.pick(feed(item(400), item(300), item(200)), None, {400}, {300: "fail"}.get, None,
                                  has_notes=lambda b: True)
        self.assertEqual(result["build"], "200")
        self.assertEqual(result["refused_newer"], "build 400 was pulled from the cmux NEXT feed; "
                                                  "build 300 has a fail verdict from the cmux NEXT canary")
        self.assertEqual(stable_next.pick(feed(item(200)), None, set(), lambda b: None, None)["refused_newer"], "")
        # The older candidate is still skipped when stable already serves it or newer.
        result = stable_next.pick(feed(item(300), item(200)), feed(item(200, "cmux-next-stable")), set(),
                                  {300: "fail"}.get, None)
        self.assertEqual((result["build"], result["skip"]), ("200", "true"))
        with self.assertRaises(stable_next.Refused) as raised:
            stable_next.pick(feed(item(300), item(200)), None, {200}, {300: "fail"}.get, None)
        self.assertIn("no build on the cmux NEXT feed qualifies", str(raised.exception))

    def test_skips_when_stable_already_serves_it(self):
        result = stable_next.pick(feed(item(200)), feed(item(200, "cmux-next-stable")), set(), lambda b: "pass", None)
        self.assertEqual(result["skip"], "true")

    def test_a_build_pulled_from_stable_is_never_picked_again(self):
        result = stable_next.pick(feed(item(300), item(200)), None, set(), lambda b: None, None, {300})
        self.assertEqual(result["build"], "200")
        with self.assertRaises(stable_next.Refused):
            stable_next.pick(feed(item(300)), None, set(), lambda b: None, 300, {300})
        with self.assertRaises(stable_next.Refused):
            stable_next.pick(feed(item(300)), None, set(), lambda b: None, None, {300})

    def test_takes_the_newest_build_whose_release_notes_are_published(self):
        """notes/4424316677601.json was never published: plan failed on every tick of 2026-11-17's night."""
        has = {300: False, 200: True, 100: True}.get
        result = stable_next.pick(feed(item(300), item(200), item(100)), None, set(), lambda b: None, None, has_notes=has)
        self.assertEqual(result["build"], "200")
        self.assertEqual(result["passed_without_notes"], "300")
        self.assertEqual(stable_next.pick(feed(item(300)), None, set(), lambda b: None, None)["passed_without_notes"], "")
        with self.assertRaises(stable_next.Refused):
            stable_next.pick(feed(item(300)), None, set(), lambda b: None, None, has_notes=lambda b: False)
        with self.assertRaises(stable_next.Refused):
            stable_next.pick(feed(item(300), item(200)), None, set(), lambda b: None, 300, has_notes=has)

    def test_notes_published_reads_a_folder_and_stops_at_the_first_build_with_notes(self):
        import tempfile
        with tempfile.TemporaryDirectory() as folder:
            Path(folder, "200.json").write_text("{}")
            self.assertTrue(stable_next.notes_published(folder, 200))
            self.assertFalse(stable_next.notes_published(folder, 300))
        asked = []
        has = lambda b: asked.append(b) or b <= 200  # noqa: E731
        stable_next.pick(feed(item(300), item(200), item(100)), None, set(), lambda b: None, None, has_notes=has)
        self.assertEqual(asked, [300, 200])

    def test_an_unreadable_notes_url_is_a_refusal_not_a_crash(self):
        import urllib.error
        from unittest import mock
        boom = urllib.error.HTTPError("u", 503, "unavailable", {}, None)
        with mock.patch.object(stable_next.deadline_http, "request", side_effect=boom), \
             mock.patch.object(stable_next.time, "sleep"):
            with self.assertRaises(stable_next.Refused):
                stable_next.notes_published("https://files-next.cmux.com/nightly-next/notes", 1)
        forbidden = urllib.error.HTTPError("u", 403, "forbidden", {}, None)
        with mock.patch.object(stable_next.deadline_http, "request", side_effect=forbidden):
            with self.assertRaises(stable_next.Refused):
                stable_next.notes_published("https://files-next.cmux.com/nightly-next/notes", 1)

    def test_accepts_item_with_source_commit_when_notes_are_absent(self):
        sha = "a" * 40
        with_commit = item(300).replace(
            "</item>",
            f'<cmux:sourceCommit xmlns:cmux="https://cmux.com/xml-namespaces/cmux">{sha}</cmux:sourceCommit></item>',
        )
        asked = []
        result = stable_next.pick(
            feed(with_commit, item(200)), None, set(), lambda b: None, None,
            has_notes=lambda b: asked.append(b) or False,
        )
        self.assertEqual(result["build"], "300")
        self.assertEqual(result["source_commit"], sha)
        self.assertEqual(asked, [])

    def test_an_explicit_build_must_be_on_the_feed(self):
        self.assertEqual(stable_next.pick(feed(item(200), item(100)), None, set(), lambda b: None, 100)["build"], "100")
        with self.assertRaises(stable_next.Refused):
            stable_next.pick(feed(item(200)), None, set(), lambda b: None, 150)


class Soak(unittest.TestCase):
    def test_a_build_off_the_feed_passes_the_soak(self):
        """The feed keeps 2 builds; the picked one is gone by the time the gates end (run 41419773317)."""
        stable_next.soak(200, set(), lambda b: "pass")
        stable_next.soak(200, set(), lambda b: None)

    def test_a_pulled_or_failed_build_is_refused(self):
        with self.assertRaises(stable_next.Refused):
            stable_next.soak(200, {200}, lambda b: "pass")
        with self.assertRaises(stable_next.Refused):
            stable_next.soak(200, set(), lambda b: "fail")


class PublishedTonight(unittest.TestCase):
    def test_compares_the_newest_items_pub_date(self):
        start = dt.datetime(2026, 10, 30, 4, tzinfo=dt.timezone.utc)
        self.assertTrue(stable_next.published_tonight(feed(item(2, date="Fri, 30 Oct 2026 05:00:00 +0000")), start))
        self.assertFalse(stable_next.published_tonight(feed(item(2, date="Thu, 29 Oct 2026 05:00:00 +0000")), start))
        self.assertFalse(stable_next.published_tonight(None, start))


class MergeAndRollback(unittest.TestCase):
    def test_merge_tags_the_new_item_and_keeps_two_earlier(self):
        live = feed(item(30, "cmux-next-stable"), item(20, "cmux-next-stable"), item(10, "cmux-next-stable"))
        merged = stable_next.merge_feed(feed(item(40)), live)
        builds = [b for _, b in stable_next.items(merged)]
        self.assertEqual(builds, [40, 30, 20])
        for match, _ in stable_next.items(merged):
            self.assertEqual(stable_next.channel_of(match.group(0)), "cmux-next-stable")
        self.assertEqual(merged.count("<sparkle:channel>"), 3)

    def test_merge_adds_a_channel_to_an_untagged_item_and_starts_a_feed(self):
        merged = stable_next.merge_feed(feed(item(40, None)), None)
        self.assertEqual(stable_next.channel_of(stable_next.items(merged)[0][0].group(0)), "cmux-next-stable")

    def test_merge_stamps_the_source_commit_on_the_new_item_only(self):
        live = feed(item(30, "cmux-next-stable"))
        merged = stable_next.merge_feed(feed(item(40)), live, source="a" * 40)
        (new, _), (old, _) = stable_next.items(merged)
        self.assertIn('<cmux:sourceCommit xmlns:cmux="https://cmux.com/xml-namespaces/cmux">' + "a" * 40, new.group(0))
        self.assertNotIn("sourceCommit", old.group(0))
        root = ET.fromstring(merged)
        self.assertEqual(root.find(".//{https://cmux.com/xml-namespaces/cmux}sourceCommit").text, "a" * 40)
        restamped = stable_next.merge_feed(merged.replace("<sparkle:version>40", "<sparkle:version>50", 1)
                                           .replace(old.group(0), ""), None, source="b" * 40)
        self.assertEqual(restamped.count("sourceCommit>"), 1)
        self.assertIn("b" * 40, restamped)
        for bad in ("A" * 40, "abc1234", ""):
            with self.subTest(bad=bad), self.assertRaises(stable_next.Refused):
                stable_next.merge_feed(feed(item(40)), None, source=bad)

    def test_merge_feed_cli_requires_the_source(self):
        with self.assertRaises(SystemExit), mock.patch("sys.stderr"):
            stable_next.main(["merge-feed", "--new", "n.xml", "--out", "o.xml"])

    def test_merge_refuses_a_build_the_feed_already_has(self):
        with self.assertRaises(stable_next.Refused):
            stable_next.merge_feed(feed(item(30)), feed(item(30, "cmux-next-stable")))

    def test_rollback_drops_the_bad_build_and_newer_but_never_empties(self):
        live = feed(item(30), item(20), item(10))
        text, dropped = stable_next.rollback(live, 20, None)
        self.assertEqual(dropped, [20, 30])
        self.assertEqual([b for _, b in stable_next.items(text)], [10])
        text, dropped = stable_next.rollback(live, None, 20)
        self.assertEqual(dropped, [30])
        with self.assertRaises(stable_next.Refused):
            stable_next.rollback(live, 10, None)

    def test_rollback_may_pull_the_only_build_when_asked(self):
        text, dropped = stable_next.rollback(feed(item(10)), 10, None, allow_empty=True)
        self.assertEqual(dropped, [10])
        self.assertEqual(stable_next.items(text), [])

    def test_record_pulled_adds_each_build_once(self):
        first = stable_next.record_pulled(None, [30, 20], "crash", "2026-10-30T05:00:00Z")
        again = stable_next.record_pulled(first, [30, 40], "crash", "2026-10-30T06:00:00Z")
        self.assertEqual([e["build"] for e in json.loads(again)], ["30", "20", "40"])
        self.assertEqual(stable_next.pulled_builds_text(again), {20, 30, 40})


STUB_RATCHET = textwrap.dedent("""
    import json, os
    from types import SimpleNamespace
    WAIVED, COUNTED = "waived", "counted"
    def scan_tree(root, _quiet):
        data = json.load(open(os.path.join(root, "scan.json")))
        return SimpleNamespace(counts=data["counts"], waived={}, banned_files={})
    def load_baseline(path):
        return json.load(open(path)) if os.path.exists(path) else None
    def baseline_rows(data):
        rows = {}
        for lang, kinds in data.items():
            if lang == WAIVED:
                continue
            for kind, modules in kinds.items():
                for module, hits in modules.items():
                    if hits:
                        rows[(COUNTED, lang, kind, module)] = hits
        return rows
    def proven_moves(_old, _new):
        return {}
    def carry_moves(base_rows, risen, _moves):
        return dict(base_rows), {}
    def row_label(row):
        return f"{row[1]} {row[3]}: {row[2]}"
""")


class CrashDelta(unittest.TestCase):
    def tree(self, root: Path, exits: int, baseline: int | None) -> Path:
        (root / "scripts/cmux-next").mkdir(parents=True)
        (root / "scripts/cmux-next/crash_ratchet.py").write_text(STUB_RATCHET)
        (root / "scan.json").write_text(json.dumps({"counts": {"rust": {"exit": {"acpmux": exits}}}}))
        if baseline is not None:
            (root / "scripts/cmux-next/crash-safety-baseline.json").write_text(
                json.dumps({"rust": {"exit": {"acpmux": baseline}}, "waived": {}}))
        return root

    def delta(self, stable: int, candidate: int, baseline: int | None) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            base = self.tree(Path(tmp) / "base", stable, baseline)
            head = self.tree(Path(tmp) / "head", candidate, baseline)
            return stable_next.crash_delta(base, head)

    def test_a_rise_within_the_candidates_reviewed_baseline_is_no_new_hit(self):
        """acpmux exit 4 -> 5 under a baseline of 5 blocked the night (run 42918010143)."""
        self.assertEqual(self.delta(4, 5, 5), [])

    def test_a_rise_over_the_baseline_and_the_stable_build_fails(self):
        self.assertEqual(self.delta(4, 6, 5), ["rust acpmux: exit: 4 -> 6"])
        self.assertEqual(self.delta(4, 5, None), ["rust acpmux: exit: 4 -> 5"])


if __name__ == "__main__":
    unittest.main()
