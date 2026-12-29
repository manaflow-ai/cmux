"""swift-mac-fallback-rerun.sh & package-test-lane.sh use full ios_ffi_cache.py single-flight restore, warm build, and store."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts/ci"
FALLBACK_SCRIPT = SCRIPTS / "swift-mac-fallback-rerun.sh"
LANE_SCRIPT = SCRIPTS / "package-test-lane.sh"

FAKE_FFI_CACHE = """#!/usr/bin/env python3
import json
import os
import pathlib
import subprocess
import sys

calls = pathlib.Path(os.environ["FFI_CALLS"])
mode = os.environ["FFI_MODE"]
cmd = sys.argv[1]
with calls.open("a", encoding="utf-8") as fh:
    fh.write(json.dumps({"cmd": cmd, "argv": sys.argv[2:]}) + "\\n")

key = "a" * 64
if cmd == "key":
    pathlib.Path(sys.argv[3]).write_text(json.dumps({"key": key}) + "\\n", encoding="utf-8")
    print(key)
    sys.exit(0)
if cmd == "restore":
    if mode == "hit":
        xcf = pathlib.Path(sys.argv[2]) / "cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework"
        xcf.mkdir(parents=True, exist_ok=True)
        (xcf / "Info.plist").write_text("ok\\n", encoding="utf-8")
        sys.exit(0)
    sys.exit(1)
if cmd == "probe":
    pathlib.Path(sys.argv[3]).write_text(json.dumps({"landed": True}) + "\\n", encoding="utf-8")
    sys.exit(0)
if cmd == "build":
    if mode == "helper_crash":
        sys.exit(5)
    rc_file = pathlib.Path(sys.argv[3])
    res = subprocess.run(sys.argv[4:], cwd=sys.argv[2])
    rc_file.write_text(f"{res.returncode}\\n", encoding="utf-8")
    sys.exit(res.returncode)
if cmd == "store":
    sys.exit(0)
sys.exit(2)
"""


def extract_function(src: str, name: str) -> str:
    start = src.index(f"{name}() {{")
    depth = 0
    for idx in range(start, len(src)):
        ch = src[idx]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return src[start : idx + 1]
    raise AssertionError(f"unterminated function {name}")


class MobileLinkFfiWarmCacheTests(unittest.TestCase):
    def test_both_scripts_wire_restore_inputs_probe_warm_build_and_store(self):
        for path in (FALLBACK_SCRIPT, LANE_SCRIPT):
            src = path.read_text(encoding="utf-8")
            self.assertIn('ios_ffi_cache.py restore "$PWD" "$key" "$work/inputs.json"', src, str(path))
            self.assertIn('ios_ffi_cache.py probe "$work/inputs.json" "$work/tip.json"', src, str(path))
            self.assertIn('ios_ffi_cache.py build "$PWD" "$work/ffi-build.rc" bash cmux-next-ios/rust/scripts/build-xcframework.sh', src, str(path))
            self.assertIn('ios_ffi_cache.py store "$PWD" "$work/inputs.json" "$work/tip.json"', src, str(path))

    def _run_ensure_mobile_link_ffi(self, mode: str, build_rc: int = 0):
        fn = extract_function(LANE_SCRIPT.read_text(encoding="utf-8"), "ensure_mobile_link_ffi")
        with tempfile.TemporaryDirectory(prefix="ffi-warm-lane-") as tmp:
            root = Path(tmp)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "cmux-next-ios/rust/scripts").mkdir(parents=True)
            (root / "scripts/ci/ios_ffi_cache.py").write_text(FAKE_FFI_CACHE, encoding="utf-8")
            build_log = root / "direct-build.log"
            (root / "cmux-next-ios/rust/scripts/build-xcframework.sh").write_text(
                f"""#!/usr/bin/env bash
set -euo pipefail
echo "ran-build" >> "{build_log}"
mkdir -p cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework
printf 'ok\\n' > cmux-next-ios/CmuxMobileKit/Frameworks/CmuxMobileLinkFFI.xcframework/Info.plist
exit {build_rc}
""",
                encoding="utf-8",
            )
            calls = root / "calls.jsonl"
            harness = root / "run.sh"
            harness.write_text(f"#!/usr/bin/env bash\nset -euo pipefail\n{fn}\nensure_mobile_link_ffi\n", encoding="utf-8")
            env = {**os.environ, "FFI_CALLS": str(calls), "FFI_MODE": mode}
            res = subprocess.run(["bash", str(harness)], cwd=root, env=env, text=True, capture_output=True, timeout=20)
            parsed = [json.loads(line) for line in calls.read_text(encoding="utf-8").splitlines()] if calls.exists() else []
            builds = build_log.read_text(encoding="utf-8").splitlines() if build_log.exists() else []
            return res, parsed, builds

    def test_hit_passes_inputs_json_and_skips_build_and_store(self):
        res, calls, builds = self._run_ensure_mobile_link_ffi("hit")
        self.assertEqual(res.returncode, 0, res.stderr)
        cmds = [c["cmd"] for c in calls]
        self.assertEqual(cmds, ["key", "restore"])
        self.assertEqual(len(calls[1]["argv"]), 3)
        self.assertTrue(calls[1]["argv"][2].endswith("/inputs.json"))
        self.assertEqual(builds, [])

    def test_miss_uses_warm_build_probe_and_store(self):
        res, calls, builds = self._run_ensure_mobile_link_ffi("miss")
        self.assertEqual(res.returncode, 0, res.stderr)
        cmds = [c["cmd"] for c in calls]
        self.assertEqual(cmds[0:2], ["key", "restore"])
        self.assertIn("probe", cmds)
        self.assertIn("build", cmds)
        self.assertEqual(cmds[-1], "store")
        self.assertEqual(builds, ["ran-build"])

    def test_helper_crash_falls_back_to_direct_build_and_still_stores(self):
        res, calls, builds = self._run_ensure_mobile_link_ffi("helper_crash")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(builds, ["ran-build"])
        self.assertEqual([c["cmd"] for c in calls][-1], "store")

    def test_build_failure_skips_store_and_fails(self):
        res, calls, _ = self._run_ensure_mobile_link_ffi("miss", build_rc=1)
        self.assertEqual(res.returncode, 1)
        self.assertNotIn("store", [c["cmd"] for c in calls])


if __name__ == "__main__":
    unittest.main()
