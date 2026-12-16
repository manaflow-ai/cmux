"""Offline receipts for the Nightly and RC preparation planner."""
import io
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import prepare_candidate_plan as plan  # noqa: E402


class Plans(unittest.TestCase):
    def fixture(self, track="rc", run=91, legs=("arm64", "x86_64")):
        branch = "rc/v1.2.3" if track == "rc" else "nightly-next"
        prefix = "cmux-rc-macos" if track == "rc" else "cmux-nightly-next-macos"
        repo = {"id": 1144115288, "full_name": "manaflow-ai/cmux"}
        sha = "b" * 40
        self.c = dict(track=track, run_id=run, attempt=2, workflow_sha=sha, source_sha="a"*40,
                      build="12301", variants="split", artifacts={})
        self.path = f"runs/{run}/attempts/2"
        self.jobs = []
        self.data = {self.path: dict(id=run, repository=repo, head_repository=repo, head_branch=branch,
                                    head_sha=sha, workflow_id=234270400, path=".github/workflows/nightly.yml",
                                    event="push", run_attempt=2)}

        def job(name, log):
            n = len(self.jobs) + 1
            self.jobs.append(dict(name=name, run_attempt=2, id=n, status="completed", conclusion="success",
                                  head_sha=sha, run_id=run))
            self.jobs[-1]["steps"] = [dict(name=step, conclusion="success") for step in
                                      ("Notarize app ticket through final DMG", "Verify final DMG artifact",
                                       "Finish verifying the final DMG")]
            self.data[f"jobs/{n}/logs"] = "".join(f"2026-12-15T17:09:12.145Z {x}\n" for x in log)

        job("resolve-nightly-cmux-tui-client", [f"built_sha={'a'*40} tip_sha={sha}"])
        for n, arch in enumerate(legs, start=1):
            dmg = str(n)*64
            digest = str(n+2)*64
            self.c["artifacts"][arch] = dict(id=n, zip_sha256=digest, dmg_sha256=dmg)
            name = f"cmux-nightly-variant-{arch}"
            self.data[f"artifacts/{n}"] = dict(id=n, name=name, expired=False, digest=f"sha256:{digest}",
                workflow_run=dict(id=run, head_sha=sha, head_branch=branch, repository_id=repo["id"],
                                  head_repository_id=repo["id"]))
            common = [f"  NIGHTLY_VARIANT: {arch}", "  NIGHTLY_BUILD: 12301", f"  TRACK: {track}"]
            job(f"build-sign-notarize-nightly ({arch})", common + [
                f"SHA256 digest of uploaded artifact is {digest}",
                f"Artifact {name} successfully finalized. Artifact ID {n}"])
            job(f"Verify final nightly DMG ({arch})", common + [f"{dmg}  {prefix}-{arch}-12301.dmg"])
        self.data[self.path+"/jobs?per_page=100"] = dict(jobs=self.jobs, total_count=len(self.jobs))

    def read(self, path):
        data = self.data[path]
        return data if isinstance(data, str) else json.dumps(data)

    def test_explicit_nightly_and_rc_choices(self):
        for track, run, arch in (("rc", 90, "universal"), ("rc", 91, "x86_64"),
                                 ("nightly-next", 83, "arm64"), ("nightly-next", 99, "x86_64")):
            with self.subTest(track=track, arch=arch):
                self.fixture(track, run, (arch,))
                self.c["variants"] = arch
                result = plan.inspect(self.c, self.read)
                self.assertEqual(result["lanes"][arch]["state"], "matched")
                self.assertEqual(result["run_id"], run)
                self.assertFalse(result["publish"])

    def test_nightly_one_job_and_later_r2_upload_require_the_same_attempt(self):
        self.fixture("nightly-next", legs=("arm64",))
        self.jobs[1]["name"] = "nightly-next-one"
        self.jobs[2]["name"] = "nightly-next-variant-from-r2"
        self.data["jobs/2/logs"], self.data["jobs/3/logs"] = self.data["jobs/3/logs"], self.data["jobs/2/logs"]
        self.data["jobs/3/logs"] += (
            "2026-12-15T17:10:00Z   CHANNEL_DMG_PREFIX: cmux-nightly-next-macos\n"
            f"2026-12-15T17:10:01Z cmux-nightly-next-macos-arm64-12301.dmg ({'1'*64}) "
            "from R2 matches the tested digest; 5 files in the variant artifact\n")
        arm = plan.inspect(self.c, self.read)["lanes"]["arm64"]
        self.assertEqual((arm["signer"], arm["verifier"], arm["uploader"]), (2, 2, 3))
        original = self.data["jobs/3/logs"]
        for old, new in (("NIGHTLY_BUILD: 12301", "NIGHTLY_BUILD: 99999"),
                         ("PREFIX: cmux-nightly-next-macos", "PREFIX: cmux-rc-macos"),
                         ("3"*64, "a"*64), ("1"*64, "e"*64), ("-12301.dmg", "-12302.dmg")):
            with self.subTest(old=old):
                self.data["jobs/3/logs"] = original.replace(old, new)
                self.assertEqual(plan.inspect(self.c, self.read)["lanes"]["arm64"]["state"], "rejected")
        self.data["jobs/3/logs"] = original
        self.jobs[2]["run_attempt"] = 1
        self.assertEqual(plan.inspect(self.c, self.read)["lanes"]["arm64"]["state"], "rejected")

    def test_missing_intel_is_separate_from_matched_arm(self):
        self.fixture(legs=("arm64",))
        lanes = plan.inspect(self.c, self.read)["lanes"]
        self.assertEqual(lanes["arm64"]["state"], "matched")
        self.assertEqual(lanes["x86_64"]["state"], "unfinished")

    def test_mixed_digests_or_attempts_do_not_pass(self):
        for mismatch in ("zip", "tested", "attempt", "expired", "upload", "source", "notary", "verify"):
            with self.subTest(mismatch=mismatch):
                self.fixture()
                if mismatch == "notary":
                    self.jobs[3]["steps"][0]["conclusion"] = "skipped"
                if mismatch == "verify":
                    self.jobs[4]["steps"][1]["conclusion"] = "failure"
                if mismatch == "zip":
                    self.c["artifacts"]["x86_64"]["zip_sha256"] = "f"*64
                if mismatch == "tested":
                    self.c["artifacts"]["x86_64"]["dmg_sha256"] = "f"*64
                if mismatch == "attempt":
                    self.jobs[-1]["run_attempt"] = 3
                if mismatch == "expired":
                    self.data["artifacts/2"]["expired"] = True
                if mismatch == "upload":
                    self.data["jobs/4/logs"] = self.data["jobs/4/logs"].replace("ID 2", "ID 99")
                if mismatch == "source":
                    self.data["jobs/5/logs"] += "2026-12-15T17:10:01Z   BUILD_SHA: " + "e"*40 + "\n"
                result = plan.inspect(self.c, self.read)
                self.assertEqual(result["lanes"]["x86_64"]["state"], "rejected")
                self.assertEqual(result["lanes"]["arm64"]["state"], "matched")
                self.assertFalse(result["publish"])

    def test_no_dry_or_arbitrary_source_or_duplicate_artifact_claims(self):
        for key, value in (("head_branch", "rc-dry/test"), ("head_branch", "rc/test"),
                           ("event", "pull_request"), ("workflow_id", 1), ("run_attempt", 3)):
            self.fixture()
            self.data[self.path][key] = value
            with self.assertRaises(ValueError):
                plan.inspect(self.c, self.read)
        for key, value in (("source_sha", "c"*40), ("variants", "auto"), ("publish", True)):
            self.fixture()
            self.c[key] = value
            with self.assertRaises(ValueError):
                plan.inspect(self.c, self.read)
        self.fixture()
        self.c["artifacts"]["arm64"] = self.c["artifacts"]["x86_64"]
        with self.assertRaises(ValueError):
            plan.inspect(self.c, self.read)

    def test_full_cli_is_get_only_even_with_every_receipt(self):
        self.fixture()
        calls = []

        def gh(args, **kwargs):
            calls.append(args)
            self.assertEqual(args[:4], ["gh", "api", "--method", "GET"])
            self.assertTrue(args[4].startswith("repos/manaflow-ai/cmux/actions/"))
            return self.read(args[4].split("/actions/")[1])

        out = io.StringIO()
        with patch("subprocess.check_output", gh), patch("sys.stdin", io.StringIO(json.dumps(self.c))), patch("sys.stdout", out):
            self.assertEqual(plan.main(), 0)
        self.assertTrue(calls)
        result = json.loads(out.getvalue())
        self.assertEqual({v["state"] for v in result["lanes"].values()}, {"matched"})
        self.assertFalse(result["publish"])


if __name__ == "__main__":
    unittest.main()
