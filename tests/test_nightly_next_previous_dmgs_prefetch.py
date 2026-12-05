"""nightly_next_previous_dmgs.py --prefetch: the nearest delta bases onto the Mac while the app builds."""
from __future__ import annotations

import importlib.util
import signal
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("previous_prefetch", ROOT / "scripts/ci/nightly_next_previous_dmgs.py")
previous = importlib.util.module_from_spec(spec)
spec.loader.exec_module(previous)

FEED = b"""<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
<item><sparkle:version>500</sparkle:version><sparkle:deltas>
<enclosure sparkle:deltaFrom="400"/><enclosure sparkle:deltaFrom="300"/></sparkle:deltas></item>
<item><sparkle:version>450</sparkle:version></item>
</channel></rss>"""


class PrefetchTest(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.cache = Path(tmp.name) / "cache"
        self.got: list[str] = []
        original = previous.fetch
        previous.fetch = lambda url, timeout=30: FEED
        self.addCleanup(setattr, previous, "fetch", original)

    def get(self, url: str, destination: Path) -> str:
        self.got.append(url.rsplit("/", 1)[1])
        destination.write_bytes(b"x" * 10)
        return destination.name

    def run_prefetch(self, served=lambda url: 10, below=10**12, keep=4):
        return previous.prefetch("https://feed/appcast-arm64.xml", "https://feed", "p", "arm64", below, 3,
                                 self.cache, keep, served=served, get=self.get)

    def test_it_downloads_the_three_nearest_into_the_cache(self) -> None:
        self.run_prefetch()
        self.assertEqual(sorted(self.got), ["p-arm64-400.dmg", "p-arm64-450.dmg", "p-arm64-500.dmg"])
        self.assertEqual(sorted(p.name for p in self.cache.iterdir()),
                         ["p-arm64-400.dmg", "p-arm64-450.dmg", "p-arm64-500.dmg"])

    def test_a_kept_copy_at_the_served_size_is_not_downloaded_again(self) -> None:
        self.cache.mkdir()
        (self.cache / "p-arm64-500.dmg").write_bytes(b"x" * 10)
        (self.cache / "p-arm64-450.dmg").write_bytes(b"x" * 3)  # R2 serves 10: dropped and downloaded
        self.run_prefetch()
        self.assertEqual(sorted(self.got), ["p-arm64-400.dmg", "p-arm64-450.dmg"])
        self.assertEqual((self.cache / "p-arm64-450.dmg").stat().st_size, 10)

    def test_only_builds_below_this_one_and_the_cache_stays_bounded(self) -> None:
        self.cache.mkdir()
        for old in (100, 200, 250):
            (self.cache / f"p-arm64-{old}.dmg").write_bytes(b"x")
        self.run_prefetch(below=480, keep=4)
        self.assertEqual(sorted(self.got), ["p-arm64-300.dmg", "p-arm64-400.dmg", "p-arm64-450.dmg"])
        self.assertEqual(sorted(p.name for p in self.cache.iterdir()),
                         ["p-arm64-250.dmg", "p-arm64-300.dmg", "p-arm64-400.dmg", "p-arm64-450.dmg"])

    def test_a_failed_download_is_a_warning(self) -> None:
        def fail(url: str, destination: Path) -> str:
            raise RuntimeError("stalled")
        lines = previous.prefetch("u", "https://feed", "p", "arm64", 10**12, 3, self.cache, 4,
                                  served=lambda url: 10, get=fail)
        self.assertEqual(sum(line.startswith("::warning::") for line in lines), 3)

    def test_main_never_fails_the_build(self) -> None:
        self.addCleanup(signal.signal, signal.SIGTERM, signal.getsignal(signal.SIGTERM))
        previous.fetch = lambda url, timeout=30: (_ for _ in ()).throw(OSError("offline"))
        self.assertEqual(previous.main(["--prefetch", "--feed-url", "u", "--base", "b", "--prefix", "p",
                                        "--variant", "arm64", "--cache-dir", str(self.cache)]), 0)


if __name__ == "__main__":
    unittest.main()
