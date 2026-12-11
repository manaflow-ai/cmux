import importlib.util
import json
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).with_name("build-key-determinism.py")
SPEC = importlib.util.spec_from_file_location("build_key_determinism", SCRIPT)
BKD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BKD)


def record(unit="unit", key=None, toolchain="same", incomplete=None):
    receipt = {
        "schema": BKD.CAPTURE_SCHEMA,
        "target": "host",
        "compiler": {"identity": {"path": "$SYSROOT/bin/rustc", "sha": "compiler"}, "version": "rustc", "version_sha": "version"},
        "toolchain": {"rustup_toolchain": "toolchain"},
        "sysroot": {"path": "$SYSROOT", "path_sha": "sysroot"},
        "sdk": {"path": None, "path_sha": None, "version": None},
        "linker": {"value": None, "sha": None, "env": {}},
        "wrapper": {"path": "$WRAPPER", "sha": "wrapper"},
        "cache": {},
    }
    receipt["compiler"]["identity"]["sha"] = toolchain
    parts = {
        "args": ["--crate-name", unit],
        "env": {"CARGO_FEATURES": BKD.sha(b"features")},
        "srcs": {"$ROOT/src.rs": BKD.sha(b"source")},
        "externs": {},
        "cwd": "$ROOT",
        "toolchain": receipt,
    }
    raw_key = BKD.sha(json.dumps(parts, sort_keys=True).encode())
    return {
        "capture_schema": BKD.CAPTURE_SCHEMA,
        "unit": unit,
        "key": key or raw_key,
        "bkey": key or raw_key,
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

    def test_compare_allows_per_unit_linker_identities(self):
        with tempfile.TemporaryDirectory() as directory:
            a = Path(directory) / "a.jsonl"
            b = Path(directory) / "b.jsonl"
            rows_a = [record(unit="library"), record(unit="binary")]
            rows_b = [record(unit="library"), record(unit="binary")]
            rows_a[1]["parts"]["toolchain"]["linker"] = {"value": "$SYSROOT/bin/cc", "sha": "cc", "env": {}}
            rows_b[1]["parts"]["toolchain"]["linker"] = {"value": "$SYSROOT/bin/cc", "sha": "cc", "env": {}}
            for row in (rows_a[1], rows_b[1]):
                row["comp"] = {name: BKD.sha(json.dumps(value, sort_keys=True).encode()) for name, value in row["parts"].items()}
                row["key"] = row["bkey"] = BKD.sha(json.dumps(row["parts"], sort_keys=True).encode())
            a.write_text("\n".join(json.dumps(row) for row in rows_a) + "\n")
            b.write_text("\n".join(json.dumps(row) for row in rows_b) + "\n")
            row = BKD.compare(BKD.load(a), BKD.load(b))
            self.assertTrue(row["proof"]["metadata_consistent"])
            self.assertTrue(row["proof"]["same_input_proven"])

    def test_load_rejects_partial_toolchain_receipt(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "capture.jsonl"
            row = record()
            row["parts"]["toolchain"] = {"schema": BKD.CAPTURE_SCHEMA}
            path.write_text(json.dumps(row) + "\n")
            with self.assertRaises(BKD.CaptureError):
                BKD.load(path)

    def test_toolchain_receipt_keeps_linker_environment_identity(self):
        receipt = BKD.toolchain_receipt(
            [("/checkout", "$ROOT")], "/checkout/wrapper", {"CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER": "/checkout/cc"}
        )
        self.assertEqual(
            receipt["linker"]["env"]["CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER"],
            BKD.sha(b"$ROOT/cc"),
        )


if __name__ == "__main__":
    unittest.main()
