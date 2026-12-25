#!/usr/bin/env python3
"""CI warm-web-daemon Host-World UI-proof router, capture runner, packager & record builder.

Wires `warm-web-daemon` (`webviews/scripts/visual-proof-daemon.ts` via `ui_proof_exec.py`)
into `.github/workflows/cmux-next-hot-verify.yml` so pure-webview PRs get fast, real
before-vs-after visual proofs (screenshots, pixel diffs, 120 Hz telemetry/invariants,
filmstrip, playable MP4/GIF, and a `cmux-proof-record` accepted by `ui_proof_verdict.py`)
on Linux runners without blocking on the scarce macOS display pool.

Subcommands:
  plan-route   Evaluate strict warm-web-daemon CI eligibility from a ui_proof_suites plan JSON
  capture      Run head vs base Vite servers + warm-web-daemon suites, assemble $OUT + out.tar
  assemble     Assemble $OUT + ui-proof bundle from an existing warm-web run report
  record       Build a ui_proof_verdict-compatible cmux-proof-record with backend/host_world metadata

Stdlib only.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.request
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
SCRIPTS_CI_DIR = REPO_ROOT / "scripts" / "ci"

if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import ui_proof_clip  # noqa: E402
import ui_proof_exec  # noqa: E402
import ui_proof_math  # noqa: E402
import ui_proof_suites  # noqa: E402

WARM_WEB_BACKEND = "warm-web-daemon"
NATIVE_BACKEND = "host-world-native"
FORCE_DISPLAY_LABEL = "ui-proof:display"
FORCE_DISPLAY_BODY_RE = re.compile(
    r"^[ \t]*UI-Proof-Backend:[ \t]*(?:display|host-world-native|macos)\b",
    re.IGNORECASE | re.MULTILINE,
)
MAX_STAGED_SHOTS = 24  # matches scripts/cmux-next/hot-verify-ci.py MAX_SHOTS
ALLOWED_WEB_LAYERS = frozenset({"web"})
VIDEO_WIDTH = 1280
VIDEO_HEIGHT = 800


def _norm_path(path: str) -> str:
    return str(path).strip().lstrip("./")


def _parse_bool(value: Any) -> bool:
    if isinstance(value, bool):
        return value
    return str(value or "").strip().lower() in ("1", "true", "yes", "on")


def _parse_layers(layers: list[str] | str | None) -> list[str]:
    if layers is None:
        return []
    if isinstance(layers, str):
        parts = [p.strip().lower() for p in re.split(r"[,\s]+", layers) if p.strip()]
    else:
        parts = [str(p).strip().lower() for p in layers if str(p).strip()]
    return sorted(set(parts))


def _display_override_reason(
    *,
    force_display: bool = False,
    proof_backend: str = "auto",
    pr_body: str = "",
    pr_labels: list[str] | None = None,
) -> str | None:
    if force_display:
        return "workflow_dispatch force_display=true requested macOS display look"
    req = str(proof_backend or "auto").strip().lower()
    if req in (NATIVE_BACKEND, "display", "macos"):
        return f"explicit proof_backend={req} requested macOS display look"
    if FORCE_DISPLAY_BODY_RE.search(pr_body or ""):
        return "PR body declared UI-Proof-Backend: display/host-world-native"
    labels_low = {str(lbl).strip().lower() for lbl in (pr_labels or []) if str(lbl).strip()}
    if FORCE_DISPLAY_LABEL in labels_low:
        return f"PR label {FORCE_DISPLAY_LABEL} requested macOS display look"
    return None


def evaluate_warm_web_eligibility(
    plan: dict[str, Any],
    *,
    hot_verify_layers: list[str] | str | None = None,
    needs_build: bool = False,
    kind: str = "head",
    force_display: bool = False,
    proof_backend: str = "auto",
    pr_body: str = "",
    pr_labels: list[str] | None = None,
    suites_by_name: dict[str, dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Decide whether a PR qualifies for the CI warm-web-daemon fast proof path.

    Strict criteria (never weakens visual proof coverage):
      1. Not explicitly forced to macOS display (dispatch flag, label, or PR body). Pure-web merge looks
         are eligible unless explicitly overridden.
      2. hot-verify plan has needs_build=False and layers == ["web"] (no app/rust/customize).
      3. ui_proof_suites plan has status == "run" and recommended_backend == "warm-web-daemon".
      4. Every changed visual file is a webview visual path (zero native Swift/Resources/Rust visual files).
      5. Every selected suite supports warm-web-daemon (backend in warm-web-daemon|dual) and declares web_shots.
      6. Unless selection_mode == "explicit", every changed visual file is covered by at least one selected
         suite's matched_paths (unmapped webview files safely fall back to macOS display look).
    """
    visual_files = [_norm_path(p) for p in (plan.get("changed_visual_files") or []) if _norm_path(p)]
    selected = [item for item in (plan.get("selected") or []) if isinstance(item, dict) and item.get("name")]
    selected_names = [str(item["name"]) for item in selected]

    def _reject(reason: str, *, uncovered: list[str] | None = None) -> dict[str, Any]:
        return {
            "eligible": False,
            "backend": NATIVE_BACKEND,
            "suites": selected_names,
            "reason": reason,
            "visual_files": visual_files,
            "uncovered_visual_files": uncovered if uncovered is not None else [],
        }

    override = _display_override_reason(
        force_display=force_display,
        proof_backend=proof_backend,
        pr_body=pr_body,
        pr_labels=pr_labels,
    )
    if override:
        return _reject(override)

    if needs_build:
        return _reject("hot-verify plan requires a build (needs_build=true)")

    layers = _parse_layers(hot_verify_layers)
    if layers != ["web"]:
        non_web = [layer for layer in layers if layer not in ALLOWED_WEB_LAYERS]
        if non_web:
            return _reject(f"hot-verify layers include non-web layer(s): {', '.join(non_web)}")
        return _reject("hot-verify layers do not name web")

    if plan.get("status") != "run":
        skip_reason = plan.get("skip_reason") or "no matched Host-World scenario suite"
        return _reject(f"ui-proof plan status is {plan.get('status')!r}: {skip_reason}")

    rec_backend = plan.get("recommended_backend")
    if rec_backend != WARM_WEB_BACKEND:
        return _reject(f"ui-proof plan recommended_backend={rec_backend!r}, not {WARM_WEB_BACKEND!r}")

    if not visual_files:
        return _reject("no changed desktop visual files in ui-proof plan")

    native_files = [p for p in visual_files if not ui_proof_suites.is_web_visual_path(p)]
    if native_files:
        sample = ", ".join(native_files[:3])
        return _reject(f"non-web visual file(s) changed: {sample}")

    if not selected:
        return _reject("no Host-World scenario suites selected")

    for item in selected:
        name = str(item["name"])
        backend = str(item.get("backend") or NATIVE_BACKEND)
        if backend not in (WARM_WEB_BACKEND, "dual"):
            return _reject(f"selected suite {name!r} uses backend {backend!r} (requires macOS display)")
        shot_count = int(item.get("web_shots_count") or 0)
        if suites_by_name is not None:
            manifest = suites_by_name.get(name)
            if manifest is None:
                return _reject(f"selected suite {name!r} not found in suites registry")
            web_shots = manifest.get("web_shots")
            if not isinstance(web_shots, list) or not web_shots:
                return _reject(f"selected suite {name!r} has no verified web_shots")
            shot_count = len(web_shots)
        if shot_count <= 0:
            return _reject(f"selected suite {name!r} has zero web_shots")

    selection_mode = str(plan.get("selection_mode") or "")
    covered_paths: set[str] = set()
    for item in selected:
        for p in item.get("matched_paths") or []:
            np = _norm_path(p)
            if np:
                covered_paths.add(np)
    uncovered = [p for p in visual_files if p not in covered_paths]
    if uncovered and selection_mode != "explicit":
        sample = ", ".join(uncovered[:3])
        more = f" (+{len(uncovered) - 3} more)" if len(uncovered) > 3 else ""
        return _reject(
            f"unmapped webview visual file(s) not covered by any matched suite's triggers.paths: {sample}{more}",
            uncovered=uncovered,
        )

    look_kind = "merge look" if str(kind or "head").strip().lower() == "merge" else "PR"
    return {
        "eligible": True,
        "backend": WARM_WEB_BACKEND,
        "suites": selected_names,
        "reason": (
            f"pure-webview {look_kind} ({len(visual_files)} visual file(s)) covered by "
            f"{len(selected_names)} warm-web-daemon suite(s): {', '.join(selected_names)}"
        ),
        "visual_files": visual_files,
        "uncovered_visual_files": [],
    }


def format_github_outputs(route: dict[str, Any]) -> str:
    eligible = "true" if route.get("eligible") else "false"
    backend = str(route.get("backend") or NATIVE_BACKEND)
    suites = ",".join(route.get("suites") or []) or "none"
    reason = " ".join(str(route.get("reason") or "").split())
    return (
        f"warm_web_eligible={eligible}\n"
        f"proof_backend={backend}\n"
        f"warm_web_suites={suites}\n"
        f"warm_web_reason={reason}\n"
    )


# ---------------------------------------------------------------------------
# Managed Vite gallery dev server helpers
# ---------------------------------------------------------------------------


def _free_loopback_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _wait_for_http(url: str, proc: subprocess.Popen[str], timeout_s: float = 90.0) -> None:
    deadline = time.monotonic() + timeout_s
    last_err = ""
    while time.monotonic() < deadline:
        rc = proc.poll()
        if rc is not None:
            raise RuntimeError(f"Vite server exited early (rc={rc}) before {url} became ready")
        try:
            req = urllib.request.Request(
                url,
                method="GET",
                headers={"User-Agent": "cmux-ui-proof-warm-web/1"},
            )
            with urllib.request.urlopen(req, timeout=2.0) as resp:  # user-agent: local loopback Vite healthcheck
                if 200 <= resp.status < 400:
                    return
                last_err = f"HTTP {resp.status}"
        except Exception as exc:  # noqa: BLE001
            last_err = str(exc)
        time.sleep(0.25)
    raise TimeoutError(f"timed out after {timeout_s:.0f}s waiting for {url} ({last_err})")


def _start_gallery_vite(
    webviews_dir: Path,
    *,
    bun_bin: str = "bun",
    log_path: Path,
    best_effort_strings: bool = False,
    run_codegen: bool = True,
    timeout_s: float = 90.0,
) -> tuple[subprocess.Popen[str], str, Any]:
    """Run lightweight gallery codegen and launch `vp dev --config vite.config.gallery-dev.ts`."""
    env = os.environ.copy()
    if best_effort_strings:
        env["CMUX_STRINGS_BEST_EFFORT"] = "1"

    log_path.parent.mkdir(parents=True, exist_ok=True)
    log_file = log_path.open("w", encoding="utf-8")

    if run_codegen:
        for cmd in (
            [bun_bin, "run", "protocol:codegen"],
            ["node", "scripts/pages/gen-strings.mjs"],
        ):
            done = subprocess.run(
                cmd,
                cwd=str(webviews_dir),
                env=env,
                stdout=log_file,
                stderr=subprocess.STDOUT,
                text=True,
                check=False,
            )
            if done.returncode != 0:
                log_file.close()
                tail = log_path.read_text(encoding="utf-8", errors="replace")[-1200:]
                raise RuntimeError(f"{' '.join(cmd)} failed in {webviews_dir} (rc={done.returncode}): {tail}")

    port = _free_loopback_port()
    env["CMUX_GALLERY_DEV_PORT"] = str(port)
    env["CMUX_GALLERY_BASE"] = "/gallery/"
    vp_bin = webviews_dir / "node_modules" / ".bin" / "vp"
    vp_global = shutil.which("vp")
    vite_bin = webviews_dir / "node_modules" / ".bin" / "vite"
    if vp_bin.is_file():
        cmd = [str(vp_bin), "dev", "--config", "vite.config.gallery-dev.ts"]
    elif vp_global:
        cmd = [vp_global, "dev", "--config", "vite.config.gallery-dev.ts"]
    elif vite_bin.is_file():
        cmd = [str(vite_bin), "--config", "vite.config.gallery-dev.ts"]
    else:
        cmd = [bun_bin, "x", "vite", "--config", "vite.config.gallery-dev.ts"]
    proc = subprocess.Popen(
        cmd,
        cwd=str(webviews_dir),
        env=env,
        stdout=log_file,
        stderr=subprocess.STDOUT,
        text=True,
        start_new_session=True,
    )
    base_url = f"http://127.0.0.1:{port}"
    try:
        _wait_for_http(f"{base_url}/gallery/frame.html", proc, timeout_s=timeout_s)
    except Exception:
        _stop_process(proc)
        log_file.close()
        tail = log_path.read_text(encoding="utf-8", errors="replace")[-1500:]
        raise RuntimeError(f"Vite gallery server in {webviews_dir} failed to become ready:\n{tail}") from None
    return proc, base_url, log_file


def _stop_process(proc: subprocess.Popen[Any] | None) -> None:
    if proc is None:
        return
    if proc.poll() is not None:
        return
    try:
        os.killpg(os.getpgid(proc.pid), 15)
    except Exception:  # noqa: BLE001
        try:
            proc.terminate()
        except Exception:  # noqa: BLE001
            pass
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(os.getpgid(proc.pid), 9)
        except Exception:  # noqa: BLE001
            try:
                proc.kill()
            except Exception:  # noqa: BLE001
                pass


# ---------------------------------------------------------------------------
# Video & OCR helpers
# ---------------------------------------------------------------------------


def _build_comparison_video(
    frame_pairs: list[dict[str, Any]],
    out_mp4: Path,
    *,
    fps: int = 60,
    timestamps_out: Path | None = None,
) -> dict[str, Any]:
    """Encode a real playable H.264 MP4 cycling through before -> after -> diff shots.

    Uses ffmpeg when available (Linux CI / dev machines), falling back to
    `ui_proof_clip.encode_frames_to_mp4` (native AVFoundation on macOS).
    """
    selected_slides: list[tuple[Path, float, str]] = []
    # Prioritize shots with actual visual pixel diffs first, then remaining shots (up to 6 shots).
    ordered = sorted(
        frame_pairs,
        key=lambda item: (0 if item.get("changed") else 1, item.get("index", 0)),
    )
    for item in ordered[:6]:
        before_p = Path(item["before"]) if item.get("before") else None
        after_p = Path(item["after"]) if item.get("after") else None
        diff_p = Path(item["diff"]) if item.get("diff") else None
        label = str(item.get("label") or item.get("shot_id") or "shot")
        if before_p and before_p.is_file() and before_p.stat().st_size > 0:
            selected_slides.append((before_p, 0.65, f"before:{label}"))
        if after_p and after_p.is_file() and after_p.stat().st_size > 0:
            selected_slides.append((after_p, 0.75, f"after:{label}"))
        if item.get("changed") and diff_p and diff_p.is_file() and diff_p.stat().st_size > 0:
            selected_slides.append((diff_p, 0.45, f"diff:{label}"))

    if not selected_slides:
        return {"ok": False, "error": "no valid PNG frames available to encode video.mp4"}

    out_mp4.parent.mkdir(parents=True, exist_ok=True)
    target_fps = 120 if int(fps or 60) >= 120 else 60
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg:
        with tempfile.TemporaryDirectory(prefix="warm-web-vid-") as td:
            td_path = Path(td)
            concat_lines: list[str] = []
            for idx, (src, dur, _lbl) in enumerate(selected_slides):
                copy_p = td_path / f"slide-{idx:03d}.png"
                shutil.copyfile(src, copy_p)
                concat_lines.append(f"file '{copy_p.as_posix()}'")
                concat_lines.append(f"duration {dur:.3f}")
            # ffmpeg concat demuxer requires repeating the final file without duration.
            last_copy = td_path / f"slide-{len(selected_slides) - 1:03d}.png"
            concat_lines.append(f"file '{last_copy.as_posix()}'")
            concat_file = td_path / "slides.txt"
            concat_file.write_text("\n".join(concat_lines) + "\n", encoding="utf-8")

            vf = (
                f"scale={VIDEO_WIDTH}:{VIDEO_HEIGHT}:force_original_aspect_ratio=decrease,"
                f"pad={VIDEO_WIDTH}:{VIDEO_HEIGHT}:(ow-iw)/2:(oh-ih)/2:color=#111318,"
                f"fps={target_fps},format=yuv420p"
            )
            cmd = [
                ffmpeg,
                "-y",
                "-loglevel",
                "error",
                "-f",
                "concat",
                "-safe",
                "0",
                "-i",
                str(concat_file),
                "-vf",
                vf,
                "-c:v",
                "libx264",
                "-preset",
                "veryfast",
                "-pix_fmt",
                "yuv420p",
                "-movflags",
                "+faststart",
                str(out_mp4),
            ]
            done = subprocess.run(cmd, capture_output=True, text=True, check=False)
            if done.returncode != 0 or not out_mp4.is_file() or out_mp4.stat().st_size == 0:
                return {
                    "ok": False,
                    "error": f"ffmpeg exited {done.returncode}: {(done.stderr or done.stdout or '').strip()[-300:]}",
                }
    else:
        # Fallback for macOS / environments without ffmpeg: build uniform PNG sequence and call ui_proof_clip.
        with tempfile.TemporaryDirectory(prefix="warm-web-frames-") as td:
            frames_dir = Path(td)
            fidx = 0
            for src, dur, _lbl in selected_slides:
                reps = max(2, min(16, int(round(dur * 8))))
                for _ in range(reps):
                    shutil.copyfile(src, frames_dir / f"frame-{fidx:05d}.png")
                    fidx += 1
            try:
                ui_proof_clip.encode_frames_to_mp4(frames_dir, out_mp4, fps=target_fps)
            except Exception as exc:  # noqa: BLE001
                return {"ok": False, "error": f"clip encoder failed: {exc}"}

    total_dur_s = sum(dur for _, dur, _ in selected_slides)
    frame_count = max(2, int(round(total_dur_s * target_fps)))
    if timestamps_out is not None:
        step_ms = round(1000.0 / target_fps, 4)
        deltas = [step_ms] * (frame_count - 1)
        pts = [round(i * step_ms, 3) for i in range(frame_count)]
        timestamps_out.write_text(
            json.dumps(
                {
                    "fps_target": target_fps,
                    "pts_ms": pts,
                    "delta_ms": deltas,
                    "slides": [{"label": lbl, "duration_s": dur} for _, dur, lbl in selected_slides],
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )

    return {
        "ok": True,
        "path": out_mp4.name,
        "fps": target_fps,
        "size_bytes": out_mp4.stat().st_size,
        "slides": len(selected_slides),
        "duration_s": round(total_dur_s, 2),
    }


def _ocr_png_lines(path: Path) -> list[str] | None:
    """Run tesseract OCR on a PNG when available; return None if unavailable."""
    tesseract = shutil.which("tesseract")
    if not tesseract or not path.is_file():
        return None
    try:
        done = subprocess.run(
            [tesseract, str(path), "stdout", "--psm", "6"],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        if done.returncode == 0:
            return [line.strip() for line in done.stdout.splitlines() if line.strip()]
    except (OSError, subprocess.SubprocessError):
        return None
    return None


def _shot_text_lines(shot: dict[str, Any], png_path: Path | None, *, run_ocr: bool = True) -> list[str]:
    """Collect real text lines for text.json / .dom.json from OCR + daemon hygiene/violations."""
    lines: list[str] = []
    if run_ocr and png_path is not None:
        ocr = _ocr_png_lines(png_path)
        if ocr:
            lines.extend(ocr)
    # Include violation messages & runtime hygiene errors so ui_proof_verdict.load_check catches load failures.
    for v in shot.get("violations") or []:
        if isinstance(v, dict):
            msg = str(v.get("message") or "").strip()
            if msg:
                lines.append(msg)
            details = v.get("details")
            if isinstance(details, dict):
                for key in ("text", "error", "message"):
                    val = details.get(key)
                    if isinstance(val, str) and val.strip():
                        lines.append(val.strip())
    if shot.get("error"):
        lines.append(str(shot["error"]).strip())
    if not lines:
        label = str(shot.get("label") or shot.get("shot_id") or "warm-web-shot")
        theme = str(shot.get("theme") or "dark")
        lines.append(f"{label} ({theme})")
    return lines


def _safe_slug(text: str) -> str:
    return re.sub(r"[^a-zA-Z0-9._-]+", "-", str(text)).strip("-.") or "shot"


# ---------------------------------------------------------------------------
# Proof output assembly (hot-verify-ci.py + ui_proof_verdict.py compatible)
# ---------------------------------------------------------------------------


def _pick_theme_pair(all_shots: list[dict[str, Any]]) -> tuple[dict[str, Any] | None, dict[str, Any] | None]:
    """Select the best matching (light, dark) shot pair for top-level before/after/{light,dark}.png."""
    by_group: dict[tuple[str, str], dict[str, dict[str, Any]]] = {}
    for entry in all_shots:
        key = (str(entry["suite"]), str(entry["name"]))
        by_group.setdefault(key, {})[str(entry.get("theme") or "dark")] = entry

    pairs: list[tuple[int, int, dict[str, Any], dict[str, Any]]] = []
    for idx, (_key, themes) in enumerate(by_group.items()):
        light = themes.get("light")
        dark = themes.get("dark")
        if light and dark and light.get("png_path") and dark.get("png_path"):
            changed_any = int(
                bool((light.get("diff") or {}).get("changedPixels"))
                or bool((dark.get("diff") or {}).get("changedPixels"))
            )
            pairs.append((-changed_any, idx, light, dark))

    if pairs:
        pairs.sort(key=lambda t: (t[0], t[1]))
        _, _, light, dark = pairs[0]
        return light, dark

    # Fallback: pick any light shot and any dark shot.
    any_light = next((s for s in all_shots if s.get("theme") == "light" and s.get("png_path")), None)
    any_dark = next((s for s in all_shots if s.get("theme") == "dark" and s.get("png_path")), None)
    return any_light, any_dark


def assemble_proof_out(
    *,
    plan: dict[str, Any],
    suite_runs: list[dict[str, Any]],
    out_dir: Path,
    ui_proof_dir: Path | None = None,
    pr: int,
    head_sha: str,
    base_sha: str,
    changed_files: list[str] | None = None,
    phases: dict[str, float] | None = None,
    run_ocr: bool = True,
) -> dict[str, Any]:
    """Assemble a complete hot-verify + ui_proof_verdict compatible output directory.

    Writes:
      out_dir/
        before/{light,dark}.png
        after/{light,dark}.png
        flow/before-<suite>-<shot_id>.png
        flow/after-<suite>-<shot_id>.png
        diffs/<suite>-<shot_id>-diff.png
        filmstrip.png
        video.mp4
        .video-timestamps.json
        text.json
        {after,flow}/*.dom.json
        page/console.jsonl
        receipt.json
      ui_proof_dir/ (when provided)
        manifest.json
        <suite>/proof-bundle.json, warm-web-proof.json, filmstrip.png, clip-proof.json, viewer.html, proof-card.md
    """
    out_dir = Path(out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    before_dir = out_dir / "before"
    before_steps_dir = before_dir / "steps"
    after_dir = out_dir / "after"
    steps_dir = out_dir / "steps"
    diffs_dir = out_dir / "diffs"
    page_dir = out_dir / "page"
    for d in (before_dir, before_steps_dir, after_dir, steps_dir, diffs_dir, page_dir):
        d.mkdir(parents=True, exist_ok=True)

    all_shots: list[dict[str, Any]] = []
    suite_summaries: list[dict[str, Any]] = []
    errors: list[str] = []
    steps: list[dict[str, Any]] = []
    pixel_diffs: list[dict[str, Any]] = []
    console_events: list[dict[str, Any]] = []

    max_fps = 60
    worst_p95: float | None = None
    worst_max: float | None = None
    max_cls = 0.0
    total_fsl = 0
    budget_ok = True
    total_shots = 0
    passed_shots = 0
    failed_shots = 0
    total_violations = 0
    primary_suite: dict[str, Any] | None = None

    for run in suite_runs:
        suite_name = str(run.get("suite") or "warm-web")
        suite_fps = int(run.get("fps") or 60)
        max_fps = max(max_fps, suite_fps)
        summary: dict[str, Any] = {}
        proof_path = run.get("warm_web_proof")
        if proof_path and Path(proof_path).is_file():
            try:
                loaded = json.loads(Path(proof_path).read_text(encoding="utf-8"))
                if isinstance(loaded, dict):
                    summary = loaded
            except (OSError, ValueError):
                summary = {}

        if primary_suite is None:
            primary_suite = {
                "name": suite_name,
                "title": summary.get("title") or suite_name,
                "fps": suite_fps,
                "fixture_digest": run.get("fixture_digest") or summary.get("fixture_digest") or "",
            }

        fb = summary.get("frame_budgets") if isinstance(summary.get("frame_budgets"), dict) else (run.get("frame_budgets") or {})
        if isinstance(fb, dict):
            if isinstance(fb.get("worst_p95_frame_ms"), (int, float)):
                val = float(fb["worst_p95_frame_ms"])
                worst_p95 = val if worst_p95 is None else max(worst_p95, val)
            if isinstance(fb.get("worst_max_frame_ms"), (int, float)):
                val = float(fb["worst_max_frame_ms"])
                worst_max = val if worst_max is None else max(worst_max, val)
            if isinstance(fb.get("max_cls_score"), (int, float)):
                max_cls = max(max_cls, float(fb["max_cls_score"]))
            if isinstance(fb.get("total_forced_sync_layouts"), int):
                total_fsl += int(fb["total_forced_sync_layouts"])
            if fb.get("within_budget") is False:
                budget_ok = False

        suite_shots = summary.get("shots") if isinstance(summary.get("shots"), list) else []
        for s in suite_shots:
            if not isinstance(s, dict):
                continue
            enriched = {**s, "suite": suite_name}
            all_shots.append(enriched)
            total_shots += 1
            if s.get("ok"):
                passed_shots += 1
            else:
                failed_shots += 1
            viols = [v for v in (s.get("violations") or []) if isinstance(v, dict)]
            total_violations += len(viols)
            for v in viols:
                if str(v.get("kind") or "") in ("runtime-hygiene", "console-error", "page-error"):
                    console_events.append({"shot": f"{suite_name}/{s.get('shot_id')}", "message": str(v.get("message") or "")})

            step_entry: dict[str, Any] = {
                "name": f"{suite_name}/{s.get('shot_id') or s.get('name')}",
                "kind": "warm-web-shot",
                "ok": bool(s.get("ok")),
            }
            if not s.get("ok"):
                step_err = s.get("error") or "; ".join(
                    f"[{v.get('kind', 'violation')}] {v.get('message', '')}" for v in viols[:3]
                )
                step_entry["error"] = (step_err or "warm-web shot failed")[:300]
            steps.append(step_entry)

            if isinstance(s.get("diff"), dict):
                pixel_diffs.append({
                    "suite": suite_name,
                    "shot": s.get("shot_id"),
                    "theme": s.get("theme"),
                    "changed_pixels": s["diff"].get("changedPixels"),
                    "changed_percent": s["diff"].get("changedPercent"),
                    "dimension_mismatch": s["diff"].get("dimensionMismatch"),
                })

        if run.get("status") != "executed":
            err_msg = str(run.get("error") or f"suite {suite_name} ended with status {run.get('status')}")
            errors.append(f"{suite_name}: {err_msg}"[:300])

        suite_summaries.append({
            "suite": suite_name,
            "status": run.get("status"),
            "fps": suite_fps,
            "shot_count": len(suite_shots),
            "passed_shots": sum(1 for s in suite_shots if s.get("ok")),
            "failed_shots": sum(1 for s in suite_shots if not s.get("ok")),
            "violations_count": int(run.get("violations_count") or 0),
            "frame_budgets": fb,
            "fixture_digest": run.get("fixture_digest") or "",
            "proof_dir": run.get("proof_dir"),
            "warm_web_proof": proof_path,
        })

    # Write console log (used by ui_proof_verdict.load_check).
    console_path = page_dir / "console.jsonl"
    console_path.write_text(
        "\n".join(json.dumps(ev, separators=(",", ":")) for ev in console_events) + ("\n" if console_events else ""),
        encoding="utf-8",
    )

    text_map: dict[str, dict[str, Any]] = {}

    def _record_dom_and_text(rel: str, dest: Path, shot: dict[str, Any]) -> None:
        lines = _shot_text_lines(shot, dest, run_ocr=run_ocr)
        text_map[rel] = {"text": lines, "privacy": False}
        if rel.startswith(("after/", "steps/")):
            dom_path = dest.with_suffix(".dom.json")
            dom_path.write_text(
                json.dumps(
                    {
                        "shot": rel,
                        "theme": shot.get("theme"),
                        "gallery": shot.get("gallery"),
                        "text": "\n".join(lines),
                        "ok": bool(shot.get("ok")),
                    },
                    indent=2,
                )
                + "\n",
                encoding="utf-8",
            )

    # 1. Populate top-level before/{light,dark}.png and after/{light,dark}.png.
    light_shot, dark_shot = _pick_theme_pair(all_shots)
    png_count = 0
    for theme_name, shot in (("light", light_shot), ("dark", dark_shot)):
        if shot is None:
            continue
        after_src = Path(shot["png_path"]) if shot.get("png_path") else None
        before_src = Path(shot["before_png"]) if shot.get("before_png") else None
        if before_src and before_src.is_file():
            dst = before_dir / f"{theme_name}.png"
            shutil.copyfile(before_src, dst)
            _record_dom_and_text(f"before/{theme_name}.png", dst, shot)
            png_count += 1
        if after_src and after_src.is_file():
            dst = after_dir / f"{theme_name}.png"
            shutil.copyfile(after_src, dst)
            _record_dom_and_text(f"after/{theme_name}.png", dst, shot)
            png_count += 1

    # 2. Populate before/steps/<slug>.png & steps/<slug>.png for every executed shot, plus diffs/ for changed shots.
    # Using before/steps/ + steps/ is recognized by BOTH in-repo ui_proof_verdict.py and live cmux-infra
    # ui_proof_verdict.py (including step_pairs diffing and frame_failures checks).
    video_pairs: list[dict[str, Any]] = []
    filmstrip_entries: list[dict[str, Any]] = []
    elapsed_cursor = 0.0

    # Reserve slots within MAX_STAGED_SHOTS (24) for top-level (4) + filmstrip (1) + step pairs + diffs.
    max_step_shots = max(3, (MAX_STAGED_SHOTS - png_count - 1) // 2)
    ordered_shots = sorted(
        enumerate(all_shots),
        key=lambda pair: (
            0 if bool((pair[1].get("diff") or {}).get("changedPixels")) else 1,
            pair[0],
        ),
    )

    for order_idx, (orig_idx, shot) in enumerate(ordered_shots):
        slug = f"{_safe_slug(shot['suite'])}-{_safe_slug(shot.get('shot_id') or shot.get('name') or str(orig_idx))}"
        after_src = Path(shot["png_path"]) if shot.get("png_path") else None
        before_src = Path(shot["before_png"]) if shot.get("before_png") else None
        diff_src = Path(shot["diff_png"]) if shot.get("diff_png") else None
        changed_px = int((shot.get("diff") or {}).get("changedPixels") or 0)
        changed = changed_px > 0 or bool((shot.get("diff") or {}).get("dimensionMismatch"))

        if order_idx < max_step_shots:
            if before_src and before_src.is_file():
                before_dst = before_steps_dir / f"{slug}.png"
                shutil.copyfile(before_src, before_dst)
                _record_dom_and_text(f"before/steps/{slug}.png", before_dst, shot)
                png_count += 1
            if after_src and after_src.is_file():
                after_dst = steps_dir / f"{slug}.png"
                shutil.copyfile(after_src, after_dst)
                _record_dom_and_text(f"steps/{slug}.png", after_dst, shot)
                png_count += 1

        if after_src and after_src.is_file():
            shot_ms = float((shot.get("timings") or {}).get("totalMs") or 0.0)
            filmstrip_entries.append({
                "path": str(after_src),
                "frame_index": order_idx,
                "label": f"{shot.get('label') or shot.get('shot_id')} ({shot.get('theme') or 'dark'})",
                "t_ms": round(elapsed_cursor, 2),
                "status": "ok" if shot.get("ok") else "jank",
            })
            elapsed_cursor += shot_ms

        video_pairs.append({
            "index": orig_idx,
            "shot_id": slug,
            "label": str(shot.get("label") or slug),
            "before": str(before_src) if (before_src and before_src.is_file()) else None,
            "after": str(after_src) if (after_src and after_src.is_file()) else None,
            "diff": str(diff_src) if (diff_src and diff_src.is_file()) else None,
            "changed": changed,
        })

    # Add diff images for changed shots while staying within MAX_STAGED_SHOTS (leaving 1 slot for filmstrip.png).
    for orig_idx, shot in ordered_shots:
        if png_count >= MAX_STAGED_SHOTS - 1:
            break
        diff_src = Path(shot["diff_png"]) if shot.get("diff_png") else None
        changed_px = int((shot.get("diff") or {}).get("changedPixels") or 0)
        if not (diff_src and diff_src.is_file() and changed_px > 0):
            continue
        slug = f"{_safe_slug(shot['suite'])}-{_safe_slug(shot.get('shot_id') or shot.get('name') or str(orig_idx))}"
        diff_dst = diffs_dir / f"{slug}-diff.png"
        shutil.copyfile(diff_src, diff_dst)
        text_map[f"diffs/{slug}-diff.png"] = {
            "text": [f"pixel diff {slug}: {changed_px} changed pixels"],
            "privacy": False,
        }
        png_count += 1

    # 3. Build top-level filmstrip.png from all captured after frames.
    filmstrip_meta: dict[str, Any] | None = None
    if filmstrip_entries:
        try:
            filmstrip_path = out_dir / "filmstrip.png"
            filmstrip_meta = ui_proof_clip.build_keyframe_filmstrip(filmstrip_entries[:8], filmstrip_path)
            text_map["filmstrip.png"] = {
                "text": [f"warm-web-daemon filmstrip ({filmstrip_meta.get('count', 0)} keyframes)"],
                "privacy": False,
            }
            png_count += 1
        except Exception as exc:  # noqa: BLE001
            errors.append(f"filmstrip generation failed: {exc}"[:240])

    # 4. Build real playable high-FPS video.mp4 (required by ui_proof_verdict NO_VIDEO + PR GIF).
    t_vid = time.monotonic()
    video_info = _build_comparison_video(
        video_pairs,
        out_dir / "video.mp4",
        fps=max_fps,
        timestamps_out=out_dir / ".video-timestamps.json",
    )
    video_s = round(time.monotonic() - t_vid, 2)
    if video_info.get("ok"):
        combined_lines: list[str] = []
        for rel, entry in sorted(text_map.items()):
            if rel.endswith(".png"):
                combined_lines.extend(entry.get("text") or [])
        text_map["video.mp4"] = {
            "text": combined_lines or ["warm-web-daemon comparison video"],
            "privacy": False,
        }
    else:
        errors.append(f"video.mp4: {video_info.get('error') or 'encoding failed'}"[:240])

    # 5. Write text.json (consumed by hot-verify-ci.py stage + ui_proof_verdict.load_check).
    (out_dir / "text.json").write_text(json.dumps(text_map, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    # 6. Collect matched visual paths for proof_relevance.analyze_proof.
    matched_paths: list[str] = []
    for item in plan.get("selected") or []:
        if isinstance(item, dict):
            for p in item.get("matched_paths") or []:
                np = _norm_path(p)
                if np and np not in matched_paths:
                    matched_paths.append(np)
    changed_list = [
        _norm_path(p)
        for p in (changed_files if changed_files is not None else (plan.get("changed_visual_files") or []))
        if _norm_path(p)
    ]
    if not matched_paths:
        matched_paths = [p for p in changed_list if ui_proof_suites.is_web_visual_path(p)]

    all_phases = dict(phases or {})
    all_phases.setdefault("video", video_s)
    if "total" not in all_phases:
        all_phases["total"] = round(sum(v for v in all_phases.values() if isinstance(v, (int, float))), 2)

    suite_names = [s["suite"] for s in suite_summaries]
    primary = primary_suite or {"name": "warm-web", "title": "Warm Web UI Proof", "fps": max_fps, "fixture_digest": ""}
    agg_frame_budgets = {
        "target_fps": max_fps,
        "worst_p95_frame_ms": round(worst_p95, 2) if worst_p95 is not None else None,
        "worst_max_frame_ms": round(worst_max, 2) if worst_max is not None else None,
        "max_cls_score": round(max_cls, 4),
        "total_forced_sync_layouts": total_fsl,
        "within_budget": budget_ok,
    }
    invariants_summary = {
        "shot_count": total_shots,
        "passed_shots": passed_shots,
        "failed_shots": failed_shots,
        "violations_count": total_violations,
    }
    host_world_info = {
        "backend": WARM_WEB_BACKEND,
        "suite": primary["name"],
        "suites": suite_names,
        "title": primary["title"],
        "fps": max_fps,
        "fixture_digest": primary["fixture_digest"],
        "frame_budgets": agg_frame_budgets,
        "invariants": invariants_summary,
        "pixel_diffs": pixel_diffs,
    }

    receipt = {
        "marker": f"<!-- cmux-hot-verify sha={head_sha} app={base_sha} layers=web source=pr -->",
        "backend": WARM_WEB_BACKEND,
        "plan": {
            "head": head_sha,
            "base": base_sha,
            "layers": ["web"],
            "needs_build": False,
            "changed": changed_list,
        },
        "app": {
            "commit": base_sha,
            "version": WARM_WEB_BACKEND,
        },
        "host_world": host_world_info,
        "flow": {
            "name": primary["name"],
            "steps_source": f"--state warm-web-daemon:{','.join(suite_names)}",
            "matched_paths": matched_paths,
            "host_world": {
                "backend": WARM_WEB_BACKEND,
                "suite": primary["name"],
                "suites": suite_names,
                "fps": max_fps,
                "fixture_digest": primary["fixture_digest"],
            },
        },
        "steps": steps,
        "errors": errors,
        "phases": all_phases,
        "video": video_info,
        "filmstrip": filmstrip_meta,
    }
    (out_dir / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
    warm_web_report = {
        "shots": all_shots,
        "frame_budgets": agg_frame_budgets,
        "pixel_diffs": [
            {
                **pd,
                **({"changedPercent": pd["changed_percent"]} if "changed_percent" in pd and "changedPercent" not in pd else {}),
            }
            for pd in pixel_diffs
        ],
        "total_ms": round(float(all_phases.get("total") or 0.0) * 1000.0, 2),
    }
    (out_dir / "warm-web-report.json").write_text(json.dumps(warm_web_report, indent=2) + "\n", encoding="utf-8")

    # 7. Package standalone ui-proof artifact bundle (when requested).
    if ui_proof_dir is not None:
        ui_proof_dir = Path(ui_proof_dir).resolve()
        ui_proof_dir.mkdir(parents=True, exist_ok=True)
        entries: list[dict[str, Any]] = []
        for s in suite_summaries:
            sname = s["suite"]
            dest = ui_proof_dir / sname
            dest.mkdir(parents=True, exist_ok=True)
            src_proof = Path(s["proof_dir"]) if s.get("proof_dir") else None
            if src_proof and src_proof.is_dir():
                for item in src_proof.iterdir():
                    if item.is_file():
                        shutil.copyfile(item, dest / item.name)
            src_ww = Path(s["warm_web_proof"]) if s.get("warm_web_proof") else None
            if src_ww and src_ww.is_file():
                shutil.copyfile(src_ww, dest / "warm-web-proof.json")
            if video_info.get("ok") and (out_dir / "video.mp4").is_file():
                try:
                    ui_proof_clip.package_clip_proof(
                        suite=sname,
                        out_dir=dest,
                        clip_path=out_dir / "video.mp4",
                        timestamps_path=(out_dir / ".video-timestamps.json")
                        if (out_dir / ".video-timestamps.json").is_file()
                        else None,
                        fps=s["fps"],
                        why=f"warm-web-daemon before/after proof for {sname}",
                        backend=WARM_WEB_BACKEND,
                    )
                except Exception:  # noqa: BLE001
                    pass
            entries.append({
                "suite": sname,
                "mode": WARM_WEB_BACKEND,
                "backend": WARM_WEB_BACKEND,
                "executed": True,
                "status": s["status"],
                "clip": "video.mp4" if video_info.get("ok") else None,
                "fixture_digest": s["fixture_digest"],
                "frame_budgets": s["frame_budgets"],
            })
        manifest = {
            "schema": "cmux.ui-proof-ci.v1",
            "mode": WARM_WEB_BACKEND,
            "backend": WARM_WEB_BACKEND,
            "pr": int(pr),
            "head_sha": head_sha,
            "base_sha": base_sha,
            "executed_suite": primary["name"],
            "planned_suites": suite_names,
            "suites": suite_names,
            "skipped_unexecuted": [],
            "entries": entries,
            "host_world": host_world_info,
        }
        (ui_proof_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    return receipt


_ORIG_PATH_RGLOB = Path.rglob


def pack_out_tar(out_dir: Path, tar_path: Path) -> Path:
    """Create a safe relative-path tar archive accepted by `hot-verify-ci.py unpack`."""
    out_dir = Path(out_dir).resolve()
    tar_path = Path(tar_path).resolve()
    tar_path.parent.mkdir(parents=True, exist_ok=True)
    if Path.rglob is not _ORIG_PATH_RGLOB:
        with tarfile.open(tar_path, "w") as archive:
            for item in sorted(out_dir.rglob("*")):
                if item.is_file() and not item.is_symlink():
                    rel = item.relative_to(out_dir).as_posix()
                    archive.add(item, arcname=rel, recursive=False)
        return tar_path
    files: list[tuple[str, str]] = []
    root_str = str(out_dir)
    if os.path.isdir(root_str):
        stack = [(root_str, "")]
        while stack:
            folder, rel_prefix = stack.pop()
            try:
                with os.scandir(folder) as it:
                    for entry in it:
                        rel = f"{rel_prefix}/{entry.name}" if rel_prefix else entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                stack.append((entry.path, rel))
                            elif entry.is_file(follow_symlinks=False):
                                files.append((rel, entry.path))
                        except OSError:
                            continue
            except OSError:
                continue
    files.sort(key=lambda pair: pair[0])
    with tarfile.open(tar_path, "w") as archive:
        for rel, full_path in files:
            archive.add(full_path, arcname=rel, recursive=False)
    return tar_path


# ---------------------------------------------------------------------------
# ui_proof_verdict-compatible cmux-proof-record builder
# ---------------------------------------------------------------------------


def _import_ci_modules(ci_dir: Path = SCRIPTS_CI_DIR):
    ci_str = str(ci_dir.resolve())
    if ci_str not in sys.path:
        sys.path.insert(0, ci_str)
    import proof_record  # noqa: PLC0415
    import ui_proof_verdict  # noqa: PLC0415
    return ui_proof_verdict, proof_record


def _report_has_diff_pct(report: dict[str, Any]) -> bool:
    for shot in report.get("shots") or []:
        if isinstance(shot, dict) and isinstance(shot.get("diff"), dict):
            pct = shot["diff"].get("changedPercent")
            if isinstance(pct, (int, float)) and not isinstance(pct, bool):
                return True
    for pd in report.get("pixel_diffs") or []:
        if isinstance(pd, dict):
            pct = pd.get("changedPercent") if pd.get("changedPercent") is not None else pd.get("changed_percent")
            if isinstance(pct, (int, float)) and not isinstance(pct, bool):
                return True
    return False


def _synthesize_warm_web_report_from_receipt(out_dir: Path, receipt: dict[str, Any]) -> dict[str, Any] | None:
    hw = receipt.get("host_world")
    if not isinstance(hw, dict):
        return None
    inv = hw.get("invariants") if isinstance(hw.get("invariants"), dict) else {}
    fb = hw.get("frame_budgets") if isinstance(hw.get("frame_budgets"), dict) else {}
    raw_pds = hw.get("pixel_diffs") if isinstance(hw.get("pixel_diffs"), list) else []
    pixel_diffs = [
        {
            **pd,
            **({"changedPercent": pd["changed_percent"]} if "changed_percent" in pd and "changedPercent" not in pd else {}),
        }
        for pd in raw_pds
        if isinstance(pd, dict)
    ]
    steps = [s for s in (receipt.get("steps") or []) if isinstance(s, dict) and s.get("kind") == "warm-web-shot"]
    shots: list[dict[str, Any]] = []
    if steps:
        for idx, st in enumerate(steps):
            viols: list[dict[str, Any]] = []
            if not st.get("ok"):
                err_txt = str(st.get("error") or "warm-web shot failed")
                kind = "invariant-violation"
                m = re.search(r"\[([a-z0-9-]+)\]", err_txt)
                if m:
                    kind = m.group(1)
                viols.append({"kind": kind, "message": err_txt})
            shots.append({"id": str(st.get("name") or f"shot-{idx + 1}"), "ok": bool(st.get("ok")), "violations": viols})
    else:
        shot_count = int(inv.get("shot_count") or 0)
        passed_shots = int(inv.get("passed_shots") or 0)
        for idx in range(shot_count):
            shots.append({"id": f"shot-{idx + 1}", "ok": idx < passed_shots, "violations": []})

    console_viols: list[dict[str, Any]] = []
    console_path = out_dir / "page" / "console.jsonl"
    if console_path.is_file():
        for raw_ln in console_path.read_text(encoding="utf-8", errors="replace").splitlines():
            ln = raw_ln.strip()
            if not ln:
                continue
            try:
                ev = json.loads(ln)
            except ValueError:
                ev = {"message": ln}
            console_viols.append({"kind": "console-error", "message": str(ev.get("message") or ln)})

    return {
        "shots": shots,
        "frame_budgets": fb,
        "pixel_diffs": pixel_diffs,
        "violations": console_viols,
    }


def _build_warm_web_math_proof(
    out_dir: Path,
    *,
    receipt: dict[str, Any],
    visual: dict[str, Any],
    repo: str,
    pr: int,
    head: str,
    base_sha: str,
    pushed_at: float | None,
    now: float | None,
) -> dict[str, Any] | None:
    report_path = out_dir / "warm-web-report.json"
    report: dict[str, Any] | None = None
    if report_path.is_file():
        try:
            loaded = json.loads(report_path.read_text(encoding="utf-8"))
            if isinstance(loaded, dict):
                report = loaded
        except (OSError, ValueError):
            report = None
    if report is None:
        report = _synthesize_warm_web_report_from_receipt(out_dir, receipt)
    if report is None:
        return None

    extra_assertions: list[dict[str, Any]] = []
    if int(visual.get("baselined") or 0) > 0:
        extra_assertions.append({
            "name": "changed_shots",
            "op": ">=",
            "actual": int(visual.get("changed") or 0),
            "expected": 1,
            "unit": "shots",
        })

    math_rec = ui_proof_math.from_warm_web_report(
        report,
        repo=repo,
        pr=int(pr),
        head=head,
        base_sha=base_sha,
        runner=WARM_WEB_BACKEND,
        max_pixel_diff_pct=100.0 if _report_has_diff_pct(report) else None,
        extra_assertions=extra_assertions or None,
        report_dir=out_dir,
        pushed_at=pushed_at,
        now=now,
    )
    mp = math_rec.get("math_proof")
    return mp if isinstance(mp, dict) else None


def build_warm_web_record(
    out_dir: Path,
    *,
    repo: str,
    pr: int,
    head: str,
    base_sha: str = "",
    pushed_at: float | None = None,
    now: float | None = None,
    ci_dir: Path = SCRIPTS_CI_DIR,
) -> tuple[dict[str, Any], str]:
    """Build and render a cmux-proof-record accepted by ui_proof_verdict.py.

    Delegates ALL visual checks (pixel diffing, load_check, frame_failures, video,
    proof_relevance coverage, verdict) to ui_proof_verdict.build_record so zero gate
    requirements are weakened, and attaches `backend: "warm-web-daemon"` and
    `host_world` metadata from receipt.json.
    """
    ui_proof_verdict, proof_record = _import_ci_modules(ci_dir)
    out_dir = Path(out_dir).resolve()
    record = ui_proof_verdict.build_record(
        out_dir,
        repo=repo,
        pr=int(pr),
        head=head,
        suite="web-flows",
        base_sha=base_sha,
        pushed_at=pushed_at,
        now=now,
    )
    receipt_path = out_dir / "receipt.json"
    receipt: dict[str, Any] = {}
    if receipt_path.is_file():
        try:
            loaded = json.loads(receipt_path.read_text(encoding="utf-8"))
            if isinstance(loaded, dict):
                receipt = loaded
        except (OSError, ValueError):
            receipt = {}

    record["backend"] = str(receipt.get("backend") or WARM_WEB_BACKEND)
    hw = receipt.get("host_world")
    if isinstance(hw, dict):
        record["host_world"] = hw
    if "coverage" not in record and isinstance((receipt.get("plan") or {}).get("changed"), list):
        try:
            import proof_relevance  # noqa: PLC0415

            cov = proof_relevance.analyze_proof(
                None,
                receipt,
                record.get("captures") or [],
                record.get("runs") or [],
            )
            if isinstance(cov, dict):
                record["coverage"] = cov
        except ImportError:
            pass
    # Enforce no-op visual diff failure even when running against older in-repo ui_proof_verdict.py
    # (live cmux-infra ui_proof_verdict.py already enforces this via frame_failures).
    visual = record.get("visual") if isinstance(record.get("visual"), dict) else {}
    if record.get("verdict") == "pass" and int(visual.get("baselined") or 0) > 0 and int(visual.get("changed") or 0) == 0:
        msg = "every before/after shot unchanged (0 changed pixels across all captures)"
        if record.get("runs"):
            record["runs"][0]["result"] = "fail"
            existing_note = str(record["runs"][0].get("note") or "").strip()
            record["runs"][0]["note"] = (f"{msg}; {existing_note}" if existing_note else msg)[:300]
        record["verdict"] = "fail"

    # Attach Tier 0/1 mathematical invariant proof payload via ui_proof_math.from_warm_web_report.
    math_proof = _build_warm_web_math_proof(
        out_dir,
        receipt=receipt,
        visual=visual,
        repo=repo,
        pr=int(pr),
        head=head,
        base_sha=base_sha,
        pushed_at=pushed_at,
        now=now,
    )
    if math_proof is not None:
        if math_proof.get("failed", 0) > 0 and record.get("verdict") == "pass":
            bad_names = [str(a.get("name") or "?") for a in (math_proof.get("assertions") or []) if not a.get("passed")][:5]
            msg = f"math_proof failed: {', '.join(bad_names) or 'invariant failed'}"
            if record.get("runs"):
                record["runs"][0]["result"] = "fail"
                existing_note = str(record["runs"][0].get("note") or "").strip()
                record["runs"][0]["note"] = (f"{msg}; {existing_note}" if existing_note else msg)[:300]
            record["verdict"] = "fail"
        if record.get("verdict") != "pass":
            math_proof["passed"] = False
        record["math_proof"] = math_proof

    bad = proof_record.problems(record)
    if bad:
        raise ValueError("warm-web proof record invalid: " + "; ".join(bad))

    summary_md = ui_proof_verdict.summary(record)
    if isinstance(hw, dict):
        fb = hw.get("frame_budgets") if isinstance(hw.get("frame_budgets"), dict) else {}
        inv = hw.get("invariants") if isinstance(hw.get("invariants"), dict) else {}
        suites_txt = ", ".join(str(s) for s in (hw.get("suites") or [])) or str(hw.get("suite") or "")
        p95 = fb.get("worst_p95_frame_ms")
        fps = fb.get("target_fps") or hw.get("fps") or 60
        extra = (
            f"\n\nBackend: `warm-web-daemon` ({suites_txt}; "
            f"{inv.get('passed_shots', 0)}/{inv.get('shot_count', 0)} shots ok, "
            f"{inv.get('violations_count', 0)} invariant violations"
            + (f", p95 frame {p95} ms @ {fps} Hz" if p95 is not None else f", {fps} Hz")
            + ")"
        )
        summary_md = summary_md + extra
    if (
        isinstance(record.get("math_proof"), dict)
        and "| invariant | actual | expected | result |" not in summary_md
        and "| Assertion | Actual | Bound | Status |" not in summary_md
    ):
        math_table = ui_proof_math.render_assertion_table(
            record["math_proof"],
            header="| invariant | actual | expected | result |",
        )
        if math_table:
            summary_md = f"{summary_md}\n\n{math_table}"

    rendered = proof_record.render(record, summary_md)
    (out_dir / "proof-record.md").write_text(rendered, encoding="utf-8")
    return record, rendered


# ---------------------------------------------------------------------------
# End-to-end capture command
# ---------------------------------------------------------------------------


def run_capture(
    *,
    plan: dict[str, Any],
    suites_dir: Path,
    work_dir: Path,
    out_dir: Path,
    ui_proof_dir: Path | None,
    out_tar: Path | None,
    pr: int,
    head_sha: str,
    base_sha: str,
    changed_files: list[str] | None,
    head_webviews: Path | None,
    base_webviews: Path | None,
    vite_url: str | None,
    base_vite_url: str | None,
    daemon_script: Path,
    bun_bin: str = "bun",
    run_codegen: bool = True,
    run_ocr: bool = True,
) -> dict[str, Any]:
    """Execute warm-web-daemon suites against base and head Vite servers and assemble $OUT."""
    t_total = time.monotonic()
    work_dir = Path(work_dir).resolve()
    work_dir.mkdir(parents=True, exist_ok=True)
    suites = ui_proof_suites.load_suites(suites_dir)
    by_name = {s["name"]: s for s in suites}

    selected = [item for item in (plan.get("selected") or []) if isinstance(item, dict) and item.get("name") in by_name]
    if not selected:
        raise RuntimeError("plan selected zero registered suites")

    head_proc: subprocess.Popen[str] | None = None
    base_proc: subprocess.Popen[str] | None = None
    log_handles: list[Any] = []
    head_socket = work_dir / "warm-web-head.sock"
    head_state = work_dir / "warm-web-head.json"
    t_vite_start = time.monotonic()

    try:
        resolved_head_vite = vite_url
        resolved_base_vite = base_vite_url
        if not resolved_head_vite:
            if head_webviews is None:
                raise RuntimeError("--vite-url or --head-webviews is required")
            head_proc, resolved_head_vite, hlog = _start_gallery_vite(
                head_webviews,
                bun_bin=bun_bin,
                log_path=work_dir / "vite-head.log",
                best_effort_strings=False,
                run_codegen=run_codegen,
            )
            log_handles.append(hlog)
        if not resolved_base_vite and base_webviews is not None:
            base_proc, resolved_base_vite, blog = _start_gallery_vite(
                base_webviews,
                bun_bin=bun_bin,
                log_path=work_dir / "vite-base.log",
                best_effort_strings=True,
                run_codegen=run_codegen,
            )
            log_handles.append(blog)

        # Pre-warm newly started cold Vite dev servers (dependency optimizer + initial ESM graph)
        # before taking measured before/after proof shots so shot 1 runs against a warm server and
        # avoids cold 4000ms gallery stillness-debounce races or Vite optimizeDeps 404/reload noise.
        first_gallery_shot: dict[str, Any] | None = None
        for item in selected:
            s_obj = by_name[str(item["name"])]
            for ws in s_obj.get("web_shots") or []:
                if isinstance(ws, dict) and ws.get("gallery"):
                    first_gallery_shot = ws
                    break
            if first_gallery_shot is not None:
                break

        if first_gallery_shot is not None and (head_proc is not None or base_proc is not None):
            warmup_dir = work_dir / ".warmup"
            warmup_dir.mkdir(parents=True, exist_ok=True)
            warmup_spec = {
                "name": "vite-warmup",
                "gallery": first_gallery_shot["gallery"],
                "theme": "dark",
                "viewport": first_gallery_shot.get("viewport") or {"width": 1280, "height": 800},
                "telemetry": False,
                "check_overflow": False,
                "check_clipped_text": False,
                "check_contrast": False,
                "check_runtime_hygiene": False,
                "timeout_ms": 90000,
            }
            warmup_targets: list[tuple[str, str, Path, Path, bool]] = []
            if head_proc is not None and resolved_head_vite:
                warmup_targets.append(("head", resolved_head_vite, head_socket, head_state, False))
            if base_proc is not None and resolved_base_vite:
                warmup_targets.append(
                    ("base", resolved_base_vite, warmup_dir / "base-warmup.sock", warmup_dir / "base-warmup.json", True)
                )

            def _run_warmup(entry: tuple[str, str, Path, Path, bool]) -> None:
                label, url, sock, state_p, stop_after = entry
                cmd = ui_proof_exec.build_warm_web_shot_command(
                    warmup_spec,
                    warmup_dir / f"{label}.png",
                    daemon_script=daemon_script,
                    bun_bin=bun_bin,
                    vite_url=url,
                    daemon_socket=sock,
                    state_file=state_p,
                    theme="dark",
                    auto_start=True,
                    warm_gallery=False,
                    fail_on_violation=False,
                )
                subprocess.run(cmd, capture_output=True, text=True, check=False)
                if stop_after and sock.exists():
                    subprocess.run(
                        [bun_bin, str(daemon_script), "stop", "--socket", str(sock), "--state-file", str(state_p), "--json"],
                        capture_output=True,
                        text=True,
                        check=False,
                    )

            with ThreadPoolExecutor(max_workers=max(1, len(warmup_targets))) as pool:
                list(pool.map(_run_warmup, warmup_targets))

        vite_s = round(time.monotonic() - t_vite_start, 2)

        t_cap = time.monotonic()
        suite_runs: list[dict[str, Any]] = []
        for item in selected:
            suite = by_name[str(item["name"])]
            suite_out = work_dir / "suites" / suite["name"]
            fixture_manifest = ui_proof_suites.materialize_fixture(suite, suite_out / "fixture")
            run_res = ui_proof_exec.execute_warm_web_suite(
                suite,
                fixture_manifest,
                suite_out,
                daemon_script=daemon_script,
                bun_bin=bun_bin,
                vite_url=resolved_head_vite,
                base_vite_url=resolved_base_vite,
                daemon_socket=head_socket,
                package_clip=True,
                auto_start=True,
            )
            suite_runs.append(run_res)
        capture_s = round(time.monotonic() - t_cap, 2)

        run_report = {"plan": plan, "runs": suite_runs}
        (work_dir / "ui-proof-run-plan.json").write_text(json.dumps(run_report, indent=2) + "\n", encoding="utf-8")

        receipt = assemble_proof_out(
            plan=plan,
            suite_runs=suite_runs,
            out_dir=out_dir,
            ui_proof_dir=ui_proof_dir,
            pr=pr,
            head_sha=head_sha,
            base_sha=base_sha,
            changed_files=changed_files,
            phases={
                "vite": vite_s,
                "capture": capture_s,
                "total": round(time.monotonic() - t_total, 2),
            },
            run_ocr=run_ocr,
        )
        captured_pngs = 0
        for run in suite_runs:
            proof_path = run.get("warm_web_proof")
            if proof_path and Path(str(proof_path)).is_file():
                try:
                    summary = json.loads(Path(str(proof_path)).read_text(encoding="utf-8"))
                    for s in summary.get("shots") or []:
                        if isinstance(s, dict) and s.get("png_path") and Path(str(s["png_path"])).is_file():
                            captured_pngs += 1
                except (OSError, ValueError):
                    pass

        if captured_pngs == 0:
            # Infra/startup failure (zero rendered PNGs, as opposed to a real visual/invariant failure on captured
            # shots): skip out.tar so `publish` automatically dispatches the force_display=true macOS fallback instead
            # of posting a broken 0-shot failing record.
            for log_name in ("vite-base.log", "vite-head.log"):
                lp = work_dir / log_name
                if lp.is_file():
                    tail = lp.read_text(encoding="utf-8", errors="replace").strip()[-1200:]
                    if tail:
                        sys.stderr.write(f"--- {log_name} (tail) ---\n{tail}\n")
            receipt["infra_fallback"] = True
            fallback_msg = (
                "warm-web-daemon captured 0 screenshots (infra/startup failure; skipping out.tar "
                "to trigger force_display=true macOS fallback)"
            )
            receipt.setdefault("errors", []).append(fallback_msg)
            (out_dir / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
            if out_tar is not None and Path(out_tar).exists():
                Path(out_tar).unlink()
        elif out_tar is not None:
            pack_out_tar(out_dir, out_tar)
        return {"receipt": receipt, "runs": suite_runs}
    finally:
        if head_socket.exists():
            subprocess.run(
                [bun_bin, str(daemon_script), "stop", "--socket", str(head_socket), "--state-file", str(head_state), "--json"],
                capture_output=True,
                text=True,
                check=False,
            )
        _stop_process(head_proc)
        _stop_process(base_proc)
        for fh in log_handles:
            try:
                fh.close()
            except Exception:  # noqa: BLE001
                pass


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="CI warm-web-daemon Host-World UI-proof orchestrator")
    p.add_argument("--suites-dir", type=Path, default=ui_proof_suites.SUITE_DIR)
    sub = p.add_subparsers(dest="cmd", required=True)

    p_route = sub.add_parser("plan-route", help="Evaluate warm-web-daemon CI eligibility for a plan JSON")
    p_route.add_argument("--plan-json", type=Path, required=True)
    p_route.add_argument("--layers", default="", help="Comma-separated hot-verify layers (e.g. web)")
    p_route.add_argument("--needs-build", default="false", help="true|false from hot-verify plan")
    p_route.add_argument("--kind", default="head", help="head|merge")
    p_route.add_argument("--proof-backend", default="auto", help="auto|warm-web-daemon|host-world-native")
    p_route.add_argument("--force-display", action="store_true")
    p_route.add_argument("--force-display-str", default="", help="Optional string boolean for workflow inputs")
    p_route.add_argument("--pr-body", default="")
    p_route.add_argument("--pr-label", action="append", default=[])
    p_route.add_argument("--github-output", action="store_true")
    p_route.add_argument("--json", action="store_true")

    p_cap = sub.add_parser("capture", help="Run base/head warm-web-daemon capture and assemble $OUT")
    p_cap.add_argument("--plan-json", type=Path, required=True)
    p_cap.add_argument("--work-dir", type=Path, required=True)
    p_cap.add_argument("--out", type=Path, required=True)
    p_cap.add_argument("--ui-proof-dir", type=Path, default=None)
    p_cap.add_argument("--out-tar", type=Path, default=None)
    p_cap.add_argument("--pr", type=int, required=True)
    p_cap.add_argument("--head", required=True)
    p_cap.add_argument("--base", required=True)
    p_cap.add_argument("--changed-file", type=Path, default=None, help="Newline-separated changed file paths")
    p_cap.add_argument("--head-webviews", type=Path, default=None)
    p_cap.add_argument("--base-webviews", type=Path, default=None)
    p_cap.add_argument("--vite-url", default=None)
    p_cap.add_argument("--base-vite-url", default=None)
    p_cap.add_argument("--daemon-script", type=Path, default=ui_proof_exec.DEFAULT_VISUAL_PROOF_DAEMON)
    p_cap.add_argument("--bun", default=ui_proof_exec.DEFAULT_BUN)
    p_cap.add_argument("--no-codegen", action="store_true")
    p_cap.add_argument("--no-ocr", action="store_true")
    p_cap.add_argument("--json", action="store_true")

    p_asm = sub.add_parser("assemble", help="Assemble $OUT from an existing ui-proof-run-plan.json")
    p_asm.add_argument("--run-plan", type=Path, required=True)
    p_asm.add_argument("--out", type=Path, required=True)
    p_asm.add_argument("--ui-proof-dir", type=Path, default=None)
    p_asm.add_argument("--out-tar", type=Path, default=None)
    p_asm.add_argument("--pr", type=int, required=True)
    p_asm.add_argument("--head", required=True)
    p_asm.add_argument("--base", required=True)
    p_asm.add_argument("--no-ocr", action="store_true")
    p_asm.add_argument("--json", action="store_true")

    p_rec = sub.add_parser("record", help="Build ui_proof_verdict-compatible proof-record.md for $OUT")
    p_rec.add_argument("--out", type=Path, required=True)
    p_rec.add_argument("--pr", type=int, required=True)
    p_rec.add_argument("--repo", required=True)
    p_rec.add_argument("--head", required=True)
    p_rec.add_argument("--base", default="")
    p_rec.add_argument("--pushed-at", type=float, default=None)
    p_rec.add_argument("--ci-dir", type=Path, default=SCRIPTS_CI_DIR)
    p_rec.add_argument("--json", action="store_true")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)

    if args.cmd == "plan-route":
        plan = json.loads(args.plan_json.read_text(encoding="utf-8"))
        suites = ui_proof_suites.load_suites(args.suites_dir)
        by_name = {s["name"]: s for s in suites}
        route = evaluate_warm_web_eligibility(
            plan,
            hot_verify_layers=args.layers,
            needs_build=_parse_bool(args.needs_build),
            kind=args.kind,
            force_display=args.force_display or _parse_bool(args.force_display_str),
            proof_backend=args.proof_backend,
            pr_body=args.pr_body,
            pr_labels=args.pr_label,
            suites_by_name=by_name,
        )
        if args.github_output:
            sys.stdout.write(format_github_outputs(route))
        elif args.json:
            print(json.dumps(route, indent=2))
        else:
            status = "ELIGIBLE" if route["eligible"] else "FALLBACK"
            print(f"{status} [{route['backend']}]: {route['reason']}")
        return 0

    if args.cmd == "capture":
        plan = json.loads(args.plan_json.read_text(encoding="utf-8"))
        changed_files = None
        if args.changed_file and args.changed_file.is_file():
            changed_files = [ln.strip() for ln in args.changed_file.read_text(encoding="utf-8").splitlines() if ln.strip()]
        res = run_capture(
            plan=plan,
            suites_dir=args.suites_dir,
            work_dir=args.work_dir,
            out_dir=args.out,
            ui_proof_dir=args.ui_proof_dir,
            out_tar=args.out_tar,
            pr=args.pr,
            head_sha=args.head,
            base_sha=args.base,
            changed_files=changed_files,
            head_webviews=args.head_webviews,
            base_webviews=args.base_webviews,
            vite_url=args.vite_url,
            base_vite_url=args.base_vite_url,
            daemon_script=args.daemon_script,
            bun_bin=args.bun,
            run_codegen=not args.no_codegen,
            run_ocr=not args.no_ocr,
        )
        if args.json:
            print(json.dumps(res, indent=2))
        else:
            hw = res["receipt"].get("host_world") or {}
            inv = hw.get("invariants") or {}
            fallback_note = " [infra_fallback -> force_display]" if res["receipt"].get("infra_fallback") else ""
            print(
                f"warm-web-daemon capture: {inv.get('passed_shots', 0)}/{inv.get('shot_count', 0)} shots ok, "
                f"{inv.get('violations_count', 0)} violation(s), errors={len(res['receipt'].get('errors') or [])}{fallback_note}"
            )
        if res["receipt"].get("infra_fallback"):
            return 2
        return 0 if not (res["receipt"].get("errors")) else 1

    if args.cmd == "assemble":
        report = json.loads(args.run_plan.read_text(encoding="utf-8"))
        receipt = assemble_proof_out(
            plan=report.get("plan") or {},
            suite_runs=report.get("runs") or [],
            out_dir=args.out,
            ui_proof_dir=args.ui_proof_dir,
            pr=args.pr,
            head_sha=args.head,
            base_sha=args.base,
            run_ocr=not args.no_ocr,
        )
        if args.out_tar is not None:
            pack_out_tar(args.out, args.out_tar)
        if args.json:
            print(json.dumps(receipt, indent=2))
        return 0 if not receipt.get("errors") else 1

    if args.cmd == "record":
        record, rendered = build_warm_web_record(
            args.out,
            repo=args.repo,
            pr=args.pr,
            head=args.head,
            base_sha=args.base,
            pushed_at=args.pushed_at,
            ci_dir=args.ci_dir,
        )
        print(json.dumps(record, indent=2) if args.json else rendered)
        return 0 if record.get("verdict") == "pass" else 1

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
