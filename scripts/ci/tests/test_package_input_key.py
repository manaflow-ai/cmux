"""Compare indexed Swift package keys with the original path-union formula."""
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import package_input_key as keys
import select_package_tests as selector


def reference(root, names, entries, extras):
    dirs = keys.package_dirs(root)
    prefixes = {n: keys.input_prefixes(root, n, dirs) for n in dirs}
    known = set().union(*prefixes.values())
    shared = sorted(
        (p, v) for p, v in entries.items()
        if any(selector.under(p, g.rstrip("/") + "/") for g in keys.GLOBAL_INPUTS)
        or not (p.startswith("Packages/") or any(selector.under(p, k) for k in known)
                or p.startswith(keys.UNRELATED_PREFIXES) or p.endswith(keys.UNRELATED_SUFFIXES))
    )
    common = keys.digest(keys.VERSION, sorted(extras), shared)
    return {n: keys.digest(common, n, sorted(
        (p, v) for p, v in entries.items() if any(selector.under(p, k) for k in prefixes[n])
    )) for n in names}


class PackageIndex(unittest.TestCase):
    def test_equivalent_across_selections_and_edits(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            for name, paths in {"A": ["../B", "../../../vendor", "../../../vendor/sub"],
                                "B": ["../A", "../../../ghostty"],
                                "C": ["../../../other"]}.items():
                folder = root / "Packages/macOS" / name
                folder.mkdir(parents=True)
                (folder / "Package.swift").write_text(" ".join(f'.package(path: "{p}")' for p in paths))
            paths = ["vendor/sub/source", "vendor/sub/a.md", "vendor2/main", "ghostty", "other/a",
                     "Packages/macOS/A/A.swift", "Packages/macOS/C/C.swift", "Packages/X",
                     "scripts/ci/package_input_key.py", "docs/note.md", "π/unknown"]
            extras = ["swift=6.4", "arch=arm64"]
            for edit in [None, *paths]:
                entries = {p: ("new" if p == edit else "base") for p in paths}
                for names in (["A", "B", "C"], ["B"], ["C"], []):
                    with patch.object(keys, "tree_entries", return_value=entries):
                        self.assertEqual(keys.package_keys(root, names, extras),
                                         reference(root, names, entries, extras), (edit, names))


if __name__ == "__main__":
    unittest.main()
