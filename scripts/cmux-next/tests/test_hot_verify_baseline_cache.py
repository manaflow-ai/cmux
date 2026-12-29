#!/usr/bin/env python3
"""Unit and integration tests for Cached NIGHTLY Baselines (`after`-only looks) in hot-verify.py.

    python3 -I scripts/cmux-next/tests/test_hot_verify_baseline_cache.py
"""
from __future__ import annotations

import contextlib
import importlib.util
import json
import os
import struct
import sys
import tempfile
import unittest
import unittest.mock
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
NEXT = HERE.parent
ROOT = NEXT.parents[1]
CI_DIR = ROOT / "scripts" / "ci"

if str(NEXT) not in sys.path:
    sys.path.insert(0, str(NEXT))
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import hot_verify_baseline_cache as bc  # noqa: E402
import ui_proof_verdict  # noqa: E402


def _hv():
    mod = sys.modules.get("hot_verify")
    if mod is None:
        spec = importlib.util.spec_from_file_location("hot_verify", NEXT / "hot-verify.py")
        assert spec and spec.loader
        mod = importlib.util.module_from_spec(spec)
        sys.modules["hot_verify"] = mod
        spec.loader.exec_module(mod)
    return mod


def make_png(rgba: tuple[int, int, int, int], width: int = 4, height: int = 4) -> bytes:
    """Create a minimal valid 8-bit RGBA PNG decodable by both hot_verify_baseline_cache and ui_proof_verdict."""
    def chunk(tag: bytes, payload: bytes) -> bytes:
        crc = zlib.crc32(tag + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    row = b"\x00" + bytes(rgba) * width
    raw = row * height
    idat = zlib.compress(raw)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


LIGHT_PNG = make_png((240, 240, 240, 255))
DARK_PNG = make_png((24, 24, 28, 255))
AFTER_LIGHT_PNG = make_png((220, 235, 255, 255))
AFTER_DARK_PNG = make_png((30, 50, 80, 255))
STEP_BEFORE_PNG = make_png((180, 180, 180, 255))
STEP_AFTER_PNG = make_png((120, 190, 220, 255))
FLOW_BEFORE_PNG = make_png((100, 110, 120, 255))
FLOW_AFTER_PNG = make_png((200, 110, 120, 255))

NIGHTLY_SHA_1 = "a" * 40
NIGHTLY_SHA_2 = "b" * 40
NIGHTLY_SHA_3 = "c" * 40
NIGHTLY_SHA_4 = "d" * 40


def _write_before_pair(out_dir: Path, light: bytes = LIGHT_PNG, dark: bytes = DARK_PNG) -> None:
    (out_dir / "before").mkdir(parents=True, exist_ok=True)
    (out_dir / "before" / "light.png").write_bytes(light)
    (out_dir / "before" / "dark.png").write_bytes(dark)


class BaselineCacheKeyTest(unittest.TestCase):
    def test_key_is_deterministic_and_sensitive_to_every_dimension(self):
        base_kwargs = dict(
            nightly_sha=NIGHTLY_SHA_1,
            app_version="1.2.3 456",
            flow_id="sidebar-collapse",
            suite_name="sidebar",
            fixture_digest="deadbeef",
            route_id="settings/appearance",
            route_steps=[{"cmux": ["ui", "goto", "settings/appearance"]}],
            paired=True,
            paired_steps=[{"shot": "settings-appearance"}],
            flow_steps=[{"shot": "step1"}],
            flow_cleanup=[{"action": "closeTab"}],
            want_flow_video=True,
            kit_mode=True,
            state_sha="1234",
            engine="webkit",
            theme_mode="light+dark",
            themes={"light": "Light", "dark": "Dark"},
            display_scale=2.0,
            display_points=(1920.0, 1080.0),
            window_size="1280x800",
        )
        k1 = bc.build_cache_key(**base_kwargs)
        k2 = bc.build_cache_key(**base_kwargs)
        self.assertEqual(k1.key, k2.key)
        self.assertEqual(k1.digest, k2.digest)

        mutations = {
            "nightly_sha": NIGHTLY_SHA_2,
            "app_version": "1.2.4 457",
            "flow_id": "other-flow",
            "suite_name": "composer",
            "fixture_digest": "cafebabe",
            "route_id": "settings/general",
            "route_steps": [{"cmux": ["ui", "goto", "settings/general"]}],
            "paired": False,
            "paired_steps": [{"shot": "other-shot"}],
            "flow_steps": [{"shot": "step2"}],
            "flow_cleanup": [],
            "want_flow_video": False,
            "kit_mode": False,
            "state_sha": "5678",
            "engine": "cef",
            "theme_mode": "dark-only",
            "themes": {"light": "Solarized", "dark": "Dark"},
            "display_scale": 1.0,
            "display_points": (2560.0, 1440.0),
            "window_size": "1440x900",
            "schema_version": bc.SCHEMA_VERSION + 1,
        }
        for field, value in mutations.items():
            changed = dict(base_kwargs)
            changed[field] = value
            other = bc.build_cache_key(**changed)
            self.assertNotEqual(k1.key, other.key, f"key did not change when {field!r} changed")

    def test_rejects_invalid_or_dirty_nightly_sha(self):
        for bad in ("", "unknown", "abc1234", f"{NIGHTLY_SHA_1}-dirty", f"{NIGHTLY_SHA_1}+local", "z" * 40):
            with self.assertRaises(ValueError):
                bc.build_cache_key(nightly_sha=bad)


class BypassRulesTest(unittest.TestCase):
    def test_bypass_conditions(self):
        self.assertIsNone(bc.bypass_reason(nightly_sha=NIGHTLY_SHA_1, env={}))
        self.assertEqual(bc.bypass_reason(nightly_sha=NIGHTLY_SHA_1, fresh_before=True, env={}), "fresh-before")
        self.assertEqual(
            bc.bypass_reason(nightly_sha=NIGHTLY_SHA_1, env={bc.ENV_ENABLED: "0"}),
            "disabled",
        )
        self.assertEqual(
            bc.bypass_reason(nightly_sha=NIGHTLY_SHA_1, env={bc.ENV_ENABLED: "false"}),
            "disabled",
        )
        self.assertEqual(bc.bypass_reason(nightly_sha=NIGHTLY_SHA_1, readback=True, env={}), "readback")
        self.assertEqual(
            bc.bypass_reason(nightly_sha=NIGHTLY_SHA_1, ffi_baseline={"release": "r1"}, env={}),
            "ffi-baseline",
        )
        self.assertEqual(bc.bypass_reason(nightly_sha=NIGHTLY_SHA_1, custom_base=True, env={}), "custom-base")
        self.assertEqual(bc.bypass_reason(nightly_sha="", env={}), "missing-nightly-sha")
        self.assertEqual(bc.bypass_reason(nightly_sha="unknown", env={}), "invalid-nightly-sha")
        self.assertEqual(bc.bypass_reason(nightly_sha=f"{NIGHTLY_SHA_1}-dirty", env={}), "dirty-nightly-sha")
        self.assertEqual(bc.bypass_reason(nightly_sha="deadbeef", env={}), "invalid-nightly-sha")


class BaselineCacheStoreRestoreTest(unittest.TestCase):
    def test_miss_store_restore_and_attach_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache_dir = Path(tmp) / "cache"
            out1 = Path(tmp) / "out1"
            out2 = Path(tmp) / "out2"
            cache = bc.BaselineCache(cache_dir=cache_dir)
            key = bc.build_cache_key(nightly_sha=NIGHTLY_SHA_1, flow_id="composer-flow", want_flow_video=True)

            miss = cache.restore(key, out1, flow_active=True, want_flow_video=True)
            self.assertFalse(miss.hit)
            self.assertIsNone(miss.corrupt_reason)

            _write_before_pair(out1)
            (out1 / "flow").mkdir(parents=True, exist_ok=True)
            (out1 / "flow" / "before-step1.png").write_bytes(FLOW_BEFORE_PNG)
            (out1 / "flow" / "before.mp4").write_bytes(b"ftypmp42-before-video")

            stored = cache.store(
                key,
                out1,
                metadata={"flow_before_video": {"window": True}},
                flow_active=True,
                flow_shots=["flow/before-step1.png"],
                want_flow_video=True,
            )
            self.assertTrue(stored.stored, stored.skip_reason)
            self.assertEqual(
                stored.stored_files,
                ["before/dark.png", "before/light.png", "flow/before-step1.png", "flow/before.mp4"],
            )
            # Ensure atomic rename left zero staging dirs.
            nightly_dir = cache_dir / NIGHTLY_SHA_1
            self.assertEqual([p.name for p in nightly_dir.iterdir() if p.name.startswith(".tmp-")], [])

            # Attach flow/before.gif atomically afterwards.
            (out1 / "flow" / "before.gif").write_bytes(b"GIF89a-before")
            self.assertTrue(cache.attach_file(key, out1, "flow/before.gif", metadata_updates={"flow_gif": True}))

            hit = cache.restore(key, out2, flow_active=True, want_flow_video=True)
            self.assertTrue(hit.hit)
            self.assertEqual(hit.source, "local")
            self.assertEqual(hit.metadata.get("flow_before_video"), {"window": True})
            self.assertTrue(hit.metadata.get("flow_gif"))
            self.assertEqual((out2 / "before" / "light.png").read_bytes(), LIGHT_PNG)
            self.assertEqual((out2 / "before" / "dark.png").read_bytes(), DARK_PNG)
            self.assertEqual((out2 / "flow" / "before-step1.png").read_bytes(), FLOW_BEFORE_PNG)
            self.assertEqual((out2 / "flow" / "before.mp4").read_bytes(), b"ftypmp42-before-video")
            self.assertEqual((out2 / "flow" / "before.gif").read_bytes(), b"GIF89a-before")

    def test_store_rejects_invalid_png_identical_themes_or_load_failures(self):
        with tempfile.TemporaryDirectory() as tmp:
            cache = bc.BaselineCache(cache_dir=Path(tmp) / "cache")
            key = bc.build_cache_key(nightly_sha=NIGHTLY_SHA_1)

            # Invalid PNG bytes
            out_bad_png = Path(tmp) / "bad_png"
            _write_before_pair(out_bad_png, light=b"not-a-png", dark=DARK_PNG)
            res = cache.store(key, out_bad_png)
            self.assertFalse(res.stored)
            self.assertIn("invalid-png", res.skip_reason or "")

            # Identical light/dark pixels
            out_same = Path(tmp) / "same_pixels"
            _write_before_pair(out_same, light=LIGHT_PNG, dark=LIGHT_PNG)
            res = cache.store(key, out_same)
            self.assertFalse(res.stored)
            self.assertEqual(res.skip_reason, "identical-theme-pixels")

            # Load failures
            out_ok = Path(tmp) / "ok"
            _write_before_pair(out_ok)
            res = cache.store(key, out_ok, load_failures=["vite error overlay"])
            self.assertFalse(res.stored)
            self.assertEqual(res.skip_reason, "load-failures")

    def test_corrupt_or_incomplete_entries_auto_fallback_and_clean_up(self):
        scenarios = [
            "corrupt_manifest",
            "missing_png",
            "tampered_png_bytes",
            "schema_mismatch",
            "missing_required_paired_shot",
        ]
        for scenario in scenarios:
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as tmp:
                cache_dir = Path(tmp) / "cache"
                cache = bc.BaselineCache(cache_dir=cache_dir)
                key = bc.build_cache_key(nightly_sha=NIGHTLY_SHA_1, paired=(scenario == "missing_required_paired_shot"))
                out_seed = Path(tmp) / "seed"
                _write_before_pair(out_seed)
                self.assertTrue(cache.store(key, out_seed).stored)
                entry_dir = key.entry_dir(cache_dir)
                self.assertTrue(entry_dir.is_dir())

                if scenario == "corrupt_manifest":
                    (entry_dir / bc.MANIFEST_FILE).write_text("{broken json", encoding="utf-8")
                elif scenario == "missing_png":
                    (entry_dir / bc.FILES_SUBDIR / "before" / "dark.png").unlink()
                elif scenario == "tampered_png_bytes":
                    (entry_dir / bc.FILES_SUBDIR / "before" / "light.png").write_bytes(AFTER_LIGHT_PNG)
                elif scenario == "schema_mismatch":
                    manifest = json.loads((entry_dir / bc.MANIFEST_FILE).read_text(encoding="utf-8"))
                    manifest["schema_version"] = 999
                    (entry_dir / bc.MANIFEST_FILE).write_text(json.dumps(manifest), encoding="utf-8")

                out_restore = Path(tmp) / "restore"
                res = cache.restore(
                    key,
                    out_restore,
                    expected_paired_shots=["settings-appearance"] if scenario == "missing_required_paired_shot" else (),
                )
                self.assertFalse(res.hit)
                self.assertIsNotNone(res.corrupt_reason)
                self.assertFalse(entry_dir.exists(), "corrupt cache entry should be removed")
                self.assertFalse((out_restore / "before" / "light.png").exists())

    def test_remote_pull_and_push_hooks_are_optional_and_fail_open(self):
        with tempfile.TemporaryDirectory() as tmp:
            remote_root = Path(tmp) / "remote"
            local_a = Path(tmp) / "local_a"
            local_b = Path(tmp) / "local_b"
            key = bc.build_cache_key(nightly_sha=NIGHTLY_SHA_1)

            def push(k: bc.BaselineCacheKey, entry_dir: Path) -> bool:
                dest = remote_root / k.nightly_sha / k.key
                dest.parent.mkdir(parents=True, exist_ok=True)
                import shutil
                shutil.copytree(entry_dir, dest, dirs_exist_ok=True)
                return True

            def pull(k: bc.BaselineCacheKey, stage_dir: Path) -> bool:
                src = remote_root / k.nightly_sha / k.key
                if not src.is_dir():
                    return False
                import shutil
                shutil.copytree(src, stage_dir, dirs_exist_ok=True)
                return True

            out_seed = Path(tmp) / "seed"
            _write_before_pair(out_seed)
            cache_a = bc.BaselineCache(cache_dir=local_a, remote_push=push)
            self.assertTrue(cache_a.store(key, out_seed).stored)

            out_b = Path(tmp) / "out_b"
            cache_b = bc.BaselineCache(cache_dir=local_b, remote_pull=pull)
            res = cache_b.restore(key, out_b)
            self.assertTrue(res.hit)
            self.assertEqual(res.source, "remote")
            self.assertEqual((out_b / "before" / "light.png").read_bytes(), LIGHT_PNG)

            # Failing remote hooks never raise.
            def boom(_k, _d):
                raise RuntimeError("R2 unavailable")

            cache_c = bc.BaselineCache(cache_dir=Path(tmp) / "local_c", remote_pull=boom, remote_push=boom)
            self.assertFalse(cache_c.restore(key, Path(tmp) / "out_c").hit)
            self.assertTrue(cache_c.store(key, out_seed).stored)


class BaselineCachePruningTest(unittest.TestCase):
    def test_lru_pruning_keeps_most_recently_used_nightlies_and_respects_ttl(self):
        with tempfile.TemporaryDirectory() as tmp:
            now = [1000.0]
            cache_dir = Path(tmp) / "cache"
            cache = bc.BaselineCache(
                cache_dir=cache_dir,
                max_nightlies=2,
                max_entries=10,
                ttl_seconds=500,
                now_fn=lambda: now[0],
            )
            seed = Path(tmp) / "seed"
            _write_before_pair(seed)

            k1 = bc.build_cache_key(nightly_sha=NIGHTLY_SHA_1)
            k2 = bc.build_cache_key(nightly_sha=NIGHTLY_SHA_2)
            k3 = bc.build_cache_key(nightly_sha=NIGHTLY_SHA_3)

            self.assertTrue(cache.store(k1, seed).stored)
            now[0] = 1010.0
            self.assertTrue(cache.store(k2, seed).stored)

            # Touch k1 at t=1020 via restore() so k1 becomes MORE recent than k2!
            now[0] = 1020.0
            self.assertTrue(cache.restore(k1, Path(tmp) / "r1").hit)

            # Store k3 at t=1030 -> max_nightlies=2 must evict k2 (oldest LRU), keeping k1 and k3!
            now[0] = 1030.0
            res3 = cache.store(k3, seed)
            self.assertTrue(res3.stored)
            self.assertTrue(k1.entry_dir(cache_dir).is_dir())
            self.assertFalse((cache_dir / NIGHTLY_SHA_2).exists(), "least recently used nightly should be evicted")
            self.assertTrue(k3.entry_dir(cache_dir).is_dir())

            # Advance past TTL -> k1 expires on restore & prune.
            now[0] = 1600.0
            expired_restore = cache.restore(k1, Path(tmp) / "r_exp")
            self.assertFalse(expired_restore.hit)
            self.assertIsNone(expired_restore.corrupt_reason)
            self.assertFalse(k1.entry_dir(cache_dir).exists())

    def test_max_entries_pruning_and_stale_tmp_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp:
            now = [2000.0]
            cache_dir = Path(tmp) / "cache"
            cache = bc.BaselineCache(
                cache_dir=cache_dir,
                max_nightlies=6,
                max_entries=2,
                ttl_seconds=86400,
                now_fn=lambda: now[0],
            )
            seed = Path(tmp) / "seed"
            _write_before_pair(seed)

            keys = [bc.build_cache_key(nightly_sha=NIGHTLY_SHA_1, route_id=f"route/{i}") for i in range(3)]
            for idx, key in enumerate(keys):
                now[0] = 2000.0 + idx * 10
                self.assertTrue(cache.store(key, seed).stored)

            # Oldest entry evicted, newest 2 kept.
            self.assertFalse(keys[0].entry_dir(cache_dir).exists())
            self.assertTrue(keys[1].entry_dir(cache_dir).is_dir())
            self.assertTrue(keys[2].entry_dir(cache_dir).is_dir())

            # Stale .tmp-* directory gets cleaned up on prune.
            stale_tmp = cache_dir / NIGHTLY_SHA_1 / ".tmp-store-crashed"
            stale_tmp.mkdir(parents=True)
            os.utime(stale_tmp, (100.0, 100.0))
            now[0] = 10000.0
            cache.prune()
            self.assertFalse(stale_tmp.exists())


class HotVerifyBaselineCacheIntegrationTest(unittest.TestCase):
    def _run_built_look(
        self,
        *,
        tmp: Path,
        out_name: str,
        cache_dir: Path,
        nightly_sha: str = NIGHTLY_SHA_1,
        fresh_before: bool = False,
        ffi_baseline: dict | None = None,
        env_extra: dict[str, str] | None = None,
    ) -> tuple[int, dict, list[str], list[str]]:
        hv = _hv()
        launched_apps: list[str] = []
        theme_stages: list[str] = []
        current_app = [None]
        current_theme = ["light"]

        class FakeSide:
            name = "bc-test"
            _exists = False

            def exists(self):
                return self._exists

            def run(self, *cmd, **kwargs):
                if cmd[0] == "make":
                    self._exists = True
                    app_arg = cmd[cmd.index("--from") + 1]
                    current_app[0] = Path(app_arg).name
                    return ""
                if cmd[0] == "launch":
                    launched_apps.append(current_app[0])
                    return f"bc-test: pid {100 + len(launched_apps)}"
                if cmd[0] == "remove":
                    self._exists = False
                    return ""
                return ""

            def env(self):
                return {"CMUX_NEXT_CONFIG_FILE": str(tmp / "config.json")}

            def socket(self):
                return "/tmp/bc-test.sock"

            def app(self):
                return tmp / (current_app[0] or "copy.app")

            def remember(self, **fields):
                pass

            def stop(self):
                return []

        def shooter(_kit):
            def shoot(_pid, dest):
                Path(dest).parent.mkdir(parents=True, exist_ok=True)
                is_after = current_app[0] == "head.app"
                if current_theme[0] == "light":
                    Path(dest).write_bytes(AFTER_LIGHT_PNG if is_after else LIGHT_PNG)
                else:
                    Path(dest).write_bytes(AFTER_DARK_PNG if is_after else DARK_PNG)
                return "fake"
            return shoot

        def fake_set_theme(_sock, mode, side=None, pid=None):
            current_theme[0] = mode
            return []

        real_theme_pair = hv.theme_pair

        def spy_theme_pair(stage, *a, **kw):
            theme_stages.append(stage)
            return real_theme_pair(stage, *a, **kw)

        out = tmp / out_name
        out.mkdir(parents=True, exist_ok=True)
        head_app = tmp / "head.app"
        nightly_app = tmp / "nightly.app"
        args = type(
            "Args",
            (),
            {
                "kit": None,
                "state": None,
                "suite": None,
                "watch": False,
                "no_video": True,
                "no_page_log": True,
                "source": "sha:" + ("e" * 40),
                "prebuilt_fleet_app": str(head_app),
                "head_app": None,
                "fresh_before": fresh_before,
                "readback": False,
                "reuse_side": False,
                "keep_side": False,
            },
        )()
        planned = {
            "layers": [],
            "head": "e" * 40,
            "base": nightly_sha,
            "changed": [],
            **({"ffi_baseline": ffi_baseline} if ffi_baseline else {}),
        }
        receipt = {
            "schema": 1,
            "plan": planned,
            "app": {"commit": nightly_sha, "version": "0.1.0 100"},
            "steps": [],
            "errors": [],
            "phases": {},
        }
        env_patch = {bc.ENV_CACHE_DIR: str(cache_dir), **(env_extra or {})}
        with contextlib.ExitStack() as stack:
            for cm in (
                unittest.mock.patch.dict(os.environ, env_patch, clear=False),
                unittest.mock.patch.object(hv, "load_kit", return_value=None),
                unittest.mock.patch.object(hv, "load_steps", return_value=[]),
                unittest.mock.patch.object(hv, "steps_engine", return_value="webkit"),
                unittest.mock.patch.object(hv, "Shooter", side_effect=shooter),
                unittest.mock.patch.object(hv, "Repaint"),
                unittest.mock.patch.object(hv, "rules_for", return_value=None),
                unittest.mock.patch.object(hv, "resolve_tree", return_value=None),
                unittest.mock.patch.object(hv, "real_app", side_effect=lambda p: Path(p)),
                unittest.mock.patch.object(hv, "commit_time", return_value=None),
                unittest.mock.patch.object(hv, "set_browser_engine"),
                unittest.mock.patch.object(hv, "apply_ffi_baseline", return_value={"ok": True}),
                unittest.mock.patch.object(hv, "set_theme", side_effect=fake_set_theme),
                unittest.mock.patch.object(hv, "theme_pair", side_effect=spy_theme_pair),
                unittest.mock.patch.object(hv, "control_socket", return_value="/tmp/bc-test.sock"),
                unittest.mock.patch.object(hv, "copy_socket", return_value="/tmp/bc-test.sock"),
                unittest.mock.patch.object(hv, "until"),
                unittest.mock.patch.object(hv, "main_display_points", return_value=(1920.0, 1080.0)),
                unittest.mock.patch.object(bc, "_macos_display_scale", return_value=2.0),
                unittest.mock.patch.object(hv, "app_info", return_value={"commit": nightly_sha, "version": "0.1.0 100"}),
                unittest.mock.patch.object(hv, "head_registry", return_value=None),
                unittest.mock.patch.object(hv, "route_plan", return_value=([], {"id": "chief", "arrived": True, "passes": []})),
                unittest.mock.patch.object(hv.time, "sleep"),
            ):
                stack.enter_context(cm)
            code = hv.look(
                args,
                None,
                planned,
                FakeSide(),
                nightly_app,
                out,
                receipt,
                hv.hot().Phases(),
                hv.time.monotonic(),
                built=True,
            )
        return code, json.loads((out / "receipt.json").read_text(encoding="utf-8")), launched_apps, theme_stages

    def test_built_look_miss_populates_and_hit_skips_nightly_launch_with_identical_verdict(self):
        with tempfile.TemporaryDirectory() as tmp_str:
            tmp = Path(tmp_str)
            cache_dir = tmp / "baseline-cache"

            # 1st look: cache miss -> launches nightly.app AND head.app, captures before+after, stores cache.
            code1, rec1, launches1, stages1 = self._run_built_look(tmp=tmp, out_name="out1", cache_dir=cache_dir)
            self.assertEqual(code1, 0, rec1)
            self.assertEqual(launches1, ["nightly.app", "head.app"])
            self.assertEqual(stages1, ["before", "after"])
            self.assertFalse(rec1["baseline_cache"]["hit"])
            self.assertTrue(rec1["baseline_cache"]["stored"])
            self.assertFalse(rec1["baseline_cache"]["saved_before_run"])
            self.assertFalse(rec1["baseline_cache"]["skipped_before_app_launch"])

            # 2nd look: cache hit -> SKIPS nightly.app completely, runs after ONLY!
            code2, rec2, launches2, stages2 = self._run_built_look(tmp=tmp, out_name="out2", cache_dir=cache_dir)
            self.assertEqual(code2, 0, rec2)
            self.assertEqual(launches2, ["head.app"], "NIGHTLY app launch must be completely skipped on cache hit")
            self.assertEqual(stages2, ["after"], "before theme_pair must be skipped on cache hit")
            self.assertTrue(rec2["baseline_cache"]["hit"])
            self.assertTrue(rec2["baseline_cache"]["saved_before_run"])
            self.assertTrue(rec2["baseline_cache"]["skipped_before_app_launch"])
            self.assertEqual(rec2["baseline_cache"]["nightly_sha"], NIGHTLY_SHA_1)
            self.assertEqual(rec2["baseline_cache"]["key"], rec1["baseline_cache"]["key"])
            self.assertNotIn("before", rec2["phases"])

            # Downstream ui_proof_verdict.build_record produces 100% identical visual/capture/baseline verdict!
            proof1 = ui_proof_verdict.build_record(tmp / "out1", repo="manaflow-ai/cmux", pr=99, head="e" * 40, now=1700000000.0)
            proof2 = ui_proof_verdict.build_record(tmp / "out2", repo="manaflow-ai/cmux", pr=99, head="e" * 40, now=1700000000.0)
            self.assertEqual(proof1["verdict"], "pass")
            self.assertEqual(proof2["verdict"], "pass")
            self.assertEqual(proof1["captures"], proof2["captures"])
            self.assertEqual(proof1["visual"], proof2["visual"])
            self.assertEqual(proof1["baseline"], proof2["baseline"])

    def test_corrupt_cache_in_look_auto_falls_back_to_fresh_before(self):
        with tempfile.TemporaryDirectory() as tmp_str:
            tmp = Path(tmp_str)
            cache_dir = tmp / "baseline-cache"

            code1, rec1, _, _ = self._run_built_look(tmp=tmp, out_name="out1", cache_dir=cache_dir)
            self.assertEqual(code1, 0)
            key = rec1["baseline_cache"]["key"]

            # Corrupt cached before/light.png on disk.
            cached_light = cache_dir / NIGHTLY_SHA_1 / key / bc.FILES_SUBDIR / "before" / "light.png"
            cached_light.write_bytes(b"corrupted-garbage")

            # 2nd look must safely fall back to running fresh before and repopulate cache.
            code2, rec2, launches2, stages2 = self._run_built_look(tmp=tmp, out_name="out2", cache_dir=cache_dir)
            self.assertEqual(code2, 0, rec2)
            self.assertEqual(launches2, ["nightly.app", "head.app"])
            self.assertEqual(stages2, ["before", "after"])
            self.assertFalse(rec2["baseline_cache"]["hit"])
            self.assertTrue(rec2["baseline_cache"].get("corrupt_fallback"))
            self.assertTrue(rec2["baseline_cache"]["stored"])

            # 3rd look hits the healed cache!
            code3, rec3, launches3, stages3 = self._run_built_look(tmp=tmp, out_name="out3", cache_dir=cache_dir)
            self.assertEqual(code3, 0)
            self.assertEqual(launches3, ["head.app"])
            self.assertEqual(stages3, ["after"])
            self.assertTrue(rec3["baseline_cache"]["hit"])

    def test_bypass_flags_in_look(self):
        with tempfile.TemporaryDirectory() as tmp_str:
            tmp = Path(tmp_str)
            cache_dir = tmp / "baseline-cache"

            # Populate cache first.
            code1, _, _, _ = self._run_built_look(tmp=tmp, out_name="seed", cache_dir=cache_dir)
            self.assertEqual(code1, 0)

            # --fresh-before bypasses warm cache.
            code_f, rec_f, launches_f, stages_f = self._run_built_look(
                tmp=tmp, out_name="fresh", cache_dir=cache_dir, fresh_before=True,
            )
            self.assertEqual(code_f, 0)
            self.assertEqual(launches_f, ["nightly.app", "head.app"])
            self.assertEqual(stages_f, ["before", "after"])
            self.assertEqual(rec_f["baseline_cache"]["bypass_reason"], "fresh-before")
            self.assertFalse(rec_f["baseline_cache"]["hit"])

            # CMUX_HOT_VERIFY_BASELINE_CACHE=0 bypasses warm cache.
            code_d, rec_d, launches_d, _ = self._run_built_look(
                tmp=tmp, out_name="disabled", cache_dir=cache_dir, env_extra={bc.ENV_ENABLED: "0"},
            )
            self.assertEqual(code_d, 0)
            self.assertEqual(launches_d, ["nightly.app", "head.app"])
            self.assertEqual(rec_d["baseline_cache"]["bypass_reason"], "disabled")

            # Mutated base (ffi_baseline) bypasses warm cache.
            code_m, rec_m, launches_m, _ = self._run_built_look(
                tmp=tmp, out_name="ffi", cache_dir=cache_dir, ffi_baseline={"release": "r1"},
            )
            self.assertEqual(code_m, 0)
            self.assertEqual(launches_m, ["nightly.app", "head.app"])
            self.assertEqual(rec_m["baseline_cache"]["bypass_reason"], "ffi-baseline")

            # Dirty nightly_sha bypasses cache.
            code_s, rec_s, launches_s, _ = self._run_built_look(
                tmp=tmp, out_name="dirty", cache_dir=cache_dir, nightly_sha=f"{NIGHTLY_SHA_1}-dirty",
            )
            self.assertEqual(code_s, 0)
            self.assertEqual(launches_s, ["nightly.app", "head.app"])
            self.assertEqual(rec_s["baseline_cache"]["bypass_reason"], "dirty-nightly-sha")

    def test_hotswap_web_look_with_route_and_paired_steps_restores_before_and_opens_route_after(self):
        hv = _hv()
        with tempfile.TemporaryDirectory() as tmp_str:
            tmp = Path(tmp_str)
            cache_dir = tmp / "baseline-cache"

            def run_once(out_name: str):
                arrive_calls: list[tuple[str, list]] = []
                theme_calls: list[tuple[str, bool]] = []
                applied_web = [False]
                current_theme = ["light"]

                class FakeSide:
                    name = "web-bc"

                    def exists(self):
                        return False

                    def run(self, *cmd, **kwargs):
                        return "web-bc: pid 201" if cmd[0] == "launch" else ""

                    def env(self):
                        return {"CMUX_NEXT_CONFIG_FILE": str(tmp / "config.json")}

                    def socket(self):
                        return "/tmp/web-bc.sock"

                    def app(self):
                        return tmp / "nightly.app"

                    def remember(self, **fields):
                        pass

                    def stop(self):
                        return []

                def shooter(_kit):
                    def shoot(_pid, dest):
                        p = Path(dest)
                        p.parent.mkdir(parents=True, exist_ok=True)
                        if p.parent.name == "steps":
                            p.write_bytes(STEP_AFTER_PNG if applied_web[0] else STEP_BEFORE_PNG)
                        elif current_theme[0] == "light":
                            p.write_bytes(AFTER_LIGHT_PNG if applied_web[0] else LIGHT_PNG)
                        else:
                            p.write_bytes(AFTER_DARK_PNG if applied_web[0] else DARK_PNG)
                        return "fake"
                    return shoot

                def fake_arrive(stage, rsteps, sock, side, info, env=None):
                    arrive_calls.append((stage, list(rsteps)))
                    info.setdefault("passes", []).append({"stage": stage, "ok": True, "steps": []})
                    info["arrived"] = True
                    return True

                def fake_apply_web(*_a, **_kw):
                    applied_web[0] = True
                    return {"how": "published bundles", "key": "k" * 64}

                def fake_set_theme(_sock, mode, *_a, **_kw):
                    current_theme[0] = mode
                    return []

                real_tp = hv.theme_pair

                def spy_tp(stage, *a, **kw):
                    theme_calls.append((stage, bool(kw.get("first_changed", False))))
                    return real_tp(stage, *a, **kw)

                out = tmp / out_name
                out.mkdir(parents=True, exist_ok=True)
                args = type(
                    "Args",
                    (),
                    {
                        "kit": None,
                        "state": None,
                        "suite": None,
                        "watch": False,
                        "no_video": True,
                        "no_page_log": True,
                        "source": "sha:" + ("f" * 40),
                        "prebuilt_fleet_app": None,
                        "head_app": None,
                        "fresh_before": False,
                        "readback": False,
                        "reuse_side": False,
                        "keep_side": False,
                    },
                )()
                planned = {
                    "layers": ["web"],
                    "head": "f" * 40,
                    "base": NIGHTLY_SHA_1,
                    "changed": ["webviews/src/pages/settings/Appearance.tsx"],
                }
                receipt = {
                    "schema": 1,
                    "plan": planned,
                    "app": {"commit": NIGHTLY_SHA_1, "version": "0.1.0 100"},
                    "steps": [],
                    "errors": [],
                    "phases": {},
                }
                route_steps = [{"cmux": ["ui", "goto", "settings/appearance"]}]
                route_info = {
                    "id": "settings/appearance",
                    "surface": {"category": "appearance", "title": "Appearance"},
                    "arrived": False,
                    "passes": [],
                }
                with contextlib.ExitStack() as stack:
                    for cm in (
                        unittest.mock.patch.dict(os.environ, {bc.ENV_CACHE_DIR: str(cache_dir)}, clear=False),
                        unittest.mock.patch.object(hv, "load_kit", return_value=None),
                        unittest.mock.patch.object(hv, "load_steps", return_value=[{"shot": "settings-appearance"}]),
                        unittest.mock.patch.object(hv, "steps_engine", return_value="webkit"),
                        unittest.mock.patch.object(hv, "Shooter", side_effect=shooter),
                        unittest.mock.patch.object(hv, "Repaint"),
                        unittest.mock.patch.object(hv, "rules_for", return_value=None),
                        unittest.mock.patch.object(hv, "resolve_tree", return_value=None),
                        unittest.mock.patch.object(hv, "commit_time", return_value=None),
                        unittest.mock.patch.object(hv, "set_browser_engine"),
                        unittest.mock.patch.object(hv, "set_theme", side_effect=fake_set_theme),
                        unittest.mock.patch.object(hv, "theme_pair", side_effect=spy_tp),
                        unittest.mock.patch.object(hv, "arrive", side_effect=fake_arrive),
                        unittest.mock.patch.object(hv, "apply_web", side_effect=fake_apply_web),
                        unittest.mock.patch.object(hv, "LookWebPrefetch", return_value=None),
                        unittest.mock.patch.object(hv, "control_socket", return_value="/tmp/web-bc.sock"),
                        unittest.mock.patch.object(hv, "copy_socket", return_value="/tmp/web-bc.sock"),
                        unittest.mock.patch.object(hv, "until"),
                        unittest.mock.patch.object(hv, "main_display_points", return_value=(1920.0, 1080.0)),
                        unittest.mock.patch.object(bc, "_macos_display_scale", return_value=2.0),
                        unittest.mock.patch.object(hv, "app_info", return_value={"commit": NIGHTLY_SHA_1, "version": "0.1.0 100"}),
                        unittest.mock.patch.object(hv, "head_registry", return_value=None),
                        unittest.mock.patch.object(hv, "route_plan", return_value=(route_steps, dict(route_info))),
                        unittest.mock.patch.object(hv.time, "sleep"),
                    ):
                        stack.enter_context(cm)
                    code = hv.look(
                        args,
                        None,
                        planned,
                        FakeSide(),
                        tmp / "nightly.app",
                        out,
                        receipt,
                        hv.hot().Phases(),
                        hv.time.monotonic(),
                        built=False,
                    )
                return code, json.loads((out / "receipt.json").read_text(encoding="utf-8")), arrive_calls, theme_calls

            code1, rec1, arrives1, themes1 = run_once("web1")
            self.assertEqual(code1, 0, rec1)
            self.assertEqual([a[0] for a in arrives1], ["before"])
            self.assertEqual(themes1, [("before", False), ("after", True)])
            self.assertTrue(rec1["baseline_cache"]["stored"])
            self.assertIn("before/steps/settings-appearance.png", rec1["baseline_cache"]["stored_files"])

            code2, rec2, arrives2, themes2 = run_once("web2")
            self.assertEqual(code2, 0, rec2)
            self.assertTrue(rec2["baseline_cache"]["hit"])
            self.assertTrue(rec2["baseline_cache"]["saved_before_run"])
            self.assertEqual([a[0] for a in arrives2], ["after"], "must navigate route after overlay when before was cached")
            self.assertEqual(themes2, [("after", False)], "after first_changed must be False when before was skipped")
            self.assertTrue(rec2["route"]["arrived"])
            self.assertEqual(
                (tmp / "web2" / "before" / "steps" / "settings-appearance.png").read_bytes(),
                STEP_BEFORE_PNG,
            )
            self.assertEqual(
                (tmp / "web2" / "steps" / "settings-appearance.png").read_bytes(),
                STEP_AFTER_PNG,
            )

    def test_flow_look_caches_before_video_gif_and_shots_and_skips_flow_before_on_hit(self):
        hv = _hv()
        with tempfile.TemporaryDirectory() as tmp_str:
            tmp = Path(tmp_str)
            cache_dir = tmp / "baseline-cache"

            def run_flow_once(out_name: str):
                flow_stages: list[str] = []
                gif_stages: list[str] = []
                current_theme = ["light"]
                after_app = [False]

                class FakeSide:
                    name = "flow-bc"
                    _exists = False

                    def exists(self):
                        return self._exists

                    def run(self, *cmd, **kwargs):
                        if cmd[0] == "make":
                            self._exists = True
                            after_app[0] = Path(cmd[cmd.index("--from") + 1]).name == "head.app"
                            return ""
                        if cmd[0] == "launch":
                            return "flow-bc: pid 301"
                        if cmd[0] == "remove":
                            self._exists = False
                            return ""
                        return ""

                    def env(self):
                        return {"CMUX_NEXT_CONFIG_FILE": str(tmp / "config.json")}

                    def socket(self):
                        return "/tmp/flow-bc.sock"

                    def app(self):
                        return tmp / ("head.app" if after_app[0] else "nightly.app")

                    def remember(self, **fields):
                        pass

                    def stop(self):
                        return []

                class FakeVideo:
                    running = False
                    recorder = None
                    self_recording = True
                    name = "fake-video"

                    def __init__(self, folder, kit, stage="video", sock=None):
                        self.folder, self.stage = Path(folder), stage
                        self.facts = {"window": True}

                    def start(self, pid):
                        return 1

                    def stop(self):
                        mp4 = self.folder / f"{self.stage}.mp4"
                        mp4.parent.mkdir(parents=True, exist_ok=True)
                        mp4.write_bytes(f"mp4-{self.stage}".encode())
                        return mp4

                    def abandon(self):
                        pass

                def shooter(_kit):
                    def shoot(_pid, dest):
                        Path(dest).parent.mkdir(parents=True, exist_ok=True)
                        if current_theme[0] == "light":
                            Path(dest).write_bytes(AFTER_LIGHT_PNG if after_app[0] else LIGHT_PNG)
                        else:
                            Path(dest).write_bytes(AFTER_DARK_PNG if after_app[0] else DARK_PNG)
                        return "fake"
                    return shoot

                def fake_set_theme(_sock, mode, *_a, **_kw):
                    current_theme[0] = mode
                    return []

                def fake_run_kit_steps(kit, steps, pid, sock, app, work, **_kw):
                    shots_dir = Path(work) / "steps"
                    shots_dir.mkdir(parents=True, exist_ok=True)
                    is_after = after_app[0]
                    (shots_dir / "s1.png").write_bytes(FLOW_AFTER_PNG if is_after else FLOW_BEFORE_PNG)
                    return [{"name": "s1", "ok": True, "shot": "steps/s1.png"}]

                real_flow_pass = hv.flow_pass

                def spy_flow_pass(stage, *a, **kw):
                    flow_stages.append(stage)
                    return real_flow_pass(stage, *a, **kw)

                def fake_make_gif(mp4: Path, gif: Path):
                    gif_stages.append(gif.stem)
                    gif.write_bytes(f"GIF89a-{gif.stem}".encode())
                    return None

                out = tmp / out_name
                out.mkdir(parents=True, exist_ok=True)
                flow_def = {"name": "demo-flow", "steps": [{"shot": "s1"}]}
                flow_info = {
                    "name": "demo-flow",
                    "matched_paths": ["Packages/macOS/A.swift"],
                    "steps_source": "look-flows/demo-flow.json",
                    "gif": False,
                    "errors": [],
                }
                args = type(
                    "Args",
                    (),
                    {
                        "kit": "/fake/kit",
                        "state": None,
                        "suite": None,
                        "watch": False,
                        "no_video": False,
                        "no_page_log": True,
                        "source": "sha:" + ("d" * 40),
                        "prebuilt_fleet_app": str(tmp / "head.app"),
                        "head_app": None,
                        "fresh_before": False,
                        "readback": False,
                        "reuse_side": False,
                        "keep_side": False,
                    },
                )()
                planned = {"layers": [], "head": "d" * 40, "base": NIGHTLY_SHA_1, "changed": ["Packages/macOS/A.swift"]}
                receipt = {
                    "schema": 1,
                    "plan": planned,
                    "app": {"commit": NIGHTLY_SHA_1, "version": "0.1.0 100"},
                    "steps": [],
                    "errors": [],
                    "phases": {},
                }
                kit_mock = unittest.mock.Mock(__file__="/fake/kit/nightly_steps.py")
                with contextlib.ExitStack() as stack:
                    for cm in (
                        unittest.mock.patch.dict(os.environ, {bc.ENV_CACHE_DIR: str(cache_dir)}, clear=False),
                        unittest.mock.patch.object(hv, "load_kit", return_value=kit_mock),
                        unittest.mock.patch.object(hv, "choose_flow", return_value=(flow_def, flow_def["steps"], dict(flow_info))),
                        unittest.mock.patch.object(hv, "prepare_kit_home", return_value=({}, unittest.mock.Mock(notes={}))),
                        unittest.mock.patch.object(hv, "kit_launch_args", return_value=[]),
                        unittest.mock.patch.object(hv, "steps_engine", return_value="webkit"),
                        unittest.mock.patch.object(hv, "Shooter", side_effect=shooter),
                        unittest.mock.patch.object(hv, "Video", FakeVideo),
                        unittest.mock.patch.object(hv, "Repaint"),
                        unittest.mock.patch.object(hv, "rules_for", return_value=None),
                        unittest.mock.patch.object(hv, "resolve_tree", return_value=None),
                        unittest.mock.patch.object(hv, "real_app", side_effect=lambda p: Path(p)),
                        unittest.mock.patch.object(hv, "commit_time", return_value=None),
                        unittest.mock.patch.object(hv, "set_browser_engine"),
                        unittest.mock.patch.object(hv, "set_theme", side_effect=fake_set_theme),
                        unittest.mock.patch.object(hv, "run_kit_steps", side_effect=fake_run_kit_steps),
                        unittest.mock.patch.object(hv, "flow_pass", side_effect=spy_flow_pass),
                        unittest.mock.patch.object(hv, "make_flow_gif", side_effect=fake_make_gif),
                        unittest.mock.patch.object(hv.shutil, "which", return_value="/usr/bin/ffmpeg"),
                        unittest.mock.patch.object(hv, "control_socket", return_value="/tmp/flow-bc.sock"),
                        unittest.mock.patch.object(hv, "copy_socket", return_value="/tmp/flow-bc.sock"),
                        unittest.mock.patch.object(hv, "until"),
                        unittest.mock.patch.object(hv, "main_display_points", return_value=(1920.0, 1080.0)),
                        unittest.mock.patch.object(bc, "_macos_display_scale", return_value=2.0),
                        unittest.mock.patch.object(hv, "app_info", return_value={"commit": NIGHTLY_SHA_1, "version": "0.1.0 100"}),
                        unittest.mock.patch.object(hv, "head_registry", return_value=None),
                        unittest.mock.patch.object(hv, "route_plan", return_value=([], {"id": None, "arrived": True, "passes": []})),
                        unittest.mock.patch.object(hv.time, "sleep"),
                    ):
                        stack.enter_context(cm)
                    code = hv.look(
                        args,
                        None,
                        planned,
                        FakeSide(),
                        tmp / "nightly.app",
                        out,
                        receipt,
                        hv.hot().Phases(),
                        hv.time.monotonic(),
                        built=True,
                    )
                return code, json.loads((out / "receipt.json").read_text(encoding="utf-8")), flow_stages, gif_stages

            code1, rec1, fstages1, gstages1 = run_flow_once("flow1")
            self.assertEqual(code1, 0, rec1)
            self.assertEqual(fstages1, ["before", "after"])
            self.assertEqual(gstages1, ["before", "after"])
            self.assertTrue(rec1["baseline_cache"]["stored"])
            self.assertIn("flow/before.gif", rec1["baseline_cache"]["stored_files"])

            code2, rec2, fstages2, gstages2 = run_flow_once("flow2")
            self.assertEqual(code2, 0, rec2)
            self.assertEqual(fstages2, ["after"], "flow-before must be skipped on cache hit")
            self.assertEqual(gstages2, ["after"], "before.gif must be restored from cache without re-encoding")
            self.assertTrue(rec2["baseline_cache"]["hit"])
            self.assertEqual((tmp / "flow2" / "flow" / "before.gif").read_bytes(), b"GIF89a-before")
            self.assertEqual((tmp / "flow2" / "flow" / "before-s1.png").read_bytes(), FLOW_BEFORE_PNG)

            # build_proof_record produces identical flow diffs on both!
            p1 = hv.build_proof_record(ui_proof_verdict, tmp / "flow1", repo="manaflow-ai/cmux", pr=10, head="d" * 40, now=1700000000.0)
            p2 = hv.build_proof_record(ui_proof_verdict, tmp / "flow2", repo="manaflow-ai/cmux", pr=10, head="d" * 40, now=1700000000.0)
            self.assertEqual(p1["verdict"], "pass")
            self.assertEqual(p2["verdict"], "pass")
            self.assertEqual(p1["captures"], p2["captures"])
            self.assertEqual(p1["visual"], p2["visual"])

    def test_cli_parses_fresh_before_flag(self):
        hv = _hv()
        captured = {}

        def fake_cmd(args):
            captured["fresh_before"] = args.fresh_before
            return 0

        with unittest.mock.patch.object(hv, "command_look_recorded", side_effect=fake_cmd):
            rc = hv.main(["look", "--source", "sha:" + ("a" * 40), "--app", "/tmp/a.app", "--out", "/tmp/out", "--fresh-before"])
        self.assertEqual(rc, 0)
        self.assertTrue(captured["fresh_before"])




class HotVerifyOriginHeadsAndShortCommitTest(unittest.TestCase):
    def test_origin_heads_prefers_local_refs_before_ls_remote(self):
        hv = _hv()
        head = "a" * 40
        calls = []
        def fake_git(repo, *args, **kwargs):
            calls.append(args)
            if args[:2] == ("for-each-ref", "--format=%(objectname)"):
                return head + "\n"
            raise AssertionError(f"unexpected git call: {args}")
        with unittest.mock.patch.object(hv, "git", side_effect=fake_git):
            tips = hv.origin_heads(Path("/tmp"), head, pr=90863)
        self.assertIn(head, tips)
        self.assertEqual(len(calls), 1)

    def test_short_7char_nightly_commit_resolves_from_planned_base(self):
        src = (Path(__file__).resolve().parents[1] / "hot-verify.py").read_text()
        self.assertIn("re.fullmatch(r\"[0-9a-fA-F]{7,39}\", nightly_sha_raw)", src)
        self.assertIn("planned_base.lower().startswith(nightly_sha_raw.lower())", src)

if __name__ == "__main__":
    unittest.main()
