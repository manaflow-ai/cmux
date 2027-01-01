"""RC5 reused both Mac slices from RC4's repaired universal supplement."""
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from test_rc_tui_reuse import _make_prefix_manifests, rc_tui_reuse as rc

RC4 = "9c51af4c9e126eeb6a215860b19db9dfa0180f7f"
RC5 = "e177736817b563d96c31b1abbbaea68df956332e"
TREE = "57966ccfbcb0f8bae25e16679a094e51ccbbea50"
ARM = "cmux-tui-aarch64-apple-darwin"
INTEL = "cmux-tui-x86_64-apple-darwin"
# Publisher jobs 153511712102 and 153582070785 printed these same two digests.
BINS = {
    ARM: "4f7e468330d3834fd9ea3a052a5c340281e004a76a032c8ad0d6bff17206da5f",
    INTEL: "840d7f158197c27c18cffda57f75f60f78bd0746a25e9ae954da38b83b15766e",
}


class Provenance(unittest.TestCase):
    def test_rc5_cannot_infer_producers_from_repaired_universal(self):
        name = "manifest-universal.json"
        store = _make_prefix_manifests(RC4, rc.ALL_TARGETS, manifest_name=name)
        donor = store[f"{rc.BASE_URL}/cmux-tui/{RC4}/{name}"]
        donor["binaries"].update(BINS)
        store[f"{rc.BASE_URL}/cmux-tui/tree/{TREE}/universal.json"] = {
            "key": TREE, "commit": RC4, "manifest": name,
        }

        def mode():
            return rc.inspect_rc_reuse(tree_key=TREE, sha=RC5, tree_ready=True,
                                       fetch_json=lambda url: store.get(url.split("?")[0]))["rc_build_mode"]

        self.assertEqual(mode(), "full")
        donor["producerTreeKey"] = TREE
        donor["producerByBinary"] = {ARM: "a" * 40, INTEL: RC4}
        self.assertEqual(mode(), "reuse-universal")

    def test_common_producer_survives_the_second_publication(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            producer = "a" * 40
            bins = {}
            for name in BINS:
                data = (name + producer).encode()
                (root / name).write_bytes(data)
                bins[name] = hashlib.sha256(data).hexdigest()
            donor = {"commit": RC4, "sourceCommit": RC4, "binaries": bins,
                     "producerTreeKey": TREE, "producerByBinary": dict.fromkeys(bins, producer)}
            for prefix in ("base", "x86"):
                (root / f"{prefix}-cmux-tui-manifest.json").write_text(json.dumps(donor))
            out = root / "manifest.json"
            out.write_text(json.dumps({"commit": RC5, "sourceCommit": RC5, "binaries": bins}))
            rc.record_producers(out, TREE, root, "base:" + RC4, "x86:" + RC4)
            published = json.loads(out.read_text())
            self.assertEqual(published["adoptedFrom"], {"commit": producer, "treeKey": TREE})
            self.assertEqual(published["sourceCommit"], RC5)
            self.assertEqual(published["binaries"], bins)

    def test_repair_and_republish_mixed_slices(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "repair").mkdir()
            producers = {ARM: "a" * 40, INTEL: RC4}
            digests = {}
            for name, commit in producers.items():
                (root / name).write_text(commit)
                digests[name] = hashlib.sha256(commit.encode()).hexdigest()
            base = {"commit": RC4, "sourceCommit": RC4, "binaries": {ARM: digests[ARM]},
                    "adoptedFrom": {"commit": producers[ARM], "treeKey": TREE}}
            (root / "repair/base-cmux-tui-manifest.json").write_text(json.dumps(base))
            out = root / "manifest-universal.json"
            out.write_text(json.dumps({"commit": RC4, "sourceCommit": RC4, "binaries": digests}))
            rc.record_producers(out, TREE, root, "repair/base:" + RC4, "")
            for prefix in ("base", "x86"):
                (root / f"{prefix}-cmux-tui-manifest.json").write_bytes(out.read_bytes())
            out.write_text(json.dumps({"commit": RC5, "sourceCommit": RC5, "binaries": digests}))
            rc.record_producers(out, TREE, root, "base:" + RC4, "x86:" + RC4)
            published = json.loads(out.read_text())
            self.assertEqual(published["producerByBinary"], producers)
            self.assertNotIn("adoptedFrom", published)
            self.assertEqual(published["commit"], RC5)
            (root / "base-cmux-tui-manifest.json").write_text(json.dumps({
                "commit": RC4, "sourceCommit": RC4, "binaries": digests}))
            with self.assertRaisesRegex(ValueError, "lacks the verified producer"):
                rc.record_producers(out, TREE, root, "base:" + RC4, "x86:" + RC4)

    def test_preserve_each_verified_slice_across_republication(self):
        source = {"commit": RC4, "sourceCommit": RC4, "binaries": BINS,
                  "adoptedFrom": {"commit": "a" * 40, "treeKey": TREE}}
        self.assertEqual(rc.slice_producer(source, RC4, TREE, ARM, BINS[ARM]), "a" * 40)
        del source["adoptedFrom"]
        source["producerTreeKey"] = TREE
        source["producerByBinary"] = {ARM: "a" * 40, INTEL: RC4}
        for binary in BINS:
            self.assertEqual(rc.slice_producer(source, RC4, TREE, binary, BINS[binary]),
                             source["producerByBinary"][binary])
        for invalid in ({"sourceCommit": RC5}, {"binaries": {ARM: BINS[INTEL]}},
                        {"producerByBinary": {}}, {"producerByBinary": {ARM: "short"}},
                        {"adoptedFrom": {"commit": RC4, "treeKey": "b" * 40}}):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                rc.slice_producer({**source, **invalid}, RC4, TREE, ARM, BINS[ARM])


if __name__ == "__main__":
    unittest.main()
