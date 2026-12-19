#!/usr/bin/env python3
"""Host-World UI-proof suite flow compiler and executor.

Bridges declarative scenario suites (`scripts/cmux-next/ui-proof-suites/*.json`, schema
`cmux.ui-proof-suite.v1`) and their materialized Host-World fixtures (`host-world-fixture.json`)
directly into executable `hot-verify.py --state` flows and `ui_proof_clip.py package` proof bundles.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
DEFAULT_HOT_VERIFY = HERE / "hot-verify.py"
DEFAULT_CLIP_TOOL = HERE / "ui_proof_clip.py"


def _translate_step(raw: dict[str, Any]) -> list[dict[str, Any]]:
    """Convert one declarative Host-World suite step into one or more `hot-verify` steps."""
    step = {k: v for k, v in raw.items() if k not in ("wait_ms", "keyframe")}
    action = step.get("action")
    if isinstance(action, str) and action.startswith("key."):
        key_name = action.split(".", 1)[1].strip()
        step.pop("action", None)
        step.pop("args", None)
        step["key"] = key_name or "escape"
    elif action == "scroll.fling":
        args = step.pop("args", {}) if isinstance(step.get("args"), dict) else {}
        step.pop("action", None)
        delta_y = int(args.get("delta_y") or -1200)
        step["scroll"] = {
            "direction": "up" if delta_y < 0 else "down",
            "amount": max(1, abs(delta_y) // 400),
        }

    out = [step]
    wait_ms = raw.get("wait_ms")
    if isinstance(wait_ms, (int, float)) and wait_ms > 0:
        out.append({"wait": round(float(wait_ms) / 1000.0, 3)})
    return out


def suite_to_flow(suite: dict[str, Any], fixture_manifest: dict[str, Any]) -> dict[str, Any]:
    """Compile a Host-World suite + materialized fixture manifest into a `hot-verify --state` flow."""
    raw_steps = fixture_manifest.get("steps") or suite.get("steps") or []
    steps: list[dict[str, Any]] = []
    for item in raw_steps:
        if isinstance(item, dict):
            steps.extend(_translate_step(item))

    raw_cleanup = fixture_manifest.get("cleanup") or suite.get("cleanup") or []
    cleanup: list[dict[str, Any]] = []
    for item in raw_cleanup:
        if isinstance(item, dict):
            cleanup.extend(_translate_step(item))

    capture = suite.get("capture") or {}
    flow: dict[str, Any] = {
        "schema": "cmux.host-world-flow.v1",
        "suite": suite["name"],
        "title": suite.get("title", suite["name"]),
        "why": suite.get("why", ""),
        "backend": suite.get("backend", "host-world-native"),
        "fps": int(capture.get("fps") or 120),
        "compare": bool(capture.get("before_after", True)),
        "host_world_env": dict(fixture_manifest.get("env") or {}),
        "steps": steps,
    }
    if cleanup:
        flow["cleanup"] = cleanup
    return flow


def _pick_clip(look_out: Path) -> tuple[Path | None, Path | None]:
    candidates = (
        ("flow/after.mp4", "flow/.after-timestamps.json"),
        ("video.mp4", ".video-timestamps.json"),
        ("flow/before.mp4", "flow/.before-timestamps.json"),
    )
    for clip_rel, ts_rel in candidates:
        clip = look_out / clip_rel
        if clip.is_file() and clip.stat().st_size > 0:
            ts = look_out / ts_rel
            return clip, (ts if ts.is_file() else None)
    return None, None


def execute_suite(
    suite: dict[str, Any],
    fixture_manifest: dict[str, Any],
    suite_out: Path,
    *,
    hot_verify: Path = DEFAULT_HOT_VERIFY,
    clip_tool: Path = DEFAULT_CLIP_TOOL,
    pr: str | None = None,
    head: str | None = None,
    app_path: Path | None = None,
    cmux_cli: str | None = None,
    package_clip: bool = True,
) -> dict[str, Any]:
    """Execute one materialized Host-World suite via `hot-verify.py` and package its clip proof."""
    suite_out = Path(suite_out)
    suite_out.mkdir(parents=True, exist_ok=True)
    flow = suite_to_flow(suite, fixture_manifest)
    flow_path = suite_out / "flow.json"
    flow_path.write_text(json.dumps(flow, indent=2) + "\n", encoding="utf-8")

    look_out = suite_out / "look"
    look_out.mkdir(parents=True, exist_ok=True)
    cmd = [sys.executable, "-I", str(hot_verify), "look", "--state", str(flow_path), "--out", str(look_out)]
    if pr:
        cmd += ["--pr", str(pr)]
    if head:
        cmd += ["--head", str(head)]
    if app_path is not None:
        cmd += ["--head-app", str(app_path)]

    env = os.environ.copy()
    if cmux_cli:
        env["CMUX_CU_CLI"] = cmux_cli
    done = subprocess.run(cmd, env=env, capture_output=True, text=True, check=False)
    result: dict[str, Any] = {
        "suite": suite["name"],
        "backend": suite["backend"],
        "fps": suite["capture"]["fps"],
        "fixture_digest": fixture_manifest["digest_sha256"],
        "fixture_manifest": str(suite_out / "fixture" / "host-world-fixture.json"),
        "flow_path": str(flow_path),
        "look_out": str(look_out),
        "look_exit": done.returncode,
        "status": "executed" if done.returncode == 0 else "failed",
    }
    if done.returncode != 0:
        result["error"] = ((done.stderr or done.stdout or "").strip())[-400:]
        return result

    clip, timestamps = _pick_clip(look_out)
    if clip is not None:
        result["clip_path"] = str(clip)
    if package_clip and clip is not None:
        proof_dir = suite_out / "proof"
        pkg_cmd = [
            sys.executable,
            "-I",
            str(clip_tool),
            "package",
            "--suite",
            suite["name"],
            "--out",
            str(proof_dir),
            "--clip",
            str(clip),
            "--fps",
            str(int(suite["capture"].get("fps") or 120)),
            "--why",
            str(suite.get("why") or ""),
            "--backend",
            str(suite.get("backend") or "host-world-native"),
            "--budgets",
            json.dumps(suite.get("budgets") or {}),
            "--json",
        ]
        if timestamps is not None:
            pkg_cmd += ["--timestamps", str(timestamps)]
        pkg = subprocess.run(pkg_cmd, env=env, capture_output=True, text=True, check=False)
        result["proof_dir"] = str(proof_dir)
        result["package_exit"] = pkg.returncode
        if pkg.returncode != 0:
            result["status"] = "package_failed"
            result["error"] = ((pkg.stderr or pkg.stdout or "").strip())[-400:]
    return result
