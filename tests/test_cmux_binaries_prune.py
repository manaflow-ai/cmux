#!/usr/bin/env python3
"""The cmux-binaries pruner deletes only unpinned, old branch-head prefixes, metadata first."""
import datetime as dt
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock
import urllib.error

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import cmux_binaries_prune as prune  # noqa: E402

NOW = dt.datetime(2026, 10, 11, 12, tzinfo=dt.timezone.utc)
TRUNK = {f"{n:040x}" for n in range(1, prune.MIN_TRUNK_COMMITS + 1)}
MAIN = f"{1:040x}"


def sha(n):
    return f"{0xb0000 + n:040x}"


def stamp(days):
    return (NOW - dt.timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%S.000Z")


class FakeBucket:
    def __init__(self, files=None, bodies=None, complete=True):
        self.objects = []
        self.bodies = dict(bodies or {})
        self.complete = complete
        self.deleted = []
        for key, days in (files or {}).items():
            self.objects.append({"key": key, "size": 10, "last_modified": stamp(days)})
        for key in self.bodies:
            if not any(item["key"] == key for item in self.objects):
                self.objects.append({"key": key, "size": 1, "last_modified": stamp(30)})

    def add_build(self, family, commit, days):
        for name in ("cmux-tui-x86_64-unknown-linux-musl", "manifest.json"):
            self.objects.append({"key": f"{family}/{commit}/{name}", "size": 10, "last_modified": stamp(days)})

    def list(self):
        return list(self.objects), self.complete

    def read(self, key):
        if key not in self.bodies:
            raise urllib.error.HTTPError(key, 404, "Not Found", {}, None)
        return self.bodies[key]

    def read_bytes(self, key):
        return self.bodies.get(key, f"bytes of {key}").encode()

    def delete(self, key):
        self.deleted.append(key)


def run(bucket, delete=True, pins=(), windows=(), cold_out=None):
    return prune.prune(bucket, NOW, trunk=TRUNK, pins=set(pins), delete=delete, windows=list(windows),
                       cold_out=cold_out, signer=lambda method, key: f"https://signed/{method}/{key}")


def trunk(n):
    return f"{n:040x}"


class Prune(unittest.TestCase):
    def test_an_old_unpinned_branch_head_is_deleted_metadata_first(self):
        bucket = FakeBucket()
        bucket.add_build("cmux-tui", sha(1), 20)
        summary = run(bucket)
        self.assertEqual(bucket.deleted, [f"cmux-tui/{sha(1)}/manifest.json",
                                          f"cmux-tui/{sha(1)}/cmux-tui-x86_64-unknown-linux-musl"])
        self.assertEqual(summary["deleted_objects"], 2)

    def test_dry_run_deletes_nothing(self):
        bucket = FakeBucket()
        bucket.add_build("cmux-relay", sha(1), 20)
        summary = run(bucket, delete=False)
        self.assertEqual(bucket.deleted, [])
        self.assertEqual(summary["candidates"]["cmux-relay"][0], 1)

    def test_trunk_pinned_recent_latest_and_tree_source_commits_are_kept(self):
        bucket = FakeBucket(bodies={
            "cmux-tui/latest/manifest.json": json.dumps({"commit": sha(4)}),
            "cmux-tui/tree/v2-abc/source.json": json.dumps({"commit": sha(5), "family": "branch"}),
            "cmux-tui/tree/v2-abc/completion-windows.json": json.dumps({"sourceCommit": sha(9)}),
        })
        bucket.add_build("cmux-tui", MAIN, 20)
        bucket.add_build("cmux-tui", sha(2), 90)
        bucket.add_build("cmux-tui", sha(3), 13)
        bucket.add_build("cmux-tui", sha(4), 90)
        bucket.add_build("cmux-tui", sha(5), 90)
        bucket.add_build("cmux-tui-windows", sha(5), 90)
        bucket.add_build("cmux-tui-windows", sha(9), 90)
        run(bucket, pins=[sha(2), "v2-abc"])
        self.assertEqual(bucket.deleted, [])

    def test_a_kept_relay_keeps_its_cmux_tui_prefix(self):
        # chatmux-relay's manifest names its commit only as sourceCommit.
        bucket = FakeBucket(bodies={"chatmux-relay/latest/manifest.json": json.dumps(
            {"schemaVersion": 1, "sourceCommit": sha(6), "version": f"0.0.0-r2.sha-{sha(6)}"})})
        bucket.add_build("chatmux-relay", sha(6), 90)
        bucket.add_build("cmux-tui", sha(6), 90)
        bucket.add_build("chatmux-relay", sha(7), 90)
        bucket.add_build("cmux-tui", sha(7), 90)
        run(bucket)
        self.assertEqual({key.split("/")[1] for key in bucket.deleted}, {sha(7)})

    def test_other_prefixes_markers_channels_and_named_trees_are_never_touched(self):
        bucket = FakeBucket(files={
            "mux/latest/cmux-mux-linux": 400, f"mux/{sha(8)}/cmux-mux-linux": 400,
            "cmux-next-web/abc/manifest.json": 400, "nightly/appcast.xml": 400,
            "cmux-tui/tree/v2-old/cmux-tui-aarch64-apple-darwin": 400,
            "cmux-tui/latest/cmux-tui-x86_64-unknown-linux-musl": 400,
        }, bodies={"cmux-tui/latest/manifest.json": json.dumps({"commit": MAIN}),
                   "cmux-tui/channels/feat-cmux-next.json": json.dumps({"key": "v2-old"}),
                   f"cmux-tui/tree-commits/{sha(8)}.json": json.dumps({"commit": sha(8), "key": "v2-x"})})
        run(bucket)
        self.assertEqual(bucket.deleted, [])

    def test_the_cap_takes_whole_prefixes_oldest_first(self):
        bucket = FakeBucket()
        for n, days in ((1, 20), (2, 40), (3, 30)):
            bucket.add_build("cmux-relay", sha(n), days)
        limit, prune.MAX_DELETES = prune.MAX_DELETES, 5
        try:
            summary = run(bucket)
        finally:
            prune.MAX_DELETES = limit
        # Prefixes are deleted PARALLEL at a time, so only which prefixes went is fixed, not their order.
        self.assertEqual(sorted(key.split("/")[1] for key in bucket.deleted), [sha(2)] * 2 + [sha(3)] * 2)
        self.assertTrue(summary["capped"])
        self.assertEqual(summary["deleted_objects"], 4)
        self.assertEqual(summary["deleted_bytes"], 40)

    def test_it_refuses_on_a_shallow_trunk_an_incomplete_listing_or_an_unreadable_latest(self):
        bucket = FakeBucket(complete=False)
        bucket.add_build("cmux-tui", sha(1), 20)
        with self.assertRaises(RuntimeError):
            run(bucket)
        with self.assertRaises(RuntimeError):
            prune.prune(FakeBucket(), NOW, trunk=set(list(TRUNK)[:10]), pins=set(), delete=True)
        broken = FakeBucket(bodies={"cmux-tui/latest/manifest.json": "{}"})
        broken.add_build("cmux-tui", sha(1), 20)
        with self.assertRaises(RuntimeError):
            run(broken)
        self.assertEqual(bucket.deleted + broken.deleted, [])


class TrunkRule(unittest.TestCase):
    def test_old_trunk_builds_keep_one_snapshot_a_day_and_the_rest_go(self):
        bucket = FakeBucket()
        bucket.add_build("cmux-tui", trunk(10), 40.2)   # same UTC day, older
        bucket.add_build("cmux-tui", trunk(11), 40.1)   # that day's newest: cold
        bucket.add_build("cmux-tui", trunk(12), 29)     # under 30 days: kept
        summary = run(bucket)
        self.assertEqual({key.split("/")[1] for key in bucket.deleted}, {trunk(10)})
        self.assertEqual(summary["cold"]["cmux-tui"][0], 1)

    def test_the_newest_published_commits_behind_a_shipped_build_stay(self):
        bucket = FakeBucket()
        for n in range(20, 26):
            bucket.add_build("cmux-tui", trunk(n), 60 + n / 100)
        # A shipped nightly-next build's window, newest first; 21 was never published.
        window = [trunk(30), trunk(21 + 100), trunk(25), trunk(24), trunk(23), trunk(22)]
        run(bucket, windows=[window])
        deleted = {key.split("/")[1] for key in bucket.deleted}
        self.assertTrue({trunk(25), trunk(24), trunk(23)}.isdisjoint(deleted))
        self.assertIn(trunk(22), deleted)  # fourth in the window, not the day's snapshot

    def test_cold_prefixes_are_queued_with_sha256_and_a_private_delete_list_only_when_deleting(self):
        bucket = FakeBucket()
        bucket.add_build("cmux-tui", trunk(40), 50)
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp, "cold")
            run(bucket, delete=False, cold_out=out)
            self.assertFalse(out.exists())
            summary = run(bucket, cold_out=out)
            queue = json.loads((out / "queue.json").read_text())
            deletes = json.loads((out / "deletes.json").read_text())
            mode = (out / "deletes.json").stat().st_mode & 0o777
        self.assertEqual(summary["cold_queued"][0], 1)
        objects = queue["groups"][0]["objects"]
        self.assertEqual(objects[0]["key"], f"cmux-tui/{trunk(40)}/manifest.json")
        key = objects[0]["key"]
        self.assertEqual(objects[0]["sha256"], hashlib.sha256(f"bytes of {key}".encode()).hexdigest())
        self.assertEqual(deletes[key], f"https://signed/DELETE/{key}")
        self.assertNotIn("signed", json.dumps(queue))
        self.assertEqual(mode, 0o600)
        self.assertEqual(bucket.deleted, [])  # cold prefixes stay until the host has both copies

    def test_presigned_urls_are_scoped_to_one_object_and_expire(self):
        env = {"AWS_ACCESS_KEY_ID": "AK", "AWS_SECRET_ACCESS_KEY": "SK"}
        with mock.patch.dict(prune.os.environ, env):
            url = prune.presign("DELETE", "https://acct.r2.cloudflarestorage.com", "cmux-binaries",
                                "cmux-tui/abc/manifest.json", now=NOW)
        self.assertTrue(url.startswith("https://acct.r2.cloudflarestorage.com/cmux-binaries/cmux-tui/abc/manifest.json?"))
        self.assertIn("X-Amz-Expires=604800", url)
        self.assertIn("X-Amz-SignedHeaders=host", url)
        self.assertRegex(url, r"X-Amz-Signature=[0-9a-f]{64}$")
        self.assertNotIn("SK", url)


class ColdSnapshots(unittest.TestCase):
    def test_a_cold_relay_keeps_its_cmux_tui_beside_it(self):
        bucket = FakeBucket()
        # The relay of the day's newest cmux-tui commit landed earlier than another commit's relay.
        bucket.add_build("cmux-tui", trunk(50), 40.10)
        bucket.add_build("chatmux-relay", trunk(50), 40.30)
        bucket.add_build("cmux-tui", trunk(51), 40.20)
        bucket.add_build("chatmux-relay", trunk(51), 40.15)
        summary = run(bucket)
        self.assertEqual({key.split("/")[1] for key in bucket.deleted}, {trunk(51)})
        self.assertEqual((summary["cold"]["cmux-tui"][0], summary["cold"]["chatmux-relay"][0]), (1, 1))

    def test_a_prefix_without_a_manifest_takes_no_window_slot(self):
        bucket = FakeBucket()
        for n in (60, 61, 62, 63):
            bucket.add_build("cmux-tui", trunk(n), 70 + n / 1000)
        bucket.objects = [o for o in bucket.objects if o["key"] != f"cmux-tui/{trunk(60)}/manifest.json"]
        run(bucket, windows=[[trunk(60), trunk(61), trunk(62), trunk(63)]])
        self.assertNotIn(trunk(63), {key.split("/")[1] for key in bucket.deleted})


class Main(unittest.TestCase):
    def test_an_empty_pin_history_stops_the_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            trunk, pins = Path(tmp, "trunk"), Path(tmp, "pins")
            trunk.write_text("\n".join(TRUNK))
            pins.write_text("")
            with self.assertRaises(SystemExit):
                prune.main(["--endpoint-url", "https://r2.invalid", "--trunk-commits", str(trunk),
                            "--pin-file", str(pins)])


class TreeRule(unittest.TestCase):
    """Until 2026-12-03 every tree was kept whole while its rule was pending, and every tree's source
    commit kept its cmux-tui and relay prefixes."""

    def tree(self, bucket, key, days, commit):
        bucket.objects.append({"key": f"cmux-tui/tree/{key}/cmux-tui-aarch64-apple-darwin", "size": 100,
                               "last_modified": stamp(days)})
        bucket.objects.append({"key": f"cmux-tui/tree/{key}/source.json", "size": 1, "last_modified": stamp(days)})
        bucket.bodies[f"cmux-tui/tree/{key}/source.json"] = json.dumps({"commit": commit, "family": "branch"})

    def marker(self, bucket, commit, key, days):
        name = f"cmux-tui/tree-commits/{commit}.json"
        bucket.objects.append({"key": name, "size": 1, "last_modified": stamp(days)})
        bucket.bodies[name] = json.dumps({"commit": commit, "key": key})

    def test_an_old_unnamed_tree_goes_metadata_first_and_takes_its_source_commit_with_it(self):
        bucket = FakeBucket()
        self.tree(bucket, "t-old", 40, sha(1))
        bucket.add_build("cmux-tui", sha(1), 40)
        summary = run(bucket)
        tree_keys = [key for key in bucket.deleted if "/tree/" in key]
        self.assertEqual(tree_keys, ["cmux-tui/tree/t-old/source.json",
                                     "cmux-tui/tree/t-old/cmux-tui-aarch64-apple-darwin"])
        self.assertIn(f"cmux-tui/{sha(1)}/manifest.json", bucket.deleted)
        self.assertEqual(summary["candidates"]["cmux-tui-tree"], [1, 101])

    def test_recent_pinned_channel_window_and_recent_trunk_trees_stay_with_their_source_commits(self):
        bucket = FakeBucket()
        self.tree(bucket, "t-new", 3, sha(1))
        self.tree(bucket, "t-pin", 90, sha(2))
        self.tree(bucket, "t-chan", 90, sha(3))
        self.tree(bucket, "t-ship", 90, sha(4))
        self.tree(bucket, "t-trunk", 90, sha(5))
        self.tree(bucket, "t-oldtrunk", 90, sha(6))
        for n in range(1, 7):
            bucket.add_build("cmux-tui", sha(n), 90)
        bucket.objects.append({"key": "cmux-tui/channels/stable.json", "size": 1, "last_modified": stamp(90)})
        bucket.bodies["cmux-tui/channels/stable.json"] = json.dumps({"tree": {"key": "t-chan"}})
        self.marker(bucket, sha(40), "t-ship", 90)      # a shipped nightly-next build's commit, in a window
        self.marker(bucket, trunk(7), "t-trunk", 10)    # a trunk commit marked 10 days ago
        self.marker(bucket, trunk(8), "t-oldtrunk", 60)  # marked 60 days ago: protects nothing
        run(bucket, pins=["t-pin"], windows=[[sha(40)]])
        gone = {key.split("/")[2] if "/tree/" in key else key.split("/")[1] for key in bucket.deleted}
        self.assertEqual(gone, {"t-oldtrunk", sha(6)})

    def test_the_manifest_lists_every_planned_key_before_any_delete(self):
        bucket = FakeBucket()
        self.tree(bucket, "t-old", 40, sha(1))
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "deletes.jsonl"
            written_first = []
            real = bucket.delete
            bucket.delete = lambda key: (written_first.append(out.exists()), real(key))
            prune.prune(bucket, NOW, trunk=TRUNK, pins=set(), delete=True, windows=[], manifest_out=out)
            rows = [json.loads(line) for line in out.read_text().splitlines()]
        self.assertEqual({row["key"] for row in rows}, set(bucket.deleted))
        self.assertTrue(written_first and all(written_first))

    def test_past_the_deadline_no_new_prefix_starts(self):
        bucket = FakeBucket()
        for n in range(1, 4):
            bucket.add_build("cmux-relay", sha(n), 20 + n)
        summary = prune.prune(bucket, NOW, trunk=TRUNK, pins=set(), delete=True, windows=[],
                              delete_seconds=-1)
        self.assertTrue(summary["capped"])
        self.assertEqual(bucket.deleted, [])
        self.assertEqual(summary["deleted_objects"], 0)


class Parallel(unittest.TestCase):
    """Run 46123449617 (2026-11-28) and most daily runs since 2026-10-17 hit the 75-minute timeout
    with every R2 request one at a time; runs 44262972486 and 44483583581 stopped on one 500 or
    read timeout among ~20,000 requests."""

    def test_many_prefixes_delete_metadata_first_each_and_all_of_them(self):
        bucket = FakeBucket()
        for n in range(1, 41):
            bucket.add_build("cmux-relay", sha(n), 20 + n)
        summary = run(bucket)
        self.assertEqual(summary["deleted_objects"], 80)
        self.assertEqual(len(bucket.deleted), 80)
        for n in range(1, 41):
            mine = [key for key in bucket.deleted if key.split("/")[1] == sha(n)]
            self.assertEqual(mine, [f"cmux-relay/{sha(n)}/manifest.json",
                                    f"cmux-relay/{sha(n)}/cmux-tui-x86_64-unknown-linux-musl"])

    def test_tree_metadata_read_in_parallel_still_keeps_every_named_commit(self):
        bodies = {}
        for n in range(1, 31):
            bodies[f"cmux-tui/tree/v2-{n}/source.json"] = json.dumps({"commit": sha(n), "family": "branch"})
        bucket = FakeBucket(bodies=bodies)
        for n in range(1, 31):
            bucket.add_build("cmux-tui", sha(n), 90)
        bucket.add_build("cmux-tui", sha(99), 90)
        run(bucket, pins=[f"v2-{n}" for n in range(1, 31)])
        self.assertEqual({key.split("/")[1] for key in bucket.deleted}, {sha(99)})

    def test_a_failed_delete_stops_the_run(self):
        bucket = FakeBucket()
        for n in range(1, 41):
            bucket.add_build("cmux-relay", sha(n), 20 + n)

        def delete(key):
            raise urllib.error.HTTPError(key, 403, "Forbidden", {}, None)

        bucket.delete = delete
        with self.assertRaises(urllib.error.HTTPError):
            run(bucket)

    def test_in_parallel_keeps_order_and_raises_the_failure(self):
        self.assertEqual(prune.in_parallel(lambda n: n * n, list(range(50))), [n * n for n in range(50)])

        def boom(n):
            if n == 7:
                raise ValueError("unreadable")
            return n

        with self.assertRaises(ValueError):
            prune.in_parallel(boom, list(range(50)))


class Retrying(unittest.TestCase):
    def flaky(self, *errors):
        calls = []

        def fn(arg):
            calls.append(arg)
            if len(calls) <= len(errors):
                raise errors[len(calls) - 1]
            return f"ok {arg}"
        return fn, calls

    def test_a_transient_failure_is_tried_again(self):
        for error in (urllib.error.HTTPError("k", 500, "Internal Server Error", {}, None),
                      urllib.error.HTTPError("k", 429, "Too Many Requests", {}, None),
                      TimeoutError("The read operation timed out"),
                      urllib.error.URLError("connection reset"),
                      ConnectionResetError("reset by peer")):
            fn, calls = self.flaky(error)
            slept = []
            self.assertEqual(prune.retrying(fn, "k", sleep=slept.append), "ok k")
            self.assertEqual(calls, ["k", "k"])
            self.assertEqual(slept, [prune.R2_BACKOFF_SECONDS])

    def test_an_answer_such_as_a_404_is_raised_at_once(self):
        fn, calls = self.flaky(urllib.error.HTTPError("k", 404, "Not Found", {}, None))
        with self.assertRaises(urllib.error.HTTPError):
            prune.retrying(fn, "k", sleep=lambda _: None)
        self.assertEqual(calls, ["k"])

    def test_a_failure_that_outlasts_every_try_is_raised(self):
        error = urllib.error.HTTPError("k", 503, "Service Unavailable", {}, None)
        fn, calls = self.flaky(*[error] * prune.R2_TRIES)
        slept = []
        with self.assertRaises(urllib.error.HTTPError):
            prune.retrying(fn, "k", sleep=slept.append)
        self.assertEqual(len(calls), prune.R2_TRIES)
        self.assertEqual(slept, [prune.R2_BACKOFF_SECONDS * 2 ** n for n in range(prune.R2_TRIES - 1)])

    def test_the_real_bucket_retries_every_request(self):
        bucket = prune.Bucket("https://r2.example", "cmux-binaries")
        error = urllib.error.HTTPError("k", 500, "Internal Server Error", {}, None)
        with mock.patch.object(prune.time, "sleep"), \
                mock.patch.object(prune.r2_cache_prune, "signed", side_effect=[error, b"body", error, b""]) as signed:
            self.assertEqual(bucket.read_bytes("a/manifest.json"), b"body")
            bucket.delete("a/manifest.json")
        self.assertEqual([call.args[0] for call in signed.call_args_list], ["GET", "GET", "DELETE", "DELETE"])


class Workflow(unittest.TestCase):
    def test_only_main_prunes_and_only_on_an_explicit_opt_in(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/storage-maintenance.yml").read_text())
        triggers = workflow.get("on", workflow.get(True))
        # push exists only to rerun the read-only census (tests/test_storage_census_rerun.py); a prune never sees it.
        self.assertEqual(set(triggers), {"schedule", "workflow_dispatch", "push"})
        self.assertNotIn("push", workflow["jobs"]["r2-binaries"]["if"])
        self.assertEqual(workflow["permissions"], {})
        job = workflow["jobs"]["r2-binaries"]
        self.assertIn("github.ref == 'refs/heads/main'", job["if"])
        self.assertEqual(job["environment"], "artifacts")
        run_step = next(step for step in job["steps"] if "cmux_binaries_prune.py" in str(step.get("run", "")))
        self.assertIn("--delete", run_step["run"])
        condition = run_step["env"]["PRUNE_DELETE"]
        pins_step = next(step for step in job["steps"] if "pins.txt" in str(step.get("run", "")))
        self.assertIn("git log -p", pins_step["run"])
        self.assertNotIn("|| true", pins_step["run"])
        self.assertIn("windows.txt", pins_step["run"])
        self.assertIn("nightly-next", pins_step["run"])
        # A shipped classic nightly also downloads its bundled cmux-tui build's
        # Linux SSH payloads at runtime, so its builds get the same window.
        self.assertIn("for release in nightly-next nightly", pins_step["run"])
        self.assertIn("cmux-nightly(-next)?-macos-", pins_step["run"])
        # The step's gh calls run before its git fetch and log, which took 14 minutes on a runner
        # without a mirror while the shared API budget ran out (run 46240257631).
        script = pins_step["run"]
        last_gh = max(script.rindex("gh release view"), script.rindex("gh api"))
        self.assertLess(last_gh, script.index("git fetch --quiet"))
        self.assertLess(last_gh, script.index("git log -p --format="))
        # The presigned deletes leave the runner only encrypted to the host's certificate.
        publish = next(step for step in job["steps"] if step.get("name") == "Publish the cold queue")
        script = publish["run"]
        self.assertLess(script.index("openssl smime -encrypt"), script.index("upload-r2-object.py"))
        self.assertLess(script.index('rm -f "$cold/deletes.json"'), script.index("upload-r2-object.py"))
        self.assertIn("for name in deletes.p7m queue.json", script)
        # A run that queues nothing replaces the last queue with an empty one.
        self.assertIn("always()", publish["if"])
        self.assertIn('"groups": []', script)
        self.assertIn("vars.R2_BINARIES_PRUNE_DELETE == '1'", condition)
        # A dispatch decides by its input alone: delete=false is a dry run even when the variable is on.
        self.assertIn("github.event_name == 'workflow_dispatch' && inputs.delete", condition)
        self.assertIn("github.event_name == 'schedule' && vars.R2_BINARIES_PRUNE_DELETE == '1'", condition)
        self.assertIn("inputs.delete", condition)

    def test_the_three_hourly_passes_never_write_or_publish_the_cold_queue(self):
        # Lawrence's cold host deletes from cold-queue/: only the daily 07:53 pass (and a dispatch) may
        # replace it. The extra 3-hourly passes delete what is past its floor and leave cold alone.
        import subprocess
        workflow = yaml.safe_load((ROOT / ".github/workflows/storage-maintenance.yml").read_text())
        triggers = workflow.get("on", workflow.get(True))
        crons = [entry["cron"] for entry in triggers["schedule"]]
        extra = "53 1,4,10,13,16,19,22 * * *"
        self.assertIn("53 7 * * *", crons)
        self.assertIn(extra, crons)
        self.assertNotIn("7", extra.split()[1].split(","))  # never the cold pass's hour
        job = workflow["jobs"]["r2-binaries"]
        # One pass at a time, and one always ends before the next is due, so a queued daily pass
        # is never replaced by a newer pending extra one.
        self.assertEqual(job["concurrency"], {"group": "r2-binaries-prune", "cancel-in-progress": False})
        self.assertLess(job["timeout-minutes"], 180)
        publish = next(step for step in job["steps"] if step.get("name") == "Publish the cold queue")
        self.assertIn(f"github.event.schedule != '{extra}'", publish["if"])
        run_step = next(step for step in job["steps"] if "cmux_binaries_prune.py" in str(step.get("run", "")))
        self.assertEqual(run_step["env"]["COLD_PASS"],
                         "${{ github.event.schedule != '" + extra + "' && 'true' || 'false' }}")
        script = run_step["run"].replace("python3 scripts/ci/cmux_binaries_prune.py", "printf '%s\\n'")
        with tempfile.TemporaryDirectory() as tmp:
            cert = Path(tmp, "cold.crt")
            cert.write_text("cert")
            for cold_pass, expect in (("false", False), ("true", True)):
                env = {"PATH": "/usr/bin:/bin", "R2_ENDPOINT": "https://r2.invalid", "RUNNER_TEMP": tmp,
                       "GITHUB_STEP_SUMMARY": str(Path(tmp, "summary")), "PRUNE_DELETE": "true",
                       "COLD_CERT": str(cert), "COLD_PASS": cold_pass}
                out = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True,
                                     check=True).stdout.split()
                with self.subTest(cold_pass=cold_pass):
                    self.assertIn("--delete", out)
                    self.assertEqual("--cold-out" in out, expect)


if __name__ == "__main__":
    unittest.main()
