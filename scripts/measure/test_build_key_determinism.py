import importlib.util
import json
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).with_name("build-key-determinism.py")
SPEC = importlib.util.spec_from_file_location("build_key_determinism", SCRIPT)
BKD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BKD)


def record(unit="unit", key="key", toolchain="same", incomplete=None):
    parts = {
        "args": ["--crate-name", unit],
        "env": {"CARGO_FEATURES": BKD.sha(b"features")},
        "srcs": {"$ROOT/src.rs": BKD.sha(b"source")},
        "externs": {},
        "cwd": "$ROOT",
        "toolchain": {"identity": toolchain},
    }
    return {
        "capture_schema": BKD.CAPTURE_SCHEMA,
        "unit": unit,
        "key": key,
        "bkey": key,
        "out_paths": [f"$ROOT/{unit}.rlib"],
        "secs": 1.0,
        "comp": {name: BKD.sha(json.dumps(value, sort_keys=True).encode()) for name, value in parts.items()},
        "parts": parts,
        "outs": {f"{unit}.rlib": BKD.sha(b"output")},
        "incomplete": incomplete or [],
    }


class BuildKeyDeterminismTests(unittest.TestCase):
    def test_path_normalization_requires_a_path_boundary(self):
        roots = [("/checkout", "$ROOT")]
        self.assertEqual(BKD.norm("/checkout/src -C /checkout-extra", roots), "$ROOT/src -C /checkout-extra")
        self.assertEqual(BKD.norm_path("/checkout/src.rs", roots), "$ROOT/src.rs")

    def test_load_rejects_empty_and_duplicate_records(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "capture.jsonl"
            path.write_text("\n")
            with self.assertRaises(BKD.CaptureError):
                BKD.load(path)
            row = json.dumps(record())
            path.write_text(row + "\n" + row + "\n")
            with self.assertRaises(BKD.CaptureError):
                BKD.load(path)

    def test_compare_separates_prediction_from_strict_proof(self):
        with tempfile.TemporaryDirectory() as directory:
            a = Path(directory) / "a.jsonl"
            b = Path(directory) / "b.jsonl"
            a.write_text(json.dumps(record()) + "\n")
            b.write_text(json.dumps(record()) + "\n")
            row = BKD.compare(BKD.load(a), BKD.load(b))
            self.assertEqual(row["prediction"]["kind"], "advisory-replay-prediction")
            self.assertTrue(row["proof"]["same_input_proven"])
            b.write_text(json.dumps(record(incomplete=["dep-info-missing"])) + "\n")
            row = BKD.compare(BKD.load(a), BKD.load(b))
            self.assertFalse(row["proof"]["same_input_proven"])
            self.assertFalse(row["proof"]["complete"])

    def test_compare_requires_both_unit_sets(self):
        with tempfile.TemporaryDirectory() as directory:
            a = Path(directory) / "a.jsonl"
            b = Path(directory) / "b.jsonl"
            a.write_text(json.dumps(record(unit="one")) + "\n")
            b.write_text(json.dumps(record(unit="two")) + "\n")
            row = BKD.compare(BKD.load(a), BKD.load(b))
            self.assertFalse(row["proof"]["same_units"])
            self.assertFalse(row["proof"]["no_misses"])


if __name__ == "__main__":
    unittest.main()
