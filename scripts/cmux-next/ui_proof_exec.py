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
REPO_ROOT = HERE.parents[1]
DEFAULT_HOT_VERIFY = HERE / "hot-verify.py"
DEFAULT_CLIP_TOOL = HERE / "ui_proof_clip.py"

# Step kinds executed natively by hot-verify.py without --kit (scripts/cmux-next/hot-verify.py run_steps).
BUILTIN_STEP_KINDS = frozenset({"action", "rpc", "cmux", "wait", "shot", "waitFor"})
# Step kinds requiring the capture kit (--kit -> nightly_steps.py).
KIT_ONLY_STEP_KINDS = frozenset({"click", "look", "scroll", "key", "type", "hover", "move", "chat", "recording"})


def _translate_step(raw: dict[str, Any]) -> list[dict[str, Any]]:
    """Convert one declarative Host-World suite step into one or more runner-valid steps."""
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
        # Matches cmuxterm-hq build-fleet/pr_capture/nightly_steps.py check_scroll contract:
        # {"scroll": {"element": {"role": "AXWebArea"}, "direction": "up"|"down", "pages": 1..N}}
        pages = max(1, min(5, round(abs(delta_y) / 800)))
        step["scroll"] = {
            "element": {"role": "AXWebArea"},
            "direction": "up" if delta_y < 0 else "down",
            "pages": pages,
        }

    out = [step]
    wait_ms = raw.get("wait_ms")
    if isinstance(wait_ms, (int, float)) and wait_ms > 0:
        out.append({"wait": round(float(wait_ms) / 1000.0, 3)})
    return out


def _step_kind(step: dict[str, Any]) -> str | None:
    for key in (*BUILTIN_STEP_KINDS, *KIT_ONLY_STEP_KINDS):
        if key in step:
            return key
    return None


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
    compare = bool(capture.get("before_after", True))
    kit_kinds = sorted({k for st in (*steps, *cleanup) if (k := _step_kind(st)) in KIT_ONLY_STEP_KINDS})
    flow: dict[str, Any] = {
        "schema": "cmux.host-world-flow.v1",
        "suite": suite["name"],
        "title": suite.get("title", suite["name"]),
        "why": suite.get("why", ""),
        "backend": suite.get("backend", "host-world-native"),
        "fps": int(capture.get("fps") or 120),
        "compare": compare,
        "requires_kit": bool(kit_kinds or compare or cleanup),
        "kit_step_kinds": kit_kinds,
        "host_world_env": dict(fixture_manifest.get("env") or {}),
        "steps": steps,
    }
    if cleanup:
        flow["cleanup"] = cleanup
    return flow


def build_look_command(
    flow_path: Path,
    look_out: Path,
    *,
    hot_verify: Path = DEFAULT_HOT_VERIFY,
    source: str | None = None,
    app_path: Path | None = None,
    head_app: Path | None = None,
    kit_dir: Path | None = None,
    pr: str | None = None,
    head: str | None = None,
    readback: bool = False,
) -> list[str]:
    """Build a valid `hot-verify.py look` argv matching its real argparse contract."""
    if app_path is None:
        raise ValueError("execute_suite requires app_path (--app) for `hot-verify.py look`")
    resolved_source = source
    if not resolved_source:
        if pr:
            resolved_source = f"pr:{pr}"
        elif head:
            resolved_source = f"sha:{head}"
        else:
            resolved_source = f"dir:{REPO_ROOT}"
    cmd = [
        sys.executable,
        "-I",
        str(hot_verify),
        "look",
        "--source",
        resolved_source,
        "--app",
        str(app_path),
        "--out",
        str(look_out),
        "--state",
        str(flow_path),
    ]
    if head_app is not None:
        cmd += ["--head-app", str(head_app)]
    if kit_dir is not None:
        cmd += ["--kit", str(kit_dir)]
    if pr:
        cmd += ["--pr", str(pr)]
    if readback:
        cmd += ["--readback"]
    return cmd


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


def _receipt_failure(look_out: Path) -> str | None:
    """Inspect `hot-verify.py` receipt.json for look errors, failed steps, or video errors."""
    receipt_path = look_out / "receipt.json"
    if not receipt_path.is_file():
        return None
    try:
        receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        return f"invalid receipt.json: {exc}"
    if not isinstance(receipt, dict):
        return "receipt.json is not a JSON object"
    errors = [str(e) for e in (receipt.get("errors") or []) if e]
    if errors:
        return "; ".join(errors)[:400]
    failed_steps = [
        f"step {s.get('index')} ({s.get('name') or s.get('kind')})"
        for s in (receipt.get("steps") or [])
        if isinstance(s, dict) and s.get("ok") is False
    ]
    if failed_steps:
        return "failed steps: " + ", ".join(failed_steps)[:360]
    video = receipt.get("video")
    if isinstance(video, dict) and video.get("error"):
        return f"video error: {video['error']}"[:400]
    return None


def execute_suite(
    suite: dict[str, Any],
    fixture_manifest: dict[str, Any],
    suite_out: Path,
    *,
    hot_verify: Path = DEFAULT_HOT_VERIFY,
    clip_tool: Path = DEFAULT_CLIP_TOOL,
    source: str | None = None,
    pr: str | None = None,
    head: str | None = None,
    app_path: Path | None = None,
    head_app: Path | None = None,
    kit_dir: Path | None = None,
    readback: bool = False,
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
    base_result: dict[str, Any] = {
        "suite": suite["name"],
        "backend": suite["backend"],
        "fps": suite["capture"]["fps"],
        "fixture_digest": fixture_manifest["digest_sha256"],
        "fixture_manifest": str(suite_out / "fixture" / "host-world-fixture.json"),
        "flow_path": str(flow_path),
        "look_out": str(look_out),
    }

    if app_path is None:
        return {**base_result, "status": "failed", "error": "--app is required for --execute"}
    if flow.get("kit_step_kinds") and kit_dir is None:
        kinds = ", ".join(flow["kit_step_kinds"])
        return {
            **base_result,
            "status": "failed",
            "error": f"suite {suite['name']} uses kit steps ({kinds}) and requires --kit DIR",
        }

    cmd = build_look_command(
        flow_path,
        look_out,
        hot_verify=hot_verify,
        source=source,
        app_path=app_path,
        head_app=head_app,
        kit_dir=kit_dir,
        pr=pr,
        head=head,
        readback=readback,
    )

    env = os.environ.copy()
    for k, v in (flow.get("host_world_env") or {}).items():
        if isinstance(k, str) and isinstance(v, (str, int, float, bool)):
            env[k] = str(v)
    if cmux_cli:
        env["CMUX_CU_CLI"] = cmux_cli

    done = subprocess.run(cmd, env=env, capture_output=True, text=True, check=False)
    result: dict[str, Any] = {
        **base_result,
        "look_exit": done.returncode,
        "status": "executed" if done.returncode == 0 else "failed",
    }
    if done.returncode != 0:
        result["error"] = ((done.stderr or done.stdout or "").strip())[-400:]
        return result

    receipt_err = _receipt_failure(look_out)
    if receipt_err:
        result["status"] = "look_failed"
        result["error"] = receipt_err
        return result

    clip, timestamps = _pick_clip(look_out)
    if clip is not None:
        result["clip_path"] = str(clip)
    if package_clip:
        if clip is None:
            result["status"] = "missing_clip"
            result["error"] = f"no recorded clip found under {look_out}"
            return result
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
