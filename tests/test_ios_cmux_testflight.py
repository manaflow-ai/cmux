#!/usr/bin/env python3
"""cmux's (com.cmux.app) continuous TestFlight lane: its version, build number and hand-off.

scripts/ci/ios_cmux_testflight.py decides the marketing version and build number of each build
.github/workflows/ios-cmux-testflight.yml uploads to the plain cmux record, then sets its export compliance
and checks it reached the record's internal TestFlight group. The rules these hold: the lane's builds are the
top of the record's TestFlight (a version above every other train), it never shares the App Store version's build
train and never uses an all-digit build number, so it can never refuse or block an App Store upload
(ios-appstore-next-review.yml's hand-picked yyyymmddHHMMSS numbers), it never reaches an external group, and its CI
is cmux INTERNAL's: the same heads, the same runners.
"""
from __future__ import annotations

import datetime as dt
import importlib.util
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
SPEC = importlib.util.spec_from_file_location("ios_cmux_testflight", ROOT / "scripts/ci/ios_cmux_testflight.py")
t = importlib.util.module_from_spec(SPEC)
sys.modules["ios_cmux_testflight"] = t
SPEC.loader.exec_module(t)

NOW = dt.datetime(2026, 12, 5, 3, 15, 0, tzinfo=dt.timezone.utc)
PROJECT_YML = """settings:
  base:
    MARKETING_VERSION: 1.2.0
  configs:
    TestFlight:
      CMUX_MOBILE_APP_BUNDLE_ID: dev.cmux.app.internal
    AppStore:
      CMUX_MOBILE_APP_BUNDLE_ID: com.cmux.app
      MARKETING_VERSION: 1.0.0
      CMUX_MOBILE_DISPLAY_NAME: cmux
packages:
"""


class FakeAsc:
    """App Store Connect answers by path; records every call."""

    def __init__(self, *, versions=(), builds=(), groups=None, build=None, compliance=False, internal="READY_FOR_BETA_TESTING",
                 record=("cmux", "com.cmux.app"), linked=None, trains=None):
        self.calls = []
        self.versions, self.builds = list(versions), list(builds)
        self.trains = trains or {}
        self.groups = groups if groups is not None else [
            {"id": "g1", "attributes": {"name": t.GROUP, "isInternalGroup": True, "hasAccessToAllBuilds": True}}]
        self.build = build or {"id": "b1", "attributes": {"version": "20261205031500.1", "processingState": "VALID",
                                                          "usesNonExemptEncryption": None}}
        self.compliance, self.internal, self.record = compliance, internal, record
        self.linked = linked if linked is not None else []

    def call(self, method, path, body=None, seconds=90):
        self.calls.append((method, path, body))
        if method == "PATCH":
            self.compliance = body["data"]["attributes"]["usesNonExemptEncryption"]
            return {}
        if method == "POST":
            self.linked.append({"id": body["data"][0]["id"]})
            return {}
        raise AssertionError(f"unexpected {method} {path}")

    def get(self, path, **query):
        self.calls.append(("GET", path, query))
        if path == f"/v1/apps/{t.APP_ID}":
            return {"data": {"attributes": {"name": self.record[0], "bundleId": self.record[1]}}}
        if path.endswith("/appStoreVersions"):
            return {"data": [{"attributes": {"versionString": v}} for v in self.versions]}
        if path == "/v1/builds" and "filter[version]" in query:
            return {"data": [self.build]}
        if path == "/v1/preReleaseVersions":
            return {"data": [{"attributes": {"version": v}} for v in self.trains]}
        if path == "/v1/builds" and "filter[preReleaseVersion.version]" in query:
            return {"data": [{"attributes": {"version": b}} for b in self.trains[query["filter[preReleaseVersion.version]"]]]}
        if path == "/v1/builds":
            return {"data": [{"attributes": {"version": v}} for v in self.builds]}
        if path.endswith("/betaGroups"):
            return {"data": self.groups}
        if path == "/v1/builds/b1":
            return {"data": {"attributes": {"usesNonExemptEncryption": self.compliance}}}
        if path.endswith("/relationships/builds"):
            return {"data": self.linked}
        if path.endswith("/buildBetaDetail"):
            return {"data": {"attributes": {"internalBuildState": self.internal, "externalBuildState": "READY_FOR_BETA_SUBMISSION"}}}
        raise AssertionError(f"unexpected GET {path}")


class OutputTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.out = self.dir / "out"
        self.out.write_text("")
        patcher = mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(self.out), "GITHUB_STEP_SUMMARY": str(self.dir / "s")})
        patcher.start()
        self.addCleanup(patcher.stop)
        (self.dir / "project.yml").write_text(PROJECT_YML)

    def outputs(self) -> dict[str, str]:
        return dict(line.split("=", 1) for line in self.out.read_text().splitlines() if "=" in line)


class MarketingVersion(unittest.TestCase):
    def test_reads_the_appstore_configurations_own_version_not_the_base(self):
        self.assertEqual(t.appstore_marketing(PROJECT_YML), "1.0.0")
        self.assertEqual(t.appstore_marketing((ROOT / "cmux-next-ios/project.yml").read_text()),
                         re.search(r"^    AppStore:\n(?:      .*\n)*?      MARKETING_VERSION: (\S+)",
                                   (ROOT / "cmux-next-ios/project.yml").read_text(), re.M).group(1))

    def test_one_patch_above_the_app_store_version_while_it_is_open(self):
        self.assertEqual(t.marketing_for("1.0.0", ["1.0.0"])[0], "1.0.1")

    def test_moves_on_when_a_newer_app_store_version_exists(self):
        # 1.0.0 approved and 1.0.1 being prepared: the lane leaves 1.0.1's train to the App Store build.
        self.assertEqual(t.marketing_for("1.0.0", ["1.0.0", "1.0.1"])[0], "1.0.2")
        self.assertEqual(t.marketing_for("1.0.0", ["1.1"])[0], "1.1.1")

    def test_project_yml_ahead_of_app_store_connect_wins(self):
        self.assertEqual(t.marketing_for("1.3.0", ["1.0.0"])[0], "1.3.1")
        self.assertEqual(t.marketing_for("1.0.0", [])[0], "1.0.1")

    def test_never_the_app_store_versions_own_train(self):
        for store in (["1.0.0"], ["1.0.0", "1.0.1"], ["2.0"], []):
            lane = t.parse(t.marketing_for("1.0.0", store)[0])
            self.assertTrue(all(lane > t.parse(v) for v in store + ["1.0.0"]), store)

    def test_ignores_junk_versions(self):
        self.assertEqual(t.marketing_for("1.0.0", ["", "beta", "1.0.0"])[0], "1.0.1")

    # cmux's record on 2026-12-05: the retired app's train 1.2.0 sits above the App Store version 1.0.0.
    RECORD = {"1.0.0": ["20261205045900", "20261205015500"], "1.0.4": ["20261028000000"],
              "1.2.0": ["20261119000056", "20261118222710"]}

    def test_above_every_train_another_lane_put_on_the_record(self):
        """A 1.0.1 build sat under the retired app's 1.2.0 and TestFlight showed the old app first (Aziz,
        2026-12-05: "the testflight build upload for prod cmux testflight is the old one")."""
        version, why = t.marketing_for("1.0.0", ["1.0.0"], self.RECORD)
        self.assertEqual(version, "1.2.1")
        self.assertIn("TestFlight train 1.2.0", why)

    def test_never_below_internals_version(self):
        self.assertEqual(t.marketing_for("1.0.0", ["1.0.0"], {}, internal="1.3.0")[0], "1.3.1")
        self.assertEqual(t.internal_marketing(PROJECT_YML), "1.2.0")

    def test_its_own_train_holds_until_something_else_moves_above(self):
        record = dict(self.RECORD, **{"1.2.1": ["20261205061822.1", "20261205070000.1"]})
        self.assertEqual(t.marketing_for("1.0.0", ["1.0.0"], record)[0], "1.2.1")
        record["1.2.1"].append("20261206000000")  # another lane uploaded into it: move above
        self.assertEqual(t.marketing_for("1.0.0", ["1.0.0"], record)[0], "1.2.2")
        self.assertEqual(t.marketing_for("1.0.0", ["1.0.0", "1.3.0"], record)[0], "1.3.1")

    def test_an_empty_train_decides_nothing(self):
        self.assertEqual(t.marketing_for("1.0.0", ["1.0.0"], {"9.9.9": []})[0], "1.0.1")


class BuildNumber(unittest.TestCase):
    def test_utc_timestamp_with_the_lane_suffix(self):
        self.assertEqual(t.build_number(NOW, []), "20261205031500.1")

    def test_never_all_digits_so_the_app_store_floor_never_counts_it(self):
        number = t.build_number(NOW, ["20261205015500"])
        self.assertFalse(number.isdigit())
        self.assertLessEqual(len(number), 18)  # App Store Connect's CFBundleVersion limit

    def test_above_a_newer_build_when_the_clock_is_behind(self):
        self.assertEqual(t.build_number(NOW, ["20261205040000.1", "20261205035959"]), "20261205040001.1")

    def test_testflight_build_sh_accepts_and_orders_it(self):
        """testflight-build.sh's own regex and floor (all-digit builds only) take this lane's numbers."""
        script = (ROOT / "cmux-next-ios/scripts/testflight-build.sh").read_text()
        regex = re.search(r"^build_number_re='([^']+)'$", script, re.M).group(1)
        probe = f"""re='{regex}'
for b in 20261205031500.1 20261205031500; do [[ $b =~ $re ]] || exit 1; done
for b in 2026.1.2 abc 1.; do [[ $b =~ $re ]] && exit 1; done
exit 0"""
        self.assertEqual(subprocess.run(["bash", "-c", probe]).returncode, 0)
        floor = re.search(r"python3 -I -c '(import sys; v=lambda s:[^']+)' \"\$build_number\" \"\$max_build\"", script).group(1)
        above = lambda new, old: subprocess.run([sys.executable, "-I", "-c", floor, new, old]).returncode == 0  # noqa: E731
        self.assertTrue(above("20261205031500.1", "20261205015500"))
        self.assertTrue(above("20261205031500.1", "20261205031500"))
        self.assertFalse(above("20261205015500", "20261205031500"))
        self.assertTrue(above("20261205031501", "20261205031500"))  # the INTERNAL lane's numbers as before

    def floor(self, marketing: str, number: str) -> subprocess.CompletedProcess:
        """testflight-build.sh's own floor block, run against a stand-in App Store Connect: 1.0.0 holds App
        Review's 20261205045900 (all digits), 1.0.1 this lane's 20261205040000.1."""
        script = (ROOT / "cmux-next-ios/scripts/testflight-build.sh").read_text()
        block = re.search(r'^if \[\[ "\$build_number" == \*\.\* \]\]; then\n.*?the latest \$build_scope"\n', script,
                          re.M | re.S).group(0)
        stub = """asc_() {
  case " $* " in
    *" --version 1.0.1 "*) echo '{"data":[{"attributes":{"version":"20261205040000.1"}}]}' ;;
    *" --version 1.0.0 "*|*) echo '{"data":[{"attributes":{"version":"20261205045900"}},{"attributes":{"version":"20261205040000.1"}}]}' ;;
  esac
}
json() { python3 -I -c "$1" 2>/dev/null; }
die() { echo "error: $*" >&2; exit 1; }
app_id=6783338052 app_name=cmux marketing=$1 build_number=$2
"""
        return subprocess.run(["bash", "-c", "set -euo pipefail\n" + stub + block, "_", marketing, number],
                              capture_output=True, text=True)

    def test_an_app_store_upload_to_another_train_never_refuses_this_lanes_build(self):
        """Run 47481054744: stamped 20261205045428.1 for 1.0.1, then App Review's 20261205045900 (1.0.0) landed
        before the upload and the record-wide floor refused it. The lane's floor is its own train."""
        self.assertEqual(self.floor("1.0.1", "20261205045428.1").returncode, 0)

    def test_this_lanes_build_still_floors_on_its_own_train(self):
        refused = self.floor("1.0.1", "20261205035959.1")
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("not above 20261205040000.1, the latest cmux build of version 1.0.1", refused.stderr)

    def test_an_all_digit_build_still_floors_on_every_all_digit_build_of_the_record(self):
        refused = self.floor("1.0.1", "20261205045800")
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("not above 20261205045900, the latest cmux build", refused.stderr)
        self.assertEqual(self.floor("1.0.0", "20261205050000").returncode, 0)  # this lane's dotted builds never count


class Stamp(OutputTest):
    def test_stamp_writes_both_numbers(self):
        asc = FakeAsc(versions=["1.0.0"], builds=["20261205015500"],
                      trains={"1.0.0": ["20261205015500"], "1.2.0": ["20261119000056"], "1.3.0": ["20261205020000.1"]})
        self.assertEqual(t.cmd_stamp(self.dir / "project.yml", t.APP_ID, asc=asc, now=NOW), 0)
        # 1.3.0 is this lane's own train (dotted builds only), above 1.2.0 (the retired app's): it stays.
        self.assertEqual(self.outputs(), {"marketing": "1.3.0", "build_number": "20261205031500.1"})
        self.assertTrue(all(method == "GET" for method, *_ in asc.calls))  # read only
        # Only trains at or above every other floor (1.2.0, project.yml's base version) are read build by build.
        read = [q["filter[preReleaseVersion.version]"] for m, path, q in asc.calls if "filter[preReleaseVersion.version]" in (q or {})]
        self.assertEqual(sorted(read), ["1.2.0", "1.3.0"])

    def test_stamp_moves_above_the_retired_apps_train(self):
        asc = FakeAsc(versions=["1.0.0"], builds=["20261205045900"],
                      trains={"1.0.0": ["20261205045900"], "1.0.4": ["20261028000000"], "1.2.0": ["20261119000056"]})
        (self.dir / "project.yml").write_text(PROJECT_YML.replace("MARKETING_VERSION: 1.2.0", "MARKETING_VERSION: 1.1.0"))
        self.assertEqual(t.cmd_stamp(self.dir / "project.yml", t.APP_ID, asc=asc, now=NOW), 0)
        self.assertEqual(self.outputs()["marketing"], "1.2.1")

    def test_stamp_refuses_another_record(self):
        for record in (("cmux INTERNAL", "dev.cmux.app.internal"), ("cmux", "com.cmux.app.next")):
            with self.assertRaises(SystemExit):
                t.cmd_stamp(self.dir / "project.yml", t.APP_ID, asc=FakeAsc(record=record), now=NOW)
        self.assertEqual(self.outputs(), {})


class Distribute(OutputTest):
    def test_sets_export_compliance_when_app_store_connect_left_it_empty(self):
        asc = FakeAsc()
        self.assertEqual(t.cmd_distribute(t.APP_ID, "20261205031500.1", t.GROUP, asc=asc, sleep=lambda _s: None), 0)
        patch = [c for c in asc.calls if c[0] == "PATCH"]
        self.assertEqual(patch, [("PATCH", "/v1/builds/b1", {"data": {"type": "builds", "id": "b1",
                                                                       "attributes": {"usesNonExemptEncryption": False}}})])
        self.assertEqual(self.outputs()["internal_state"], "READY_FOR_BETA_TESTING")

    def test_leaves_an_answered_build_alone_and_adds_nothing_to_an_automatic_group(self):
        asc = FakeAsc(build={"id": "b1", "attributes": {"version": "20261205031500.1", "processingState": "VALID",
                                                        "usesNonExemptEncryption": False}})
        t.cmd_distribute(t.APP_ID, "20261205031500.1", t.GROUP, asc=asc, sleep=lambda _s: None)
        self.assertEqual([c for c in asc.calls if c[0] != "GET"], [])

    def test_adds_the_build_to_a_group_without_automatic_distribution_and_reads_it_back(self):
        groups = [{"id": "g1", "attributes": {"name": t.GROUP, "isInternalGroup": True, "hasAccessToAllBuilds": False}}]
        asc = FakeAsc(groups=groups)
        t.cmd_distribute(t.APP_ID, "20261205031500.1", t.GROUP, asc=asc, sleep=lambda _s: None)
        self.assertIn(("POST", "/v1/betaGroups/g1/relationships/builds", {"data": [{"type": "builds", "id": "b1"}]}), asc.calls)

    def test_refuses_an_external_group(self):
        groups = [{"id": "g2", "attributes": {"name": t.GROUP, "isInternalGroup": False, "hasAccessToAllBuilds": None}}]
        asc = FakeAsc(groups=groups)
        with self.assertRaises(SystemExit) as error:
            t.cmd_distribute(t.APP_ID, "20261205031500.1", t.GROUP, asc=asc, sleep=lambda _s: None)
        self.assertIn("not an internal group", str(error.exception))
        self.assertEqual([c for c in asc.calls if c[0] != "GET"], [])

    def test_refuses_another_lanes_build_number(self):
        for number in ("20261205015500", "20261205015500.2", "1.0.1"):
            with self.assertRaises(SystemExit):
                t.cmd_distribute(t.APP_ID, number, t.GROUP, asc=FakeAsc(), sleep=lambda _s: None)

    def test_an_invalid_build_fails(self):
        asc = FakeAsc(build={"id": "b1", "attributes": {"version": "20261205031500.1", "processingState": "INVALID"}})
        with self.assertRaises(SystemExit):
            t.cmd_distribute(t.APP_ID, "20261205031500.1", t.GROUP, asc=asc, sleep=lambda _s: None)

    def test_a_build_internal_testers_cannot_install_fails(self):
        asc = FakeAsc(internal="MISSING_EXPORT_COMPLIANCE")
        clock = iter(range(0, 10_000, 30))
        with mock.patch.object(t.time, "monotonic", lambda: next(clock)), self.assertRaises(SystemExit) as error:
            t.cmd_distribute(t.APP_ID, "20261205031500.1", t.GROUP, asc=asc, sleep=lambda _s: None)
        self.assertIn("not testable", str(error.exception))


class Workflow(unittest.TestCase):
    """The workflow's promises: internal testers only, never a submission, cmux INTERNAL's heads and runners."""

    WORKFLOW = (ROOT / ".github/workflows/ios-cmux-testflight.yml").read_text()
    INTERNAL = (ROOT / ".github/workflows/ios-internal-nightly.yml").read_text()
    TRIGGER = (ROOT / ".github/workflows/ios-internal-nightly-trigger.yml").read_text()

    @staticmethod
    def job(text: str, name: str) -> str:
        return text.split(f"\n  {name}:\n", 1)[1].split("\n  # ", 1)[0].split("\n\n  ", 1)[0]

    @staticmethod
    def runs_on(text: str, name: str) -> str:
        return re.search(r"^    runs-on: (.*)$", text.split(f"\n  {name}:\n", 1)[1], re.M).group(1)

    def test_never_submits_or_reaches_external_testers(self):
        for word in ("--submit", "submit_review", "asc_submit_review", "betaAppReviewSubmissions", "--internal-only"):
            self.assertNotIn(word, self.WORKFLOW)

    def test_builds_the_appstore_configuration_of_the_plain_cmux_record(self):
        for line in ("--config AppStore --bundle-id com.cmux.app --app-id 6783338052",
                     "--config AppStore --ref \"$SHA\" --app-id \"$ASC_APP_ID\" --bundle-id com.cmux.app --app-name cmux",
                     "ASC_APP_ID: '6783338052'", "CMUX_MOBILE_PROFILE_NAME: cmux App Store CI",
                     "ios_cmux_testflight.py distribute"):
            self.assertIn(line, self.WORKFLOW)

    def test_every_internal_build_starts_it_never_for_app_review(self):
        """Inside INTERNAL's builder run, so a plan's build, a dispatch by hand and a YOLO stack all start it."""
        twin = self.INTERNAL.split("\n  cmux-testflight:\n", 1)[1].split("\n  pick-archive-runner:\n", 1)[0]
        self.assertIn("ios_internal_builder.py twin --sha \"$SHA\" --base \"$BASE\"", twin)
        self.assertIn("inputs.submittable != true", twin)
        self.assertIn("continue-on-error: true", twin)
        self.assertIn("actions: write", twin)
        self.assertNotIn("ios-cmux-testflight", self.TRIGGER)  # one starter: two would build every head twice

    # The Linux jobs ahead of the archive take the overflow switch before cmux-linux (2026-12-05: 45+ minutes
    # queued on cmux-linux held the archive). INTERNAL's too (2026-12-10: run 48435290341's picker sat queued on
    # cmux-linux with no runner registered while its signer held a Blacksmith Mac).
    OVERFLOW_LINUX = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}"

    def test_runs_on_internals_runners(self):
        for name in ("archive", "upload"):
            self.assertEqual(self.runs_on(self.WORKFLOW, name), self.runs_on(self.INTERNAL, name), name)
        for name in ("pick-archive-runner", "notes"):
            self.assertEqual(self.runs_on(self.WORKFLOW, name), self.OVERFLOW_LINUX, name)
        for line in self.INTERNAL.splitlines():
            if line.strip().startswith("runs-on:") and "'cmux-linux'" in line:
                self.assertIn("|| vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}", line)
        def pick(text: str) -> str:  # the job's own lines, up to the next comment or job, runs-on and its comments aside
            body = text.split("\n  pick-archive-runner:\n", 1)[1]
            body = re.split(r"\n(?=  [#a-z])", body, maxsplit=1)[0].rstrip()
            return "\n".join(line for line in body.splitlines() if not re.match(r"    (runs-on:|# )", line))
        self.assertEqual(pick(self.WORKFLOW), pick(self.INTERNAL))
        self.assertNotIn("'blacksmith-6vcpu-macos-26'", self.runs_on(self.WORKFLOW, "upload"))


if __name__ == "__main__":
    unittest.main()
