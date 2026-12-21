"""Replay the protected publisher against fake Actions and GitHub Releases."""
import hashlib
import io
import json
from pathlib import Path
import sys
import time
import unittest
from unittest.mock import patch
import zipfile

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import public_release_publish as p  # noqa: E402
sys.path.insert(0, str(ROOT / "tests"))
from test_compose_stable_appcast import sparkle_pick  # noqa: E402
from test_ci_secret_jobs_secret_jit import KEY_JIT_LABELS, leads_with_jit  # noqa: E402


def pin(data):
    return dict(size=len(data), digest="sha256:" + hashlib.sha256(data).hexdigest())


class Handoff(unittest.TestCase):
    repo = p.REPO
    api_url = "https://api.github.com"

    def setUp(self):
        self.env = dict(GITHUB_REPOSITORY=p.REPO, GITHUB_REF=p.REF, GITHUB_REF_PROTECTED="true",
                        GITHUB_EVENT_NAME="workflow_dispatch", GITHUB_SHA="c"*40, GITHUB_WORKFLOW_SHA="c"*40,
                        GITHUB_WORKFLOW_REF=f"{p.REPO}/.github/workflows/publish-prepared-release.yml@{p.REF}")
        self.c = dict(run="24", attempt="2", tag="v2.0.1", source="a"*40, build="118", draft="19",
                      previous=dict.fromkeys(p.feeds.NAMES, "d"*64), receipts={})
        repo = dict(id=1144115288, full_name=p.REPO)
        self.run_data = dict(id=24, run_attempt=2, workflow_id=227907677, event="workflow_dispatch",
                             head_sha="a"*40, path=p.PRODUCER, head_branch="rc/v2.0.1", repository=repo, head_repository=repo)
        self.release = dict(id=19, tag_name="v2.0.1", draft=True, target_commitish="a"*40, prerelease=True)
        self.latest = dict(id=18, tag_name="v2.0.0")
        self.tag = dict(sha="a"*40)
        self.files, self.api, self.jobs, self.downloads, self.writes = {}, {}, [], [], []
        self.api.update({f"contents/{file}?ref={'a'*40}": {"sha": blob} for file, blob in p.BLOBS.items()})
        self.api["actions/runs/24/attempts/2"] = self.run_data
        self.api["commits/refs/tags/v2.0.1"] = self.tag
        self.api["releases/latest"] = self.latest
        self.lanes(["universal"])
        public = patch.object(p.feeds, "_public")
        self.public = public.start()
        self.addCleanup(public.stop)
        for name, result in [("preflight", None), ("publish", {"feeds_written": 3})]:
            adapter = patch.object(p.feeds, name, return_value=result)
            setattr(self, name, adapter.start())
            self.addCleanup(adapter.stop)

    def archive(self, ident, name, entries):
        output = io.BytesIO()
        with zipfile.ZipFile(output, "w") as z:
            for member, data in entries.items():
                z.writestr(member, data)
        raw = output.getvalue()
        path = f"actions/artifacts/{ident}"
        self.api[path] = dict(id=ident, name=name, digest=pin(raw)["digest"], expired=False, size_in_bytes=len(raw),
                              workflow_run=dict(head_sha="a"*40, head_branch="rc/v2.0.1", id=24,
                                                repository_id=1144115288, head_repository_id=1144115288))
        self.api[path + "/zip"] = raw
        return dict(id=str(ident), digest=pin(raw)["digest"])

    def lanes(self, arches, conflict=False):
        self.c["receipts"].clear()
        self.files.clear()
        self.jobs.clear()
        for i, arch in enumerate(arches):
            dmg = p.DMGS[arch]
            entries = {dmg: b"signed"}
            steps = [*p.STEPS, p.RECEIPT_STEP + arch]
            if i == 0:
                entries.update({name: name.encode() for name in p.COMMON})
                steps.append("Attest SSH daemon release assets")
            cpu = "arm64 x86_64" if arch == "universal" else arch
            name = "build-sign-notarize" + (f" ({arch}, {cpu})" if len(arches) > 1 else "")
            job = dict(name=name, status="completed", conclusion="success",
                       run_id=24, run_attempt=2, head_sha="a"*40, steps=[dict(name=s, conclusion="success") for s in steps])
            self.jobs.append(job)
            assets = {k: pin(v) for k, v in entries.items()}
            self.files.update({k: dict(**v, state="uploaded") for k, v in assets.items()})
            package = self.archive(100+i, "cmux-release-variant-" + arch, entries)
            mark = "<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>" if arch == "arm64" else ""
            xml = f"""<rss xmlns:sparkle="{p.feeds.SPARKLE[1:-1]}"><channel>
  <item><sparkle:version>118</sparkle:version>{mark}
    <enclosure url="{p.feeds.RELEASES}download/v2.0.1/{dmg}" length="6" sparkle:edSignature="fixture"/>
  </item>
</channel></rss>"""
            receipt = dict(arch=arch, source="a"*40, tag="v2.0.1", run="24", attempt="2", build="118", draft="19",
                           manifest=("f" if conflict and i else "a")*64, artifact_id=package["id"], feed=xml,
                           artifact_digest=package["digest"][7:], assets=assets, verified_at=int(time.time())-12, stage_seconds=2)
            self.c["receipts"][arch] = self.archive(200+i, "cmux-release-receipt-" + arch + "-2",
                                                   {"release-receipt.json": json.dumps(receipt)})
        self.api["actions/runs/24/attempts/2/jobs?per_page=100"] = dict(jobs=self.jobs, total_count=len(self.jobs))

    def read(self, path, output=None):
        if output is None:
            return self.api[path]
        self.downloads.append(path)
        output.write(self.api[path])

    def request(self, method, url, body=None):
        if method == "PATCH":
            self.assertTrue(url.endswith("/releases/19"))
            fields = json.loads(body)
            self.assertTrue(fields.keys() <= {"tag_name", "prerelease", "draft", "make_latest"})
            was_draft = bool(self.release["draft"])
            if not was_draft:
                self.assertEqual(fields, {"tag_name": self.c["tag"], "make_latest": "true"})
            self.writes.append(fields)
            self.release.update(fields)
            if was_draft and "tag_name" not in fields:
                self.release["tag_name"] = "untagged-deadbeef"
            if fields.get("make_latest") == "true":
                self.latest.update(self.release)
        return self.release

    def releases(self):
        return [self.release]

    def assets(self, rid):
        self.assertEqual(rid, 19)
        return self.files

    def upload(self, rid, asset):
        self.assertTrue(self.release["draft"])
        self.assertEqual(rid, 19)
        self.assertNotIn(asset.path.name, self.files)
        self.writes.append(asset.path.name)
        self.files[asset.path.name] = dict(state="uploaded", **pin(asset.path.read_bytes()))

    def promote(self, write=True):
        return p.run(self.env, self.c, self, write, self.read)

    def test_optional_receipt_write_failure_after_publication(self):
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            receipt = Path(tmp) / "homebrew.json"
            receipt.write_text("stale")
            output = Path(tmp) / "output"
            output.touch()
            self.env.update(HOMEBREW_RECEIPT=str(receipt), GITHUB_OUTPUT=str(output),
                            GITHUB_RUN_ID="91", GITHUB_RUN_ATTEMPT="2")
            write = Path.write_text

            def partial(path, data, *args, **kwargs):
                if path.name == receipt.name:
                    write(path, data[:10])
                    raise OSError("simulated disk full")
                return write(path, data, *args, **kwargs)

            with patch.object(Path, "write_text", partial), patch("sys.stderr", new_callable=io.StringIO) as log:
                report = self.promote()
            self.assertIn("::warning::", log.getvalue())
            self.assertIn("simulated disk full", log.getvalue())
            self.assertEqual(report["feeds_written"], 3)
            self.assertFalse(self.release["draft"])
            self.assertFalse(receipt.exists())
            self.assertEqual(output.read_text(), "")

            self.publish.side_effect = OSError("feed publication failed")
            with self.assertRaisesRegex(OSError, "feed publication failed"):
                self.promote()
            self.assertEqual(output.read_text(), "")

    def test_homebrew_publication(self):
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            receipt = Path(tmp) / "homebrew.json"
            output = Path(tmp) / "output"
            self.env.update(HOMEBREW_RECEIPT=str(receipt), GITHUB_OUTPUT=str(output),
                            GITHUB_RUN_ID="91", GITHUB_RUN_ATTEMPT="2")
            self.promote(False)
            self.assertFalse(receipt.exists())
            self.assertFalse(output.exists())
            self.promote()
            self.assertEqual(output.read_text(), "homebrew_ready=true\n")
            self.assertTrue(receipt.exists(), "successful publication left no Homebrew handoff")

            import homebrew_publication as gate

            run = dict(self.run_data, id=91, workflow_id=455842988, head_branch="main",
                       head_sha="c"*40, path=".github/workflows/publish-prepared-release.yml", conclusion="success")
            comparison = {"status": "ahead"}
            self.api[f"compare/{run['head_sha']}...main?per_page=1"] = comparison
            publisher = yaml.safe_load((ROOT / run["path"]).read_text())
            steps = [dict(name=s["name"], conclusion="success") for s in publisher["jobs"]["finalize"]["steps"][-2:]]
            job = dict(name="finalize", run_id=91, run_attempt=2, conclusion="success", head_sha=run["head_sha"], steps=steps)
            self.api["actions/runs/91/attempts/2/jobs"] = {"jobs": [job]}
            name = "homebrew-91-2"
            self.archive(300, name, {"homebrew.json": receipt.read_bytes()})
            meta = self.api["actions/artifacts/300"]
            meta["workflow_run"].update(id=91, head_sha=run["head_sha"], head_branch="main")
            page = {"artifacts": [meta]}
            self.api["actions/runs/91/artifacts?name=" + name] = page
            self.latest["assets"] = [dict(name=k, **v) for k, v in self.files.items()]
            self.assertEqual(gate.verify(run, self.read), ("v2.0.1", pin(b"signed")["digest"][7:]))
            for obj, key, bad in (
                (comparison, "status", "diverged"), (job, "run_attempt", 1), (steps[-1], "conclusion", "skipped"),
                (run, "workflow_id", 1), (run, "event", "pull_request"), (run, "head_branch", "rc/2"),
                (run, "conclusion", "failure"), (run, "path", p.PRODUCER),
                (run, "head_repository", {"full_name": "fork/cmux", "id": 2}),
                (meta["workflow_run"], "id", 92), (self.tag, "sha", "b"*40),
                (self.latest, "tag_name", "v2.0.0"), (self.latest, "id", 20),
                (self.latest, "draft", True), (self.latest, "prerelease", True),
                (self.latest, "assets", self.latest["assets"][:-1]),
                (self.latest["assets"][0], "digest", "sha256:" + "b"*64),
            ):
                with self.subTest(key=key), patch.dict(obj, {key: bad}), self.assertRaises(ValueError):
                    gate.verify(run, self.read)
            page["artifacts"] = []
            self.assertIsNone(gate.verify(run, self.read))


    def test_homebrew_steps(self):
        """Execute the consumer shell with a fixture DMG and a local-only tap."""
        import os
        import subprocess
        import tempfile

        jobs = yaml.safe_load((ROOT / ".github/workflows/update-homebrew.yml").read_text())["jobs"]
        steps = jobs["update-cask"]["steps"]
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            out = folder / "output"
            env = dict(PATH=tmp + os.pathsep + os.environ["PATH"], HOME=tmp, GITHUB_OUTPUT=str(out),
                       GITHUB_REPOSITORY=p.REPO, GITHUB_SERVER_URL="https://github.com", GITHUB_RUN_ID="9")
            for name, script in {
                "curl": 'truncate -s 1000001 cmux.dmg; echo 200',
                "gh": '''case "$1" in
                  api) if test -f "$HOME/open"; then echo existing; fi ;;
                  pr) test "$2" = create && test "$4" = manaflow-ai/homebrew-cmux || exit 2
                      test -f "$HOME/allow" || exit 1
                      echo "$@" >> "$HOME/open" ;;
                  *) exit 2 ;;
                esac''',
            }.items():
                (folder / name).write_text("#!/bin/bash\n" + script)
                (folder / name).chmod(0o755)

            def run(*args, **extra):
                return subprocess.run(args, cwd=folder, env={**env, **extra}, capture_output=True,
                                      text=True, check=True).stdout.strip()

            def shell(step, **extra):
                out.write_text("")
                run("bash", "-e", "-c", step["run"], **extra)
                return dict(line.split("=", 1) for line in out.read_text().splitlines())

            version = next(s for s in steps if s.get("id") == "version")
            self.assertEqual(version["env"]["PUBLISHED_TAG"], "${{ needs.gate.outputs.tag }}")
            tag = shell(version, PUBLISHED_TAG="v2.0.1", HEAD_BRANCH="main", EVENT_NAME="workflow_run")
            self.assertEqual(tag["version"], "2.0.1")
            self.assertEqual(shell(version, INPUT_VERSION="v1.2.3", EVENT_NAME="workflow_dispatch")["version"], "1.2.3")
            self.assertEqual(shell(version, HEAD_BRANCH="v1.2.3", EVENT_NAME="workflow_run")["version"], "1.2.3")
            env.update(VERSION=tag["version"], PREPARED="true")
            download = next(s for s in steps if s.get("id") == "sha")
            with self.assertRaises(subprocess.CalledProcessError):
                shell(download, EXPECTED_SHA="0"*64)
            digest = hashlib.sha256(bytes(1000001)).hexdigest()
            env.update(SHA256=shell(download, EXPECTED_SHA=digest)["sha256"])

            run("git", "init", "--bare", "-b", "main", "remote")

            def git(*args):
                return run("git", "-C", "homebrew-cmux", *args)

            for attempt in range(3):
                run("git", "clone", "remote", "homebrew-cmux")
                tap = folder / "homebrew-cmux"
                if attempt == 0:
                    (tap / "Casks").mkdir()
                    (tap / "Casks/cmux.rb").write_text('  version "0.64.25"\n')
                    git("add", ".")
                    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.org", "commit", "-m", "base")
                    git("push", "origin", "main")
                    base = git("rev-parse", "HEAD")
                for step in steps[-3:-1]:
                    shell(step)
                if attempt == 0:
                    with self.assertRaises(subprocess.CalledProcessError):
                        shell(steps[-1])
                    (folder / "allow").touch()
                else:
                    shell(steps[-1])
                tap.rename(folder / str(attempt))
            self.assertEqual(run("git", "-C", "remote", "rev-parse", "main"), base)
            self.assertIn(digest, run("git", "-C", "remote", "show", "update-cmux-2.0.1:Casks/cmux.rb"))
            self.assertEqual(len((folder / "open").read_text().splitlines()), 1)

    def test_fast_path_and_retry(self):
        self.lanes(["arm64", "x86_64", "universal"])
        report = self.promote()
        self.assertCountEqual(self.writes[:3], p.feeds.NAMES)
        self.assertEqual(self.writes[3:], [
            {"tag_name": "v2.0.1", "prerelease": False},
            {"tag_name": "v2.0.1", "draft": False, "make_latest": "false"},
            {"tag_name": "v2.0.1", "make_latest": "true"},
        ])
        self.assertEqual(report["reused"], len(p.COMMON)+3)
        self.assertEqual(report["feeds_written"], 3)
        self.assertEqual(report["fallback_packages"], [])
        self.assertTrue(report["under_five_minutes"])
        self.assertEqual(report["upload_bytes"], sum(self.files[n]["size"] for n in p.feeds.NAMES))
        self.assertGreaterEqual(report["verified_to_public_seconds"], 12)
        self.assertTrue(all(path.startswith("actions/artifacts/2") for path in self.downloads))
        self.assertEqual(len(self.downloads), 3)
        data = self.publish.call_args.args[0]
        self.assertEqual(len(p.feeds._downloads(data, "v2.0.1", "118")), 3)
        self.writes.clear()
        self.promote()
        self.assertFalse(self.writes)

    def test_retry_after_publish_patch_rechecks_release_by_tag(self):
        reviewed = p.REVIEWED_PRODUCERS["13683780ef08a5ef31401c602c97c69723236c03"]
        for path, sha in reviewed.items():
            self.api[f"contents/{path}?ref={self.c['source']}"] = {"sha": sha}
        previous = self.c["previous"].copy()
        request = self.request

        def lose_response(method, url, body=None):
            result = request(method, url, body)
            if method == "PATCH" and self.latest["id"] == self.release["id"]:
                raise TimeoutError("lost publish response")
            return result

        with patch.object(self, "request", lose_response), self.assertRaisesRegex(TimeoutError, "lost publish"):
            self.promote()
        self.assertFalse(self.release["draft"])
        self.writes.clear()

        def stale_tag(method, url, body=None):
            if url.endswith("/releases/tags/v2.0.1"):
                return dict(self.release, id=18)
            return request(method, url, body)

        with patch.object(self, "request", stale_tag), self.assertRaisesRegex(RuntimeError, "release 18"):
            self.promote()
        self.publish.assert_not_called()
        self.promote()
        self.assertFalse(self.writes)
        self.publish.assert_called_once()
        self.assertEqual(self.publish.call_args.args[1:], (previous, "v2.0.1", "118"))

    def test_detached_release_never_becomes_latest(self):
        # RC7 run 49868433587 published the ID, then all three release-by-tag reads returned 404.
        request = self.request

        def detached(method, url, body=None):
            if "/releases/tags/" in url:
                raise p.finalizer.RequestError("Not Found", status=404)
            result = request(method, url, body)
            if method == "PATCH" and not self.release["draft"]:
                self.release["tag_name"] = "untagged-96beee7a1863d4c28f96"
            return result

        with patch.object(self, "request", detached), patch.object(p.finalizer.publisher, "backoff") as wait:
            with self.assertRaisesRegex(p.finalizer.RequestError, "Not Found"):
                self.promote()
            self.assertEqual(wait.call_count, 2)
        self.assertEqual(self.tag["sha"], self.c["source"])
        self.assertFalse(self.release["draft"])
        self.assertEqual(self.latest["id"], 18)
        self.writes.clear()
        with self.assertRaisesRegex(RuntimeError, "not the release"):
            self.promote()
        self.assertFalse(self.writes)
        self.publish.assert_not_called()

    def test_missing_tagged_dmg_blocks_latest(self):
        self.public.side_effect = FileNotFoundError("DMG 404")
        with self.assertRaisesRegex(FileNotFoundError, "DMG 404"):
            self.promote()
        self.public.assert_called_once_with(p.feeds.RELEASES + "download/v2.0.1/cmux-macos.dmg", "6")
        self.assertEqual(self.latest["id"], 18)
        self.writes.clear()
        with self.assertRaisesRegex(ValueError, "no longer latest"):
            self.promote()
        self.assertFalse(self.writes)
        self.publish.assert_not_called()

    def test_tag_moves_during_download_check(self):
        def move(*args):
            self.tag["sha"] = "b"*40

        self.public.side_effect = move
        with self.assertRaisesRegex(ValueError, "different tag target"):
            self.promote()
        self.assertEqual(self.latest["id"], 18)
        self.publish.assert_not_called()

    def test_latest_changed_during_readback(self):
        def supersede(*args):
            self.latest.update(id=20, tag_name="v2.0.2")

        self.public.side_effect = supersede
        with self.assertRaisesRegex(ValueError, "latest"):
            self.promote()
        self.assertEqual(self.latest["id"], 20)
        self.publish.assert_not_called()

    def test_latest_requires_universal_for_sparkle_281(self):
        self.lanes(["arm64", "x86_64"])
        with self.assertRaisesRegex(ValueError, "universal"):
            self.promote()
        self.assertFalse(self.writes)
        self.publish.assert_not_called()
        for arches in (["universal"], ["arm64", "x86_64", "universal"]):
            self.release.update(draft=True, prerelease=True)
            self.latest.update(id=18, tag_name="v2.0.0")
            self.lanes(arches)
            self.promote()
            legacy = self.publish.call_args.args[0]["appcast.xml"]
            self.assertEqual(sparkle_pick(legacy, sparkle_29=False, native_intel=True), "cmux-macos.dmg")

    def test_check_is_read_only_and_fallback_downloads_only_missing_lane(self):
        self.lanes(["arm64", "x86_64", "universal"])
        del self.files[p.DMGS["x86_64"]]
        plan = self.promote(False)
        self.assertIn(p.DMGS["x86_64"], plan["missing"])
        self.assertEqual(plan["fallback_packages"], ["x86_64"])
        self.assertFalse(self.writes)
        self.publish.assert_not_called()
        self.promote()
        self.assertNotIn("actions/artifacts/100/zip", self.downloads)
        self.assertEqual(self.downloads.count("actions/artifacts/101/zip"), 1)
        self.assertEqual(self.writes[0], "cmux-macos-x86_64.dmg")
        self.assertEqual(len(p.feeds._downloads(self.publish.call_args.args[0], "v2.0.1", "118")), 3)

    def test_reviewed_tag_route_requires_its_exact_selector(self):
        workflow = self.api[f"contents/{p.PRODUCER}?ref={self.c['source']}"]
        selector = f"contents/.github/scripts/public_release_tag.py?ref={self.c['source']}"
        workflow["sha"] = "c5108e79e7c02dc3ffaffd01ecab71d702f58d2e"
        self.api[selector] = {"sha": "6209948635e13392515c3290f1cf0aa26fe602ae"}
        self.assertFalse(self.promote(False)["fallback_packages"])
        self.api[selector]["sha"] = "f"*40
        with self.assertRaisesRegex(ValueError, "unreviewed producer"):
            self.promote()
        self.assertFalse(self.writes)
        self.publish.assert_not_called()

    def test_no_mutations_on_conflict_or_tamper(self):
        for obj, key, value in (
            (self.env, "GITHUB_REF", "refs/heads/rc/other"), (self.env, "GITHUB_REF_PROTECTED", "false"),
            (self.c, "build", "117"), (self.c, "compile", True), (self.tag, "sha", "b"*40),
            (self.latest, "tag_name", "v2.0.2"), (self.release, "target_commitish", "main"),
            (self.release, "draft", False), (self.run_data, "head_branch", "topic"),
            (self.run_data, "run_attempt", 3), (self.jobs[0]["steps"][0], "conclusion", "skipped"),
            (self.jobs[0]["steps"][-2], "name", p.RECEIPT_STEP + "arm64"),
            (self.api[f"contents/{p.PRODUCER}?ref={'a'*40}"], "sha", "e"*40),
            (self.files["cmux-macos.dmg"], "digest", "sha256:"+"0"*64),
            (self.api["actions/artifacts/100"], "expired", True), (self.api, "actions/artifacts/200/zip", b"bad"),
        ):
            with self.subTest(key=key), patch.dict(obj, {key: value}), self.assertRaises(ValueError):
                self.promote()
        self.lanes(["arm64", "x86_64", "universal"], conflict=True)
        with self.assertRaises(ValueError):
            self.promote()
        self.assertFalse(self.writes)
        self.publish.assert_not_called()

    def test_asset_changed_while_staging_stays_private(self):
        def race(*args):
            if self.writes:
                self.files[p.DMGS["universal"]]["digest"] = "sha256:" + "b"*64
        self.preflight.side_effect = race
        with self.assertRaisesRegex(ValueError, "conflicting draft"):
            self.promote()
        self.assertCountEqual(self.writes, p.feeds.NAMES)
        self.assertTrue(self.release["draft"])
        self.publish.assert_not_called()

    def test_corrupt_missing_asset_archive_never_reaches_upload(self):
        del self.files["cmux-macos.dmg"]
        self.api["actions/artifacts/100/zip"] = b"corrupt"
        with self.assertRaisesRegex(ValueError, "ZIP"):
            self.promote()
        self.assertFalse(self.writes)

    def replace_receipt(self, arch, **changes):
        # Re-pin the ZIP so the publisher reaches the inner receipt checks.
        ident = int(self.c["receipts"][arch]["id"])
        path = f"actions/artifacts/{ident}"
        with zipfile.ZipFile(io.BytesIO(self.api[path + "/zip"])) as z:
            record = json.loads(z.read("release-receipt.json"))
        record.update(changes)
        self.c["receipts"][arch] = self.archive(
            ident, self.api[path]["name"], {"release-receipt.json": json.dumps(record)})

    def test_rehearsal_missing_or_foreign_slice_receipt(self):
        for change in (None, {"draft": "18"}, {"source": "b"*40}):
            with self.subTest(change=change):
                self.lanes(["arm64", "x86_64", "universal"])
                if change is None:
                    del self.c["receipts"]["x86_64"]
                else:
                    self.replace_receipt("x86_64", **change)
                for write in (False, True):
                    with self.assertRaisesRegex(ValueError, "wrong candidate" if change else "universal archive"):
                        self.promote(write)
                self.assertFalse(self.writes)
                self.preflight.assert_not_called()
                self.publish.assert_not_called()

    def test_rehearsal_valid_zip_with_wrong_dmg_bytes(self):
        self.lanes(["arm64", "x86_64", "universal"])
        dmg = p.DMGS["x86_64"]
        del self.files[dmg]
        package = self.archive(101, "cmux-release-variant-x86_64", {dmg: b"forged"})
        self.replace_receipt("x86_64", artifact_digest=package["digest"][7:])
        self.assertEqual(self.promote(False)["fallback_packages"], ["x86_64"])
        with self.assertRaisesRegex(ValueError, "bad member digest"):
            self.promote()
        self.assertFalse(self.writes)
        self.publish.assert_not_called()

    def test_rehearsal_retry_after_lost_upload_response(self):
        import tempfile

        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        receipt = Path(folder.name) / "homebrew.json"
        self.env.update(HOMEBREW_RECEIPT=str(receipt), GITHUB_OUTPUT=str(receipt.with_name("output")),
                        GITHUB_RUN_ID="91", GITHUB_RUN_ATTEMPT="1")
        self.lanes(["arm64", "x86_64", "universal"])
        dmg = p.DMGS["x86_64"]
        original = self.files.pop(dmg)
        upload = self.upload

        def lose_response(rid, asset):
            upload(rid, asset)
            if asset.path.name in p.feeds.NAMES:
                raise ConnectionError("lost upload response")

        with patch.object(self, "upload", lose_response), self.assertRaisesRegex(ConnectionError, "lost upload"):
            self.promote()
        self.assertFalse(receipt.exists())
        self.assertEqual(self.files[dmg], original)
        self.assertEqual(len(self.writes), 2)
        self.assertEqual(self.writes[0], dmg)
        staged = self.writes[1]
        self.assertIn(staged, p.feeds.NAMES)
        self.assertTrue(self.release["draft"])
        self.publish.assert_not_called()

        self.writes.clear()
        with patch.dict(self.files[staged], digest="sha256:" + "0"*64):
            with self.assertRaisesRegex(ValueError, "conflicting draft asset"):
                self.promote()
        self.assertFalse(self.writes)
        self.publish.assert_not_called()

        remaining = set(p.feeds.NAMES) - {staged}
        plan = self.promote(False)
        self.assertCountEqual(plan["missing"], remaining)
        self.assertFalse(plan["fallback_packages"])
        self.assertFalse(self.writes)
        self.publish.assert_not_called()
        self.assertFalse(receipt.exists())
        self.env["GITHUB_RUN_ATTEMPT"] = "2"
        self.promote()
        handoff = json.loads(receipt.read_text())
        self.assertEqual(handoff["attempt"], "2")
        self.assertEqual(handoff["tag"], self.c["tag"])
        self.assertFalse(p.missing_assets(self.files, handoff["assets"]))
        self.assertCountEqual(self.writes[:-3], remaining)
        self.assertEqual(self.writes[-3:], [
            {"tag_name": "v2.0.1", "prerelease": False},
            {"tag_name": "v2.0.1", "draft": False, "make_latest": "false"},
            {"tag_name": "v2.0.1", "make_latest": "true"},
        ])
        self.assertEqual(self.downloads.count("actions/artifacts/101/zip"), 1)
        self.publish.assert_called_once()

    def test_dispatch_has_no_compilation_inputs_or_automatic_event(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/publish-prepared-release.yml").read_text())
        events = workflow.get("on", workflow.get(True))
        self.assertEqual(list(events), ["workflow_dispatch"])
        fields = events["workflow_dispatch"]["inputs"]
        self.assertEqual(set(fields), {"mode", "candidate"})
        self.assertEqual(fields["mode"]["default"], "check")
        job = workflow["jobs"]["finalize"]
        self.assertEqual(job["environment"], "release")
        # Only one release VM, on every attempt, with no variable or matrix indirection.
        self.assertEqual(
            job["runs-on"],
            "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-secret' }}",
        )
        self.assertNotIn("strategy", job)
        self.assertIn("cmux-need-secret", KEY_JIT_LABELS)
        self.assertTrue(leads_with_jit(job["runs-on"]))
        self.assertEqual(set(job["env"]), {"CI_READ_POOL_TOKENS"})
        self.assertNotIn("CI_READ_POOL_TOKENS", workflow["env"])
        mint_step = next(s for s in job["steps"] if s.get("id") == "publish-app-token")
        self.assertTrue(mint_step.get("continue-on-error"))
        self.assertEqual(mint_step["with"]["app-id"], "${{ secrets.CMUX_RELEASE_APP_ID }}")
        self.assertEqual(mint_step["with"]["private-key"], "${{ secrets.CMUX_RELEASE_APP_KEY }}")
        self.assertEqual(mint_step["with"]["permission-contents"], "write")
        self.assertEqual(mint_step["with"]["permission-actions"], "read")
        upload = job["steps"][-1]
        self.assertEqual(job["steps"][-2]["id"], "publication")
        self.assertEqual(upload["if"], "inputs.mode == 'publish' && steps.publication.outputs.homebrew_ready == 'true'")
        self.assertEqual(upload["with"]["path"], job["steps"][-2]["env"]["HOMEBREW_RECEIPT"])
        self.assertEqual(job["steps"][-2]["env"]["GH_APP_TOKEN"], "${{ steps.publish-app-token.outputs.token }}")
        self.assertEqual(job["steps"][-2]["env"]["GH_TOKEN"], "${{ github.token }}")
        self.assertEqual(job["permissions"], {"actions": "read", "contents": "write"})
        self.assertEqual(job["steps"][0]["with"]["ref"], "${{ github.workflow_sha }}")

    def test_get_prefers_release_app_token_and_falls_back_to_github_token(self):
        import os, subprocess, tempfile
        seen = []

        def ok_app(cmd, stdout=None, stderr=None, env=None, timeout=None):
            seen.append((env or os.environ).get("GH_TOKEN"))
            return subprocess.CompletedProcess(cmd, 0, stdout=b'{"ok": true}')

        with patch.dict(os.environ, {"GH_APP_TOKEN": "app-tok", "GH_TOKEN": "job-tok"}),                 patch.object(p.subprocess, "run", side_effect=ok_app):
            self.assertEqual(p.get("releases/latest"), {"ok": True})
        self.assertEqual(seen, ["app-tok"])

        seen.clear()

        def fail_app_then_fallback(cmd, stdout=None, stderr=None, env=None, timeout=None):
            tok = (env or os.environ).get("GH_TOKEN")
            seen.append(tok)
            if tok == "app-tok":
                if stdout not in (None, subprocess.PIPE):
                    stdout.write(b"partial")
                return subprocess.CompletedProcess(cmd, 1, stdout=b"")
            if stdout not in (None, subprocess.PIPE):
                stdout.write(b"clean-zip")
                return subprocess.CompletedProcess(cmd, 0, stdout=None)
            return subprocess.CompletedProcess(cmd, 0, stdout=b'{"fallback": true}')

        with patch.dict(os.environ, {"GH_APP_TOKEN": "app-tok", "GH_TOKEN": "job-tok"}),                 patch.object(p.subprocess, "run", side_effect=fail_app_then_fallback):
            self.assertEqual(p.get("releases/19"), {"fallback": True})
            self.assertEqual(seen, ["app-tok", "job-tok"])
            seen.clear()
            with tempfile.TemporaryFile() as buf:
                p.get("actions/artifacts/100/zip", buf)
                buf.seek(0)
                self.assertEqual(buf.read(), b"clean-zip")
            self.assertEqual(seen, ["app-tok", "job-tok"])

    def test_reviewed_tag_bridge_producers_replay_check_and_publish_across_variants(self):
        workflow = self.api[f"contents/{p.PRODUCER}?ref={self.c['source']}"]
        selector = f"contents/.github/scripts/public_release_tag.py?ref={self.c['source']}"
        preparer = f"contents/.github/scripts/public_release_prepare.py?ref={self.c['source']}"
        cases = [
            (sha, p.BLOBS[".github/scripts/public_release_prepare.py"]) for sha in p.TAG_BRIDGE_PRODUCERS
        ] + [
            (sha, p.PREPARE_ZERO_REST) for sha in p.ZERO_REST_PREPARE_PRODUCERS
        ]
        for workflow_sha, prepare_sha in cases:
            workflow["sha"] = workflow_sha
            self.api[selector] = {"sha": p.TAG_BRIDGE_SELECTOR}
            self.api[preparer] = {"sha": prepare_sha}
            for arches in (["universal"], ["arm64", "x86_64", "universal"]):
                with self.subTest(workflow=workflow_sha[:8], arches=arches):
                    self.release.update(draft=True, prerelease=True)
                    self.latest.update(id=18, tag_name="v2.0.0")
                    self.writes.clear()
                    self.publish.reset_mock()
                    self.lanes(arches)
                    check_result = self.promote(False)
                    self.assertFalse(check_result["fallback_packages"])
                    self.assertFalse(self.writes)
                    self.publish.assert_not_called()

                    pub_result = self.promote(True)
                    self.assertFalse(self.release["draft"])
                    self.assertIn("total_seconds", pub_result)
                    self.publish.assert_called_once()
                    # Retrying publish after finalization stays idempotent without mutating GitHub assets.
                    self.writes.clear()
                    self.latest.update(id=self.release["id"], tag_name=self.c["tag"])
                    self.promote(True)
                    self.assertFalse(self.writes)

        # Tampered tag-bridge selector or mismatched prepare script is rejected.
        workflow["sha"] = p.TAG_BRIDGE_PRODUCERS[-1]
        self.api[preparer] = {"sha": p.BLOBS[".github/scripts/public_release_prepare.py"]}
        self.api[selector] = {"sha": "f" * 40}
        with self.assertRaisesRegex(ValueError, "unreviewed producer"):
            self.promote(False)

        workflow["sha"] = p.ZERO_REST_PREPARE_PRODUCERS[-1]
        self.api[selector] = {"sha": p.TAG_BRIDGE_SELECTOR}
        self.api[preparer] = {"sha": p.BLOBS[".github/scripts/public_release_prepare.py"]}
        with self.assertRaisesRegex(ValueError, "unreviewed producer"):
            self.promote(False)

    def test_next_producer_accepts_exact_branch_not_a_lookalike(self):
        self.lanes(["universal"])
        self.run_data["head_branch"] = "feat-cmux-next"
        for entry in self.api.values():
            if isinstance(entry, dict) and isinstance(entry.get("workflow_run"), dict):
                entry["workflow_run"]["head_branch"] = "feat-cmux-next"
        self.promote(False)
        self.assertEqual(self.writes, [])
        self.publish.assert_not_called()
        self.run_data["head_branch"] = "feat-cmux-next-other"
        with self.assertRaisesRegex(ValueError, "wrong producer"):
            self.promote(False)

    def test_go_restore_producer_requires_all_four_reviewed_files(self):
        # Independent git ls-tree snapshot. Only release.yml changed from #85365.
        source = "d9bd4e27b6dec56e330138d2b50ab4321372ae3b"
        self.c.update(source=source, tag="v2.0.0")
        self.run_data.update(head_sha=source, head_branch="rc/v2.0.0")
        self.jobs[0]["head_sha"] = source
        blobs = {
            ".github/workflows/release.yml": "d59b80b5d5146328fe7b7f45681529e39c156206",
            ".github/scripts/public_release_prepare.py": "85a290841d6b6a6f84a2893905b17e6bf506f9a9",
            ".github/scripts/public_release_tag.py": "c337460cf7ada749617a33b9848f89e56b760ccc",
            "scripts/cmux-next/appcast-require-arm64.py": "b6bf0af078175b9f1e257ce20780935b4a4e7ebd",
        }
        self.api.update({f"contents/{path}?ref={source}": {"sha": sha} for path, sha in blobs.items()})
        self.assertEqual(p.producer(self.c, self.read), "rc/v2.0.0")
        for path, sha in blobs.items():
            with self.subTest(path=path):
                record = self.api[f"contents/{path}?ref={source}"]
                record["sha"] = "f" * 40
                with self.assertRaisesRegex(ValueError, "unreviewed producer"):
                    p.producer(self.c, self.read)
                record["sha"] = sha

    def test_split_or_thin_only_candidates_are_rejected_without_mutations(self):
        for thin_set in (["arm64", "x86_64"], ["arm64"], ["x86_64"]):
            with self.subTest(variants=thin_set):
                self.lanes(["arm64", "x86_64", "universal"])
                self.c["receipts"] = {k: self.c["receipts"][k] for k in thin_set}
                self.writes.clear()
                self.publish.reset_mock()
                with self.assertRaisesRegex(ValueError, "universal archive"):
                    self.promote(False)
                self.assertFalse(self.writes)
                self.publish.assert_not_called()


if __name__ == "__main__":
    unittest.main()
