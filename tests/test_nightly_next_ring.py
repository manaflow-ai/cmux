#!/usr/bin/env python3
"""Release-ring tags on the cmux NEXT feed (scripts/ci/nightly_next_ring.py)."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

import yaml
sys.path.insert(0, str(Path(__file__).resolve().parent))  # tests/ helpers beside this file (python3 -I adds no script dir)
from nightly_workflow_text import nightly_text, write_out_step_aliases  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly_next_ring.py"
# Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import nightly_next_ring as ring  # noqa: E402

GUARD = ROOT / "scripts/ci/nightly-next-guard.py"
NIGHTLY_YML = ROOT / ".github/workflows/nightly.yml"
REPUBLISH_DELTAS = ROOT / "scripts" / "ci" / "nightly-steps" / "republish-deltas-and-appcasts.sh"
VERDICT_YML = ROOT / ".github/workflows/nightly-next-verdict.yml"
BASE = "https://github.com/manaflow-ai/cmux/releases/download/nightly-next/"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


def item(build: str, channel: str | None = "cmux-next") -> str:
    tag = f"            <sparkle:channel>{channel}</sparkle:channel>\n" if channel else ""
    return f"""        <item>
{tag}            <title>1.0.0-nightly.{build}</title>
            <description><![CDATA[New

- line]]></description>
            <sparkle:version>{build}</sparkle:version>
            <enclosure url="{BASE}cmux-nightly-next-macos-arm64-{build}.dmg" length="1" type="application/octet-stream" sparkle:edSignature="s=="/>
        </item>
"""


def feed(*entries: str) -> str:
    return ("""<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
    <channel>
        <title>cmux NEXT</title>
""" + "".join(entries) + """    </channel>
</rss>
""")


def sourced(entry: str, sha: str) -> str:
    """ENTRY with a bare <cmux:sourceCommit>, as the live feed of 2026-11-01 carried
    it: bound by nothing, since that feed's <rss> root declared only sparkle:."""
    return entry.replace("        </item>", f"            <cmux:sourceCommit>{sha}</cmux:sourceCommit>\n        </item>")


def offered(text: str, allowed: set[str]) -> list[str]:
    """The builds Sparkle offers an updater that allows `allowed`: an item with a
    channel only when it is allowed (AppcastItem.isOffered, SUAppcastDriver)."""
    builds = []
    for chunk in re.findall(r"<item>.*?</item>", text, re.S):
        channel = re.search(r"<sparkle:channel>([^<]*)</sparkle:channel>", chunk)
        if channel is None or channel.group(1) in allowed:
            builds.append(re.search(r"<sparkle:version>(\d+)</sparkle:version>", chunk).group(1))
    return builds


# UpdateRing.acceptedSparkleChannels, and what a build from before rings allows.
DEV_RING = {"cmux-next-stable", "cmux-next", "cmux-next-canary", "cmux-next-dev"}
NIGHTLY_RING = {"cmux-next-stable", "cmux-next"}
PRE_RING_BUILD = {"cmux-next"}
MAIN_BUILD: set[str] = set()


class ChannelTests(unittest.TestCase):
    def test_a_new_build_is_dev_when_on_and_nightly_when_off(self):
        self.assertEqual(ring.new_build_channel("on"), "cmux-next-dev")
        self.assertEqual(ring.new_build_channel("off"), "cmux-next")
        with self.assertRaises(ring.Refused):
            ring.new_build_channel("")


class RetagTests(unittest.TestCase):
    FEED = feed(item("300", "cmux-next-dev"), item("200", "cmux-next-dev"), item("100"))

    def test_on_a_build_moves_to_nightly_only_with_a_pass_verdict(self):
        verdicts = {"300": None, "200": "pass", "100": "fail"}
        text, summary = ring.retag(self.FEED, "on", verdicts.get)
        self.assertEqual(summary["channels"], {"300": "cmux-next-dev", "200": "cmux-next", "100": "cmux-next-dev"})
        self.assertTrue(summary["changed"])
        self.assertEqual(text, feed(item("300", "cmux-next-dev"), item("200"), item("100", "cmux-next-dev")))

    def test_nightly_and_older_builds_never_see_an_unpromoted_build(self):
        text, _ = ring.retag(self.FEED, "on", {"200": "pass"}.get)
        self.assertEqual(offered(text, DEV_RING), ["300", "200", "100"])
        self.assertEqual(offered(text, NIGHTLY_RING), ["200"])
        self.assertEqual(offered(text, PRE_RING_BUILD), ["200"])
        self.assertEqual(offered(text, MAIN_BUILD), [])

    def test_off_puts_every_item_back_on_nightly(self):
        text, summary = ring.retag(self.FEED, "off", lambda build: self.fail("off reads no verdict"))
        self.assertEqual(text, feed(item("300"), item("200"), item("100")))
        self.assertEqual(offered(text, PRE_RING_BUILD), ["300", "200", "100"])

    def test_a_feed_already_right_is_unchanged(self):
        current = feed(item("300", "cmux-next-dev"), item("200"))
        text, summary = ring.retag(current, "on", {"200": "pass"}.get)
        self.assertFalse(summary["changed"])
        self.assertEqual(text, current)

    def test_an_untagged_item_gets_one_tag_and_a_doubled_tag_becomes_one(self):
        doubled = item("200").replace("<sparkle:channel>cmux-next</sparkle:channel>",
                                      "<sparkle:channel>cmux-next</sparkle:channel>\n"
                                      "            <sparkle:channel>cmux-next-dev</sparkle:channel>")
        text, _ = ring.retag(feed(item("300", None), doubled), "on", {}.get)
        self.assertEqual(text, feed(item("300", "cmux-next-dev"), item("200", "cmux-next-dev")))
        compact = '<rss xmlns:sparkle="x"><channel><item><sparkle:version>5</sparkle:version></item></channel></rss>'
        text, _ = ring.retag(compact, "on", {}.get)
        self.assertIn("<item><sparkle:channel>cmux-next-dev</sparkle:channel><sparkle:version>5", text)

    def test_refuses_a_feed_with_no_items_or_a_bad_version(self):
        with self.assertRaises(ring.Refused):
            ring.retag(feed(), "on", {}.get)
        with self.assertRaises(ring.Refused):
            ring.retag(feed(item("x1")), "on", {}.get)

    def test_the_retagged_feed_passes_the_guard(self):
        text, _ = ring.retag(self.FEED, "on", {"200": "pass"}.get)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "appcast-arm64.xml"
            path.write_text(text)
            result = subprocess.run([sys.executable, str(GUARD), "appcast", str(path)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(result.returncode, 0, result.stderr)


class SelectTests(unittest.TestCase):
    def test_select_keeps_only_the_ring_and_the_rest_byte_for_byte(self):
        text, summary = ring.select(feed(item("300", "cmux-next-dev"), item("200"), item("100")), "cmux-next")
        self.assertEqual(summary, {"kept": ["200", "100"], "dropped": ["300"]})
        self.assertEqual(text, feed(item("200"), item("100")))

    def test_select_with_nothing_promoted_leaves_no_items(self):
        _, summary = ring.select(feed(item("300", "cmux-next-dev")), "cmux-next")
        self.assertEqual(summary, {"kept": [], "dropped": ["300"]})


class LegacyTests(unittest.TestCase):
    """The old cmux NIGHTLY-identity feed after a build is copied (nightly_next_ring.py legacy)."""

    def verdicts(self, **passed):
        return lambda build: "pass" if passed.get(f"b{build}") else None

    def test_a_dev_build_joins_beside_the_nightly_one(self):
        out, summary = ring.legacy(feed(item("300")), feed(item("200")), "on", self.verdicts(b200=True))
        self.assertEqual(summary["channels"], {"300": "cmux-next-dev", "200": "cmux-next"})
        self.assertEqual(offered(out, NIGHTLY_RING), ["200"])
        self.assertEqual(offered(out, DEV_RING), ["300", "200"])
        self.assertEqual(offered(out, PRE_RING_BUILD), ["200"])
        self.assertEqual(offered(out, MAIN_BUILD), [])

    def test_a_carried_item_with_an_unbound_cmux_prefix_is_bound_on_the_new_root(self):
        current = feed(sourced(item("200"), "b" * 40))
        out, _ = ring.legacy(feed(item("300")), current, "on", self.verdicts(b200=True))
        root = ET.fromstring(out)
        self.assertEqual(root.findtext(".//{https://cmux.com/xml-namespaces/cmux}sourceCommit"), "b" * 40)
        self.assertEqual(out.count("xmlns:cmux="), 1)

    def test_a_promoted_build_replaces_the_older_nightly_item(self):
        current = feed(item("300", "cmux-next-dev"), item("200"))
        out, summary = ring.legacy(feed(item("400")), current, "on", self.verdicts(b200=True, b300=True))
        self.assertEqual(summary["channels"], {"400": "cmux-next-dev", "300": "cmux-next", "200": "cmux-next"})
        self.assertEqual(offered(out, NIGHTLY_RING), ["300", "200"])

    def test_only_one_earlier_nightly_item_is_kept(self):
        current = feed(item("300"), item("200"), item("100"))
        out, summary = ring.legacy(feed(item("400")), current, "off", self.verdicts())
        self.assertEqual(summary["channels"], {"400": "cmux-next", "300": "cmux-next"})
        self.assertEqual(summary["dropped"], ["200", "100"])

    def test_at_most_five_dev_items_above_the_nightly_one(self):
        current = feed(*(item(str(b), "cmux-next-dev") for b in range(301, 307)), item("200"))
        out, summary = ring.legacy(feed(item("400")), current, "on", self.verdicts(b200=True))
        self.assertEqual(list(summary["channels"]), ["400", "306", "305", "304", "303", "200"])

    def test_a_nightly_build_copied_below_a_dev_one_keeps_both(self):
        current = feed(item("300", "cmux-next-dev"), item("100"))
        out, summary = ring.legacy(feed(item("200")), current, "on", self.verdicts(b100=True, b200=True))
        self.assertEqual(summary["channels"], {"300": "cmux-next-dev", "200": "cmux-next", "100": "cmux-next"})
        self.assertEqual(offered(out, NIGHTLY_RING), ["200", "100"])

    def test_off_keeps_the_newest_build_and_the_one_before_on_nightly(self):
        current = feed(item("300", "cmux-next-dev"), item("200"))
        out, summary = ring.legacy(feed(item("400")), current, "off", self.verdicts())
        self.assertEqual(summary["channels"], {"400": "cmux-next", "300": "cmux-next"})
        self.assertEqual(out.count("<item>"), 2)

    def test_no_current_feed_and_the_guard_passes(self):
        out, summary = ring.legacy(feed(item("300")), None, "on", self.verdicts())
        self.assertEqual(summary["channels"], {"300": "cmux-next-dev"})
        self.assertTrue(out.startswith('<?xml version="1.0"'))
        self.assertTrue(out.endswith("    </channel>\n</rss>\n"))
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "appcast-arm64.xml"
            path.write_text(out)
            result = subprocess.run([sys.executable, str(GUARD), "appcast", str(path)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_refuses_a_new_appcast_with_no_items(self):
        with self.assertRaises(ring.Refused):
            ring.legacy(feed(), feed(item("200")), "on", self.verdicts())


class KeepNightlyScriptTests(unittest.TestCase):
    """scripts/ci/nightly-steps/publish-next-feed-keep-nightly.sh with a stand-in curl."""

    SCRIPT = ROOT / "scripts/ci/nightly-steps/publish-next-feed-keep-nightly.sh"

    def run_script(self, live_code: int, live_text: str = "", ring: str = "on", curl_exit: int | None = None):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "verdicts").mkdir()
            (root / "verdicts" / "200.json").write_text(json.dumps({"build": "200", "verdict": "pass"}))
            (root / "live.xml").write_text(live_text)
            curl = root / "curl"
            curl.write_text(f"""#!/usr/bin/env bash
out=""; while [ $# -gt 0 ]; do [ "$1" = -o ] && {{ out="$2"; shift; }}; shift; done
[ {live_code} = 200 ] && cp "{root}/live.xml" "$out"
printf {live_code}
{f"exit {curl_exit}" if curl_exit is not None else f"[ {live_code} -lt 400 ]"}
""")
            curl.chmod(0o755)
            new = root / "appcast-arm64.xml"
            new.write_text(feed(item("400", "cmux-next-dev")))
            env = {"PATH": f"{root}:/usr/bin:/bin", "DEV_RING": ring, "CHANNEL_FEED_BASE": "https://example.invalid/next",
                   "NIGHTLY_NEXT_VERDICTS_BASE": str(root), "RUNNER_TEMP": str(root), "GITHUB_RUN_ID": "1"}
            result = subprocess.run(["bash", str(self.SCRIPT), str(new)], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            return result, new.read_text()

    def test_the_live_nightly_item_is_kept(self):
        result, out = self.run_script(200, feed(item("300", "cmux-next-dev"), item("200")))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(offered(out, NIGHTLY_RING), ["200"])
        self.assertEqual(offered(out, DEV_RING), ["400", "300", "200"])

    def test_no_live_feed_yet_publishes_the_new_build_alone(self):
        result, out = self.run_script(404)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(offered(out, DEV_RING), ["400"])

    def test_an_unreadable_live_feed_stops_the_publication(self):
        result, _ = self.run_script(503)
        self.assertEqual(result.returncode, 1)
        self.assertIn("would drop its Nightly item", result.stdout)

    def test_a_truncated_transfer_stops_the_publication_even_with_a_200(self):
        # curl exits 18 (partial file) after a 200: the body may lack the Nightly item.
        result, _ = self.run_script(200, feed(item("300", "cmux-next-dev")), curl_exit=18)
        self.assertEqual(result.returncode, 1)
        self.assertIn("curl exit 18, HTTP 200", result.stdout)

    def test_a_200_that_is_not_an_appcast_stops_the_publication(self):
        for body in ("", "<html>error</html>", feed()):
            result, _ = self.run_script(200, body)
            self.assertEqual(result.returncode, 1, body)
            self.assertIn("answered 200 with no appcast items", result.stdout)

    def test_a_live_feed_with_an_unbound_cmux_prefix_is_still_kept(self):
        # 2026-11-01: the live feed used cmux: without declaring it on <rss>. The
        # readability check must not refuse it, and the merged feed must parse.
        live = feed(item("300", "cmux-next-dev"), sourced(item("200"), "b" * 40))
        with self.assertRaises(ET.ParseError):
            ET.fromstring(live)
        result, out = self.run_script(200, live)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(offered(out, NIGHTLY_RING), ["200"])
        ET.fromstring(out)  # nightly-next-guard.py appcast reads it next, with ElementTree

    def test_ring_off_keeps_the_build_before_the_new_one(self):
        # The one feed's shape (cmux NIGHTLY): every item Nightly, the earlier build kept for a rollback.
        result, out = self.run_script(200, feed(item("300"), item("200")), ring="off")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(offered(out, NIGHTLY_RING), ["400", "300"])

    def test_ring_off_publishes_through_an_unreadable_feed(self):
        result, out = self.run_script(503, ring="off")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(offered(out, NIGHTLY_RING), ["400"])
        self.assertIn("::warning", result.stdout)


# A fixed clock for the legacy sign skip (LEGACY_NOW_EPOCH): 2026-10-31 00:00:00 UTC.
NOW_EPOCH = 1793404800
FRESH = "Fri, 30 Oct 2026 23:40:00 +0000"  # 20 min before NOW_EPOCH
STALE = "Thu, 29 Oct 2026 19:55:25 +0000"  # the old feed's build on 2026-10-30


def dated(entry: str, pub_date: str) -> str:
    return entry.replace("            <sparkle:version>", f"            <pubDate>{pub_date}</pubDate>\n            <sparkle:version>", 1)


class LegacySignSkipScriptTests(unittest.TestCase):
    """scripts/ci/nightly-steps/legacy-identity-sign-skip-published.sh with a stand-in curl that
    serves the old feed and the cmux NEXT feed from files."""

    SCRIPT = ROOT / "scripts/ci/nightly-steps/legacy-identity-sign-skip-published.sh"

    def run_script(self, build: str, old: str, next_feed: str | None, action: str = "new"):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "old").mkdir()
            (root / "next").mkdir()
            (root / "old" / "appcast-arm64.xml").write_text(old)
            if next_feed is not None:
                (root / "next" / "appcast-arm64.xml").write_text(next_feed)
            curl = root / "bin" / "curl"
            curl.parent.mkdir()
            curl.write_text("""#!/usr/bin/env bash
out=""; url=""; while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; -A) shift ;; -*) ;; *) url="$1" ;; esac; shift; done
cp "${url#file://}" "$out"
""")
            curl.chmod(0o755)
            output, summary = root / "out", root / "summary"
            env = {"PATH": f"{root / 'bin'}:/usr/bin:/bin", "RUNNER_TEMP": str(root), "GITHUB_OUTPUT": str(output),
                   "LEGACY_NOW_EPOCH": str(NOW_EPOCH),
                   "GITHUB_STEP_SUMMARY": str(summary), "NIGHTLY_BUILD": build, "LEGACY_ACTION": action,
                   "LEGACY_APPCAST": "appcast-arm64.xml", "NIGHTLY_NEXT_LEGACY_FEED_BASE": f"file://{root}/old",
                   "NIGHTLY_NEXT_FEED_BASE": f"file://{root}/next"}
            result = subprocess.run(["bash", str(self.SCRIPT)], cwd=ROOT, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            return result, output.read_text() if output.exists() else ""

    def test_a_build_newer_than_both_feeds_is_signed(self):
        result, out = self.run_script("300", feed(item("200")), feed(item("300"), item("200")))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(out, "skip=false\n")

    def test_a_build_the_old_feed_has_is_skipped(self):
        result, out = self.run_script("200", feed(item("200")), feed(item("300")))
        self.assertEqual((result.returncode, out), (0, "skip=true\n"), result.stderr)

    def test_a_new_submission_behind_the_next_feed_is_superseded(self):
        result, out = self.run_script("250", feed(dated(item("200"), FRESH)), feed(item("300"), item("250")))
        self.assertEqual((result.returncode, out), (0, "skip=true\n"), result.stderr)
        self.assertIn("cmux NEXT feed Nightly build: 300", result.stdout)

    def test_a_stale_old_feed_signs_a_build_behind_the_next_feed(self):
        # Runs 41129836857, 41130873851, 41131599639, 41138268545 (2026-10-30): cmux NEXT
        # publishes every ~10 min and a legacy sign starts 20-40 min after its target was
        # picked, so every sign was superseded and the old feed sat at 4093446036501 for
        # 28 hours. Once the old feed is stale, a build newer than it is signed.
        result, out = self.run_script("250", feed(dated(item("200"), STALE)), feed(item("300"), item("250")))
        self.assertEqual((result.returncode, out), (0, "skip=false\n"), result.stderr)
        self.assertIn("old feed is stale", result.stdout)

    def test_an_old_feed_with_no_date_signs_a_build_behind_the_next_feed(self):
        result, out = self.run_script("250", feed(item("200")), feed(item("300"), item("250")))
        self.assertEqual((result.returncode, out), (0, "skip=false\n"), result.stderr)

    def test_a_dev_item_on_the_next_feed_does_not_supersede_a_nightly_build(self):
        result, out = self.run_script("250", feed(dated(item("200"), FRESH)),
                                      feed(item("300", "cmux-next-dev"), item("250")))
        self.assertEqual((result.returncode, out), (0, "skip=false\n"), result.stderr)

    def test_a_continuation_is_kept_even_behind_the_next_feed(self):
        result, out = self.run_script("250", feed(dated(item("200"), FRESH)), feed(item("300")), action="continue")
        self.assertEqual((result.returncode, out), (0, "skip=false\n"), result.stderr)

    def test_an_unreadable_next_feed_supersedes_nothing(self):
        result, out = self.run_script("250", feed(dated(item("200"), FRESH)), None)
        self.assertEqual((result.returncode, out), (0, "skip=false\n"), result.stderr)


class LegacyTargetTests(unittest.TestCase):
    """scripts/ci/nightly-next-legacy-target.py reads the live cmux NEXT feed."""

    def test_a_next_feed_with_an_unbound_cmux_prefix_is_read(self):
        with tempfile.TemporaryDirectory() as tmp:
            next_feed, old_feed = Path(tmp) / "next.xml", Path(tmp) / "old.xml"
            next_feed.write_text(feed(sourced(item("300"), "c" * 40), sourced(item("200"), "b" * 40)))
            old_feed.write_text(feed(item("200")))
            result = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/nightly-next-legacy-target.py"), str(next_feed), str(old_feed),
                 "cmux-nightly-next-macos-arm64-"], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("action=new\nbuild=300\n", result.stdout)


class CliTests(unittest.TestCase):
    def run_cli(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_retag_reads_verdict_documents_and_counts_a_bad_one_as_none(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "verdicts").mkdir()
            (root / "verdicts" / "200.json").write_text(json.dumps({"build": "200", "verdict": "pass"}))
            (root / "verdicts" / "300.json").write_text("not json")
            # A document that names another build does not promote this one.
            (root / "verdicts" / "100.json").write_text(json.dumps({"build": "999", "verdict": "pass"}))
            (root / "live.xml").write_text(feed(item("300"), item("200"), item("100")))
            result = self.run_cli("retag", "--feed", str(root / "live.xml"), "--out", str(root / "out.xml"),
                                  "--mode", "on", "--verdicts-base", str(root))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout)["channels"],
                             {"300": "cmux-next-dev", "200": "cmux-next", "100": "cmux-next-dev"})
            self.assertEqual(offered((root / "out.xml").read_text(), NIGHTLY_RING), ["200"])

    def test_retag_writes_nothing_when_nothing_changes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "live.xml").write_text(feed(item("200")))
            result = self.run_cli("retag", "--feed", str(root / "live.xml"), "--out", str(root / "out.xml"),
                                  "--mode", "off", "--verdicts-base", str(root))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(json.loads(result.stdout)["changed"])
            self.assertFalse((root / "out.xml").exists())

    def test_channel_refuses_an_unknown_mode(self):
        self.assertEqual(self.run_cli("channel", "--mode", "on").stdout.strip(), "cmux-next-dev")
        self.assertEqual(self.run_cli("channel", "--mode", "maybe").returncode, 1)


class WorkflowTests(unittest.TestCase):
    """The writers of the cmux NEXT feed tag new builds and promote them as described."""

    def test_new_builds_are_tagged_from_the_dev_ring_switch(self):
        text = nightly_text()
        ring_expr = "vars.NIGHTLY_NEXT_DEV_RING == 'on' && 'cmux-next-dev' || 'cmux-next'"
        tags = re.findall(r"^\s+SPARKLE_CHANNEL: (.*)$", text, re.MULTILINE)
        # First publication, its deltas, a recovered build and nightly-next-one's after-feed deltas (#49094)
        # follow the switch.
        self.assertEqual(sum(ring_expr in tag for tag in tags), 4, tags)
        self.assertEqual(tags.count("cmux-next"), 0, tags)

    def test_the_delta_feed_is_retagged_from_verdicts_before_it_is_published(self):
        text = nightly_text()
        job = REPUBLISH_DELTAS.read_text(encoding="utf-8")
        retag = job.index("nightly_next_ring.py retag")
        self.assertLess(retag, job.index('python3 "$publisher"'))

    def test_the_next_feed_keeps_its_newest_nightly_item_before_it_goes_live(self):
        # 2026-10-27: the /next/ feed held only the newest build, on cmux-next-dev, so a
        # Nightly-ring app was offered nothing for hours while no verdict was written.
        text = write_out_step_aliases(nightly_text())
        job = text[text.index("\n  publish-nightly:"):text.index("\n  publish-nightly-next-github:")]
        keep = job.index("- name: Keep the live feed's newest Nightly item beside the new build")
        step = job[keep:job.index("\n      - ", keep + 1)]
        self.assertIn('read -r -a feeds < <(printf \'%s\\n\' "$NIGHTLY_FEEDS")', step)
        self.assertIn('publish-next-feed-keep-nightly.sh "${feeds[@]/#/nightly-out/}"', step)
        self.assertIn("DEV_RING: ${{ steps.ring.outputs.mode || 'off' }}", step)
        # Before the live-ring retag, the hand-off, the guard and the live write.
        for later in ("- name: Tag the new build's items from the live Dev ring switch",
                      "- name: Hand the published feed to the GitHub release job",
                      "- name: Upload nightly-next appcasts to R2"):
            self.assertLess(keep, job.index(later), later)
        # The delta republish keeps it too, before its retag and its same-build write.
        # Its run block lives in scripts/ci/nightly-steps/republish-deltas-and-appcasts.sh.
        deltas = text[text.index("\n  republish-nightly-deltas:"):text.index("\n  published-in:")]
        script = REPUBLISH_DELTAS.read_text(encoding="utf-8")
        merge = script.index("publish-next-feed-keep-nightly.sh nightly-deltas/appcast*.xml")
        self.assertLess(merge, script.index("nightly_next_ring.py retag --feed \"$feed\""))
        self.assertIn("scripts/ci/nightly-steps/publish-next-feed-keep-nightly.sh\n", deltas)
        self.assertIn("scripts/ci/nightly-steps/republish-deltas-and-appcasts.sh\n", deltas)

    def test_a_new_dev_build_leaves_the_nightly_ring_its_newest_item(self):
        # What the step above publishes: the new Dev build beside the live feed's Nightly item,
        # and a verdict that later passes a build the feed moved past can still promote it.
        live = feed(item("300", "cmux-next-dev"), item("200"))
        out, summary = ring.legacy(feed(item("400", "cmux-next-dev")), live, "on", self.verdicts_of(b200=True))
        self.assertEqual(offered(out, NIGHTLY_RING), ["200"])
        self.assertEqual(offered(out, DEV_RING), ["400", "300", "200"])
        out, _ = ring.legacy(feed(item("500", "cmux-next-dev")), out, "on", self.verdicts_of(b200=True, b300=True))
        # The promoted build first, the Nightly build before it kept for a launch-crash rollback.
        self.assertEqual(offered(out, NIGHTLY_RING), ["300", "200"])
        # Ring off: the new build on Nightly, and the build before it.
        out, summary = ring.legacy(feed(item("400")), live, "off", self.verdicts_of())
        self.assertEqual(summary["channels"], {"400": "cmux-next", "300": "cmux-next"})

    @staticmethod
    def verdicts_of(**passed):
        return lambda build: "pass" if passed.get(f"b{build}") else None

    def test_a_verdict_promotes_on_the_one_feed(self):
        # The track's one feed is cmux NIGHTLY's (hq#7156); the retired /next/ feed is not retagged.
        text = VERDICT_YML.read_text()
        steps = yaml.safe_load(text)["jobs"]["write"]["steps"]
        names = [s.get("name") for s in steps]
        self.assertNotIn("Move builds whose canary passed to Nightly", names)
        step = steps[names.index("Move the old feed's builds whose canary passed to Nightly")]
        self.assertIn("${NIGHTLY_NEXT_LEGACY_FEED_BASE}/${NIGHTLY_APPCAST}", step["run"])
        self.assertIn("--replace-sha256", step["run"])
        self.assertNotIn("continue-on-error", step)
        self.assertIn('verdicts/${KEY##*/}', text)

    def test_the_old_feeds_retag_is_guarded_against_its_own_base(self):
        # The one feed names its DMGs under nightly-next/, not the verdicts' nightly-next/next/:
        # the guard of the retagged appcast takes the feed's base, or it refuses every promotion.
        step = next(s for s in yaml.safe_load(VERDICT_YML.read_text())["jobs"]["write"]["steps"]
                    if s.get("name") == "Move the old feed's builds whose canary passed to Nightly")
        self.assertIn('NIGHTLY_NEXT_FEED_BASE="$NIGHTLY_NEXT_LEGACY_FEED_BASE" python3 scripts/ci/nightly-next-guard.py appcast',
                      step["run"])
        bare = "https://files-next.cmux.com/nightly-next"
        with tempfile.TemporaryDirectory() as tmp:
            appcast = Path(tmp) / "appcast-arm64.xml"
            appcast.write_text(
                '<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>'
                f'<item><sparkle:version>400</sparkle:version><sparkle:channel>cmux-next</sparkle:channel>'
                f'<enclosure url="{bare}/cmux-nightly-next-macos-arm64-400.dmg" length="5" sparkle:edSignature="s"/>'
                '</item></channel></rss>')
            guard = ROOT / "scripts/ci/nightly-next-guard.py"
            run = lambda base: subprocess.run(["python3", str(guard), "appcast", str(appcast)],  # noqa: E731
                                              env={"PATH": "/usr/bin:/bin", "NIGHTLY_NEXT_FEED_BASE": base},
                                              capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(run(bare).returncode, 0, run(bare).stderr)
            self.assertNotEqual(run(f"{bare}/next").returncode, 0)

    def test_a_verdict_promotes_on_the_live_feed_with_if_match(self):
        text = VERDICT_YML.read_text()
        self.assertIn("nightly_next_ring.py retag", text)
        self.assertIn("--replace-sha256", text)
        self.assertIn("scripts/ci/nightly_next_ring.py", text)


if __name__ == "__main__":
    unittest.main()
