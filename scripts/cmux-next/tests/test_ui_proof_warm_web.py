#!/usr/bin/env python3
"""Unit and integration tests for CI warm-web-daemon Host-World UI-proof routing,
capture assembly, ui_proof_verdict-compatible record generation, and workflow wiring."""
from __future__ import annotations

import concurrent.futures
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = SCRIPTS_DIR.parents[1]
CI_DIR = REPO_ROOT / "scripts" / "ci"
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "cmux-next-hot-verify.yml"

for p in (SCRIPTS_DIR, CI_DIR):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))

import proof_record  # noqa: E402
import ui_proof_suites as ups  # noqa: E402
import ui_proof_verdict  # noqa: E402
import ui_proof_warm_web as uww  # noqa: E402

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _load_hot_verify_ci():
    spec = importlib.util.spec_from_file_location("hot_verify_ci", SCRIPTS_DIR / "hot-verify-ci.py")
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


FAKE_DAEMON_CODE = r'''#!/usr/bin/env python3
import hashlib, json, os, struct, sys, zlib
from pathlib import Path

argv = sys.argv[1:]
if not argv or argv[0] == "stop":
    print(json.dumps({"ok": True, "stopped": True}))
    raise SystemExit(0)

def get_flag(name, default=None):
    for i, tok in enumerate(argv):
        if tok == name and i + 1 < len(argv):
            return argv[i + 1]
    return default

out_png = Path(get_flag("--out"))
before_arg = get_flag("--before")
diff_out = get_flag("--diff-out")
theme = get_flag("--theme", "dark")
vite_url = get_flag("--vite-url", "")
gallery = get_flag("--gallery", "")
mode = os.environ.get("FAKE_DAEMON_MODE", "changed")

def write_png(path: Path, r: int, g: int, b: int, w: int = 32, h: int = 24) -> None:
    rows = bytearray()
    for y in range(h):
        rows.append(0)
        for x in range(w):
            rows += bytes(((r + x) % 256, (g + y) % 256, b % 256))
    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(rows), 6)) + chunk(b"IEND", b"")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)

is_base = ":4210" in vite_url
# Ensure light vs dark are visually distinct, and head vs base differ unless mode == "unchanged".
if theme == "light":
    rgb = (220, 220, 230) if (is_base or mode == "unchanged") else (160, 210, 245)
else:
    rgb = (24, 28, 36) if (is_base or mode == "unchanged") else (80, 40, 120)

write_png(out_png, *rgb)

diff = None
if before_arg:
    before_bytes = Path(before_arg).read_bytes()
    after_bytes = out_png.read_bytes()
    same = before_bytes == after_bytes
    if diff_out and not same:
        write_png(Path(diff_out), 255, 40, 90)
    diff = {
        "beforePath": before_arg,
        "diffOutPath": diff_out if (diff_out and not same) else None,
        "width": 32,
        "height": 24,
        "totalPixels": 768,
        "changedPixels": 0 if same else 640,
        "changedPercent": 0.0 if same else 83.33,
        "dimensionMismatch": False,
        "diffBounds": None if same else {"x": 0, "y": 0, "width": 32, "height": 24},
    }

violations = []
p95_ms = 6.2
fsl = 0
if mode == "crash":
    if out_png.exists():
        out_png.unlink()
    sys.stderr.write("visual-proof shot failed (500): waitForFunction: Timeout 60000ms exceeded.\n")
    raise SystemExit(1)

if not is_base and mode == "violation":
    violations.append({"kind": "clipped-text", "message": "Text clipped in minimap card"})
elif not is_base and mode == "slow_frames":
    p95_ms = 14.8
elif not is_base and mode == "vite_error":
    violations.append({"kind": "runtime-hygiene", "message": "[plugin:vite:import-analysis] Failed to resolve import './broken'"})

payload = {
    "ok": len(violations) == 0,
    "target": f"gallery:{gallery}",
    "theme": theme,
    "screenshot": {"outPath": str(out_png), "width": 32, "height": 24, "bytes": out_png.stat().st_size},
    "violations": violations,
    "telemetry": {
        "frameCount": 30,
        "frameDeltaP95Ms": p95_ms,
        "frameDeltaMaxMs": p95_ms + 1.1,
        "clsScore": 0.0,
        "forcedSyncLayouts": fsl,
    },
    "diff": diff,
    "timings": {"totalMs": 140.0},
}
print(json.dumps(payload))
raise SystemExit(0 if not violations else 1)
'''


class TestWarmWebEligibilityRouting(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.suites = ups.load_suites()
        cls.by_name = {s["name"]: s for s in cls.suites}

    def test_pure_webview_composer_menus_routes_to_warm_web_daemon(self) -> None:
        files = [
            "webviews/src/agent-session/acpmux/composer/SendMenu.tsx",
            "webviews/src/agent-session/acpmux/composer/sendMenuModel.ts",
            "webviews/src/agent-session/acpmux/composer/SendMenu.test.tsx",
        ]
        plan = ups.plan_suites(self.suites, files, pr_title="feat(webviews): refine send menu options")
        route = uww.evaluate_warm_web_eligibility(
            plan, hot_verify_layers=["web"], needs_build=False, suites_by_name=self.by_name
        )
        self.assertTrue(route["eligible"], route)
        self.assertEqual(route["backend"], "warm-web-daemon")
        self.assertIn("composer-menus", route["suites"])
        self.assertEqual(route["uncovered_visual_files"], [])

    def test_pure_webview_thread_minimap_120hz_routes_to_warm_web_daemon(self) -> None:
        files = ["webviews/src/agent-session/acpmux/threadMinimap/ThreadMinimapRail.tsx"]
        plan = ups.plan_suites(self.suites, files, pr_title="perf(webviews): smooth thread minimap rail")
        route = uww.evaluate_warm_web_eligibility(
            plan, hot_verify_layers="web", needs_build=False, suites_by_name=self.by_name
        )
        self.assertTrue(route["eligible"], route)
        self.assertEqual(route["backend"], "warm-web-daemon")
        self.assertEqual(route["suites"], ["thread-minimap-rail"])

    def test_pure_webview_dual_suite_transcript_routes_to_warm_web_daemon(self) -> None:
        files = [
            "webviews/src/agent-session/acpmux/VirtualTranscript.tsx",
            "webviews/src/agent-session/acpmux/conversation/AgentMessageRow.tsx",
        ]
        plan = ups.plan_suites(self.suites, files, pr_title="fix(webviews): transcript scroll stability")
        route = uww.evaluate_warm_web_eligibility(
            plan, hot_verify_layers="web", needs_build=False, suites_by_name=self.by_name
        )
        self.assertTrue(route["eligible"], route)
        self.assertEqual(route["backend"], "warm-web-daemon")
        self.assertIn("transcript-scroll-120hz", route["suites"])

    def test_native_swift_pr_falls_back_to_macos_display(self) -> None:
        files = ["Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/SidebarView.swift"]
        plan = ups.plan_suites(self.suites, files, pr_title="feat(sidebar): tweak workspace row")
        route = uww.evaluate_warm_web_eligibility(
            plan, hot_verify_layers=["app"], needs_build=True, suites_by_name=self.by_name
        )
        self.assertFalse(route["eligible"])
        self.assertEqual(route["backend"], "host-world-native")

    def test_mixed_swift_and_webview_pr_falls_back_to_macos_display(self) -> None:
        files = [
            "webviews/src/agent-session/acpmux/VirtualTranscript.tsx",
            "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneView.swift",
        ]
        plan = ups.plan_suites(self.suites, files, pr_title="feat(agent-pane): sync swift and webview scroll")
        route = uww.evaluate_warm_web_eligibility(
            plan, hot_verify_layers=["app", "web"], needs_build=True, suites_by_name=self.by_name
        )
        self.assertFalse(route["eligible"])
        self.assertEqual(route["backend"], "host-world-native")

    def test_rust_and_webview_pr_falls_back_to_macos_display(self) -> None:
        files = [
            "webviews/src/agent-session/acpmux/threadMinimap/ThreadMinimapRail.tsx",
            "cmux-tui/crates/cmux-tui/src/cli/wire.rs",
        ]
        plan = ups.plan_suites(self.suites, files, pr_title="feat: minimap wire protocol")
        route = uww.evaluate_warm_web_eligibility(
            plan, hot_verify_layers=["rust", "web"], needs_build=False, suites_by_name=self.by_name
        )
        self.assertFalse(route["eligible"])
        self.assertEqual(route["backend"], "host-world-native")
        self.assertIn("rust", route["reason"])

    def test_unknown_unmapped_webview_file_alone_falls_back(self) -> None:
        files = ["webviews/src/completely-unmapped-surface/MysteryWidget.tsx"]
        plan = ups.plan_suites(self.suites, files, pr_title="feat(webviews): mystery widget")
        route = uww.evaluate_warm_web_eligibility(
            plan, hot_verify_layers=["web"], needs_build=False, suites_by_name=self.by_name
        )
        self.assertFalse(route["eligible"])
        self.assertEqual(route["backend"], "host-world-native")

    def test_mixed_mapped_and_unmapped_webview_file_falls_back(self) -> None:
        files = [
            "webviews/src/agent-session/acpmux/threadMinimap/ThreadMinimapRail.tsx",
            "webviews/src/unmapped-surface/HeaderBanner.tsx",
        ]
        plan = ups.plan_suites(self.suites, files, pr_title="feat(webviews): minimap and banner")
        route = uww.evaluate_warm_web_eligibility(
            plan, hot_verify_layers=["web"], needs_build=False, suites_by_name=self.by_name
        )
        self.assertFalse(route["eligible"])
        self.assertEqual(route["backend"], "host-world-native")
        self.assertEqual(route["uncovered_visual_files"], ["webviews/src/unmapped-surface/HeaderBanner.tsx"])

    def test_webview_file_matching_native_only_suite_falls_back(self) -> None:
        files = ["webviews/src/pages/onboarding/WelcomeStep.tsx"]
        plan = ups.plan_suites(self.suites, files, pr_title="feat(onboarding): polish welcome step")
        route = uww.evaluate_warm_web_eligibility(
            plan, hot_verify_layers=["web"], needs_build=False, suites_by_name=self.by_name
        )
        self.assertFalse(route["eligible"])
        self.assertEqual(route["backend"], "host-world-native")

    def test_explicit_display_overrides_force_macos_display(self) -> None:
        files = ["webviews/src/agent-session/acpmux/threadMinimap/ThreadMinimapRail.tsx"]
        plan = ups.plan_suites(self.suites, files, pr_title="feat(webviews): minimap polish")

        for label, kwargs in (
            ("force_display", {"force_display": True}),
            ("proof_backend", {"proof_backend": "host-world-native"}),
            ("pr_label", {"pr_labels": ["ui-proof:display"]}),
            ("pr_body", {"pr_body": "UI-Proof-Backend: display\n"}),
            ("merge_force_display", {"kind": "merge", "force_display": True}),
            ("merge_pr_label", {"kind": "merge", "pr_labels": ["ui-proof:display"]}),
            ("merge_pr_body", {"kind": "merge", "pr_body": "UI-Proof-Backend: display\n"}),
            ("needs_build", {"needs_build": True}),
        ):
            with self.subTest(override=label):
                route = uww.evaluate_warm_web_eligibility(
                    plan, hot_verify_layers=["web"], suites_by_name=self.by_name, **kwargs
                )
                self.assertFalse(route["eligible"])
                self.assertEqual(route["backend"], "host-world-native")

    def test_pure_webview_merge_look_routes_to_warm_web_daemon(self) -> None:
        files = [
            "webviews/src/agent-session/acpmux/MarkdownField.tsx",
            "webviews/src/agent-session/acpmux/composer/plainDocAgentText.ts",
            "webviews/src/agent-session/acpmux/newtab/NewTabScreen.tsx",
            "webviews/src/agent-session/acpmux/newtab/boot.ts",
            "webviews/src/agent-session/acpmux/newtab/useComposerLift.ts",
            "webviews/src/agent-session/acpmux/newtab/useNewTabCommand.tsx",
            "webviews/src/agent-session/acpmux/newtab/useSteadyRows.ts",
        ]
        plan = ups.plan_suites(
            self.suites,
            files,
            pr_title="perf(webviews): eliminate New Tab composer keystroke lag (#87524)",
        )
        for kind in ("head", "merge"):
            with self.subTest(kind=kind):
                route = uww.evaluate_warm_web_eligibility(
                    plan,
                    hot_verify_layers=["web"],
                    needs_build=False,
                    kind=kind,
                    suites_by_name=self.by_name,
                )
                self.assertTrue(route["eligible"], route)
                self.assertEqual(route["backend"], "warm-web-daemon")
                self.assertIn("newtab-composer", route["suites"])
                self.assertEqual(route["uncovered_visual_files"], [])
                if kind == "merge":
                    self.assertIn("merge look", route["reason"])

    def test_new_host_world_surfaces_route_to_warm_web_daemon(self) -> None:
        cases = (
            (
                "webtheme-glass-fonts",
                [
                    "webviews/src/ui/glass/Glass.tsx",
                    "webviews/src/theme/appTheme.ts",
                    "webviews/src/agent-session/acpmux/chatFonts/fontPack.ts",
                ],
                "fix(glass): tune WebTheme tokens and font smoothing",
            ),
            (
                "settings-panel",
                [
                    "webviews/src/pages/keybindings/KeybindingsPage.tsx",
                    "webviews/src/pages/debug-settings/DebugSettingsPage.tsx",
                ],
                "fix(settings): update keybindings and debug settings panels",
            ),
            (
                "diff-review",
                [
                    "webviews/src/diff/pageBoot.ts",
                    "webviews/src/diff-viewer/useRenderDiff.ts",
                    "webviews/src/pages/diff/main.tsx",
                ],
                "fix(diff): refine split diff viewer layout",
            ),
            (
                "media-player",
                [
                    "webviews/src/agent-session/acpmux/chips/ReplyMedia.tsx",
                    "webviews/src/agent-session/acpmux/chips/chips.css",
                ],
                "fix(media): crisp Retina video posters and short-video scrubber",
            ),
            (
                "agent-session-shell",
                [
                    "webviews/src/ui/notice.css",
                    "webviews/src/pages/sidebar-chats/SidebarChats.tsx",
                ],
                "fix(ui): compact toast row and sidebar chats",
            ),
            (
                "transcript-scroll-120hz",
                [
                    "webviews/src/agent-session/acpmux/list/TanStackTranscript.tsx",
                    "webviews/src/agent-session/acpmux/list/tanStackRooms.ts",
                    "webviews/src/ui/useChatVirtualizer.ts",
                ],
                "fix(transcript): eliminate sent-message layout shifts (#87488)",
            ),
        )
        for expected_suite, files, title in cases:
            with self.subTest(suite=expected_suite):
                plan = ups.plan_suites(self.suites, files, pr_title=title)
                route = uww.evaluate_warm_web_eligibility(
                    plan,
                    hot_verify_layers=["web"],
                    needs_build=False,
                    suites_by_name=self.by_name,
                )
                self.assertTrue(route["eligible"], route)
                self.assertEqual(route["backend"], "warm-web-daemon")
                self.assertIn(expected_suite, route["suites"])
                self.assertEqual(route["uncovered_visual_files"], [])

    def test_cli_plan_route_github_output(self) -> None:
        files = ["webviews/src/agent-session/acpmux/threadMinimap/ThreadMinimapRail.tsx"]
        plan = ups.plan_suites(self.suites, files, pr_title="feat(webviews): minimap")
        with tempfile.TemporaryDirectory() as td:
            plan_path = Path(td) / "plan.json"
            plan_path.write_text(json.dumps(plan), encoding="utf-8")
            done = subprocess.run(
                [
                    sys.executable,
                    "-I",
                    str(SCRIPTS_DIR / "ui_proof_warm_web.py"),
                    "plan-route",
                    "--plan-json",
                    str(plan_path),
                    "--layers",
                    "web",
                    "--needs-build",
                    "false",
                    "--github-output",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            kv = dict(line.split("=", 1) for line in done.stdout.strip().splitlines())
            self.assertEqual(kv["warm_web_eligible"], "true")
            self.assertEqual(kv["proof_backend"], "warm-web-daemon")
            self.assertEqual(kv["warm_web_suites"], "thread-minimap-rail")


FAKE_FFMPEG_CODE = r'''#!/usr/bin/env python3
import sys
from pathlib import Path

argv = sys.argv[1:]
if "-f" not in argv or "concat" not in argv or "-c:v" not in argv or "libx264" not in argv:
    sys.stderr.write(f"unexpected ffmpeg args: {argv}\n")
    raise SystemExit(2)
out_mp4 = Path(argv[-1])
out_mp4.parent.mkdir(parents=True, exist_ok=True)
# Minimal valid ISO BMFF ftyp + moov header bytes so size_bytes > 0 and MP4 signature is valid.
ftyp = b"\x00\x00\x00\x18ftypisom\x00\x00\x02\x00isomiso2avc1"
moov = b"\x00\x00\x00\x08moov"
out_mp4.write_bytes(ftyp + moov)
raise SystemExit(0)
'''


class TestWarmWebProofRecordPipeline(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.suites = ups.load_suites()
        cls.hv_ci = _load_hot_verify_ci()
        # Pre-create shared read-only fake executables on the main thread before ThreadPoolExecutor (ETXTBSY-safe).
        cls._shared_dir = Path(tempfile.mkdtemp(prefix="warm-web-shared-"))
        cls.addClassCleanup(shutil.rmtree, cls._shared_dir, True)
        cls._fake_daemon = cls._shared_dir / "fake_daemon.py"
        cls._fake_daemon.write_text(FAKE_DAEMON_CODE, encoding="utf-8")
        cls._fake_daemon.chmod(0o755)
        cls._fake_bin = cls._shared_dir / "fake-bin"
        cls._fake_bin.mkdir()
        fake_ffmpeg = cls._fake_bin / "ffmpeg"
        fake_ffmpeg.write_text(FAKE_FFMPEG_CODE, encoding="utf-8")
        fake_ffmpeg.chmod(0o755)
        cls._has_ffmpeg = bool(shutil.which("ffmpeg"))
        cls._plan_json = json.dumps(
            ups.plan_suites(
                cls.suites,
                ["webviews/src/agent-session/acpmux/threadMinimap/ThreadMinimapRail.tsx"],
                pr_title="feat(webviews): improve thread minimap rail",
            )
        )
        specs = (
            ("changed", "changed", False),
            ("unchanged", "unchanged", False),
            ("violation", "violation", False),
            ("slow_frames", "slow_frames", False),
            ("vite_error", "vite_error", False),
            ("fake_ffmpeg", "changed", True),
        )
        workers = min(_usable_cpus(), len(specs), 6)
        if workers >= 2:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                cls._captures = dict(pool.map(cls._run_capture_spec, specs))
        else:
            cls._captures = dict(cls._run_capture_spec(s) for s in specs)

    @classmethod
    def _run_capture_spec(cls, spec: tuple[str, str, bool]):
        key, mode, force_fake_ffmpeg = spec
        root_dir = cls._shared_dir / f"case-{key}"
        root_dir.mkdir(parents=True, exist_ok=True)
        return key, (root_dir, *cls._run_fake_capture_in(root_dir, mode=mode, force_fake_ffmpeg=force_fake_ffmpeg))

    @classmethod
    def _run_fake_capture_in(
        cls, root_dir: Path, *, mode: str = "changed", force_fake_ffmpeg: bool = False
    ) -> tuple[int, Path, Path, Path, str]:
        files = ["webviews/src/agent-session/acpmux/threadMinimap/ThreadMinimapRail.tsx"]
        plan_path = root_dir / "plan.json"
        plan_path.write_text(cls._plan_json, encoding="utf-8")
        changed_path = root_dir / "changed.txt"
        changed_path.write_text("\n".join(files) + "\n", encoding="utf-8")

        out_dir = root_dir / "out"
        ui_proof_dir = root_dir / "ui-proof"
        out_tar = root_dir / "out.tar"
        head_sha = "a" * 40
        base_sha = "b" * 40

        env = {**os.environ, "FAKE_DAEMON_MODE": mode}
        if force_fake_ffmpeg or not cls._has_ffmpeg:
            env["PATH"] = f"{cls._fake_bin}{os.pathsep}{env.get('PATH', '')}"
        done = subprocess.run(
            [
                sys.executable,
                "-I",
                str(SCRIPTS_DIR / "ui_proof_warm_web.py"),
                "capture",
                "--plan-json",
                str(plan_path),
                "--work-dir",
                str(root_dir / "work"),
                "--out",
                str(out_dir),
                "--ui-proof-dir",
                str(ui_proof_dir),
                "--out-tar",
                str(out_tar),
                "--pr",
                "4242",
                "--head",
                head_sha,
                "--base",
                base_sha,
                "--changed-file",
                str(changed_path),
                "--vite-url",
                "http://127.0.0.1:4211",
                "--base-vite-url",
                "http://127.0.0.1:4210",
                "--daemon-script",
                str(cls._fake_daemon),
                "--bun",
                sys.executable,
                "--no-codegen",
                "--no-ocr",
            ],
            env=env,
            capture_output=True,
            text=True,
            check=False,
            timeout=60,
        )
        diag = f"stdout={done.stdout.strip()!r} stderr={done.stderr.strip()!r}"
        return done.returncode, out_dir, ui_proof_dir, out_tar, diag

    def _run_fake_capture(
        self, root_dir: Path, *, mode: str = "changed", force_fake_ffmpeg: bool = False
    ) -> tuple[int, Path, Path, Path, str]:
        key = "fake_ffmpeg" if (force_fake_ffmpeg and mode == "changed") else mode
        if key in self._captures and (not force_fake_ffmpeg or key == "fake_ffmpeg"):
            return self._captures[key][1:]
        return self._run_fake_capture_in(root_dir, mode=mode, force_fake_ffmpeg=force_fake_ffmpeg)

    def test_end_to_end_passing_proof_record_and_comment(self) -> None:
        head_sha = "a" * 40
        base_sha = "b" * 40
        with tempfile.TemporaryDirectory() as td:
            root_dir = Path(td)
            rc, out_dir, ui_proof_dir, out_tar, diag = self._run_fake_capture(root_dir, mode="changed")
            self.assertEqual(rc, 0, diag)
            self.assertTrue(out_tar.is_file() and out_tar.stat().st_size > 0)
            self.assertTrue((ui_proof_dir / "manifest.json").is_file())

            # Unpack + stage via hot-verify-ci.py (exact privileged publisher path).
            unpacked = self.hv_ci.unpack(out_tar, root_dir / "unpacked")
            stage_res = self.hv_ci.stage(
                unpacked,
                pr=4242,
                head=head_sha,
                staging=root_dir / "hv" / "media",
                text_path=root_dir / "hv" / "text" / "hv-text.txt",
            )
            self.assertFalse(stage_res["needs_build"])
            self.assertEqual(stage_res["withheld"], [], f"unexpected withheld files: {stage_res['withheld']}")
            staged_rels = {item["rel"] for item in stage_res["staged"]}
            self.assertTrue({"before/light.png", "before/dark.png", "after/light.png", "after/dark.png", "video.mp4", "filmstrip.png"}.issubset(staged_rels))
            self.assertTrue(any(r.startswith("steps/") for r in staged_rels))
            self.assertTrue(any(r.startswith("before/steps/") for r in staged_rels))
            self.assertTrue(any(r.startswith("diffs/") for r in staged_rels))

            # Render PR comment via hot-verify-ci.py.
            uploaded = self.hv_ci.uploaded_names(stage_res)
            comment = self.hv_ci.render(
                unpacked,
                pr=4242,
                head=head_sha,
                repo="manaflow-ai/cmux",
                uploaded=uploaded,
                run_url="https://github.com/manaflow-ai/cmux/actions/runs/1",
            )
            self.assertTrue(comment.startswith(f"<!-- cmux-hot-verify sha={head_sha} app={base_sha} layers=web source=pr -->"))
            self.assertIn("First look: web (warm-web-daemon)", comment)
            self.assertIn("Warm-web telemetry & invariants:", comment)
            self.assertIn("p95 frame 6.2 ms @ 120 Hz", comment)
            self.assertIn("video.mp4", comment)

            # Build ui_proof_verdict-compatible cmux-proof-record.
            record, rendered = uww.build_warm_web_record(
                unpacked,
                repo="manaflow-ai/cmux",
                pr=4242,
                head=head_sha,
                base_sha=base_sha,
                pushed_at=1700000000.0,
                now=1700000025.0,
            )
            self.assertEqual(proof_record.problems(record), [])
            self.assertEqual(record["kind"], "cmux-proof-record")
            self.assertEqual(record["suite"], "web-flows")
            self.assertEqual(record["verdict"], "pass")
            self.assertEqual(record["backend"], "warm-web-daemon")
            self.assertEqual(record["host_world"]["backend"], "warm-web-daemon")
            self.assertEqual(record["host_world"]["suites"], ["thread-minimap-rail"])
            self.assertEqual(record["host_world"]["fps"], 120)
            self.assertGreaterEqual(record["visual"]["screens"], 5)
            self.assertTrue(record["visual"]["diffed"])
            self.assertGreaterEqual(record["visual"]["changed"], 2)
            self.assertTrue(record["visual"]["video"])
            self.assertEqual(record["coverage"]["status"], "targeted")
            self.assertIsInstance(record.get("math_proof"), dict)
            mp = record["math_proof"]
            self.assertEqual(mp["schema_version"], 1)
            self.assertTrue(mp["passed"])
            self.assertEqual(mp["failed"], 0)
            self.assertGreaterEqual(mp["checked"], 8)
            mp_names = {a["name"] for a in mp["assertions"]}
            self.assertTrue({
                "shots_ok",
                "cls",
                "overlap_count",
                "contrast_failures",
                "console_errors",
                "max_pixel_diff_pct",
                "changed_shots",
            }.issubset(mp_names), mp_names)
            self.assertIn("| invariant | actual | expected | result |", rendered)
            self.assertEqual(rendered.count("| invariant | actual | expected | result |"), 1)
            self.assertIn("`shots_ok`", rendered)

            # Verify proof_record.parse round-trip from rendered markdown comment.
            parsed = proof_record.parse(rendered)
            self.assertIsNotNone(parsed)
            self.assertEqual(parsed["backend"], "warm-web-daemon")
            self.assertEqual(parsed["verdict"], "pass")

            # Verify ui_proof_verdict.verdict accepts the record for both existing & new visible UI.
            state, desc = ui_proof_verdict.verdict("web", "", {"web-flows": parsed}, [], pr=4242)
            self.assertEqual(state, "success", desc)
            state_new, desc_new = ui_proof_verdict.verdict(
                "web",
                "Visible-UI: complete",
                {"web-flows": parsed},
                ["webviews/src/agent-session/acpmux/threadMinimap/NewCard.tsx"],
                pr=4242,
            )
            self.assertEqual(state_new, "success", desc_new)

    def test_unchanged_before_after_pixels_fail_record_honestly(self) -> None:
        head_sha = "c" * 40
        base_sha = "d" * 40
        with tempfile.TemporaryDirectory() as td:
            root_dir = Path(td)
            rc, out_dir, _ui_dir, _tar, diag = self._run_fake_capture(root_dir, mode="unchanged")
            self.assertEqual(rc, 0, diag)
            record, _rendered = uww.build_warm_web_record(
                out_dir, repo="manaflow-ai/cmux", pr=4243, head=head_sha, base_sha=base_sha
            )
            self.assertEqual(record["verdict"], "fail")
            self.assertEqual(record["visual"]["changed"], 0)
            self.assertIsInstance(record.get("math_proof"), dict)
            self.assertFalse(record["math_proof"]["passed"])
            self.assertGreaterEqual(record["math_proof"]["failed"], 1)
            note = str(record["runs"][0].get("note") or "")
            self.assertIn("unchanged", note)
            state, _desc = ui_proof_verdict.verdict("web", "", {"web-flows": record}, [], pr=4243)
            self.assertEqual(state, "failure")

    def test_invariant_violation_and_vite_error_fail_record_honestly(self) -> None:
        head_sha = "e" * 40
        base_sha = "f" * 40
        for mode, expected_word in (("violation", "clipped-text"), ("slow_frames", "frame-budget-p95"), ("vite_error", "load failure")):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as td:
                root_dir = Path(td)
                rc, out_dir, _ui_dir, out_tar, diag = self._run_fake_capture(root_dir, mode=mode)
                self.assertEqual(rc, 1, diag)
                self.assertTrue(out_tar.is_file() and out_tar.stat().st_size > 0)
                record, _rendered = uww.build_warm_web_record(
                    out_dir, repo="manaflow-ai/cmux", pr=4244, head=head_sha, base_sha=base_sha
                )
                self.assertEqual(record["verdict"], "fail")
                self.assertEqual(record["backend"], "warm-web-daemon")
                notes = " ".join(str(r.get("note") or "") for r in record["runs"])
                self.assertIn(expected_word, notes)

    def test_capture_works_with_fake_ffmpeg_on_minimal_linux_runners(self) -> None:
        head_sha = "a" * 40
        base_sha = "b" * 40
        with tempfile.TemporaryDirectory() as td:
            root_dir = Path(td)
            rc, out_dir, _ui_dir, out_tar, diag = self._run_fake_capture(
                root_dir, mode="changed", force_fake_ffmpeg=True
            )
            self.assertEqual(rc, 0, diag)
            self.assertTrue((out_dir / "video.mp4").is_file() and (out_dir / "video.mp4").stat().st_size > 0)
            self.assertTrue(out_tar.is_file() and out_tar.stat().st_size > 0)
            record, _rendered = uww.build_warm_web_record(
                out_dir, repo="manaflow-ai/cmux", pr=4245, head=head_sha, base_sha=base_sha
            )
            self.assertEqual(record["verdict"], "pass")
            self.assertTrue(record["visual"]["video"])

    def test_zero_captured_shots_skips_out_tar_for_display_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root_dir = Path(td)
            rc, out_dir, _ui_dir, out_tar, diag = self._run_fake_capture(root_dir, mode="crash")
            self.assertEqual(rc, 2, diag)
            self.assertFalse(out_tar.exists(), "0-shot infra failure must skip out.tar so publish falls back to display")
            receipt = json.loads((out_dir / "receipt.json").read_text(encoding="utf-8"))
            self.assertTrue(receipt.get("infra_fallback"))
            self.assertTrue(any("0 screenshots" in e for e in receipt.get("errors") or []))

    def test_headless_60hz_vsync_passes_smooth_120hz_suite_but_catches_jank_and_heavy_work(self) -> None:
        import ui_proof_exec

        budgets = {"p95_frame_ms": 8.33}
        assertions = ["zero_forced_sync_layout", "frame_budget_within_target"]

        # 1. Smooth 60 Hz headless virtual vsync with low per-frame CPU work -> PASS.
        smooth = ui_proof_exec._evaluate_shot_frame_budget(
            "minimap-light",
            {
                "frameCount": 23,
                "frameDeltaP95Ms": 16.7,
                "vsyncPeriodMs": 16.67,
                "displayRefreshHz": 60,
                "mainThreadWorkPerFrameMs": 2.14,
                "forcedSyncLayouts": 0,
            },
            budgets,
            assertions,
        )
        self.assertEqual(smooth, [])

        # 2. Dropped frame on 60 Hz headless (33.3ms > 18.17ms) -> FAIL frame-budget-p95.
        janky = ui_proof_exec._evaluate_shot_frame_budget(
            "minimap-light",
            {
                "frameCount": 23,
                "frameDeltaP95Ms": 33.3,
                "vsyncPeriodMs": 16.67,
                "displayRefreshHz": 60,
                "mainThreadWorkPerFrameMs": 3.0,
                "forcedSyncLayouts": 0,
            },
            budgets,
            assertions,
        )
        self.assertEqual([v["kind"] for v in janky], ["frame-budget-p95"])

        # 3. Smooth 60 Hz rAF but heavy main-thread work (> 8.33ms/frame) -> FAIL frame-budget-120hz-work.
        heavy = ui_proof_exec._evaluate_shot_frame_budget(
            "minimap-light",
            {
                "frameCount": 23,
                "frameDeltaP95Ms": 16.7,
                "vsyncPeriodMs": 16.67,
                "displayRefreshHz": 60,
                "mainThreadWorkPerFrameMs": 11.2,
                "forcedSyncLayouts": 0,
            },
            budgets,
            assertions,
        )
        self.assertEqual([v["kind"] for v in heavy], ["frame-budget-120hz-work"])

        # 4. Telemetry without vsyncPeriodMs -> strict raw budget check (backward compatible).
        legacy = ui_proof_exec._evaluate_shot_frame_budget(
            "minimap-light",
            {"frameCount": 23, "frameDeltaP95Ms": 14.8, "forcedSyncLayouts": 0},
            budgets,
            assertions,
        )
        self.assertEqual([v["kind"] for v in legacy], ["frame-budget-p95"])


class TestHotVerifyWarmWebWorkflow(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.raw = WORKFLOW.read_text(encoding="utf-8")
        cls.doc = yaml.load(cls.raw, Loader=_YAML_SAFE_LOADER)
        cls.jobs = cls.doc["jobs"]

    def test_workflow_inputs_and_routing_contract(self) -> None:
        inputs = self.doc[True]["workflow_dispatch"]["inputs"]
        self.assertIn("proof_backend", inputs)
        self.assertIn("force_display", inputs)
        self.assertEqual(inputs["force_display"]["type"], "boolean")
        self.assertIn("needs.target.outputs.warm_web != 'true'", self.jobs["request"]["if"])
        self.assertIn("warm_web", self.jobs["target"]["outputs"])
        target_steps = {s.get("name"): s for s in self.jobs["target"]["steps"]}
        warm_route_if = target_steps["Check warm-web-daemon eligibility"]["if"]
        self.assertNotIn("kind != 'merge'", warm_route_if)
        cap_steps = {s.get("name"): s for s in self.jobs["capture-web-daemon"]["steps"]}
        self.assertIn("rev-parse \"${HEAD_SHA}^\"", cap_steps["Capture warm-web-daemon before/after proof"]["run"])

    def test_capture_job_is_unprivileged_and_off_display_pool(self) -> None:
        cap = self.jobs["capture-web-daemon"]
        self.assertNotIn("environment", cap)
        self.assertEqual(cap["permissions"], {"contents": "read"})
        self.assertIn("vars.CI_OVERFLOW_LINUX || 'cmux-linux'", cap["runs-on"])
        self.assertNotIn("secrets.", yaml.safe_dump(cap))
        self.assertIn("needs.target.outputs.warm_web == 'true'", cap["if"])
        steps = {s.get("name"): s for s in cap["steps"]}
        trusted_sparse = steps["Checkout trusted warm-web-daemon scripts"]["with"]["sparse-checkout"]
        for expected in (
            "/webviews/scripts/visual-proof-daemon.ts",
            "/webviews/scripts/visual-proof/",
            "/webviews/scripts/ui-invariants/",
            "/webviews/test/support/systemChrome.ts",
        ):
            self.assertIn(expected, trusted_sparse)
        cap_run = steps["Capture warm-web-daemon before/after proof"]["run"]
        self.assertIn("$GITHUB_WORKSPACE/.build/node-pin/webviews", cap_run)
        self.assertIn("visual-proof-daemon.ts", cap_run)

    def test_publish_handles_warm_web_and_preserves_privacy_and_record_gates(self) -> None:
        self.assertNotIn("publish-web-daemon", self.jobs)
        pub = self.jobs["publish"]
        self.assertEqual(pub["needs"], ["target", "capture-web-daemon", "capture-swift-math"])
        self.assertEqual(pub["environment"], "pr-media")
        self.assertLess(int(pub["env"]["GH_BUDGET_WAIT_MAX_SECONDS"]), int(pub["timeout-minutes"]) * 60)
        self.assertIn("needs.target.outputs.warm_web == 'true'", pub["if"])
        steps = {s.get("name"): s for s in pub["steps"]}
        self.assertIn("Download warm-web-daemon proof artifact", steps)
        self.assertIn("Check, upload and comment", steps)
        self.assertEqual(steps["Check, upload and comment"]["uses"], "./.github/actions/pr-media-publish")
        post_rec = steps["Post the proof record"]
        self.assertIn("ui_proof_warm_web.py record", post_rec["run"])
        self.assertIn("ui_proof_verdict.py record", post_rec["run"])
        self.assertIn("ui_proof_verdict.py post-record", post_rec["run"])
        self.assertIn("cmux-bot-post-token", post_rec["env"]["POST_TOKENS"])
        again = steps["Dispatch one more look"]
        self.assertIn("force_display=true", again["run"])

    def test_new_workflow_shell_steps_pass_bash_n(self) -> None:
        if not shutil.which("bash"):
            self.skipTest("bash not installed")
        expr_re = re.compile(r"\$\{\{.*?\}\}", re.S)
        items = []
        for job_name in ("plan", "target", "capture-web-daemon", "publish"):
            for step in self.jobs[job_name]["steps"]:
                script = step.get("run")
                if not isinstance(script, str) or not script.strip():
                    continue
                items.append((f"{job_name}/{step.get('name')}", expr_re.sub("PLACEHOLDER", script)))

        def _check_one(item):
            label, sanitized = item
            done = subprocess.run(["bash", "-n"], input=sanitized, text=True, capture_output=True, check=False, timeout=60)
            return label, done

        workers = min(_usable_cpus(), len(items), 8)
        if workers >= 2:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                results = list(pool.map(_check_one, items))
        else:
            results = [_check_one(item) for item in items]
        for label, done in results:
            self.assertEqual(done.returncode, 0, f"{label} bash -n failed: {done.stderr}")


if __name__ == "__main__":
    unittest.main()
