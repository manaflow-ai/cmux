#!/usr/bin/env python3
"""Tests for parallel offscreen scene & gallery sharding in scripts/ci/ui-shell-shoot.sh."""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import json
import os
import shutil
import stat
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "ui-shell-shoot.sh"


def write_exec(path: Path, body: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class UiShellShootParallelTest(unittest.TestCase):
    def make_fixture(self, tmp: Path, sleep_s: float = 0.25, *, wait_for_concurrency: bool = False) -> tuple[Path, Path, Path, Path]:
        repo = tmp / "repo"
        script_dst = repo / "scripts" / "ci" / "ui-shell-shoot.sh"
        script_dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(SCRIPT, script_dst)

        (repo / "Prototypes" / "UiLayerHost").mkdir(parents=True, exist_ok=True)
        (repo / "Prototypes" / "UiLayerHost" / "Package.swift").write_text(
            '.executable(name: "cmux-ui-layer", targets: ["UiLayerHost"])\n'
            '.executableTarget(name: "UiLayerHost", dependencies: ["UiShellShootKit"], path: "Sources/UiLayerHost")\n',
            encoding="utf-8",
        )

        scene_map = {
            "cmux-ui-layer": {"scenes": ["tabs", "sidebar"]},
            "cmux-ui-home": {"scenes": ["home-a", "home-b"]},
            "cmux-ui-gallery": {"scenes": ["tabs", "sidebar", "home-a", "home-b", "g5", "g6", "g7", "g8"]},
        }
        write_exec(
            repo / "scripts" / "cmux-next" / "check-ui-shell-scenes.py",
            f"""#!/usr/bin/env python3
import json, os, sys
MAP = {json.dumps(scene_map)}
with open("{tmp / 'scene-calls.jsonl'}", "a", encoding="utf-8") as log:
    log.write(json.dumps(sys.argv[1:]) + "\\n")
mode = os.environ.get("STUB_SCENE_CATALOG_MODE", "")
if mode == "ambiguous":
    MAP["cmux-ui-home"]["scenes"].append("tabs")
if "--json" in sys.argv:
    if mode == "legacy":
        sys.exit(2)
    if mode == "malformed":
        print("invalid")
        sys.exit(0)
    print(json.dumps(MAP, sort_keys=True))
    sys.exit(0)
if "--product-for" in sys.argv:
    sc = sys.argv[sys.argv.index("--product-for") + 1]
    for prod, meta in MAP.items():
        if prod != "cmux-ui-gallery" and sc in meta["scenes"]:
            print(prod)
            sys.exit(0)
    sys.exit(1)
""",
        )

        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        built_bin = tmp / "built-bin"
        built_bin.mkdir()
        homes_log = tmp / "homes.log"
        active_dir = tmp / "active"
        active_dir.mkdir()
        peak_log = tmp / "peak.log"

        write_exec(
            bin_dir / "swift",
            f"""#!/usr/bin/env bash
if [[ " $* " == *" --show-bin-path "* ]]; then
  echo "{built_bin}"
  exit 0
fi
exit 0
""",
        )

        wait_block = f"""active_path = Path("{active_dir}")
marker = active_path / f"p-{{os.getpid()}}"
done_flag = active_path / "peak_reached"
marker.write_text("1", encoding="utf-8")
peak = 1
deadline = time.monotonic() + 2.0
while time.monotonic() < deadline:
    n = sum(1 for p in active_path.iterdir() if p.name.startswith("p-"))
    if n > peak:
        peak = n
    if peak >= 2:
        done_flag.write_text("1", encoding="utf-8")
        break
    if done_flag.exists():
        break
    time.sleep(0.01)
with open("{peak_log}", "a", encoding="utf-8") as fh:
    fh.write(f"{{peak}}\\n")
""" if wait_for_concurrency else ""
        unlink_block = """try:
    marker.unlink()
except FileNotFoundError:
    pass
""" if wait_for_concurrency else ""
        host_body = f"""#!/usr/bin/env python3
import json, os, sys, time
from pathlib import Path
args = sys.argv[1:]
if "--tour" in args:
    sys.exit(0)
out = Path(args[args.index("--shoot") + 1])
out.mkdir(parents=True, exist_ok=True)
scenes = args[args.index("--scene") + 1].split(",") if "--scene" in args else ["default"]
appear = args[args.index("--appearance") + 1].split(",") if "--appearance" in args else ["dark"]
with open("{homes_log}", "a", encoding="utf-8") as fh:
    fh.write(os.environ.get("HOME", "") + "\\n")
{wait_block}shots = []
for sc in scenes:
    files = []
    for ap in appear:
        name = f"{{sc}}-{{ap}}.png"
        (out / name).write_bytes(b"\\x89PNG\\r\\n\\x1a\\n" + name.encode())
        files.append(name)
    shots.append({{"scene": sc, "files": files, "ms": 25.0}})
(out / "receipt.json").write_text(json.dumps({{"shots": shots, "totalMs": sum(s["ms"] for s in shots)}}), encoding="utf-8")
(out / "gallery.json").write_text(json.dumps({{"states": shots, "totalMs": sum(s["ms"] for s in shots)}}), encoding="utf-8")
{unlink_block}"""
        for prod in ("cmux-ui-layer", "cmux-ui-home", "cmux-ui-gallery"):
            write_exec(built_bin / prod, host_body)

        return script_dst, bin_dir, homes_log, peak_log

    def test_parses_under_bash(self):
        subprocess.run(["bash", "-n", str(SCRIPT)], check=True, stdin=subprocess.DEVNULL, timeout=300)

    def test_scene_plan_keeps_legacy_and_ambiguous_catalog_lookup(self):
        cases = (
            ("legacy", [["--json"], ["--product-for", "tabs"], ["--product-for", "home-a"]]),
            ("malformed", [["--json"], ["--product-for", "tabs"], ["--product-for", "home-a"]]),
            ("ambiguous", [["--json"], ["--product-for", "tabs"]]),
        )

        with ExitStack() as stack:
            prepared = []
            for mode, expected in cases:
                tmp = Path(stack.enter_context(tempfile.TemporaryDirectory()))
                script, bin_dir, _, _ = self.make_fixture(tmp)
                prepared.append((mode, expected, tmp, script, bin_dir))

            def run_one(item):
                mode, expected, tmp, script, bin_dir = item
                out_dir = tmp / "out"
                env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "CMUX_CI_STEP_KEY": "",
                       "STUB_SCENE_CATALOG_MODE": mode}
                subprocess.run(
                    ["bash", str(script), "--scene", "tabs,home-a", "--out", str(out_dir), "--jobs", "2"],
                    env=env, capture_output=True, text=True, check=True, timeout=60, stdin=subprocess.DEVNULL,
                )
                calls = [json.loads(line) for line in (tmp / "scene-calls.jsonl").read_text().splitlines()]
                receipt = json.loads((out_dir / "receipt.json").read_text())
                return mode, expected, calls, receipt

            with ThreadPoolExecutor(max_workers=len(prepared)) as pool:
                outcomes = list(pool.map(run_one, prepared))
        for mode, expected, calls, receipt in outcomes:
            with self.subTest(mode=mode):
                self.assertEqual(calls, expected)
                self.assertEqual([shot["product"] for shot in receipt["shots"]], ["cmux-ui-layer", "cmux-ui-home"])
                self.assertEqual(receipt["files"], ["tabs-dark.png", "home-a-dark.png"])

    def test_parallel_multi_scene_shoot_isolates_homes_and_merges_receipt(self):
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            script, bin_dir, homes_log, peak_log = self.make_fixture(tmp, wait_for_concurrency=True)
            out_dir = tmp / "out"
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "CMUX_CI_STEP_KEY": ""}
            proc = subprocess.run(
                ["bash", str(script), "--scene", "tabs,sidebar,home-a,home-b", "--appearance", "light,dark",
                 "--out", str(out_dir), "--jobs", "4"],
                env=env, capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL, timeout=300)
            peaks = [int(x) for x in peak_log.read_text(encoding="utf-8").splitlines() if x.strip()]
            self.assertGreaterEqual(max(peaks), 2, f"expected concurrent scene workers, peaks={peaks}")
            receipt = json.loads((out_dir / "receipt.json").read_text(encoding="utf-8"))
            self.assertEqual(receipt["scenes"], ["tabs", "sidebar", "home-a", "home-b"])
            self.assertEqual(receipt["jobs"], 4)
            self.assertEqual(len(receipt["files"]), 8)
            for name in receipt["files"]:
                self.assertTrue((out_dir / name).is_file(), name)
            homes = [h for h in homes_log.read_text(encoding="utf-8").splitlines() if h]
            self.assertEqual(len(homes), 4)
            self.assertEqual(len(set(homes)), 4, f"workers shared HOME: {homes}")
            self.assertTrue(all(h != os.environ.get("HOME") for h in homes))
            self.assertIn("ui-shell-shoot:", proc.stdout)
            calls = [json.loads(line) for line in (tmp / "scene-calls.jsonl").read_text().splitlines()]
            self.assertEqual(calls, [["--json"]])

    def test_explicit_scene_requires_receipt_and_declared_files(self):
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            script, bin_dir, _, _ = self.make_fixture(tmp)
            write_exec(tmp / "built-bin" / "cmux-ui-layer", """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
out = Path(sys.argv[sys.argv.index("--shoot") + 1])
mode = os.environ["STUB_RESULT"]
if mode == "no-receipt":
    sys.exit(0)
files = [] if mode == "empty" else ["tabs-dark.png"]
if mode == "partial":
    files.append("missing.png")
if files:
    (out / files[0]).write_bytes(b"fixture")
(out / "receipt.json").write_text(json.dumps({
    "shots": [{"scene": "tabs", "files": files}], "totalMs": 1
}))
""")
            modes = ("ok", "no-receipt", "empty", "partial")

            def run_mode(mode: str):
                out_dir = tmp / ("case-" + mode) / "out"
                out_dir.parent.mkdir(parents=True, exist_ok=True)
                env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}",
                       "CMUX_CI_STEP_KEY": "", "STUB_RESULT": mode}
                proc = subprocess.run(
                    ["bash", str(script), "--scene", "tabs", "--out", str(out_dir), "--jobs", "1"],
                    env=env, capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL,
                )
                receipt = json.loads((out_dir / "receipt.json").read_text(encoding="utf-8"))
                return mode, out_dir, proc, receipt

            with ThreadPoolExecutor(max_workers=len(modes)) as pool:
                outcomes = list(pool.map(run_mode, modes))
            for mode, out_dir, proc, receipt in outcomes:
                with self.subTest(mode=mode):
                    self.assertEqual(proc.returncode, 0 if mode == "ok" else 1, proc.stderr)
                    if mode in ("ok", "partial"):
                        self.assertEqual(receipt["files"], ["tabs-dark.png"])
                        self.assertTrue((out_dir / "tabs-dark.png").is_file())
                    else:
                        self.assertEqual(receipt["files"], [])
                    if mode == "ok":
                        self.assertNotIn("errors", receipt)
                    else:
                        self.assertTrue(receipt["errors"])
                    if mode == "partial":
                        self.assertEqual(receipt["shots"][0]["missing_files"], ["missing.png"])

    def test_opt_in_batching_preserves_scene_receipts_and_parallel_slots(self):
        requested = ["tabs", "sidebar", "home-a", "home-b"]
        cases = (("1", 4), ("2", 2), ("8", 2))

        with ExitStack() as stack:
            prepared = []
            for batch_size, expected_invocations in cases:
                tmp = Path(stack.enter_context(tempfile.TemporaryDirectory()))
                script, bin_dir, homes_log, _ = self.make_fixture(tmp)
                prepared.append((batch_size, expected_invocations, tmp, script, bin_dir, homes_log))

            def run_batch(item):
                batch_size, expected_invocations, tmp, script, bin_dir, homes_log = item
                out_dir = tmp / "out"
                env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}",
                       "CMUX_CI_STEP_KEY": "", "CMUX_UI_SHOOT_BATCH_SIZE": batch_size}
                subprocess.run(
                    ["bash", str(script), "--scene", ",".join(requested), "--appearance", "light,dark",
                     "--out", str(out_dir), "--jobs", "2"],
                    env=env, capture_output=True, text=True, check=True, timeout=60, stdin=subprocess.DEVNULL,
                )
                receipt = json.loads((out_dir / "receipt.json").read_text(encoding="utf-8"))
                home_count = len(set(homes_log.read_text().splitlines()))
                img_map = {name: (out_dir / name).read_bytes() for name in receipt["files"]}
                return batch_size, expected_invocations, receipt, home_count, img_map

            with ThreadPoolExecutor(max_workers=len(prepared)) as pool:
                outcomes = list(pool.map(run_batch, prepared))
        receipts = []
        images = []
        for batch_size, expected_invocations, receipt, home_count, img_map in outcomes:
            with self.subTest(batch_size=batch_size):
                self.assertEqual(receipt["scenes"], requested)
                self.assertEqual(receipt["jobs"], 2)
                self.assertEqual(receipt["renderer_invocations"], expected_invocations)
                self.assertEqual(home_count, expected_invocations)
                self.assertEqual([shot["scene"] for shot in receipt["shots"]], requested)
                receipts.append((receipt["files"], receipt["shots"]))
                images.append(img_map)
        self.assertEqual(receipts, [receipts[0]] * len(receipts))
        self.assertEqual(images, [images[0]] * len(images))

    def test_batched_renderer_success_requires_every_requested_scene(self):
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            script, bin_dir, _, _ = self.make_fixture(tmp)
            write_exec(tmp / "built-bin" / "cmux-ui-layer", """#!/usr/bin/env python3
import json, sys
from pathlib import Path
out = Path(sys.argv[sys.argv.index("--shoot") + 1])
scene = sys.argv[sys.argv.index("--scene") + 1].split(",")[0]
name = scene + "-dark.png"
(out / name).write_bytes(b"fixture")
(out / "receipt.json").write_text(json.dumps({
    "shots": [{"scene": scene, "files": [name]}], "totalMs": 1
}))
""")
            out_dir = tmp / "out"
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}",
                   "CMUX_CI_STEP_KEY": "", "CMUX_UI_SHOOT_BATCH_SIZE": "2"}
            proc = subprocess.run(
                ["bash", str(script), "--scene", "tabs,sidebar,home-a,home-b", "--appearance", "dark",
                 "--out", str(out_dir), "--jobs", "2"],
                env=env, capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL,
            )
            self.assertEqual(proc.returncode, 1, proc.stderr)
            self.assertIn("missing scene images: sidebar", proc.stderr)
            receipt = json.loads((out_dir / "receipt.json").read_text(encoding="utf-8"))
            self.assertEqual(receipt["renderer_invocations"], 2)
            self.assertEqual(set(receipt["files"]), {"tabs-dark.png", "home-a-dark.png", "home-b-dark.png"})
            self.assertTrue((out_dir / "tabs-dark.png").is_file())

    def test_parallel_gallery_sharding_merges_all_pngs_and_gallery_json(self):
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            script, bin_dir, homes_log, peak_log = self.make_fixture(tmp, wait_for_concurrency=True)
            out_dir = tmp / "gallery-out"
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "CMUX_CI_STEP_KEY": ""}
            proc = subprocess.run(
                ["bash", str(script), "--gallery", "--appearance", "light,dark", "--out", str(out_dir), "--jobs", "4"],
                env=env, capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL, timeout=300)
            peaks = [int(x) for x in peak_log.read_text(encoding="utf-8").splitlines() if x.strip()]
            self.assertGreaterEqual(max(peaks), 2, f"expected concurrent gallery shards, peaks={peaks}")
            pngs = sorted(p.name for p in out_dir.glob("*.png"))
            self.assertEqual(len(pngs), 16, pngs)
            gjson = json.loads((out_dir / "gallery.json").read_text(encoding="utf-8"))
            self.assertEqual(len(gjson["states"]), 8)
            homes = [h for h in homes_log.read_text(encoding="utf-8").splitlines() if h]
            self.assertEqual(len(set(homes)), 4, f"gallery shards shared HOME: {homes}")
            self.assertIn('"pngs": 16', proc.stdout)

    def test_gallery_overlaps_tour_with_shards_and_skips_when_zero_pngs(self):
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            script, bin_dir, _, _ = self.make_fixture(tmp)
            overlap_dir = tmp / "overlap"
            overlap_dir.mkdir()
            overlap_seen = tmp / "tour-saw-shoot.txt"
            write_exec(
                tmp / "built-bin" / "cmux-ui-gallery",
                f"""#!/usr/bin/env python3
import json, os, sys, time
from pathlib import Path
args = sys.argv[1:]
ov = Path("{overlap_dir}")
if "--tour" in args:
    tour_out = Path(args[args.index("--tour") + 1])
    tour_out.mkdir(parents=True, exist_ok=True)
    marker = ov / "tour.active"
    marker.write_text("1", encoding="utf-8")
    deadline = time.monotonic() + 2.0
    saw_shoot = False
    while time.monotonic() < deadline:
        if any(p.name.startswith("shoot-") for p in ov.iterdir()):
            saw_shoot = True
            break
        time.sleep(0.01)
    if saw_shoot:
        (ov / "overlap.done").write_text("1", encoding="utf-8")
    Path("{overlap_seen}").write_text("1" if saw_shoot else "0", encoding="utf-8")
    (tour_out / "tour.mp4").write_bytes(b"mp4-fixture")
    marker.unlink(missing_ok=True)
    sys.exit(0)
out = Path(args[args.index("--shoot") + 1])
out.mkdir(parents=True, exist_ok=True)
scenes = args[args.index("--scene") + 1].split(",") if "--scene" in args else ["default"]
if os.environ.get("STUB_ZERO_PNGS") == "1":
    sys.exit(0)
marker = ov / f"shoot-{{os.getpid()}}"
marker.write_text("1", encoding="utf-8")
deadline = time.monotonic() + 2.0
while time.monotonic() < deadline and not (ov / "overlap.done").exists():
    time.sleep(0.01)
marker.unlink(missing_ok=True)
shots = []
for sc in scenes:
    name = f"{{sc}}-dark.png"
    (out / name).write_bytes(b"\\x89PNG\\r\\n\\x1a\\n" + name.encode())
    shots.append({{"scene": sc, "files": [name], "ms": 10.0}})
(out / "gallery.json").write_text(json.dumps({{"states": shots, "totalMs": 10.0 * len(shots)}}), encoding="utf-8")
""",
            )
            out_dir = tmp / "gallery-out"
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "CMUX_CI_STEP_KEY": ""}
            proc = subprocess.run(
                ["bash", str(script), "--gallery", "--appearance", "dark", "--out", str(out_dir), "--jobs", "4"],
                env=env, capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL, timeout=60,
            )
            self.assertEqual(overlap_seen.read_text(encoding="utf-8").strip(), "1", "expected --tour to overlap with gallery shards")
            self.assertTrue((out_dir / "tour.mp4").is_file())
            self.assertEqual((out_dir / "tour.mp4").read_bytes(), b"mp4-fixture")
            self.assertIn('"tour": "0"', proc.stdout)
            gjson = json.loads((out_dir / "gallery.json").read_text(encoding="utf-8"))
            self.assertEqual(
                [s["scene"] for s in gjson["states"]],
                ["tabs", "sidebar", "home-a", "home-b", "g5", "g6", "g7", "g8"],
            )

            # Zero PNGs drawn -> status 2 -> tour discarded and exit 1.
            out_empty = tmp / "gallery-empty"
            env_empty = {**env, "STUB_ZERO_PNGS": "1"}
            proc_empty = subprocess.run(
                ["bash", str(script), "--gallery", "--appearance", "dark", "--out", str(out_empty), "--jobs", "2"],
                env=env_empty, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=60,
            )
            self.assertEqual(proc_empty.returncode, 1)
            self.assertFalse((out_empty / "tour.mp4").exists())
            self.assertIn('"tour": "skipped"', proc_empty.stdout)




    def test_warm_contract_sdkroot_binary_guard_and_workspace_state_skip_update(self):
        script_text = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("# cmux-ci-warm-contract: swiftpm-v1", script_text)

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            script_dst, bin_dir, _homes_log, _peak_log = self.make_fixture(tmp, sleep_s=0.0)
            repo = script_dst.parents[2]
            events = tmp / "events.log"
            fake_sdk = tmp / "FakeMacOSX.sdk"
            fake_sdk.mkdir()
            # Warm workspace-state.json without Package.resolved should still pass --skip-update.
            ws_state = repo / "Prototypes" / "UiLayerHost" / ".build" / "workspace-state.json"
            ws_state.parent.mkdir(parents=True, exist_ok=True)
            ws_state.write_text("{}", encoding="utf-8")

            # Stub swiftpm-binary-module-guard.sh next to ui-shell-shoot.sh
            write_exec(
                script_dst.parent / "swiftpm-binary-module-guard.sh",
                f"""#!/usr/bin/env bash
swiftpm_capture_swift_version_b64() {{ echo "c3dpZnQtNi4x"; }}
swiftpm_binary_module_guard() {{ echo "guard:$1:$2:ver=${{CMUX_SWIFTPM__SWIFT_VERSION_B64:-}}" >> {str(events)!r}; }}
""",
            )
            # Stub xcrun and uname to exercise Darwin SDKROOT alignment on both macOS and Linux
            write_exec(
                bin_dir / "uname",
                "#!/usr/bin/env bash\necho Darwin\n",
            )
            write_exec(
                bin_dir / "xcrun",
                f"""#!/usr/bin/env bash
if [[ "$*" == *"--show-sdk-path"* ]]; then
  echo {str(fake_sdk)!r}
  exit 0
fi
exit 0
""",
            )
            swift_path = bin_dir / "swift"
            orig_swift = swift_path.read_text(encoding="utf-8")
            write_exec(
                swift_path,
                f'#!/usr/bin/env bash\necho "swift:sdk=${{SDKROOT:-}}:$*" >> {str(events)!r}\n' + orig_swift.split("\n", 1)[1],
            )
            env = {
                **os.environ,
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "DEVELOPER_DIR": "/Applications/Xcode_Fake.app/Contents/Developer",
                "SDKROOT": "/stale/sdk",
                "CMUX_CI_STEP_KEY": "",
            }
            env.pop("CMUX_SWIFTPM__SWIFT_VERSION_B64", None)
            proc = subprocess.run(
                ["bash", str(script_dst), "--build-all"],
                cwd=repo, env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            lines = events.read_text(encoding="utf-8").splitlines()
            self.assertGreaterEqual(len(lines), 2, lines)
            self.assertTrue(lines[0].startswith("guard:"), lines)
            self.assertIn("ver=c3dpZnQtNi4x", lines[0])
            self.assertIn(f"sdk={fake_sdk}:", lines[1])
            self.assertIn("--skip-update", lines[1])

            # CMUX_UI_SHELL_SKIP_GUARD=1 skips binary module guard
            events.unlink()
            proc2 = subprocess.run(
                ["bash", str(script_dst), "--build-all"],
                cwd=repo,
                env={**env, "CMUX_UI_SHELL_SKIP_GUARD": "1", "CMUX_SWIFTPM_SKIP_UPDATE": "0"},
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(proc2.returncode, 0, proc2.stdout + proc2.stderr)
            lines2 = events.read_text(encoding="utf-8").splitlines()
            self.assertFalse(any(l.startswith("guard:") for l in lines2), lines2)
            self.assertNotIn("--skip-update", lines2[0])


def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_UI_SHELL_SHOOT_PARALLEL_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    ctx = _mp.get_context("fork")
    with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()

