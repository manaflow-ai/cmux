#!/usr/bin/env python3
"""scripts/ci/app_pointer_publisher.py: the pick, the never-back rule and the day rows (RFD 0217 parts 5-6)."""
import importlib.util
import json
import sys
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "ci" / "app_pointer_publisher.py"
spec = importlib.util.spec_from_file_location("app_pointer_publisher", SCRIPT)
pointer = importlib.util.module_from_spec(spec)
sys.modules["app_pointer_publisher"] = pointer
spec.loader.exec_module(pointer)


def sha(n: int) -> str:
    return f"{n:040x}"


def dig(n: int) -> str:
    return f"{n:064x}"


def manifest(commit: str, digest: str, name: str = "cmux-nightly-next-macos-arm64-12301.dmg") -> bytes:
    return json.dumps({"app_input_digest": digest, "commit": commit, "bundle_sha256": "e" * 64,
                       "bundle_name": name, "notarization_submission_id": "sub-1"}).encode()


class Fetcher:
    def __init__(self, objects):
        self.objects, self.urls = objects, []

    def __call__(self, url):
        self.urls.append(url)
        return self.objects.get(url)


def nightly(digest):
    return pointer.STORES["nightly"].format(digest=digest)


def shadow(digest):
    return pointer.STORES["pointer"].format(digest=digest)


class PickTest(unittest.TestCase):
    def test_broken_head_is_passed_over_for_the_newest_notarized_commit(self):
        commits = [sha(3), sha(2), sha(1)]  # newest first; 3 failed to build, 2 was built
        digests = {sha(3): dig(3), sha(2): dig(2), sha(1): dig(1)}
        fetch = Fetcher({nightly(dig(2)): manifest(sha(2), dig(2)), nightly(dig(1)): manifest(sha(1), dig(1))})
        chosen, passed = pointer.pick(commits, digests.get, fetch)
        self.assertEqual(chosen["commit"], sha(2))
        self.assertEqual(chosen["behind"], 1)
        self.assertFalse(chosen["reused_build"])
        self.assertEqual([p["commit"] for p in passed], [sha(3)])

    def test_landing_with_its_parents_digest_points_at_itself_at_once(self):
        commits = [sha(5), sha(4)]  # 5 changed only docs: same digest as 4
        fetch = Fetcher({nightly(dig(4)): manifest(sha(4), dig(4))})
        chosen, _ = pointer.pick(commits, {sha(5): dig(4), sha(4): dig(4)}.get, fetch)
        self.assertEqual(chosen["commit"], sha(5))
        self.assertEqual(chosen["built_commit"], sha(4))
        self.assertTrue(chosen["reused_build"])

    def test_pointer_store_counts_beside_the_nightly_store(self):
        fetch = Fetcher({shadow(dig(7)): manifest(sha(7), dig(7))})
        chosen, _ = pointer.pick([sha(7)], {sha(7): dig(7)}.get, fetch)
        self.assertEqual(chosen["store"], "pointer")

    def test_manifest_for_another_digest_or_without_bundle_hash_is_not_used(self):
        bad = json.loads(manifest(sha(8), dig(9)))
        no_hash = json.loads(manifest(sha(8), dig(8)))
        no_hash.pop("bundle_sha256")
        fetch = Fetcher({nightly(dig(8)): json.dumps(bad).encode(), shadow(dig(8)): json.dumps(no_hash).encode()})
        chosen, passed = pointer.pick([sha(8)], {sha(8): dig(8)}.get, fetch)
        self.assertIsNone(chosen)
        self.assertEqual(passed[0]["why"], "no notarized build")

    def test_one_digest_store_read_per_digest(self):
        fetch = Fetcher({})
        pointer.pick([sha(3), sha(2), sha(1)], lambda c: dig(1), fetch)
        digest_reads = [u for u in fetch.urls if "/builds/app/" in u]
        self.assertEqual(len(digest_reads), len(pointer.STORES))

    def test_per_commit_build_is_keyed_here_and_reused_by_a_later_same_digest_landing(self):
        built = json.dumps({"commit": sha(4), "bundle_sha256": "f" * 64, "bundle_name": "cmux-NEXT-DEV-9.dmg",
                            "notarized": True, "identity": "cmux NEXT DEV"}).encode()
        fetch = Fetcher({pointer.COMMIT_STORE.format(commit=sha(4)): built})
        chosen, _ = pointer.pick([sha(6), sha(5), sha(4)], {sha(6): dig(6), sha(5): dig(4), sha(4): dig(4)}.get,
                                 fetch)
        self.assertEqual((chosen["commit"], chosen["built_commit"], chosen["store"]), (sha(5), sha(4), "commit"))
        out = pointer.digest_manifest(chosen)
        self.assertEqual((out["app_input_digest"], out["commit"]), (dig(4), sha(4)))
        self.assertTrue(pointer.usable(out, dig(4)))

    def test_per_commit_build_not_notarized_is_not_used(self):
        built = json.dumps({"commit": sha(4), "bundle_sha256": "f" * 64, "notarized": False}).encode()
        fetch = Fetcher({pointer.COMMIT_STORE.format(commit=sha(4)): built})
        chosen, _ = pointer.pick([sha(4)], {sha(4): dig(4)}.get, fetch)
        self.assertIsNone(chosen)

    def test_a_stalled_read_is_a_miss_and_never_aborts_the_row(self):
        # Run 48594447043 (job 149323021396): one files.cmux.com read past its 20 s deadline raised out of pick, and
        # serial reads of 200 commits ran the step into its 9 minute bound; the landing got no row.
        class Stalls(Fetcher):
            def __call__(self, url):
                if url == nightly(dig(3)):
                    raise pointer.deadline_http.RequestTimeout("TLS with files.cmux.com: past the 20 s deadline")
                return super().__call__(url)
        failed = []
        fetch = Stalls({nightly(dig(2)): manifest(sha(2), dig(2))})
        chosen, passed = pointer.pick([sha(3), sha(2)], {sha(3): dig(3), sha(2): dig(2)}.get, fetch, failed=failed)
        self.assertEqual(chosen["commit"], sha(2))
        self.assertEqual([p["commit"] for p in passed], [sha(3)])
        self.assertEqual([f["url"] for f in failed], [nightly(dig(3))])

    def test_reads_run_in_parallel(self):
        # 200 commits with distinct digests are 600 reads; one at a time at 50 ms each is 30 s, in parallel about 2.
        import time
        commits = [sha(n) for n in range(200, 0, -1)]
        def slow(url):
            time.sleep(0.05)
            return None
        started = time.monotonic()
        chosen, passed = pointer.pick(commits, lambda c: dig(int(c, 16)), slow)
        self.assertIsNone(chosen)
        self.assertEqual(len(passed), 200)
        self.assertLess(time.monotonic() - started, 10)

    def test_digests_past_the_deadline_are_passed_over_not_waited_for(self):
        import time
        fetch = Fetcher({nightly(dig(2)): manifest(sha(2), dig(2))})
        deadline = time.monotonic() + 5
        def digest_of(commit):
            if commit == sha(2):  # the walk reaches the deadline while computing this one
                time.sleep(max(0.0, deadline - time.monotonic()) + 0.05)
            return dig(int(commit, 16))
        chosen, passed = pointer.pick([sha(3), sha(2), sha(1)], digest_of, fetch, deadline=deadline)
        self.assertEqual(chosen["commit"], sha(2))
        self.assertEqual(passed, [{"commit": sha(3), "digest": dig(3), "why": "no notarized build"}])
        self.assertNotIn(pointer.COMMIT_STORE.format(commit=sha(1)), fetch.urls)

    def test_commit_without_digest_is_passed_over(self):
        fetch = Fetcher({nightly(dig(1)): manifest(sha(1), dig(1))})
        chosen, passed = pointer.pick([sha(2), sha(1)], {sha(1): dig(1)}.get, fetch)
        self.assertEqual(chosen["commit"], sha(1))
        self.assertEqual(passed, [{"commit": sha(2), "why": "no digest"}])


class MovesTest(unittest.TestCase):
    def test_first_pick_moves(self):
        self.assertTrue(pointer.moves(None, {"commit": sha(1)}, lambda a, b: False))

    def test_forward_moves_back_and_same_do_not(self):
        previous = {"pick": {"commit": sha(2)}}
        order = [sha(1), sha(2), sha(3)]
        ancestor = lambda a, b: order.index(a) <= order.index(b)
        self.assertTrue(pointer.moves(previous, {"commit": sha(3)}, ancestor))
        self.assertFalse(pointer.moves(previous, {"commit": sha(1)}, ancestor))
        self.assertFalse(pointer.moves(previous, {"commit": sha(2)}, ancestor))
        self.assertFalse(pointer.moves(previous, None, ancestor))


class RowsTest(unittest.TestCase):
    def test_rows_sorted_and_a_retried_run_replaces_its_own_row(self):
        day = [{"at": "2026-12-08T10:00:00Z", "head": sha(1), "run_id": "1"},
               {"at": "2026-12-08T10:05:00Z", "head": sha(2), "run_id": "2"}]
        out = pointer.append_row(day, {"at": "2026-12-08T10:02:00Z", "head": sha(3), "run_id": "3"})
        self.assertEqual([r["head"] for r in out], [sha(1), sha(3), sha(2)])
        again = pointer.append_row(out, {"at": "2026-12-08T10:06:00Z", "head": sha(3), "run_id": "3"})
        self.assertEqual([r["head"] for r in again], [sha(1), sha(2), sha(3)])


class FeedTest(unittest.TestCase):
    REAL = (b'<rss><channel><item><sparkle:version>12301</sparkle:version><enclosure url="https://x/'
            b'cmux-nightly-next-macos-arm64-12301.dmg"/></item><item><sparkle:version>12201</sparkle:version>'
            b'</item></channel></rss>')

    def test_newest_build(self):
        self.assertEqual(pointer.newest_build(self.REAL), 12301)
        self.assertIsNone(pointer.newest_build(None))

    def test_real_signed_item_is_reused_else_a_stub(self):
        chosen = {"commit": sha(1), "built_commit": sha(1), "digest": dig(1), "bundle_sha256": "e" * 64,
                  "store": "nightly", "bundle_name": "cmux-nightly-next-macos-arm64-12301.dmg"}
        self.assertIn(b"<sparkle:version>12301</sparkle:version>", pointer.feed(chosen, self.REAL))
        chosen["bundle_name"] = "cmux-nightly-next-macos-arm64-99901.dmg"
        body = pointer.feed(chosen, self.REAL)
        self.assertIn(f"<cmux:sourceCommit>{sha(1)}</cmux:sourceCommit>".encode(), body)
        self.assertNotIn(b"12301", body)


class StoreTest(unittest.TestCase):
    def test_keys_outside_the_shadow_prefix_are_refused(self):
        store = pointer.Store.__new__(pointer.Store)
        store.endpoint, store.module = "https://r2.example", None
        for key in ("nightly-next/appcast-arm64.xml", "cmux-next-pointer-shadow/../nightly-next/x"):
            with self.assertRaises(ValueError):
                store._request(key, b"", "PUT", {}, "application/json")


if __name__ == "__main__":
    unittest.main()
