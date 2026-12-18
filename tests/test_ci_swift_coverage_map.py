import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import swift_coverage_map as s  # noqa: E402

P = "Packages/Shared/Foo"


def llvm(*files):
    return {"data": [{"files": [{"filename": f"/Users/r/{f}", "summary": {"lines": {"covered": n}}} for f, n in files]}]}


class SwiftCoverageMap(unittest.TestCase):
    def cmap(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            (d / f"{P.replace('/', '::')}__AlphaTests.json").write_text(json.dumps(llvm((f"{P}/Sources/Foo/A.swift", 3), (f"{P}/Sources/Foo/B.swift", 0), (f"{P}/Tests/FooTests/AlphaTests.swift", 5))))
            (d / f"{P.replace('/', '::')}__BetaTests.json").write_text(json.dumps(llvm((f"{P}/Sources/Foo/B.swift", 2))))
            return s.ingest(d)

    def test_ingest_drops_uncovered_and_test_files(self):
        c = self.cmap()["classes"]
        self.assertEqual(c[f"{P}::AlphaTests"], [f"{P}/Sources/Foo/A.swift"])
        self.assertEqual(c[f"{P}::BetaTests"], [f"{P}/Sources/Foo/B.swift"])

    def test_select(self):
        m = self.cmap()
        r = s.select(m, [f"{P}/Sources/Foo/B.swift"])
        self.assertEqual(r["classes"], [f"{P}::BetaTests"])
        self.assertEqual(r["only_testing"], ["-only-testing:FooTests/BetaTests"])
        r = s.select(m, [f"{P}/Sources/Foo/New.swift", "README.md"])
        self.assertEqual(r["classes"], [])
        self.assertEqual(r["unmapped"], [f"{P}/Sources/Foo/New.swift"])
        self.assertEqual(len(s.select(m, [f"{P}/Package.swift"])["classes"]), 2)

    def test_report_misses(self):
        m = self.cmap()
        out = s.report(s.select(m, [f"{P}/Sources/Foo/B.swift"]), [f"{P}::AlphaTests"], 1)
        self.assertIn("| test classes selected | 1 of 2 |", out)
        self.assertIn("| failed and not selected (misses) | 1 |", out)


if __name__ == "__main__":
    unittest.main()
