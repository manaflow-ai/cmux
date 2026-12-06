#!/usr/bin/env python3
"""scripts/ci/nightly_runner_preflight.py: a nightly fails in minutes when a label it would wait on has no online
runner, and only on proof (a fresh, complete census).

2026-11-10: CI_NIGHTLY_MINI=cmux-lawrence-2-light, CI_NIGHTLY_MINI_BUILDER=cmux-lawrence-2 and
CI_NIGHTLY_SIGN_RUNNER=cmux-lawrence-2 (set about 21:31Z); that host's runners went offline at 00:45Z and the nightly
sat queued for 3+ h while the dedicated nightly Macs were idle. The census rows below are that night's, trimmed.
#75070 folded the one-mini variables (set nowhere since) out of every runs-on, so decide's label is
vars.CI_NIGHTLY_ONLY_RUNNER, else the dedicated label; the dead label of these tests goes there.
"""
from __future__ import annotations

import base64
import datetime as dt
import gzip
import json
import re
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
    runner("cmux15-glaeda-nightly-only-3", "online", "glaeda-nightly-only-m4pro", "glaeda-nightly-mini"),
    runner("cmux7s-mac-mini-glaeda-nightly-only-3", "online", "glaeda-nightly-only-m4pro", "glaeda-nightly-mini"),
    runner("cmux15-glaeda-nightly-only-1", "online", "glaeda-nightly-only-m4pro-builder"),
    runner("cmux15-glaeda", "online", "glaeda-trusted-next-signing"),
    runner("cmux-lawrence-2", "offline", "glaeda-trusted-next-signing", "glaeda-nightly-mini-builder", "cmux-lawrence-2"),
    runner("cmux-lawrence-2-light-1", "offline", "cmux-lawrence-2-light"),
    runner("cmux-lawrence-2-light-2", "offline", "cmux-lawrence-2-light"),
]


def census(rows=ROWS, *, at: dt.datetime = NOW - dt.timedelta(minutes=3), complete: bool = True,
           repository: str = "manaflow-ai/cmux") -> str:
    doc = {"schema": "runner-state/v1", "repository": repository, "complete": complete,
           "generated_at": at.strftime("%Y-%m-%dT%H:%M:%S.%fZ"), "repository_runners": rows[:4],
           "runner_groups": {"glaeda-minis": rows[4:]}, "scale_sets": {}}
    return base64.b64encode(gzip.compress(json.dumps(doc).encode())).decode()


def env(**overrides) -> dict:
    out = {"CI_RUNNER_STATE": census(), "CI_NIGHTLY_ONLY_RUNNER": "glaeda-nightly-only-m4pro",
           "GITHUB_REF": "refs/heads/nightly-next", "GITHUB_EVENT_NAME": "push"}
    out.update(overrides)
    return out


class Preflight(unittest.TestCase):
    def test_a_dead_decide_label_fails_with_its_var_and_fix(self) -> None:
        ok, lines = preflight.judge(env(CI_NIGHTLY_ONLY_RUNNER="cmux-lawrence-2-light",
                                        CI_NIGHTLY_SIGN_RUNNER="cmux-lawrence-2"), NOW)
        self.assertFalse(ok)
        errors = [l for l in lines if l.startswith("::error")]
        self.assertEqual(len(errors), 1, lines)
        self.assertIn("CI_NIGHTLY_ONLY_RUNNER=cmux-lawrence-2-light", errors[0])
        self.assertIn("gh variable set CI_NIGHTLY_ONLY_RUNNER -R manaflow-ai/cmux --body glaeda-nightly-only-m4pro",
                      errors[0])
        self.assertIn("all 2 runners that carry it are offline", errors[0])

    def test_the_one_mini_variables_route_nothing_and_are_never_judged(self) -> None:
        # The 2026-11-10 variables: no runs-on reads CI_NIGHTLY_MINI or CI_NIGHTLY_MINI_BUILDER since #75070, so their
        # dead labels fail nothing, and decide's real label is the one judged.
        night = env(CI_NIGHTLY_MINI="cmux-lawrence-2-light", CI_NIGHTLY_MINI_BUILDER="cmux-lawrence-2",
                    CI_NIGHTLY_SIGN_RUNNER="cmux-lawrence-2")
        ok, lines = preflight.judge(night, NOW)
        self.assertTrue(ok, lines)
        self.assertEqual(lines, ["CI_NIGHTLY_ONLY_RUNNER=glaeda-nightly-only-m4pro: 2 of 2 runners online"])
        ok, lines = preflight.judge({**night, "CI_NIGHTLY_ONLY_RUNNER": "cmux-nowhere"}, NOW)
        self.assertFalse(ok)
        self.assertEqual(len(lines), 1, lines)
        self.assertIn("CI_NIGHTLY_ONLY_RUNNER=cmux-nowhere", lines[0])

    def test_the_default_route_on_the_dedicated_macs_passes(self) -> None:
        ok, lines = preflight.judge(env(CI_NIGHTLY_SIGN_RUNNER="glaeda-trusted-next-signing"), NOW)
        self.assertTrue(ok, lines)
        self.assertIn("CI_NIGHTLY_ONLY_RUNNER=glaeda-nightly-only-m4pro: 2 of 2 runners online", lines)
        ok, lines = preflight.judge(env(CI_NIGHTLY_ONLY_RUNNER=""), NOW)
        self.assertTrue(ok, lines)
        self.assertIn("the default label glaeda-nightly-only-m4pro: 2 of 2 runners online", lines)

    def test_a_label_no_runner_carries_fails(self) -> None:
        ok, lines = preflight.judge(env(CI_NIGHTLY_ONLY_RUNNER="cmux-nowhere"), NOW)
        self.assertFalse(ok)
        self.assertIn("no runner registered with manaflow-ai/cmux carries it", lines[0])

    def test_the_dedicated_macs_all_offline_fails(self) -> None:
        rows = [runner(r["name"], "offline", *[l["name"] for l in r["labels"]]) for r in ROWS]
        ok, lines = preflight.judge(env(CI_RUNNER_STATE=census(rows)), NOW)
        self.assertFalse(ok)
        self.assertIn("bring the runners of glaeda-nightly-only-m4pro back", lines[0])

    def test_the_builder_and_the_signer_never_count(self) -> None:
        # build-nightly-app reads no CI_NIGHTLY_MINI_BUILDER since #75070, on any schedule; CI_NIGHTLY_SIGN_RUNNER routes
        # only the promote dispatch, which this preflight skips.
        quiet = env(CI_NIGHTLY_MINI="glaeda-nightly-only-m4pro", CI_NIGHTLY_MINI_BUILDER="cmux-lawrence-2",
                    CI_NIGHTLY_SIGN_RUNNER="cmux-lawrence-2")
        for schedule in ("", "17 */6 * * *", "47 8 * * *"):
            with self.subTest(schedule=schedule):
                ok, lines = preflight.judge({**quiet, "GITHUB_EVENT_NAME": "schedule", "NIGHTLY_SCHEDULE": schedule}, NOW)
                self.assertTrue(ok, lines)
                self.assertFalse(any("CI_NIGHTLY_MINI" in l or "CI_NIGHTLY_SIGN_RUNNER" in l for l in lines), lines)

    def test_no_proof_never_fails(self) -> None:
        bad = env(CI_NIGHTLY_ONLY_RUNNER="cmux-lawrence-2-light")
        for raw, why in ((census(at=NOW - dt.timedelta(minutes=45)), "min old"), ("", "is empty"),
                         ("not base64!", "does not decode"), (census(complete=False), "incomplete"),
                         (census(repository="manaflow-ai/other"), "not a runner-state/v1 census")):
            with self.subTest(why=why):
                ok, lines = preflight.judge({**bad, "CI_RUNNER_STATE": raw}, NOW)
                self.assertTrue(ok)
                self.assertTrue(lines[0].startswith("::warning") and why in lines[0], lines)

    def test_a_census_over_10_minutes_old_says_nothing(self) -> None:
        bad = env(CI_NIGHTLY_ONLY_RUNNER="cmux-lawrence-2-light")
        ok, lines = preflight.judge({**bad, "CI_RUNNER_STATE": census(at=NOW - dt.timedelta(minutes=12))}, NOW)
        self.assertTrue(ok)
        self.assertIn("12 min old", lines[0])
        self.assertFalse(preflight.judge({**bad, "CI_RUNNER_STATE": census(at=NOW - dt.timedelta(minutes=9))}, NOW)[0])

    def test_labels_match_case_insensitively(self) -> None:
        ok, lines = preflight.judge(env(CI_NIGHTLY_ONLY_RUNNER="GLAEDA-Nightly-Only-M4Pro"), NOW)
        self.assertTrue(ok, lines)
        self.assertIn("CI_NIGHTLY_ONLY_RUNNER=GLAEDA-Nightly-Only-M4Pro: 2 of 2 runners online", lines)
        rows = [runner("cmux15-glaeda-nightly-only-3", "online", "Glaeda-Nightly-Only-M4PRO")]
        self.assertTrue(preflight.judge(env(CI_RUNNER_STATE=census(rows)), NOW)[0])
        self.assertTrue(preflight.judge(env(CI_NIGHTLY_ONLY_RUNNER="Ubuntu-24.04", CI_RUNNER_STATE=""), NOW)[0])

    def test_a_custom_label_ending_in_latest_is_judged(self) -> None:
        ok, lines = preflight.judge(env(CI_NIGHTLY_ONLY_RUNNER="glaeda-nightly-latest"), NOW)
        self.assertFalse(ok)
        self.assertIn("no runner registered with manaflow-ai/cmux carries it", lines[0])
        for label in ("macos-latest", "macos-latest-xlarge", "ubuntu-latest", "windows-latest"):
            with self.subTest(label=label):
                self.assertTrue(preflight.judge(env(CI_NIGHTLY_ONLY_RUNNER=label, CI_RUNNER_STATE=""), NOW)[0])

    def test_hosted_and_blacksmith_labels_are_not_judged(self) -> None:
        for label in ("macos-26", "ubuntu-24.04", "blacksmith-6vcpu-macos-26"):
            with self.subTest(label=label):
                ok, lines = preflight.judge(env(CI_NIGHTLY_ONLY_RUNNER=label, CI_RUNNER_STATE=""), NOW)
                self.assertTrue(ok)
                self.assertNotIn("::warning", "".join(lines))


class VmHost(unittest.TestCase):
    """The macOS matrix job's runner (nightly.yml skips that job when its label is offline, so it never sits queued for
    a day): offline only on proof, and it never fails the preflight."""

    def test_offline_only_on_a_fresh_census(self) -> None:
        self.assertEqual(preflight.label_state(env(), NOW, "cmux-lawrence-2"), "offline")
        rows = ROWS[:4] + [runner("cmux-lawrence-2", "online", "cmux-lawrence-2")] + ROWS[5:]
        self.assertEqual(preflight.label_state(env(CI_RUNNER_STATE=census(rows)), NOW, "CMUX-LAWRENCE-2"), "online")
        self.assertEqual(preflight.label_state(env(CI_RUNNER_STATE=""), NOW, "cmux-lawrence-2"), "unknown")
        old = census(at=NOW - dt.timedelta(minutes=30))
        self.assertEqual(preflight.label_state(env(CI_RUNNER_STATE=old), NOW, "cmux-lawrence-2"), "unknown")

    def test_an_offline_vm_host_never_fails_the_preflight(self) -> None:
        ok, _ = preflight.judge(env(NIGHTLY_VM_HOST_LABEL="cmux-lawrence-2"), NOW)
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
        state, routes = self.route({"cmux-lawrence-2"})
        self.assertEqual(state, "online")
        self.assertEqual({(r["host"], r["fallback"], r["fallback_slots"]) for r in routes.values()},
                         {("cmux-lawrence-2", "", 0)})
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
                           capture_output=True, text=True)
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
            self.assertRegex(label, r"^(cmux-macos-vm-\d+|cmux-lawrence-2)$")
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
        return preflight.judge(env(CI_NIGHTLY_ONLY_RUNNER="cmux-lawrence-2-light"), NOW)[1]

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
        self.assertIn("CI_NIGHTLY_ONLY_RUNNER=cmux-lawrence-2-light", body["body"])
        self.assertIn("gh variable set CI_NIGHTLY_ONLY_RUNNER -R manaflow-ai/cmux", body["body"])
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

    def test_decide_waits_for_the_preflight_which_never_runs_on_what_it_judges(self) -> None:
        job = self.JOBS["runner-preflight"]
        self.assertEqual(self.JOBS["decide"]["needs"], "runner-preflight")
        self.assertEqual(job["if"], self.JOBS["decide"]["if"], "the preflight runs exactly when decide would")
        runs_on = workflow_jobs.single_runs_on(job)
        # decide's own route, never GitHub-hosted: the org-wide hosted queue held it 1h25m+ on 2026-11-18 (run
        # 44207617943), so it never waits longer than decide would.
        self.assertEqual(runs_on, workflow_jobs.single_runs_on(self.JOBS["decide"]))
        self.assertEqual(job["permissions"], {"issues": "write"})  # the failure incident only
        # 3 minutes: #75070 folded the one-mini mode's 120 more (vars.CI_NIGHTLY_MINI, set nowhere) out.
        self.assertEqual(job["timeout-minutes"], "${{ 3 }}")
        text = json.dumps(job)
        self.assertNotIn("secrets.", text)
        self.assertNotRegex(text, r"cancel|gh run|actions/runs")
        self.assertIn("/scripts/ci/deadline_http.py", next(s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))["with"]["sparse-checkout"])
        step_env = job["steps"][-1]["env"]
        self.assertEqual(step_env["GITHUB_TOKEN"], "${{ github.token }}")
        for name in ("CI_RUNNER_STATE", "CI_NIGHTLY_ONLY_RUNNER"):
            self.assertEqual(step_env[name], "${{ vars.%s }}" % name)

    def test_the_judged_labels_match_decides_route(self) -> None:
        # decide waits on vars.CI_NIGHTLY_ONLY_RUNNER, else the dedicated label, and the preflight judges exactly that.
        self.assertIn(f"vars.CI_NIGHTLY_ONLY_RUNNER || '{preflight.DEDICATED}'",
                      workflow_jobs.single_runs_on(self.JOBS["decide"]))
        one_mini = {"CI_NIGHTLY_MINI": "a", "CI_NIGHTLY_MINI_BUILDER": "b"}
        self.assertEqual(preflight.targets(one_mini), [("(default)", preflight.DEDICATED)])
        self.assertEqual(preflight.targets({**one_mini, "CI_NIGHTLY_ONLY_RUNNER": "c"}), [("CI_NIGHTLY_ONLY_RUNNER", "c")])
        # The preflight judges no one-mini label because no route reads one (#75070): nightly.yml names those
        # variables only as plain env passthroughs. A route that reads one again has to be judged here too.
        text = (ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8")
        for line in re.findall(r"^.*vars\.CI_NIGHTLY_MINI.*$", text, re.MULTILINE):
            self.assertRegex(line, r"^\s*(CI_NIGHTLY_MINI\w*): \$\{\{ vars\.\1 \}\}$")


if __name__ == "__main__":
    unittest.main()
