#!/usr/bin/env python3
"""First-party `cmux computer-use` capture, recording, and background-input driver for UI proofs.

Replaces external/global `CuaDriver` calls with cmux's own `cmux-computer-use` engine
(`cmux computer-use screenshot|record|call|alerts`), which operates window-scoped and
background-first without stealing focus or moving the global pointer.
"""
from __future__ import annotations

import importlib.util
import json
import os
import shutil
import subprocess
from pathlib import Path
from typing import Any


class CmuxCuError(RuntimeError):
    """Raised when a `cmux computer-use` command fails or writes no artifact."""


_UNATTENDED_CAPTURE_MOD: Any = None


def _load_unattended_capture() -> Any:
    global _UNATTENDED_CAPTURE_MOD
    if _UNATTENDED_CAPTURE_MOD is None:
        gate_path = Path(__file__).resolve().parents[1] / "measure" / "unattended_capture.py"
        spec = importlib.util.spec_from_file_location("cmux_unattended_capture", gate_path)
        if spec is None or spec.loader is None:
            raise CmuxCuError(f"cannot load unattended capture gate at {gate_path}")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _UNATTENDED_CAPTURE_MOD = mod
    return _UNATTENDED_CAPTURE_MOD


def _check_capture_allowed() -> None:
    """Refuse unattended ScreenCaptureKit shots/recordings without MDM forceBypassScreenCaptureAlert."""
    reason = _load_unattended_capture().capture_refusal()
    if reason:
        raise CmuxCuError(reason)


def find_cmux_cli(app_path: str | Path | None = None) -> str | None:
    """Locate a usable `cmux` CLI binary (CMUX_CU_CLI, app bundle, or PATH)."""
    env_cli = os.environ.get("CMUX_CU_CLI", "").strip()
    if env_cli and Path(env_cli).is_file():
        return env_cli
    if app_path is not None:
        bundled = Path(app_path) / "Contents" / "Resources" / "bin" / "cmux"
        if bundled.is_file():
            return str(bundled)
    return shutil.which("cmux")


def _run_json(cli: str, args: list[str], *, timeout: float = 30.0) -> dict[str, Any]:
    try:
        cmd = [cli, *([] if "--json" in args else ["--json"]), *args]
        done = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise CmuxCuError(f"cmux {' '.join(args[:3])}: {exc}") from exc
    out = (done.stdout or "").strip()
    err = (done.stderr or "").strip()
    if done.returncode != 0:
        detail = err or out or f"exit {done.returncode}"
        raise CmuxCuError(f"cmux {' '.join(args[:3])}: {detail[:300]}")
    if not out:
        return {}
    try:
        parsed = json.loads(out)
    except json.JSONDecodeError:
        return {"raw": out}
    return parsed if isinstance(parsed, dict) else {"value": parsed}


def is_available(cli: str | None, *, timeout: float = 5.0) -> bool:
    """Return True when `cli computer-use status --json` succeeds and Computer Use is enabled."""
    if not cli:
        return False
    try:
        data = _run_json(cli, ["computer-use", "status", "--json"], timeout=timeout)
    except CmuxCuError:
        return False
    if data.get("enabled") is False:
        return False
    mode = str(data.get("mode") or "").lower()
    return mode != "off"


def screenshot_window(cli: str, window_id: int | str, out_path: Path, *, timeout: float = 30.0) -> Path:
    """Capture a single window PNG via `cmux computer-use screenshot --window WID --out FILE`."""
    _check_capture_allowed()
    out = Path(out_path)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.unlink(missing_ok=True)
    _run_json(
        cli,
        ["computer-use", "screenshot", "--window", str(window_id), "--out", str(out)],
        timeout=timeout,
    )
    if not out.is_file() or out.stat().st_size == 0:
        raise CmuxCuError(f"cmux computer-use screenshot wrote no image at {out}")
    return out


def window_call(
    cli: str,
    window_id: int | str,
    tool: str,
    args: dict[str, Any] | None = None,
    *,
    mode: str = "background",
    timeout: float = 30.0,
) -> dict[str, Any]:
    """Invoke a window-scoped `cmux computer-use` tool (defaulting to background mode)."""
    payload = dict(args or {})
    payload.setdefault("window_id", str(window_id))
    payload.setdefault("delivery", mode)
    return _run_json(
        cli,
        ["computer-use", "call", tool, "--args", json.dumps(payload)],
        timeout=timeout,
    )


def list_alerts(cli: str, *, timeout: float = 15.0) -> list[dict[str, Any]]:
    """Return visible system alerts via `cmux computer-use alerts --json`."""
    data = _run_json(cli, ["computer-use", "alerts", "--json"], timeout=timeout)
    alerts = data.get("alerts")
    if isinstance(alerts, list):
        return [item for item in alerts if isinstance(item, dict)]
    value = data.get("value")
    if isinstance(value, list):
        return [item for item in value if isinstance(item, dict)]
    return []


def dismiss_alert(cli: str, alert_id: str, button: str, *, timeout: float = 15.0) -> dict[str, Any]:
    """Dismiss a system alert via `cmux computer-use alerts dismiss ID --button TITLE`."""
    return _run_json(
        cli,
        ["computer-use", "alerts", "dismiss", alert_id, "--button", button],
        timeout=timeout,
    )


class CmuxCuRecorder:
    """Per-display MP4 recorder backed by `cmux computer-use record start|stop`."""

    def __init__(self, cli: str, *, display_id: str | None = None, max_seconds: int = 300) -> None:
        self.cli = cli
        self.display_id = display_id
        self.max_seconds = max(1, int(max_seconds))
        self._out_path: Path | None = None
        self._recording_id: str | None = None

    def start(self, out_dir: Path, clip: str) -> str | None:
        _check_capture_allowed()
        out_dir = Path(out_dir)
        out_dir.mkdir(parents=True, exist_ok=True)
        self._out_path = out_dir / f".{clip}.mp4"
        self._out_path.unlink(missing_ok=True)
        cmd = ["computer-use", "record", "start", "--max-seconds", str(self.max_seconds)]
        if self.display_id:
            cmd += ["--display", str(self.display_id)]
        res = _run_json(self.cli, cmd, timeout=30.0)
        rid = res.get("recording_id")
        self._recording_id = str(rid) if rid else None
        return self._recording_id

    def stop(self) -> Path:
        if self._out_path is None:
            raise CmuxCuError("CmuxCuRecorder.stop called before start")
        out = self._out_path
        _run_json(self.cli, ["computer-use", "record", "stop", "--out", str(out)], timeout=60.0)
        if not out.is_file() or out.stat().st_size == 0:
            raise CmuxCuError(f"cmux computer-use record stop wrote no video at {out}")
        return out
