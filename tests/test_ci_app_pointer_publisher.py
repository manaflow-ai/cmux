#!/usr/bin/env python3
"""scripts/ci/app_pointer_publisher.py: the pick, the never-back rule and the day rows (RFD 0217 parts 5-6)."""
import importlib.util
import json
import sys
import threading
import unittest
from pathlib import Path
from unittest import mock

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

    def test_commit_without_digest_is_passed_over(self):
        fetch = Fetcher({nightly(dig(1)): manifest(sha(1), dig(1))})
        chosen, passed = pointer.pick([sha(2), sha(1)], {sha(1): dig(1)}.get, fetch)
        self.assertEqual(chosen["commit"], sha(1))
        self.assertEqual(passed, [{"commit": sha(2), "why": "no digest"}])

    def test_phase1_head_hit_skips_all_phase2_commit_store_reads(self):
        commits = [sha(3), sha(2), sha(1)]
        digests = {sha(3): dig(3), sha(2): dig(2), sha(1): dig(1)}
        fetch = Fetcher({nightly(dig(3)): manifest(sha(3), dig(3))})
        chosen, passed = pointer.pick(commits, digests.get, fetch)
        self.assertEqual(chosen["commit"], sha(3))
        self.assertEqual(passed, [])
        commit_reads = [u for u in fetch.urls if "/builds/commit/" in u]
        self.assertEqual(commit_reads, [])

    def test_phase2_still_checks_older_commit_matching_newer_unbuilt_digest(self):
        commits = [sha(4), sha(3), sha(2)]
        # sha(4) shares dig(2) with older sha(2); sha(3) has a Phase-1 manifest, sha(2) has a Phase-2 build.
        digests = {sha(4): dig(2), sha(3): dig(3), sha(2): dig(2)}
        built2 = json.dumps({"commit": sha(2), "bundle_sha256": "f" * 64, "notarized": True}).encode()
        fetch = Fetcher({
            nightly(dig(3)): manifest(sha(3), dig(3)),
            pointer.COMMIT_STORE.format(commit=sha(2)): built2,
        })
        chosen, passed = pointer.pick(commits, digests.get, fetch)
        self.assertEqual((chosen["commit"], chosen["built_commit"], chosen["store"]), (sha(4), sha(2), "commit"))
        self.assertEqual(passed, [])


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



class FetchTest(unittest.TestCase):
    def test_prefetch_reads_each_url_once_and_answers_from_it(self):
        fetcher = Fetcher({"a": b"1"})
        fetch = pointer.prefetch(["a", "b", "a"], fetcher, workers=4)
        self.assertEqual((fetch("a"), fetch("b")), (b"1", None))
        self.assertEqual(sorted(fetcher.urls), ["a", "b"])

    def test_store_urls_cover_every_read_pick_makes(self):
        commits = [sha(3), sha(2), sha(1)]
        digests = {sha(3): dig(9), sha(2): dig(9), sha(1): None}
        fetcher = Fetcher({})
        pointer.pick(commits, digests.get, fetcher)
        self.assertTrue(set(fetcher.urls) <= set(pointer.store_urls(commits, digests)))

    def test_a_timeout_is_tried_again_and_a_404_is_none(self):
        calls = []

        def answer(request, timeout, raise_errors):
            calls.append(request.full_url)
            if len(calls) == 1:
                raise pointer.deadline_http.RequestTimeout("slow")
            if len(calls) == 2:
                return 200, b"ok"
            raise pointer.urllib.error.HTTPError(request.full_url, 404, "nf", {}, None)

        real = pointer.deadline_http.request
        pointer.deadline_http.request = answer
        try:
            self.assertEqual(pointer.http_get("https://x.test/u"), b"ok")
            self.assertIsNone(pointer.http_get("https://x.test/u"))
        finally:
            pointer.deadline_http.request = real
        self.assertEqual(len(calls), 3)


class Wave159AppPointerPerfTest(unittest.TestCase):
    def test_http_get_uses_keepalive_pool_and_respects_monkeypatch(self):
        with mock.patch.object(pointer._HTTP_POOL, "request", return_value=(200, b"pooled", {})) as pooled:
            self.assertEqual(pointer.http_get("https://files.cmux.com/x"), b"pooled")
        pooled.assert_called_once()

        with mock.patch.object(pointer.deadline_http, "request", return_value=(200, b"patched", {})) as patched, \
                mock.patch.object(pointer._HTTP_POOL, "request", side_effect=AssertionError("should honor monkeypatch")):
            self.assertEqual(pointer.http_get("https://files.cmux.com/x"), b"patched")
        patched.assert_called_once()

    def test_run_overlaps_row_day_and_commit_manifest_r2_writes_concurrently(self):
        barrier = threading.Barrier(3, timeout=5)
        puts: list[str] = []
        lock = threading.Lock()
        chosen = {
            "commit": sha(2), "behind": 0, "digest": dig(2), "store": "commit",
            "built_commit": sha(2), "bundle_sha256": "e" * 64, "bundle_name": "cmux.dmg",
            "identity": "id", "notarization_submission_id": "sub", "built_at": "2026-12-30T00:00:00Z",
            "reused_build": False,
        }

        class FakeStore:
            def __init__(self, _env):
                pass

            def get(self, _key):
                return b"[]", "etag-1"

            def put(self, key, _body, _ctype, **_kw):
                if key.endswith((f"rows/{sha(2)}.json", f"builds/app/{dig(2)}/manifest.json")) or "/days/" in key:
                    barrier.wait()
                with lock:
                    puts.append(key)
                return True

        with mock.patch.object(pointer, "git", return_value=sha(2) + "\n"), \
                mock.patch.object(pointer, "first_parent", return_value=[sha(2)]), \
                mock.patch.object(pointer, "digests_for_commits", return_value={sha(2): dig(2)}), \
                mock.patch.object(pointer, "pick", return_value=(chosen, [])), \
                mock.patch.object(pointer, "http_get", return_value=None), \
                mock.patch.object(pointer, "is_ancestor", return_value=True), \
                mock.patch.object(pointer, "Store", FakeStore), \
                mock.patch.object(pointer, "log"):
            row = pointer.run({"R2_ENDPOINT": "https://r2.example.invalid"}, dry_run=False)
        self.assertTrue(row["moved"])
        self.assertIn(f"{pointer.PREFIX}rows/{sha(2)}.json", puts)
        self.assertIn(f"{pointer.PREFIX}builds/app/{dig(2)}/manifest.json", puts)
        self.assertTrue(any("/days/" in k for k in puts), puts)
        self.assertEqual(puts[-2:], [f"{pointer.PREFIX}{pointer.FEED_NAME}", f"{pointer.PREFIX}latest.json"])


if __name__ == "__main__":
    unittest.main()
