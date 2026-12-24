#!/usr/bin/env python3
"""Host-World UI-proof suite flow compiler and executor.

Bridges declarative scenario suites (`scripts/cmux-next/ui-proof-suites/*.json`, schema
`cmux.ui-proof-suite.v1`) and their materialized Host-World fixtures (`host-world-fixture.json`)
into executable `hot-verify.py --state` native macOS flows (`ui_proof_clip.py package` bundles)
and fast direct `warm-web-daemon` (`webviews/scripts/visual-proof-daemon.ts`) gallery shots.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import control_settings  # noqa: E402
DEFAULT_HOT_VERIFY = HERE / "hot-verify.py"
DEFAULT_CLIP_TOOL = HERE / "ui_proof_clip.py"
DEFAULT_VISUAL_PROOF_DAEMON = REPO_ROOT / "webviews" / "scripts" / "visual-proof-daemon.ts"
DEFAULT_BUN = "bun"

WARM_WEB_PROOF_SCHEMA = "cmux.warm-web-proof.v1"
UI_PROOF_BUNDLE_SCHEMA = "cmux.ui-proof-bundle.v1"
ALLOWED_EXEC_BACKENDS = ("auto", "host-world-native", "warm-web-daemon")

# Step kinds executed natively by hot-verify.py without --kit (scripts/cmux-next/hot-verify.py run_steps).
BUILTIN_STEP_KINDS = frozenset({"action", "rpc", "cmux", "wait", "shot", "waitFor"})
# Step kinds requiring the capture kit (--kit -> nightly_steps.py).
KIT_ONLY_STEP_KINDS = frozenset({"click", "look", "scroll", "key", "type", "hover", "move", "chat", "recording"})


# Conceptual suite action prefixes that are NOT real macOS control-socket `action.run` IDs unless translated.
CONCEPTUAL_ACTION_PREFIXES = ("ui.", "theme.", "composer.", "onboarding.", "terminal.")
# Verified macOS AppAction mappings for declarative `ui.goto` routes.
UI_GOTO_NATIVE_ACTIONS = {
    "settings": "openSettings",
    "agent-chat": "palette.newAgentChat",
    "sidebar": "newTab.default",
}
# Verified `settings.set appearance.theme` values (matches hot-verify.py THEMES).
THEME_SET_VALUES = {
    "light": "Apple System Colors Light",
    "dark": "Apple System Colors",
}


def unsupported_native_actions(steps: list[dict[str, Any]]) -> list[str]:
    """Return any compiled step `action` names that are untranslated conceptual actions (not real AppActions)."""
    bad: list[str] = []
    for step in steps:
        if not isinstance(step, dict):
            continue
        action = step.get("action")
        if isinstance(action, str) and action.startswith(CONCEPTUAL_ACTION_PREFIXES):
            if action not in bad:
                bad.append(action)
    return bad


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
    elif action == "ui.goto":
        args = step.get("args") if isinstance(step.get("args"), dict) else {}
        route = str(args.get("route") or "").strip()
        mapped = UI_GOTO_NATIVE_ACTIONS.get(route)
        if mapped:
            step["action"] = mapped
            step.pop("args", None)
    elif action == "theme.set":
        args = step.get("args") if isinstance(step.get("args"), dict) else {}
        theme = str(args.get("theme") or args.get("mode") or "").strip().lower()
        theme_val = THEME_SET_VALUES.get(theme)
        if theme_val:
            step.pop("action", None)
            step.pop("args", None)
            step["rpc"] = control_settings.METHOD  # hot-verify sends it with control_settings.send
            step["params"] = {"path": "appearance.theme", "value": theme_val}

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


def resolve_execution_backend(
    suite: dict[str, Any],
    *,
    backend: str = "auto",
    app_path: Path | None = None,
) -> str:
    """Resolve the concrete execution backend for SUITE given requested backend and --app."""
    req = backend or "auto"
    if req not in ALLOWED_EXEC_BACKENDS:
        raise ValueError(f"unsupported backend {req!r}; expected one of {', '.join(ALLOWED_EXEC_BACKENDS)}")
    if req != "auto":
        return req
    suite_backend = str(suite.get("backend") or "host-world-native")
    if suite_backend == "warm-web-daemon":
        return "warm-web-daemon"
    if suite_backend == "dual" and app_path is None and bool(suite.get("web_shots")):
        return "warm-web-daemon"
    return "host-world-native"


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
        if head:
            resolved_source = f"sha:{head}"
        elif pr:
            resolved_source = f"pr:{pr}"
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


def build_warm_web_shot_command(
    shot_spec: dict[str, Any],
    out_png: Path,
    *,
    daemon_script: Path = DEFAULT_VISUAL_PROOF_DAEMON,
    bun_bin: str = DEFAULT_BUN,
    vite_url: str | None = None,
    daemon_socket: Path | str | None = None,
    state_file: Path | str | None = None,
    theme: str | None = None,
    default_viewport: dict[str, Any] | None = None,
    before_path: Path | None = None,
    diff_out_path: Path | None = None,
    auto_start: bool = True,
    warm_gallery: bool | None = None,
    fail_on_violation: bool = True,
) -> list[str]:
    """Build a valid `visual-proof-daemon.ts shot` argv matching its real CLI contract."""
    gallery = shot_spec.get("gallery")
    url = shot_spec.get("url")
    if bool(gallery) == bool(url):
        raise ValueError("web_shot must specify exactly one of 'gallery' or 'url'")

    cmd = [str(bun_bin), str(daemon_script), "shot"]
    if gallery:
        cmd += ["--gallery", str(gallery)]
    else:
        cmd += ["--url", str(url)]

    cmd += ["--out", str(out_png)]

    resolved_theme = theme or shot_spec.get("theme")
    if resolved_theme:
        cmd += ["--theme", str(resolved_theme)]

    vp = shot_spec.get("viewport") or default_viewport or {}
    width = int(vp.get("width") or 1280)
    height = int(vp.get("height") or 800)
    scale = shot_spec.get("scale", 2)
    cmd += ["--width", str(width), "--height", str(height), "--scale", str(scale)]

    if shot_spec.get("full_page"):
        cmd.append("--full-page")
    if shot_spec.get("clip_selector"):
        cmd += ["--clip-selector", str(shot_spec["clip_selector"])]
    if shot_spec.get("wait_until"):
        cmd += ["--wait-until", str(shot_spec["wait_until"])]
    if shot_spec.get("wait_for"):
        cmd += ["--wait-for", str(shot_spec["wait_for"])]

    for sel in shot_spec.get("selectors") or []:
        cmd += ["--selector", str(sel)]
    for sel in shot_spec.get("hit_test_selectors") or []:
        cmd += ["--hit-test", str(sel)]
    for sel in shot_spec.get("no_overlap_selectors") or []:
        cmd += ["--no-overlap", str(sel)]
    for var_name in shot_spec.get("css_vars") or []:
        cmd += ["--css-var", str(var_name)]
    expected_vars = shot_spec.get("expected_css_vars") or {}
    for k in sorted(expected_vars):
        cmd += ["--expect-css-var", f"{k}={expected_vars[k]}"]
    for action in shot_spec.get("actions") or []:
        cmd += ["--action", json.dumps(action, separators=(",", ":"))]

    telemetry = shot_spec.get("telemetry", True)
    cmd.append("--telemetry" if telemetry else "--no-telemetry")
    if shot_spec.get("telemetry_frames") is not None:
        cmd += ["--telemetry-frames", str(int(shot_spec["telemetry_frames"]))]
    if shot_spec.get("telemetry_scroll"):
        cmd += ["--telemetry-scroll", str(shot_spec["telemetry_scroll"])]

    if shot_spec.get("check_overflow") is False:
        cmd.append("--no-overflow-check")
    if shot_spec.get("check_clipped_text") is False:
        cmd.append("--no-clip-check")
    if shot_spec.get("check_contrast") is False:
        cmd.append("--no-contrast-check")
    if shot_spec.get("min_contrast") is not None:
        cmd += ["--min-contrast", str(shot_spec["min_contrast"])]
    if shot_spec.get("check_runtime_hygiene") is False:
        cmd.append("--no-hygiene-check")
    timeout_ms = shot_spec.get("timeout_ms")
    if timeout_ms is None and gallery:
        timeout_ms = 60000
    if timeout_ms is not None:
        cmd += ["--timeout-ms", str(int(timeout_ms))]

    if before_path is not None:
        cmd += ["--before", str(before_path)]
    if diff_out_path is not None:
        cmd += ["--diff-out", str(diff_out_path)]
    if shot_spec.get("diff_threshold") is not None:
        cmd += ["--diff-threshold", str(shot_spec["diff_threshold"])]

    if daemon_socket is not None:
        cmd += ["--socket", str(daemon_socket)]
    if state_file is not None:
        cmd += ["--state-file", str(state_file)]
    if vite_url:
        cmd += ["--vite-url", str(vite_url)]
    else:
        use_warm = warm_gallery if warm_gallery is not None else bool(gallery)
        if use_warm:
            cmd.append("--warm-gallery")

    cmd.append("--auto-start" if auto_start else "--no-auto-start")
    if fail_on_violation:
        cmd.append("--fail-on-violation")
    cmd.append("--json")
    return cmd


def _parse_json_stdout(text: str) -> dict[str, Any] | None:
    stripped = (text or "").strip()
    if not stripped:
        return None
    try:
        parsed = json.loads(stripped)
        return parsed if isinstance(parsed, dict) else None
    except ValueError:
        pass
    start = stripped.find("{")
    end = stripped.rfind("}")
    if start != -1 and end > start:
        try:
            parsed = json.loads(stripped[start : end + 1])
            return parsed if isinstance(parsed, dict) else None
        except ValueError:
            return None
    return None


def _evaluate_shot_frame_budget(
    shot_id: str,
    telemetry: dict[str, Any] | None,
    budgets: dict[str, Any],
    assertions: list[str],
) -> list[dict[str, Any]]:
    if not isinstance(telemetry, dict):
        return []
    violations: list[dict[str, Any]] = []
    frame_count = int(telemetry.get("frameCount") or 0)
    p95_budget = budgets.get("p95_frame_ms")
    p95_actual = telemetry.get("frameDeltaP95Ms")
    vsync_period = telemetry.get("vsyncPeriodMs")
    display_hz = telemetry.get("displayRefreshHz")
    main_thread_work = telemetry.get("mainThreadWorkPerFrameMs")
    if (
        frame_count > 0
        and isinstance(p95_budget, (int, float))
        and p95_budget > 0
        and isinstance(p95_actual, (int, float))
    ):
        has_vsync = isinstance(vsync_period, (int, float)) and vsync_period > 0
        effective_p95_budget = (
            max(float(p95_budget), round(float(vsync_period) + 1.5, 2))
            if has_vsync
            else float(p95_budget)
        )
        if p95_actual > effective_p95_budget:
            hz_note = f" (host {int(display_hz)}Hz vsync)" if has_vsync and display_hz else ""
            violations.append({
                "kind": "frame-budget-p95",
                "shot": shot_id,
                "message": f"{shot_id}: p95 frame delta {p95_actual:.2f}ms exceeds budget {effective_p95_budget:.2f}ms{hz_note}",
                "details": {
                    "actual_ms": p95_actual,
                    "budget_ms": effective_p95_budget,
                    "suite_budget_ms": p95_budget,
                    "vsync_period_ms": vsync_period if has_vsync else None,
                    "frame_count": frame_count,
                },
            })
        # When running a 120 Hz suite on a 60 Hz headless virtual vsync display, rAF deltas are floor-clamped
        # to 16.67ms; enforce the strict 120 Hz per-frame main-thread work budget (script + layout + style)
        # so real 120 Hz regressions still fail honestly.
        if (
            has_vsync
            and float(vsync_period) > float(p95_budget)
            and isinstance(main_thread_work, (int, float))
            and main_thread_work > float(p95_budget)
        ):
            violations.append({
                "kind": "frame-budget-120hz-work",
                "shot": shot_id,
                "message": (
                    f"{shot_id}: main-thread work {main_thread_work:.2f}ms/frame exceeds "
                    f"{float(p95_budget):.2f}ms 120Hz frame budget"
                ),
                "details": {
                    "work_per_frame_ms": main_thread_work,
                    "budget_ms": p95_budget,
                    "vsync_period_ms": vsync_period,
                    "frame_count": frame_count,
                },
            })

    fsl = int(telemetry.get("forcedSyncLayouts") or 0)
    if "zero_forced_sync_layout" in assertions and fsl > 0:
        violations.append({
            "kind": "forced-sync-layout-budget",
            "shot": shot_id,
            "message": f"{shot_id}: {fsl} forced synchronous layout(s) exceeded zero_forced_sync_layout assertion",
            "details": {"forced_sync_layouts": fsl},
        })
    return violations


def _package_warm_web_proof_bundle(
    suite: dict[str, Any],
    fixture_manifest: dict[str, Any],
    suite_out: Path,
    summary_path: Path,
    summary: dict[str, Any],
    shot_records: list[dict[str, Any]],
) -> tuple[Path, Path, dict[str, Any]]:
    """Build a `suite_out/proof/` bundle with filmstrip.png + proof-bundle.json compatible with ui_proof_clip."""
    proof_dir = suite_out / "proof"
    proof_dir.mkdir(parents=True, exist_ok=True)

    kf_entries: list[dict[str, Any]] = []
    elapsed_cursor = 0.0
    for idx, rec in enumerate(shot_records):
        png_str = rec.get("png_path")
        if not png_str:
            continue
        png_path = Path(png_str)
        if not png_path.is_file() or png_path.stat().st_size == 0:
            continue
        shot_ms = float((rec.get("timings") or {}).get("totalMs") or 0.0)
        kf_entries.append({
            "path": str(png_path),
            "frame_index": idx,
            "label": rec.get("label") or rec["shot_id"],
            "t_ms": round(elapsed_cursor, 2),
            "status": "ok" if rec.get("ok") else "jank",
        })
        elapsed_cursor += shot_ms

    filmstrip_meta: dict[str, Any] | None = None
    filmstrip_error: str | None = None
    if kf_entries:
        try:
            if str(HERE) not in sys.path:
                sys.path.insert(0, str(HERE))
            import ui_proof_clip  # noqa: E402

            filmstrip_meta = ui_proof_clip.build_keyframe_filmstrip(kf_entries, proof_dir / "filmstrip.png")
            (proof_dir / "keyframes.json").write_text(json.dumps(filmstrip_meta, indent=2) + "\n", encoding="utf-8")
        except Exception as exc:  # pragma: no cover - defensive fallback for non-PNG mocks
            filmstrip_error = str(exc)[:300]

    bundle: dict[str, Any] = {
        "schema": UI_PROOF_BUNDLE_SCHEMA,
        "backend": "warm-web-daemon",
        "suite": suite["name"],
        "title": suite.get("title", suite["name"]),
        "why": suite.get("why", ""),
        "ok": summary["ok"],
        "fixture_digest": fixture_manifest["digest_sha256"],
        "warm_web_proof": str(summary_path),
        "shot_count": summary["shot_count"],
        "passed_shots": summary["passed_shots"],
        "failed_shots": summary["failed_shots"],
        "total_ms": summary["total_ms"],
        "violations_count": summary["violations_count"],
        "violations": summary["violations"],
        "frame_budgets": summary["frame_budgets"],
        "pixel_diffs": summary["pixel_diffs"],
        "proof_pngs": summary["proof_pngs"],
        "filmstrip": filmstrip_meta,
    }
    if filmstrip_error:
        bundle["filmstrip_error"] = filmstrip_error

    bundle_path = proof_dir / "proof-bundle.json"
    bundle_path.write_text(json.dumps(bundle, indent=2) + "\n", encoding="utf-8")
    return proof_dir, bundle_path, bundle


def execute_warm_web_suite(
    suite: dict[str, Any],
    fixture_manifest: dict[str, Any],
    suite_out: Path,
    *,
    daemon_script: Path = DEFAULT_VISUAL_PROOF_DAEMON,
    bun_bin: str = DEFAULT_BUN,
    vite_url: str | None = None,
    base_vite_url: str | None = None,
    daemon_socket: Path | str | None = None,
    package_clip: bool = True,
    auto_start: bool = True,
) -> dict[str, Any]:
    """Execute a Host-World web suite directly via `visual-proof-daemon.ts`."""
    t0 = time.monotonic()
    suite_out = Path(suite_out)
    suite_out.mkdir(parents=True, exist_ok=True)
    flow = suite_to_flow(suite, fixture_manifest)
    flow_path = suite_out / "flow.json"
    flow_path.write_text(json.dumps(flow, indent=2) + "\n", encoding="utf-8")

    warm_out = suite_out / "warm-web"
    shots_dir = warm_out / "shots"
    shots_dir.mkdir(parents=True, exist_ok=True)

    base_result: dict[str, Any] = {
        "suite": suite["name"],
        "backend": "warm-web-daemon",
        "suite_backend": suite["backend"],
        "fps": suite["capture"]["fps"],
        "fixture_digest": fixture_manifest["digest_sha256"],
        "fixture_manifest": str(suite_out / "fixture" / "host-world-fixture.json"),
        "flow_path": str(flow_path),
        "warm_web_out": str(warm_out),
    }

    web_shots = suite.get("web_shots") or []
    if not isinstance(web_shots, list) or not web_shots:
        return {
            **base_result,
            "status": "failed",
            "error": f"suite {suite['name']} has no web_shots configured for warm-web-daemon",
        }

    hw_spec = (suite.get("fixture") or {}).get("host_world") or {}
    default_theme = str(hw_spec.get("theme") or "dark")
    default_viewport = hw_spec.get("viewport") if isinstance(hw_spec.get("viewport"), dict) else {"width": 1280, "height": 800}
    budgets = suite.get("budgets") or {}
    assertions = list(suite.get("assertions") or [])

    env = os.environ.copy()
    for k, v in (flow.get("host_world_env") or {}).items():
        if isinstance(k, str) and isinstance(v, (str, int, float, bool)):
            env[k] = str(v)

    before_dir = warm_out / "before"
    diffs_dir = warm_out / "diffs"
    base_socket: Path | None = None
    base_state_file: Path | None = None
    if base_vite_url:
        before_dir.mkdir(parents=True, exist_ok=True)
        diffs_dir.mkdir(parents=True, exist_ok=True)
        base_socket = Path(f"{daemon_socket}.base") if daemon_socket else (warm_out / "base-daemon.sock")
        base_state_file = warm_out / "base-daemon.json"

    expanded_shots: list[tuple[dict[str, Any], str, str]] = []
    for raw_shot in web_shots:
        themes_raw = raw_shot.get("themes")
        if isinstance(themes_raw, list) and themes_raw:
            themes = [str(t) for t in themes_raw]
        elif raw_shot.get("theme"):
            themes = [str(raw_shot["theme"])]
        else:
            themes = [default_theme]
        for theme in themes:
            shot_id = raw_shot["name"] if len(themes) == 1 else f"{raw_shot['name']}-{theme}"
            expanded_shots.append((raw_shot, theme, shot_id))

    shot_records: list[dict[str, Any]] = []
    all_violations: list[dict[str, Any]] = []
    pixel_diffs: list[dict[str, Any]] = []
    proof_pngs: list[str] = []
    fatal_errors: list[str] = []

    worst_p95: float | None = None
    worst_max: float | None = None
    max_cls = 0.0
    total_fsl = 0
    total_daemon_ms = 0.0
    budget_ok = True

    try:
        for shot_spec, theme, shot_id in expanded_shots:
            out_png = shots_dir / f"{shot_id}.png"
            before_png: Path | None = None
            diff_png: Path | None = None
            base_error: str | None = None

            if base_vite_url:
                cand_before = before_dir / f"{shot_id}.png"
                cand_diff = diffs_dir / f"{shot_id}-diff.png"
                base_cmd = build_warm_web_shot_command(
                    shot_spec,
                    cand_before,
                    daemon_script=daemon_script,
                    bun_bin=bun_bin,
                    vite_url=base_vite_url,
                    daemon_socket=base_socket,
                    state_file=base_state_file,
                    theme=theme,
                    default_viewport=default_viewport,
                    auto_start=auto_start,
                    warm_gallery=False,
                    fail_on_violation=False,
                )
                base_done = subprocess.run(base_cmd, env=env, capture_output=True, text=True, check=False)
                if base_done.returncode == 0 and cand_before.is_file() and cand_before.stat().st_size > 0:
                    before_png = cand_before
                    diff_png = cand_diff
                else:
                    base_error = (
                        f"{shot_id} base capture failed (rc={base_done.returncode}): "
                        f"{((base_done.stderr or base_done.stdout or '').strip())[-240:]}"
                    )
                    fatal_errors.append(base_error)

            head_cmd = build_warm_web_shot_command(
                shot_spec,
                out_png,
                daemon_script=daemon_script,
                bun_bin=bun_bin,
                vite_url=vite_url,
                daemon_socket=daemon_socket,
                theme=theme,
                default_viewport=default_viewport,
                before_path=before_png,
                diff_out_path=diff_png,
                auto_start=auto_start,
                fail_on_violation=True,
            )
            done = subprocess.run(head_cmd, env=env, capture_output=True, text=True, check=False)
            report = _parse_json_stdout(done.stdout)

            shot_violations: list[dict[str, Any]] = []
            shot_error: str | None = base_error
            telemetry: dict[str, Any] | None = None
            diff_summary: dict[str, Any] | None = None
            timings: dict[str, Any] = {}
            resolved_png: str | None = str(out_png) if out_png.is_file() else None

            if report is None:
                head_error = (
                    f"{shot_id} daemon failed (rc={done.returncode}): "
                    f"{((done.stderr or done.stdout or 'no JSON output').strip())[-400:]}"
                )
                fatal_errors.append(head_error)
                shot_error = f"{base_error}; {head_error}" if base_error else head_error
            else:
                shot_info = report.get("screenshot") if isinstance(report.get("screenshot"), dict) else {}
                reported_out = shot_info.get("outPath")
                if isinstance(reported_out, str) and reported_out and Path(reported_out).is_file():
                    resolved_png = reported_out
                if resolved_png:
                    proof_pngs.append(resolved_png)

                timings = report.get("timings") if isinstance(report.get("timings"), dict) else {}
                if isinstance(timings.get("totalMs"), (int, float)):
                    total_daemon_ms += float(timings["totalMs"])

                raw_viols = report.get("violations")
                if isinstance(raw_viols, list):
                    for v in raw_viols:
                        if isinstance(v, dict):
                            entry = {**v, "shot": shot_id, "theme": theme}
                            shot_violations.append(entry)
                            all_violations.append(entry)

                telemetry = report.get("telemetry") if isinstance(report.get("telemetry"), dict) else None
                if telemetry is not None:
                    p95_val = telemetry.get("frameDeltaP95Ms")
                    max_val = telemetry.get("frameDeltaMaxMs")
                    cls_val = telemetry.get("clsScore")
                    fsl_val = telemetry.get("forcedSyncLayouts")
                    if isinstance(p95_val, (int, float)) and (telemetry.get("frameCount") or 0) > 0:
                        worst_p95 = p95_val if worst_p95 is None else max(worst_p95, float(p95_val))
                    if isinstance(max_val, (int, float)) and (telemetry.get("frameCount") or 0) > 0:
                        worst_max = max_val if worst_max is None else max(worst_max, float(max_val))
                    if isinstance(cls_val, (int, float)):
                        max_cls = max(max_cls, float(cls_val))
                    if isinstance(fsl_val, int):
                        total_fsl += fsl_val

                    budget_viols = _evaluate_shot_frame_budget(shot_id, telemetry, budgets, assertions)
                    if budget_viols:
                        budget_ok = False
                        for bv in budget_viols:
                            entry = {**bv, "theme": theme}
                            shot_violations.append(entry)
                            all_violations.append(entry)

                diff_summary = report.get("diff") if isinstance(report.get("diff"), dict) else None
                if diff_summary is not None:
                    pixel_diffs.append({
                        "shot": shot_id,
                        "theme": theme,
                        "before_path": diff_summary.get("beforePath"),
                        "after_path": resolved_png,
                        "diff_out_path": diff_summary.get("diffOutPath"),
                        "changed_pixels": diff_summary.get("changedPixels"),
                        "changed_percent": diff_summary.get("changedPercent"),
                        "dimension_mismatch": diff_summary.get("dimensionMismatch"),
                        "diff_bounds": diff_summary.get("diffBounds"),
                    })

                if done.returncode != 0 and not shot_violations and report.get("ok") is not False:
                    shot_error = (
                        f"{shot_id} exited {done.returncode}: "
                        f"{((done.stderr or '').strip())[-240:]}"
                    )
                    fatal_errors.append(shot_error)

            shot_ok = (
                report is not None
                and report.get("ok") is not False
                and done.returncode == 0
                and not shot_violations
                and shot_error is None
            )
            shot_records.append({
                "shot_id": shot_id,
                "name": shot_spec["name"],
                "label": shot_spec.get("label") or shot_spec["name"],
                "gallery": shot_spec.get("gallery"),
                "url": shot_spec.get("url"),
                "theme": theme,
                "ok": shot_ok,
                "exit_code": done.returncode,
                "png_path": resolved_png,
                "before_png": str(before_png) if before_png else None,
                "diff_png": str(diff_png) if (diff_png and diff_png.is_file()) else None,
                "timings": timings,
                "violations": shot_violations,
                "telemetry": telemetry,
                "diff": diff_summary,
                "error": shot_error,
            })
    finally:
        if base_socket is not None and base_socket.exists():
            stop_cmd = [str(bun_bin), str(daemon_script), "stop", "--socket", str(base_socket)]
            if base_state_file is not None:
                stop_cmd += ["--state-file", str(base_state_file)]
            stop_cmd.append("--json")
            subprocess.run(stop_cmd, env=env, capture_output=True, text=True, check=False)

    wall_ms = round((time.monotonic() - t0) * 1000.0, 2)
    passed_shots = sum(1 for r in shot_records if r["ok"])
    failed_shots = len(shot_records) - passed_shots
    overall_ok = (failed_shots == 0) and (not all_violations) and (not fatal_errors) and budget_ok

    frame_budgets_summary: dict[str, Any] = {
        "target_fps": int(suite["capture"].get("fps") or 60),
        "budget_p95_frame_ms": budgets.get("p95_frame_ms"),
        "worst_p95_frame_ms": round(worst_p95, 2) if worst_p95 is not None else None,
        "worst_max_frame_ms": round(worst_max, 2) if worst_max is not None else None,
        "max_cls_score": round(max_cls, 4),
        "total_forced_sync_layouts": total_fsl,
        "within_budget": budget_ok,
    }

    summary: dict[str, Any] = {
        "schema": WARM_WEB_PROOF_SCHEMA,
        "suite": suite["name"],
        "title": suite.get("title", suite["name"]),
        "why": suite.get("why", ""),
        "backend": "warm-web-daemon",
        "fixture_digest": fixture_manifest["digest_sha256"],
        "ok": overall_ok,
        "shot_count": len(shot_records),
        "passed_shots": passed_shots,
        "failed_shots": failed_shots,
        "total_ms": round(total_daemon_ms, 2) if total_daemon_ms > 0 else wall_ms,
        "wall_ms": wall_ms,
        "violations_count": len(all_violations),
        "violations": all_violations,
        "frame_budgets": frame_budgets_summary,
        "pixel_diffs": pixel_diffs,
        "proof_pngs": proof_pngs,
        "shots": shot_records,
    }
    summary_path = warm_out / "warm-web-proof.json"
    summary_path.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")

    result: dict[str, Any] = {
        **base_result,
        "warm_web_proof": str(summary_path),
        "shot_count": len(shot_records),
        "passed_shots": passed_shots,
        "failed_shots": failed_shots,
        "total_ms": summary["total_ms"],
        "violations_count": len(all_violations),
        "violations": all_violations,
        "frame_budgets": frame_budgets_summary,
        "pixel_diffs": pixel_diffs,
        "proof_pngs": proof_pngs,
    }

    if package_clip:
        proof_dir, bundle_path, _bundle = _package_warm_web_proof_bundle(
            suite,
            fixture_manifest,
            suite_out,
            summary_path,
            summary,
            shot_records,
        )
        result["proof_dir"] = str(proof_dir)
        result["proof_bundle"] = str(bundle_path)

    if overall_ok:
        result["status"] = "executed"
    elif fatal_errors:
        result["status"] = "failed"
        result["error"] = "; ".join(fatal_errors)[:400]
    else:
        result["status"] = "violations"
        kinds = [f"[{v.get('kind', 'violation')}] {v.get('message', '')}" for v in all_violations[:4]]
        more = f" (+{len(all_violations) - 4} more)" if len(all_violations) > 4 else ""
        result["error"] = ("; ".join(kinds) + more)[:400] if kinds else "one or more warm-web shots failed"
    return result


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
    backend: str = "auto",
    hot_verify: Path = DEFAULT_HOT_VERIFY,
    clip_tool: Path = DEFAULT_CLIP_TOOL,
    daemon_script: Path = DEFAULT_VISUAL_PROOF_DAEMON,
    bun_bin: str = DEFAULT_BUN,
    vite_url: str | None = None,
    base_vite_url: str | None = None,
    daemon_socket: Path | str | None = None,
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
    """Execute one materialized Host-World suite via `warm-web-daemon` or `hot-verify.py`."""
    effective_backend = resolve_execution_backend(suite, backend=backend, app_path=app_path)
    if effective_backend == "warm-web-daemon":
        return execute_warm_web_suite(
            suite,
            fixture_manifest,
            suite_out,
            daemon_script=daemon_script,
            bun_bin=bun_bin,
            vite_url=vite_url,
            base_vite_url=base_vite_url,
            daemon_socket=daemon_socket,
            package_clip=package_clip,
        )

    suite_out = Path(suite_out)
    suite_out.mkdir(parents=True, exist_ok=True)
    flow = suite_to_flow(suite, fixture_manifest)
    flow_path = suite_out / "flow.json"
    flow_path.write_text(json.dumps(flow, indent=2) + "\n", encoding="utf-8")

    look_out = suite_out / "look"
    look_out.mkdir(parents=True, exist_ok=True)
    base_result: dict[str, Any] = {
        "suite": suite["name"],
        "backend": effective_backend,
        "suite_backend": suite["backend"],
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
