#!/usr/bin/env python3
"""scripts/ci/nightly_runner_preflight.py: a nightly fails in minutes when a label it would wait on has no online
runner, and only on proof (a fresh, complete census).

2026-11-10: CI_NIGHTLY_MINI=lead-mac-2-light, CI_NIGHTLY_MINI_BUILDER=lead-mac-2 and
CI_NIGHTLY_SIGN_RUNNER=lead-mac-2 (set about 21:31Z); that host's runners went offline at 00:45Z and the nightly
sat queued for 3+ h while the dedicated nightly Macs were idle. The census rows below are that night's, trimmed.
"""
from __future__ import annotations

import base64
import datetime as dt
import gzip
import json
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import nightly_runner_preflight as preflight  # noqa: E402

sys.path.insert(0, str(ROOT / "tests"))
from nightly_workflow_text import expand  # noqa: E402
import workflow_jobs  # noqa: E402

NOW = dt.datetime(2026, 11, 11, 1, 40, tzinfo=dt.timezone.utc)


def runner(name: str, status: str, *labels: str) -> dict:
    return {"name": name, "status": status, "busy": False, "labels": [{"name": l} for l in labels]}


ROWS = [
    runner("cmux75-glaeda-nightly-only-3", "online", "mac-nightly-only", "glaeda-nightly-mini"),
    runner("cmux67s-glaeda-nightly-only-3", "online", "mac-nightly-only", "glaeda-nightly-mini"),
    runner("cmux75-glaeda-nightly-only-1", "online", "mac-nightly-only-builder"),
    runner("cmux75-glaeda", "online", "glaeda-trusted-next-signing"),
    runner("lead-mac-2", "offline", "glaeda-trusted-next-signing", "glaeda-nightly-mini-builder", "lead-mac-2"),
    runner("lead-mac-2-light-1", "offline", "lead-mac-2-light"),
    runner("lead-mac-2-light-2", "offline", "lead-mac-2-light"),
]


def census(rows=ROWS, *, at: dt.datetime = NOW - dt.timedelta(minutes=3), complete: bool = True,
           repository: str = "manaflow-ai/cmux") -> str:
    doc = {"schema": "runner-state/v1", "repository": repository, "complete": complete,
           "generated_at": at.strftime("%Y-%m-%dT%H:%M:%S.%fZ"), "repository_runners": rows[:4],
           "runner_groups": {"glaeda-minis": rows[4:]}, "scale_sets": {}}
    return base64.b64encode(gzip.compress(json.dumps(doc).encode())).decode()


def env(**overrides) -> dict:
    out = {"CI_RUNNER_STATE": census(), "CI_NIGHTLY_ONLY_RUNNER": "mac-nightly-only",
           "GITHUB_REF": "refs/heads/nightly-next", "GITHUB_EVENT_NAME": "push"}
    out.update(overrides)
    return out


class Preflight(unittest.TestCase):
    def test_the_2026_11_10_variables_fail_with_each_var_and_its_fix(self) -> None:
        ok, lines = preflight.judge(env(CI_NIGHTLY_MINI="lead-mac-2-light", CI_NIGHTLY_MINI_BUILDER="lead-mac-2",
                                        CI_NIGHTLY_SIGN_RUNNER="lead-mac-2"), NOW)
        self.assertFalse(ok)
        errors = [l for l in lines if l.startswith("::error")]
        self.assertEqual(len(errors), 2, lines)
        for name in ("CI_NIGHTLY_MINI=lead-mac-2-light", "CI_NIGHTLY_MINI_BUILDER=lead-mac-2"):
            self.assertTrue(any(name in l for l in errors), name)
        self.assertIn("gh variable delete CI_NIGHTLY_MINI -R manaflow-ai/cmux", errors[0])
        self.assertIn("mac-nightly-only", errors[0])
        self.assertIn("all 2 runners that carry it are offline", errors[0])

    def test_the_default_route_on_the_dedicated_macs_passes(self) -> None:
        ok, lines = preflight.judge(env(CI_NIGHTLY_SIGN_RUNNER="glaeda-trusted-next-signing"), NOW)
        self.assertTrue(ok, lines)
        self.assertIn("CI_NIGHTLY_ONLY_RUNNER=mac-nightly-only: 2 of 2 runners online", lines)
        ok, lines = preflight.judge(env(CI_NIGHTLY_ONLY_RUNNER=""), NOW)
        self.assertTrue(ok, lines)
        self.assertIn("the default label mac-nightly-only: 2 of 2 runners online", lines)

    def test_a_label_no_runner_carries_fails(self) -> None:
        ok, lines = preflight.judge(env(CI_NIGHTLY_MINI="cmux-nowhere"), NOW)
        self.assertFalse(ok)
        self.assertIn("no runner registered with manaflow-ai/cmux carries it", lines[0])

    def test_the_dedicated_macs_all_offline_fails(self) -> None:
        rows = [runner(r["name"], "offline", *[l["name"] for l in r["labels"]]) for r in ROWS]
        ok, lines = preflight.judge(env(CI_RUNNER_STATE=census(rows)), NOW)
        self.assertFalse(ok)
        self.assertIn("bring the runners of mac-nightly-only back", lines[0])

    def test_the_builder_counts_only_on_its_route_and_the_signer_never(self) -> None:
        # Without CI_NIGHTLY_MINI build-nightly-app never reads CI_NIGHTLY_MINI_BUILDER; the cache-seed schedule builds
        # no app; CI_NIGHTLY_SIGN_RUNNER routes only the promote dispatch, which this preflight skips.
        quiet = env(CI_NIGHTLY_MINI_BUILDER="lead-mac-2", CI_NIGHTLY_SIGN_RUNNER="lead-mac-2")
        self.assertTrue(preflight.judge(quiet, NOW)[0])
        mini = {**quiet, "CI_NIGHTLY_MINI": "mac-nightly-only"}
        ok, lines = preflight.judge(mini, NOW)
        self.assertFalse(ok)
        self.assertTrue(any("CI_NIGHTLY_MINI_BUILDER=lead-mac-2" in l for l in lines))
        self.assertFalse(any("CI_NIGHTLY_SIGN_RUNNER" in l for l in lines))
        seed = {**mini, "GITHUB_EVENT_NAME": "schedule", "NIGHTLY_SCHEDULE": "17 */6 * * *"}
        self.assertTrue(preflight.judge(seed, NOW)[0])
        self.assertFalse(preflight.judge({**seed, "NIGHTLY_SCHEDULE": "47 8 * * *"}, NOW)[0])

    def test_no_proof_never_fails(self) -> None:
        bad = env(CI_NIGHTLY_MINI="lead-mac-2-light")
        for raw, why in ((census(at=NOW - dt.timedelta(minutes=45)), "min old"), ("", "is empty"),
                         ("not base64!", "does not decode"), (census(complete=False), "incomplete"),
                         (census(repository="manaflow-ai/other"), "not a runner-state/v1 census")):
            with self.subTest(why=why):
                ok, lines = preflight.judge({**bad, "CI_RUNNER_STATE": raw}, NOW)
                self.assertTrue(ok)
                self.assertTrue(lines[0].startswith("::warning") and why in lines[0], lines)

    def test_a_census_over_10_minutes_old_says_nothing(self) -> None:
        bad = env(CI_NIGHTLY_MINI="lead-mac-2-light")
        ok, lines = preflight.judge({**bad, "CI_RUNNER_STATE": census(at=NOW - dt.timedelta(minutes=12))}, NOW)
        self.assertTrue(ok)
        self.assertIn("12 min old", lines[0])
        self.assertFalse(preflight.judge({**bad, "CI_RUNNER_STATE": census(at=NOW - dt.timedelta(minutes=9))}, NOW)[0])

    def test_labels_match_case_insensitively(self) -> None:
        ok, lines = preflight.judge(env(CI_NIGHTLY_ONLY_RUNNER="MAC-Nightly-Only"), NOW)
        self.assertTrue(ok, lines)
        self.assertIn("CI_NIGHTLY_ONLY_RUNNER=MAC-Nightly-Only: 2 of 2 runners online", lines)
        rows = [runner("cmux75-glaeda-nightly-only-3", "online", "Mac-Nightly-ONLY")]
        self.assertTrue(preflight.judge(env(CI_RUNNER_STATE=census(rows)), NOW)[0])
        self.assertTrue(preflight.judge(env(CI_NIGHTLY_MINI="Ubuntu-24.04", CI_RUNNER_STATE=""), NOW)[0])

    def test_a_custom_label_ending_in_latest_is_judged(self) -> None:
        ok, lines = preflight.judge(env(CI_NIGHTLY_MINI="glaeda-nightly-latest"), NOW)
        self.assertFalse(ok)
        self.assertIn("no runner registered with manaflow-ai/cmux carries it", lines[0])
        for label in ("macos-latest", "macos-latest-xlarge", "ubuntu-latest", "windows-latest"):
            with self.subTest(label=label):
                self.assertTrue(preflight.judge(env(CI_NIGHTLY_MINI=label, CI_RUNNER_STATE=""), NOW)[0])

    def test_hosted_and_blacksmith_labels_are_not_judged(self) -> None:
        for label in ("macos-26", "ubuntu-24.04", "blacksmith-6vcpu-macos-26"):
            with self.subTest(label=label):
                ok, lines = preflight.judge(env(CI_NIGHTLY_MINI=label, CI_RUNNER_STATE=""), NOW)
                self.assertTrue(ok)
                self.assertNotIn("::warning", "".join(lines))


class OwnRunner(unittest.TestCase):
    """2026-12-10 run 48450814012: a census listing the preflight's own runner offline failed the nightly."""

    def dead_census(self) -> str:
        return census([dict(r, status="offline") for r in ROWS])

    def test_a_census_listing_this_jobs_runner_offline_says_nothing(self) -> None:
        ok, lines = preflight.judge(env(CI_RUNNER_STATE=self.dead_census(),
                                        RUNNER_NAME="cmux75-glaeda-nightly-only-3"), NOW)
        self.assertTrue(ok, lines)
        self.assertIn("lists this job's own runner cmux75-glaeda-nightly-only-3 as offline", lines[0])
        self.assertTrue(lines[0].startswith("::warning"), lines)
        self.assertEqual(preflight.label_state(env(CI_RUNNER_STATE=self.dead_census(),
                                                   RUNNER_NAME="cmux75-glaeda-nightly-only-3"), NOW,
                                               "mac-nightly-only"), "unknown")

    def test_the_same_census_still_fails_from_a_runner_it_does_not_list(self) -> None:
        for name in ("", "some-hosted-runner"):
            with self.subTest(runner=name):
                ok, lines = preflight.judge(env(CI_RUNNER_STATE=self.dead_census(), RUNNER_NAME=name), NOW)
                self.assertFalse(ok, lines)
                self.assertIn("all 2 runners that carry it are offline", lines[0])

    def test_a_census_listing_this_jobs_runner_online_is_read(self) -> None:
        ok, lines = preflight.judge(env(RUNNER_NAME="cmux75-glaeda-nightly-only-3"), NOW)
        self.assertTrue(ok, lines)
        self.assertIn("CI_NIGHTLY_ONLY_RUNNER=mac-nightly-only: 2 of 2 runners online", lines)

    def test_the_vm_pool_reads_the_live_list_when_the_census_contradicts_this_job(self) -> None:
        rows = ROWS[:4] + [runner(f"{label}-1", "offline", label) for label in RING]
        dead = census([dict(r, status="offline") for r in rows])
        live_rows = [runner(f"{label}-1", "online", label) for label in RING]
        state, routes, lines = preflight.vm_routes(env(CI_RUNNER_STATE=dead, RUNNER_NAME="cmux75-glaeda-nightly-only-3"),
                                                   NOW, POOL, IMAGES, live=lambda _env: live_rows)
        self.assertEqual(state, "online", lines)
        self.assertTrue(routes)
        self.assertTrue(any("live runner list" in l for l in lines), lines)


class VmHost(unittest.TestCase):
    """The macOS matrix job's runner (nightly.yml skips that job when its label is offline, so it never sits queued for
    a day): offline only on proof, and it never fails the preflight."""

    def test_offline_only_on_a_fresh_census(self) -> None:
        self.assertEqual(preflight.label_state(env(), NOW, "lead-mac-2"), "offline")
        rows = ROWS[:4] + [runner("lead-mac-2", "online", "lead-mac-2")] + ROWS[5:]
        self.assertEqual(preflight.label_state(env(CI_RUNNER_STATE=census(rows)), NOW, "LEAD-MAC-2"), "online")
        self.assertEqual(preflight.label_state(env(CI_RUNNER_STATE=""), NOW, "lead-mac-2"), "unknown")
        old = census(at=NOW - dt.timedelta(minutes=30))
        self.assertEqual(preflight.label_state(env(CI_RUNNER_STATE=old), NOW, "lead-mac-2"), "unknown")

    def test_an_offline_vm_host_never_fails_the_preflight(self) -> None:
        ok, _ = preflight.judge(env(NIGHTLY_VM_HOST_LABEL="lead-mac-2"), NOW)
        self.assertTrue(ok)


POOL = json.loads((ROOT / ".github/macos-vm-pool.json").read_text())
IMAGES = json.loads((ROOT / "scripts/fuzz/macos-matrix/images.json").read_text())
RING = POOL["ring"]


class VmPoolRoute(unittest.TestCase):
    """The macOS VM pool (2026-12-04; Leo: "A host problem why dont we move them to more macs too?"): each major goes
    to its affinity label, else the next online label of the ring, with a different online label as its fallback.
    The pool names runner labels only; which Mac carries one is the fleet's."""

    def route(self, online: set[str] | None, extra: list[dict] = ()) -> tuple[str, dict]:
        if online is None:
            e = env(CI_RUNNER_STATE="")
        else:
            rows = ROWS[:4] + [runner(f"{label}-1", "online" if label in online else "offline", label)
                               for label in RING] + list(extra)
            e = env(CI_RUNNER_STATE=census(rows))
        state, routes, _ = preflight.vm_routes(e, NOW, POOL, IMAGES)
        return state, {r["major"]: r for r in routes}

    def test_every_major_goes_to_its_affinity_label(self) -> None:
        state, routes = self.route(set(RING))
        self.assertEqual(state, "online")
        self.assertEqual(set(routes), {i["major"] for i in IMAGES["images"]})
        for major, home in POOL["affinity"].items():
            self.assertEqual((routes[major]["host"], routes[major]["leg"], routes[major]["slots"]), (home, "primary", 1))
            self.assertEqual(routes[major]["fallback"], RING[(RING.index(home) + 1) % len(RING)])

    def test_an_offline_home_moves_to_the_next_online_label_in_the_ring(self) -> None:
        online = set(RING) - {"cmux-macos-vm-1", "cmux-macos-vm-3"}
        state, routes = self.route(online)
        self.assertEqual(routes["27"]["host"], "cmux-macos-vm-2")
        self.assertEqual(routes["27"]["fallback"], "cmux-macos-vm-4")
        self.assertEqual(routes["14"]["host"], "cmux-macos-vm-4")
        for r in routes.values():
            self.assertIn(r["host"], online)
            self.assertNotEqual(r["host"], r["fallback"])
            self.assertIn(r["fallback"], online)

    def test_one_online_label_has_no_fallback_and_none_is_offline(self) -> None:
        label = RING[0]
        state, routes = self.route({label})
        self.assertEqual(state, "online")
        self.assertEqual({(r["host"], r["fallback"], r["fallback_slots"]) for r in routes.values()},
                         {(label, "", 0)})
        state, routes = self.route(set())
        self.assertEqual((state, routes), ("offline", {}))

    def vm_live(self, census_state, live):
        pool = json.loads((ROOT / ".github/macos-vm-pool.json").read_text())
        state, routes, lines = preflight.vm_routes(env(CI_RUNNER_STATE=census_state), NOW, pool, IMAGES,
                                                   live=lambda _env: live)
        return state, {r["major"]: r for r in routes}, lines

    def test_a_stale_census_with_live_runners_routes_to_the_labels_that_have_one(self) -> None:
        old = census(at=NOW - dt.timedelta(minutes=11))
        live = [runner("vm2", "online", "cmux-macos-vm-2"), runner("vm3", "offline", "cmux-macos-vm-3")]
        state, routes, lines = self.vm_live(old, live)
        self.assertEqual(state, "online")
        self.assertEqual({r["host"] for r in routes.values()}, {"cmux-macos-vm-2"})
        self.assertTrue(any("live runner list" in line for line in lines))

    def test_a_stale_census_with_no_live_runner_is_an_infra_skip(self) -> None:
        state, routes, lines = self.vm_live(census(at=NOW - dt.timedelta(minutes=30)), [])
        self.assertEqual((state, routes), ("offline", {}))

    def test_no_census_and_no_live_read_queues_no_leg(self) -> None:
        state, routes, lines = self.vm_live("", None)
        self.assertEqual((state, routes), ("offline", {}))
        self.assertTrue(any("live runner list could not be read" in line for line in lines))

    def test_a_labels_slots_are_its_online_runners_at_most_two(self) -> None:
        extra = [runner(f"cmux-macos-vm-1-{n}", "online", "cmux-macos-vm-1") for n in (2, 3)]
        extra.append(runner("cmux-macos-vm-2-2", "offline", "cmux-macos-vm-2"))
        _, routes = self.route(set(RING), extra)
        self.assertEqual(routes["27"]["slots"], 2)  # three online runners, two macOS guests per Mac
        self.assertEqual(routes["15"]["slots"], 1)  # the offline runner is no slot
        self.assertEqual(routes["26"]["fallback_slots"], 1)

    def test_a_new_numbered_label_in_the_census_joins_the_ring(self) -> None:
        extra = [runner("new-1", "online", "cmux-macos-vm-12"), runner("new-2", "online", "cmux-macos-vm-9")]
        _, routes = self.route({"cmux-macos-vm-4"}, extra)
        self.assertEqual(routes["14.0"]["host"], "cmux-macos-vm-4")
        self.assertEqual(routes["14.0"]["fallback"], "cmux-macos-vm-9")  # numbered labels, in number order
        self.assertEqual(routes["27"]["host"], "cmux-macos-vm-4")

    def test_the_route_reaches_the_workflow_as_outputs(self) -> None:
        import os
        import subprocess
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            out = Path(d) / "out"
            e = {**os.environ, **env(CI_RUNNER_STATE=""), "GITHUB_OUTPUT": str(out),
                 "NIGHTLY_VM_POOL": str(ROOT / ".github/macos-vm-pool.json"),
                 "NIGHTLY_VM_IMAGES": str(ROOT / "scripts/fuzz/macos-matrix/images.json")}
            e.pop("GITHUB_STEP_SUMMARY", None)
            e.pop("GITHUB_TOKEN", None)  # a token would make the preflight read the live runner list over the network
            subprocess.run([sys.executable, str(ROOT / "scripts/ci/nightly_runner_preflight.py")], env=e, check=True,
                           capture_output=True, text=True, stdin=subprocess.DEVNULL)
            lines = dict(line.split("=", 1) for line in out.read_text().splitlines())
        self.assertEqual(lines["vm_host"], "offline")  # no token here, so no live read either
        self.assertEqual(json.loads(lines["vm_route"]), [])

    def test_images_json_fits_the_legs_nightly_yml_can_place(self) -> None:
        self.assertLessEqual(len(IMAGES["images"]), preflight.VM_LEGS_MAX)
        many = {"images": [{"major": str(n)} for n in range(preflight.VM_LEGS_MAX + 2)]}
        rows = ROWS[:4] + [runner(f"{label}-1", "online", label) for label in RING]
        _, routes, lines = preflight.vm_routes(env(CI_RUNNER_STATE=census(rows)), NOW, POOL, many)
        self.assertEqual(len(routes), preflight.VM_LEGS_MAX)
        self.assertTrue(any("::error" in line for line in lines), "the rest get no leg, said out loud")

    def test_the_pool_names_runner_labels_only(self) -> None:
        # Private by default: which Mac carries a label, and its specs, stay in the fleet's own notes.
        self.assertEqual(set(POOL) - {"$comment"}, {"ring", "affinity"})
        for label in RING:
            self.assertRegex(label, r"^[a-z0-9]+(?:-[a-z0-9]+)*$")
        self.assertTrue(set(POOL["affinity"].values()) <= set(RING))
        self.assertEqual(set(POOL["affinity"]), {str(i["major"]) for i in IMAGES["images"]})


class Notice(unittest.TestCase):
    """A failed preflight files the nightly's failure incident: report-nightly-failure never runs for it."""

    def fake(self, *, labels=200, issues=(), write=201):
        calls = []

        def call(method, path, token, body=None):
            calls.append((method, path, body))
            if path.startswith("labels/"):
                return labels, {}
            if method == "GET" and path.startswith("issues?"):
                return 200, list(issues)
            return write, {"number": 77}
        return call, calls

    def lines(self):
        return preflight.judge(env(CI_NIGHTLY_MINI="lead-mac-2-light"), NOW)[1]

    def notice_env(self, **extra):
        return {"GITHUB_REF_NAME": "nightly-next", "GITHUB_TOKEN": "t", "GITHUB_RUN_ID": "42", "GITHUB_SHA": "c" * 40,
                **extra}

    def test_opens_the_nightly_next_incident_with_the_variable_and_fix(self) -> None:
        call, calls = self.fake(labels=404)
        self.assertEqual(preflight.notify(self.lines(), self.notice_env(), call=call), "opened #77 (nightly-next-failure)")
        self.assertIn(("POST", "labels", {"name": "nightly-next-failure", "color": "b60205",
                                          "description": "cmux NIGHTLY publish failing"}), calls)
        method, path, body = calls[-1]
        self.assertEqual((method, path), ("POST", "issues"))
        self.assertEqual(body["title"], "cmux NIGHTLY build is failing on nightly-next")
        self.assertEqual(body["labels"], ["nightly-next-failure"])
        self.assertIn("CI_NIGHTLY_MINI=lead-mac-2-light", body["body"])
        self.assertIn("gh variable delete CI_NIGHTLY_MINI -R manaflow-ai/cmux", body["body"])
        self.assertIn("/actions/runs/42", body["body"])
        self.assertNotIn("::error", body["body"])

    def test_comments_on_an_open_incident(self) -> None:
        call, calls = self.fake(issues=[{"number": 5}])
        self.assertEqual(preflight.notify(self.lines(), self.notice_env(), call=call), "commented on #5 (nightly-next-failure)")
        self.assertEqual(calls[-1][:2], ("POST", "issues/5/comments"))
        self.assertFalse(any(c[:2] == ("POST", "labels") for c in calls))

    def test_no_token_or_another_ref_writes_nothing_and_a_refused_write_raises(self) -> None:
        call, calls = self.fake()
        self.assertIn("no token", preflight.notify(self.lines(), self.notice_env(GITHUB_TOKEN=""), call=call))
        self.assertIn("not a nightly-next run", preflight.notify(self.lines(), self.notice_env(GITHUB_REF_NAME="main"),
                                                                 call=call))
        self.assertEqual(calls, [])
        call, _ = self.fake(write=403)
        with self.assertRaises(RuntimeError):
            preflight.notify(self.lines(), self.notice_env(), call=call)

    def test_the_rest_call_goes_through_deadline_http(self) -> None:
        seen = []

        def http(req, seconds):
            seen.append((req.get_method(), req.full_url, req.get_header("Authorization"), seconds))
            return 200, b"[]", {}
        self.assertEqual(preflight.github("GET", "issues?x=1", "tok", http=http), (200, []))
        self.assertEqual(seen, [("GET", "https://api.github.com/repos/manaflow-ai/cmux/issues?x=1", "Bearer tok",
                                 preflight.NOTICE_TIMEOUT_S)])


class Wiring(unittest.TestCase):
    JOBS = yaml.safe_load(expand((ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8")))["jobs"]

    def test_the_handoff_gate_outlasts_runner_setup(self) -> None:
        # Run 48768275204 (rc/v2.0.0): setup plus the sparse checkout took 1m46s, and the 2-minute job limit cancelled
        # the whole nightly before the gate's check ran. The limit leaves room for a slow self-hosted setup.
        gate = self.JOBS["nightly-handoff-gate"]
        if "uses" in gate:
            # cmux#80773: the gate is a call to the classic handoff workflow; its job carries the limit.
            called = ROOT / gate["uses"].removeprefix("./")
            gate = yaml.safe_load(called.read_text(encoding="utf-8"))["jobs"]["nightly-handoff-gate"]
        self.assertGreaterEqual(int(gate["timeout-minutes"]), 10)

    def test_preflight_runs_on_an_owned_route(self) -> None:
        job = self.JOBS["runner-preflight"]
        decide = self.JOBS["decide"]
        self.assertEqual(job.get("needs"), "nightly-handoff-gate")
        self.assertEqual(job["if"], decide["if"])
        runs_on = workflow_jobs.single_runs_on(job)
        if decide.get("needs") == "runner-preflight":
            self.assertEqual(runs_on, workflow_jobs.single_runs_on(decide))
        else:
            # In parallel with the preflight, still behind the classic NIGHTLY handoff gate.
            self.assertEqual(decide.get("needs"), "nightly-handoff-gate")
            # Both light gates take decide's route, the nightly-only Mac pool (RFD 0021 step 2, cmux#80865;
            # cmux tests/test_nightly_light_jobs_not_xl.py holds them off cmux-need-xl). Until cmux#80865 is on
            # feat-cmux-next this copy also accepts the old xl route; drop that arm once it is.
            self.assertIn(runs_on, {workflow_jobs.single_runs_on(decide),
                                    "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-xl' }}"})
        # The failure incident, and (cmux#78538) contents: read for the preflight file it reads by the contents API.
        self.assertEqual(job["permissions"].get("issues"), "write")
        self.assertLessEqual(set(job["permissions"].items()), {("issues", "write"), ("contents", "read")})
        # 10 minutes: generous budget so slow disk I/O never fake-cancels the preflight.
        self.assertEqual(job["timeout-minutes"], "${{ 10 }}")
        # Zero-network local overlay only (no git fetch / ls-remote / codeload) and no secret.
        overlay = [s for s in job["steps"] if s.get("name", "").startswith("Use local cmux-infra scripts/ci")]
        self.assertEqual(len(overlay), 1)
        self.assertNotRegex(overlay[0]["run"], r"\bgit\b.*\b(fetch|ls-remote)\b|codeload\.github\.com|\bcurl\b")
        text = json.dumps(job)
        self.assertNotIn("secrets.", text)
        self.assertNotRegex(text, r"cancel|gh run|actions/runs")
        self.assertIn("/scripts/ci/deadline_http.py", next(s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))["with"]["sparse-checkout"])
        step_env = job["steps"][-1]["env"]
        self.assertEqual(step_env["GITHUB_TOKEN"], "${{ github.token }}")
        for name in ("CI_RUNNER_STATE", "CI_NIGHTLY_MINI", "CI_NIGHTLY_MINI_BUILDER", "CI_NIGHTLY_ONLY_RUNNER"):
            self.assertEqual(step_env[name], "${{ vars.%s }}" % name)
        self.assertEqual(step_env["NIGHTLY_SCHEDULE"], "${{ github.event.schedule }}")

    def test_build_entry_points_and_retries_wait_for_preflight(self) -> None:
        serial = self.JOBS["decide"].get("needs") == "runner-preflight"
        for name in ("refresh-compilation-caches", "resolve-nightly-cmux-tui-client",
                     "early-nightly-webviews", "find-nightly-next-recovery", "republish-nightly-next",
                     "pick-nightly-build-runner", "retry-nightly-next"):
            with self.subTest(job=name):
                job = self.JOBS[name]
                needs = job["needs"]
                self.assertIn("decide", [needs] if isinstance(needs, str) else needs)
                if not serial:
                    self.assertIn("runner-preflight", needs)
                    if name not in ("pick-nightly-build-runner", "retry-nightly-next"):
                        self.assertNotRegex(job["if"], r"\b(?:always|cancelled|failure)\(")
        if serial:
            return
        for name in ("pick-nightly-build-runner", "retry-nightly-next"):
            self.assertIn("needs.runner-preflight.result == 'success'", self.JOBS[name]["if"])

    def test_the_judged_labels_match_decides_route(self) -> None:
        # #75070 folded vars.CI_NIGHTLY_MINI (set nowhere) out of decide's and the build's routes.
        decide = self.JOBS["decide"]
        route = workflow_jobs.single_runs_on(decide)
        classic_and_rc = f"vars.CI_NIGHTLY_ONLY_RUNNER || '{preflight.DEDICATED}'"
        self.assertIn(classic_and_rc, route)
        # cmux#80865 takes NEXT's decide off cmux-need-xl; until it is on feat-cmux-next the old arm may remain.
        if "cmux-need-xl" in route:
            self.assertIn(f"'refs/heads/nightly-next' && 'cmux-need-xl' || {classic_and_rc}", route)
        self.assertNotIn("CI_NIGHTLY_MINI", route)


class PreflightPerformanceTests(unittest.TestCase):
    def test_vm_routes_decodes_census_once_across_all_ring_labels(self) -> None:
        from unittest import mock

        pool = {"ring": ["cmux-macos-vm-1", "cmux-macos-vm-2", "cmux-macos-vm-3", "cmux-macos-vm-4"],
                "affinity": {"15": "cmux-macos-vm-1", "26": "cmux-macos-vm-2"}}
        images = {"images": [{"major": "15"}, {"major": "26"}]}
        rows = ROWS[:4] + [runner(f"{label}-1", "online", label) for label in pool["ring"]]
        raw = census(rows)
        with mock.patch.object(preflight, "decode", wraps=preflight.decode) as decode_mock:
            state, routes, _ = preflight.vm_routes(env(CI_RUNNER_STATE=raw), NOW, pool, images)
        self.assertEqual(state, "online")
        self.assertEqual(len(routes), 2)
        self.assertEqual(decode_mock.call_count, 1)

    def test_notify_reads_label_and_open_issues_concurrently(self) -> None:
        import threading

        barrier = threading.Barrier(2, timeout=5.0)
        posted: list[str] = []

        def fake_call(method, path, token, body=None):
            if method == "GET":
                barrier.wait()
                if path.startswith("labels/"):
                    return 404, {}
                return 200, []
            posted.append(path)
            return 201, {"number": 88}

        lines = preflight.judge(env(CI_NIGHTLY_MINI="lead-mac-2-light"), NOW)[1]
        notice_env = {"GITHUB_REF_NAME": "nightly-next", "GITHUB_TOKEN": "t",
                      "GITHUB_RUN_ID": "42", "GITHUB_SHA": "c" * 40}
        res = preflight.notify(lines, notice_env, call=fake_call)
        self.assertEqual(res, "opened #88 (nightly-next-failure)")
        self.assertEqual(posted, ["labels", "issues"])

    def test_live_runners_fetches_remaining_pages_concurrently_and_github_uses_pool(self) -> None:
        import threading
        from unittest import mock

        barrier = threading.Barrier(2, timeout=5.0)

        def fake_call(method, path, token, body=None):
            page = int(path.rsplit("page=", 1)[1])
            if page > 1:
                barrier.wait()
            count = 100 if page < 3 else 7
            start = (page - 1) * 100
            return 200, {
                "total_count": 207,
                "runners": [{"name": f"r-{start + i}", "status": "online", "labels": []} for i in range(count)],
            }

        found = preflight.live_runners({"GITHUB_TOKEN": "t"}, call=fake_call)
        self.assertEqual([r["name"] for r in found], [f"r-{i}" for i in range(207)])

        pool = preflight._http_pool()
        with mock.patch.object(pool, "request", return_value=(200, b'{"ok":true}', {})) as req_mock:
            status, parsed = preflight.github("GET", "labels/x", "t")
        self.assertEqual((status, parsed), (200, {"ok": True}))
        req_mock.assert_called_once()


if __name__ == "__main__":
    unittest.main()
