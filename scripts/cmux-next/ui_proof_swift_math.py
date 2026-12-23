#!/usr/bin/env python3
"""Swift Tier 0/1 math-proof & offscreen-render CI router, runner, and record builder.

Maps Swift visual source globs to fast targeted `swift test` probes emitting
`CMUX_MATH_PROOF:` JSONL (Tier 0) and/or `CMUX_OFFSCREEN_PROOF_DIR` `*.manifest.json`
+ 2x Retina PNG renders (Tier 1), and wires them into `.github/workflows/cmux-next-hot-verify.yml`.

Strict fail-closed routing:
  - Only eligible when a PR modifies existing Swift visual surfaces (`layers == ["app"]`,
    `kind == "head"`), adds zero new visible UI files (unless `Visible-UI: none`), is NOT
    forced to display (`force_display`, `ui-proof:display`, `UI-Proof-Backend: display`),
    and 100% of changed Swift visual files are covered by registered fast probes.
  - Everything else falls back untouched to the display-Mac fleet look.

Subcommands:
  list             List registered Swift Tier 0/1 math/offscreen probes
  plan-swift-math  Evaluate strict CI eligibility for a PR change set
  run              Execute selected Swift probes and assemble $OUT + out.tar
  record           Build & validate a `math-proof` `cmux-proof-record` from $OUT

Stdlib only.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import time
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
SCRIPTS_CI_DIR = REPO_ROOT / "scripts" / "ci"
DEFAULT_SWIFT_PACKAGE = REPO_ROOT / "Packages" / "macOS" / "CmuxNext"

if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import ui_proof_math  # noqa: E402
import ui_proof_suites  # noqa: E402

SWIFT_MATH_BACKEND = "swift-math-proof"
NATIVE_BACKEND = "host-world-native"
FORCE_DISPLAY_LABEL = "ui-proof:display"
FORCE_DISPLAY_BODY_RE = re.compile(
    r"^[ \t]*UI-Proof-Backend:[ \t]*(?:display|host-world-native|macos)\b",
    re.IGNORECASE | re.MULTILINE,
)
_MD = r"^\s*(?:[-*+]\s+)?[*_]{0,2}"
DECLARED_NOT_NEW_RE = re.compile(_MD + r"Visible-UI:[*_]{0,2}\s*none(?![A-Za-z0-9])", re.M | re.I)
NEW_UI_EXTS = (".swift", ".tsx", ".css")
ALLOWED_APP_LAYERS = frozenset({"app"})

SWIFT_MATH_PROBES: tuple[dict[str, Any], ...] = (
    {
        "name": "tabs-toolbar-offscreen-math",
        "title": "TabStrip / NewTabChooser / PaneToolbar Tier 0/1 offscreen render + geometry proof",
        "package_path": "Packages/macOS/CmuxNext",
        "test_product": "CmuxNextTabsTests",
        "globs": (
            "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/NewTabChooserInPlus.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/TabStripView.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/TabStripView+*.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/TabStripButtonReveal.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/TabStripMetrics.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/PaneToolbarView.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/PaneToolbarView+*.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/PaneToolbarHeaderGlyph.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/PlusButton.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/PlusButtonLook.swift",
        ),
        "filters": (
            "OffscreenViewRenderProofTests",
            "PaneToolbarNarrowPaneTests/crowdedInnerPaneHoverRevealsChevronWithoutShiftingPlus",
        ),
        "offscreen_proof": True,
    },
    {
        "name": "web-theme-font-smoothing-math",
        "title": "WebTheme / WebFontSmoothing Tier 0 DOM + CSS bootstrap proof",
        "package_path": "Packages/macOS/CmuxNext",
        "test_product": "CmuxNextDesignTests",
        "globs": (
            "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Windows/WebTheme.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Windows/WebTheme+*.swift",
            "Packages/macOS/CmuxNext/Sources/**/WebFontSmoothing*.swift",
        ),
        "filters": (
            "WebFontSmoothingTests/ensureAndApplySelfHealsMissedBootstrapAndSeeThroughOnChromium",
        ),
        "offscreen_proof": False,
    },
)

_SWIFT_TEST_HELP_CACHE: dict[str, str] = {}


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
    if req == "warm-web-daemon":
        return "explicit proof_backend=warm-web-daemon requested web daemon look"
    if FORCE_DISPLAY_BODY_RE.search(pr_body or ""):
        return "PR body declared UI-Proof-Backend: display/host-world-native"
    labels_low = {str(lbl).strip().lower() for lbl in (pr_labels or []) if str(lbl).strip()}
    if FORCE_DISPLAY_LABEL in labels_low:
        return f"PR label {FORCE_DISPLAY_LABEL} requested macOS display look"
    return None


def _is_app_visual_path(path: str) -> bool:
    if hasattr(ui_proof_suites, "visual_kind"):
        return ui_proof_suites.visual_kind(path) == "app"
    if hasattr(ui_proof_suites, "is_visual_path"):
        return ui_proof_suites.is_visual_path(path) and not ui_proof_suites.is_web_visual_path(path)
    norm = _norm_path(path)
    if any(ui_proof_suites.glob_to_regex(pat).match(norm) for pat in ui_proof_suites.NOT_VISUAL_GLOBS):
        return False
    return norm.startswith(ui_proof_suites.APP_VISUAL_PREFIXES)


def _matches_any_glob(path: str, globs: tuple[str, ...] | list[str]) -> bool:
    norm = _norm_path(path)
    return any(ui_proof_suites.glob_to_regex(pat).match(norm) for pat in globs)


def probes_by_name(probes: tuple[dict[str, Any], ...] = SWIFT_MATH_PROBES) -> dict[str, dict[str, Any]]:
    return {str(p["name"]): p for p in probes}


def evaluate_swift_math_eligibility(
    changed_files: list[str],
    *,
    added_files: list[str] | None = None,
    hot_verify_layers: list[str] | str | None = None,
    kind: str = "head",
    force_display: bool = False,
    proof_backend: str = "auto",
    pr_body: str = "",
    pr_labels: list[str] | None = None,
    probes: tuple[dict[str, Any], ...] = SWIFT_MATH_PROBES,
) -> dict[str, Any]:
    """Fail-closed eligibility check for fast Swift Tier 0/1 math-proof routing."""
    norm_files = list(dict.fromkeys(_norm_path(p) for p in (changed_files or []) if _norm_path(p)))
    norm_added = list(dict.fromkeys(_norm_path(p) for p in (added_files or []) if _norm_path(p)))
    layers = _parse_layers(hot_verify_layers)

    def _reject(
        reason: str,
        *,
        matched_files: list[str] | None = None,
        uncovered_files: list[str] | None = None,
        added_ui_files: list[str] | None = None,
    ) -> dict[str, Any]:
        return {
            "schema": "cmux.swift-math-route.v1",
            "eligible": False,
            "backend": NATIVE_BACKEND,
            "probes": [],
            "matched_files": matched_files or [],
            "uncovered_files": uncovered_files or [],
            "added_ui_files": added_ui_files or [],
            "layers": layers,
            "kind": kind,
            "reason": reason,
        }

    override = _display_override_reason(
        force_display=force_display,
        proof_backend=proof_backend,
        pr_body=pr_body,
        pr_labels=pr_labels,
    )
    if override:
        return _reject(override)

    if str(kind or "head").strip().lower() != "head":
        return _reject(f"kind={kind} uses full display look")

    if ui_proof_suites.VISUAL_NONE_RE.search(pr_body or ""):
        return _reject("PR body declared Visual: none")

    if layers and set(layers) != ALLOWED_APP_LAYERS:
        return _reject(f"hot-verify layers {layers} are not app-only")

    web_visual = [p for p in norm_files if ui_proof_suites.is_web_visual_path(p)]
    app_visual = [p for p in norm_files if _is_app_visual_path(p)]

    if web_visual:
        return _reject(f"changed web visual files present ({', '.join(web_visual[:3])})")
    if not app_visual:
        return _reject("no Swift/app visual files changed")

    added_ui = [
        p
        for p in norm_added
        if (_is_app_visual_path(p) or ui_proof_suites.is_web_visual_path(p))
        and p.endswith(NEW_UI_EXTS)
    ]
    if added_ui and not DECLARED_NOT_NEW_RE.search(pr_body or ""):
        return _reject(
            f"new visible UI file(s) added ({', '.join(added_ui[:3])}); display look with gallery + video required",
            added_ui_files=added_ui,
        )

    selected_probes: list[str] = []
    matched_files: set[str] = set()
    probe_matches: dict[str, list[str]] = {}
    for probe in probes:
        hits = [p for p in app_visual if _matches_any_glob(p, probe["globs"])]
        if hits:
            pname = str(probe["name"])
            selected_probes.append(pname)
            probe_matches[pname] = hits
            matched_files.update(hits)

    uncovered = [p for p in app_visual if p not in matched_files]
    if uncovered:
        return _reject(
            f"uncovered app visual file(s): {', '.join(uncovered[:4])}",
            matched_files=sorted(matched_files),
            uncovered_files=uncovered,
            added_ui_files=added_ui,
        )
    if not selected_probes:
        return _reject("no Swift math-proof probe matched changed files", uncovered_files=app_visual)

    return {
        "schema": "cmux.swift-math-route.v1",
        "eligible": True,
        "backend": SWIFT_MATH_BACKEND,
        "probes": selected_probes,
        "probe_matches": probe_matches,
        "matched_files": sorted(matched_files),
        "uncovered_files": [],
        "added_ui_files": added_ui,
        "layers": layers or ["app"],
        "kind": "head",
        "reason": f"100% of {len(app_visual)} app visual file(s) covered by Swift Tier 0/1 math probes: {', '.join(selected_probes)}",
    }


def format_github_outputs(route: dict[str, Any]) -> str:
    probes_csv = ",".join(route.get("probes") or []) or "none"
    reason = " ".join(str(route.get("reason") or "").split())
    return (
        f"swift_math_eligible={'true' if route.get('eligible') else 'false'}\n"
        f"swift_math_probes={probes_csv}\n"
        f"swift_math_reason={reason}\n"
        f"proof_backend={route.get('backend') or NATIVE_BACKEND}\n"
    )


def _swift_supports_test_product(swift_bin: str) -> bool:
    if swift_bin not in _SWIFT_TEST_HELP_CACHE:
        try:
            done = subprocess.run(
                [swift_bin, "test", "--help"],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            _SWIFT_TEST_HELP_CACHE[swift_bin] = (done.stdout or "") + "\n" + (done.stderr or "")
        except OSError:
            _SWIFT_TEST_HELP_CACHE[swift_bin] = ""
    help_txt = _SWIFT_TEST_HELP_CACHE[swift_bin]
    return "--test-product" in help_txt and "--build-system" in help_txt


def _safe_slug(text: str) -> str:
    return re.sub(r"[^A-Za-z0-9._-]+", "-", str(text)).strip("-.") or "item"


def _pack_out_tar(out_dir: Path, tar_path: Path) -> Path:
    out_dir = Path(out_dir).resolve()
    tar_path = Path(tar_path).resolve()
    tar_path.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(tar_path, "w") as archive:
        for item in sorted(out_dir.rglob("*")):
            if item.is_file() and not item.is_symlink():
                rel = item.relative_to(out_dir).as_posix()
                archive.add(item, arcname=rel, recursive=False)
    return tar_path


def run_swift_math_probes(
    *,
    probe_names: list[str],
    out_dir: Path,
    repo: str,
    pr: int,
    head_sha: str,
    base_sha: str = "",
    package_path: Path | None = None,
    out_tar: Path | None = None,
    changed_files: list[str] | None = None,
    swift_bin: str = "swift",
    skip_build: bool = False,
    use_test_product: bool = True,
    timeout_s: int = 300,
    probes: tuple[dict[str, Any], ...] = SWIFT_MATH_PROBES,
) -> dict[str, Any]:
    """Run selected Swift Tier 0/1 math & offscreen-render probes and assemble $OUT (+ optional out.tar)."""
    t_total = time.monotonic()
    out_dir = Path(out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    renders_dir = out_dir / "renders"
    offscreen_dir = out_dir / "offscreen"
    renders_dir.mkdir(parents=True, exist_ok=True)
    offscreen_dir.mkdir(parents=True, exist_ok=True)

    by_name = probes_by_name(probes)
    selected_probes: list[dict[str, Any]] = []
    for pname in probe_names:
        clean = str(pname).strip()
        if not clean or clean == "none":
            continue
        if clean not in by_name:
            raise ValueError(f"unknown Swift math probe {clean!r}; available: {', '.join(sorted(by_name))}")
        if by_name[clean] not in selected_probes:
            selected_probes.append(by_name[clean])
    if not selected_probes:
        raise ValueError("no Swift math probes selected")

    can_test_product = use_test_product and _swift_supports_test_product(swift_bin)
    all_specs: list[dict[str, Any]] = []
    all_raw_renders: list[dict[str, Any]] = []
    runs: list[dict[str, Any]] = []
    errors: list[str] = []
    infra_error = False

    for probe in selected_probes:
        pname = str(probe["name"])
        pkg = package_path if package_path is not None else (REPO_ROOT / str(probe["package_path"]))
        test_product = str(probe.get("test_product") or "").strip()
        probe_offscreen_dir = offscreen_dir / _safe_slug(pname)
        probe_offscreen_dir.mkdir(parents=True, exist_ok=True)

        for f_idx, test_filter in enumerate(probe["filters"]):
            jsonl_path = out_dir / f"math-proof-{_safe_slug(pname)}-{f_idx}.jsonl"
            if jsonl_path.exists():
                jsonl_path.unlink()

            env = dict(os.environ)
            env["CMUX_MATH_PROOF_OUT"] = str(jsonl_path)
            env["CMUX_MATH_PROOF_RENDERS_DIR"] = str(renders_dir)
            if probe.get("offscreen_proof"):
                env["CMUX_OFFSCREEN_PROOF_DIR"] = str(probe_offscreen_dir)

            cmd = [swift_bin, "test", "--package-path", str(pkg)]
            if skip_build:
                cmd.append("--skip-build")
            if can_test_product and test_product:
                cmd += ["--build-system", "swiftbuild", "--test-product", test_product]
            cmd += ["--filter", str(test_filter)]

            t0 = time.monotonic()
            try:
                done = subprocess.run(cmd, env=env, capture_output=True, text=True, check=False, timeout=timeout_s)
                elapsed_s = round(time.monotonic() - t0, 2)
            except FileNotFoundError as exc:
                infra_error = True
                msg = f"{swift_bin} not found: {exc}"
                errors.append(msg[:300])
                runs.append({"name": f"{pname}:{test_filter}", "result": "error", "note": msg[:300]})
                continue
            except subprocess.TimeoutExpired:
                infra_error = True
                msg = f"swift test timed out after {timeout_s}s ({test_filter})"
                errors.append(msg[:300])
                runs.append({"name": f"{pname}:{test_filter}", "result": "error", "seconds": float(timeout_s), "note": msg[:300]})
                continue

            jsonl_text = jsonl_path.read_text(encoding="utf-8") if jsonl_path.is_file() else ""
            combined_log = (done.stdout or "") + "\n" + (done.stderr or "")
            if jsonl_text.strip():
                specs, r_renders = ui_proof_math.parse_swift_math_proof_lines(jsonl_text)
            else:
                specs, r_renders = ui_proof_math.parse_swift_math_proof_lines(combined_log)

            all_specs.extend(specs)
            all_raw_renders.extend(r_renders)

            run_entry: dict[str, Any] = {
                "name": f"{pname}:{test_filter}",
                "result": "pass" if done.returncode == 0 else "fail",
                "seconds": elapsed_s,
            }
            if done.returncode != 0:
                tail = " ".join((done.stderr or done.stdout or "").splitlines()[-4:]).strip()
                note = f"swift test exited {done.returncode}" + (f": {tail}" if tail else "")
                run_entry["note"] = note[:300]
                errors.append(note[:300])
                all_specs.append({
                    "name": f"swift_test_exit_code:{_safe_slug(test_filter)}",
                    "op": "==",
                    "actual": int(done.returncode),
                    "expected": 0,
                    "unit": "",
                    "source": str(test_filter),
                })
            runs.append(run_entry)

        # Parse any CMUX_OFFSCREEN_PROOF_DIR *.manifest.json files written by this probe.
        if probe.get("offscreen_proof") and probe_offscreen_dir.is_dir():
            for manifest_path in sorted(probe_offscreen_dir.glob("*.manifest.json")):
                try:
                    m_specs, m_renders = ui_proof_math.parse_offscreen_proof_manifest(
                        manifest_path, base_dir=probe_offscreen_dir
                    )
                    all_specs.extend(m_specs)
                    all_raw_renders.extend(m_renders)
                except (OSError, ValueError) as exc:
                    errors.append(f"invalid offscreen manifest {manifest_path.name}: {exc}"[:300])

            # Include contact-sheet PNGs written by OffscreenProofSession.saveContactSheet.
            known_paths = {str(Path(r["path"]).resolve()) for r in all_raw_renders if r.get("path")}
            for png in sorted(probe_offscreen_dir.glob("*contact*.png")):
                if str(png.resolve()) not in known_paths:
                    all_raw_renders.append({"name": png.stem, "path": str(png.resolve())})

    # Copy any rendered PNGs into out_dir/renders/ so relative paths remain self-contained inside out.tar.
    staged_renders: list[dict[str, Any]] = []
    text_map: dict[str, dict[str, Any]] = {}
    for idx, item in enumerate(all_raw_renders):
        raw_path = str(item.get("path") or "").strip()
        if not raw_path:
            continue
        src = Path(raw_path)
        if not src.is_file():
            continue
        slug = _safe_slug(str(item.get("name") or src.stem or f"render-{idx + 1}"))
        dest = renders_dir / f"{slug}.png"
        if src.resolve() != dest.resolve():
            shutil.copyfile(src, dest)
        rel = dest.relative_to(out_dir).as_posix()
        staged_renders.append({
            "name": str(item.get("name") or slug),
            "path": rel,
            "width": int(item.get("width") or 0),
            "height": int(item.get("height") or 0),
        })
        text_map[rel] = {
            "text": [f"swift tier 0/1 offscreen render: {item.get('name') or slug}"],
            "privacy": False,
        }

    # Remove scratch offscreen dir from out_dir once renders/manifests are ingested so out.tar stays compact.
    if offscreen_dir.exists():
        shutil.rmtree(offscreen_dir, ignore_errors=True)
    for jf in out_dir.glob("math-proof-*.jsonl"):
        jf.unlink(missing_ok=True)

    (out_dir / "text.json").write_text(json.dumps(text_map, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    evaluation = ui_proof_math.evaluate_assertions(all_specs)
    renders, captures = ui_proof_math.normalize_renders(staged_renders, base_dir=out_dir, relative_to=out_dir)
    total_s = round(time.monotonic() - t_total, 2)

    record = ui_proof_math.build_math_proof_record(
        repo=repo,
        pr=int(pr),
        head=head_sha,
        runner=SWIFT_MATH_BACKEND,
        evaluation=evaluation,
        renders=renders,
        captures=captures,
        suite=ui_proof_math.DEFAULT_SUITE,
        base_sha=base_sha,
        flows=[str(p["name"]) for p in selected_probes],
        runs=runs,
        changed=0,
        diffed=False,
        invariants_passed=evaluation["passed"] and not errors,
        duration_s=total_s,
        tool="scripts/cmux-next/ui_proof_swift_math.py",
    )
    record["backend"] = SWIFT_MATH_BACKEND
    record["probes"] = [str(p["name"]) for p in selected_probes]

    is_infra_fallback = infra_error and evaluation["checked"] == 0
    receipt: dict[str, Any] = {
        "marker": f"<!-- cmux-hot-verify sha={head_sha} app={base_sha or head_sha} layers=app source=pr -->",
        "backend": SWIFT_MATH_BACKEND,
        "probes": [str(p["name"]) for p in selected_probes],
        "plan": {
            "head": head_sha,
            "base": base_sha,
            "layers": ["app"],
            "needs_build": False,
            "changed": list(changed_files or []),
        },
        "app": {
            "commit": base_sha or head_sha,
            "version": SWIFT_MATH_BACKEND,
        },
        "math_proof": record["math_proof"],
        "runs": runs,
        "errors": errors,
        "phases": {"total": total_s},
    }
    if is_infra_fallback:
        receipt["infra_fallback"] = True

    (out_dir / "math-proof.json").write_text(json.dumps(record["math_proof"], indent=2, sort_keys=True) + "\n", encoding="utf-8")
    (out_dir / "swift-math-record.json").write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    (out_dir / "receipt.json").write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    if is_infra_fallback:
        if out_tar is not None and Path(out_tar).exists():
            Path(out_tar).unlink()
    elif out_tar is not None:
        _pack_out_tar(out_dir, out_tar)

    return {"record": record, "receipt": receipt, "infra_fallback": is_infra_fallback}


def _import_ci_modules(ci_dir: Path = SCRIPTS_CI_DIR):
    ci_str = str(ci_dir.resolve())
    if ci_str not in sys.path:
        sys.path.insert(0, ci_str)
    import proof_record  # noqa: PLC0415
    import ui_proof_verdict  # noqa: PLC0415
    return ui_proof_verdict, proof_record


def build_swift_math_record(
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
    """Build, validate, and render a trusted `math-proof` `cmux-proof-record` from `$OUT`."""
    ui_proof_verdict, proof_record = _import_ci_modules(ci_dir)
    out_dir = Path(out_dir).resolve()

    rec_path = out_dir / "swift-math-record.json"
    mp_path = out_dir / "math-proof.json"
    receipt_path = out_dir / "receipt.json"
    receipt = json.loads(receipt_path.read_text(encoding="utf-8")) if receipt_path.is_file() else {}

    if rec_path.is_file():
        record = json.loads(rec_path.read_text(encoding="utf-8"))
    elif mp_path.is_file():
        mp = json.loads(mp_path.read_text(encoding="utf-8"))
        assertions = list(mp.get("assertions") or [])
        checked = int(mp.get("checked", len(assertions)))
        failed = int(mp.get("failed", sum(1 for a in assertions if not a.get("passed"))))
        evaluation = {
            "passed": bool(mp.get("passed")) and checked > 0 and failed == 0,
            "checked": checked,
            "failed": failed,
            "assertions": assertions,
        }
        record = ui_proof_math.build_math_proof_record(
            repo=repo,
            pr=int(pr),
            head=head,
            runner=str(mp.get("runner") or SWIFT_MATH_BACKEND),
            evaluation=evaluation,
            renders=list(mp.get("renders") or []),
            suite=ui_proof_math.DEFAULT_SUITE,
            base_sha=base_sha,
            flows=list(receipt.get("probes") or [SWIFT_MATH_BACKEND]),
            runs=list(receipt.get("runs") or []) or None,
            pushed_at=pushed_at,
            now=now,
            tool="scripts/cmux-next/ui_proof_swift_math.py",
        )
    else:
        raise FileNotFoundError(f"neither swift-math-record.json nor math-proof.json found in {out_dir}")

    now_ts = time.time() if now is None else float(now)
    record["kind"] = proof_record.KIND
    record["version"] = proof_record.VERSION
    record["suite"] = ui_proof_math.DEFAULT_SUITE
    record["repo"] = repo
    record["pr"] = int(pr)
    record["head"] = head.lower()
    record["head_sha"] = head.lower()
    if base_sha:
        record["base_sha"] = base_sha
    timing = dict(record.get("timing") or {})
    timing["proof_at"] = dt.datetime.fromtimestamp(now_ts, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    if pushed_at is not None:
        timing["pushed_at"] = dt.datetime.fromtimestamp(float(pushed_at), dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        timing["push_to_proof_s"] = round(max(0.0, now_ts - float(pushed_at)), 1)
    record["timing"] = timing

    # Validate against live ui_proof_verdict.math_proof_failures when available.
    mp_failures_fn = getattr(ui_proof_verdict, "math_proof_failures", None)
    if callable(mp_failures_fn):
        mf = mp_failures_fn(record)
        if mf and record.get("verdict") == "pass":
            record["verdict"] = "fail"
            if record.get("runs"):
                record["runs"][0]["result"] = "fail"
                record["runs"][0]["note"] = "; ".join(mf)[:300]

    bad = proof_record.problems(record)
    if (
        record.get("suite") == ui_proof_math.DEFAULT_SUITE
        and ui_proof_math.DEFAULT_SUITE not in getattr(proof_record, "SUITES", ())
    ):
        bad = [b for b in bad if not b.startswith("suite is not one of ")]
    if bad:
        raise ValueError("swift math-proof record invalid: " + "; ".join(bad))

    rendered = ui_proof_math.render_markdown(record)
    (out_dir / "proof-record.md").write_text(rendered, encoding="utf-8")
    return record, rendered


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Swift Tier 0/1 math & offscreen-render UI proof runner")
    sub = p.add_subparsers(dest="cmd", required=True)

    p_list = sub.add_parser("list", help="List registered Swift math-proof probes")
    p_list.add_argument("--json", action="store_true")

    p_plan = sub.add_parser("plan-swift-math", help="Evaluate strict Swift Tier 0/1 math-proof CI eligibility")
    p_plan.add_argument("--files", nargs="*", default=[], help="Changed file paths")
    p_plan.add_argument("--files-from", type=Path, default=None, help="Optional newline-separated changed files list")
    p_plan.add_argument("--added-file", action="append", default=[], help="Newly added file path (repeatable)")
    p_plan.add_argument("--added-files-from", type=Path, default=None, help="Optional newline-separated added files list")
    p_plan.add_argument("--pr-files-json", type=Path, default=None, help="Optional GitHub pulls/N/files JSON array")
    p_plan.add_argument("--layers", default="", help="Comma-separated hot-verify layers (e.g. app)")
    p_plan.add_argument("--kind", default="head", help="head|merge")
    p_plan.add_argument("--proof-backend", default="auto")
    p_plan.add_argument("--force-display", action="store_true")
    p_plan.add_argument("--force-display-str", default="")
    p_plan.add_argument("--pr-body", default="")
    p_plan.add_argument("--pr-label", action="append", default=[])
    p_plan.add_argument("--github-output", action="store_true")
    p_plan.add_argument("--json", action="store_true")

    p_run = sub.add_parser("run", help="Run selected Swift Tier 0/1 math probes and assemble $OUT")
    p_run.add_argument("--probes", default="", help="Comma-separated probe names")
    p_run.add_argument("--plan-json", type=Path, default=None, help="Optional plan-swift-math JSON output")
    p_run.add_argument("--package-path", type=Path, default=None)
    p_run.add_argument("--out", type=Path, required=True)
    p_run.add_argument("--out-tar", type=Path, default=None)
    p_run.add_argument("--pr", type=int, required=True)
    p_run.add_argument("--repo", default="manaflow-ai/cmux")
    p_run.add_argument("--head", required=True)
    p_run.add_argument("--base", default="")
    p_run.add_argument("--changed-file", type=Path, default=None)
    p_run.add_argument("--swift-bin", default="swift")
    p_run.add_argument("--skip-build", action="store_true")
    p_run.add_argument("--no-test-product", action="store_true")
    p_run.add_argument("--timeout-s", type=int, default=300)
    p_run.add_argument("--json", action="store_true")

    p_rec = sub.add_parser("record", help="Build validated proof-record.md for a Swift math-proof $OUT")
    p_rec.add_argument("--out", type=Path, required=True)
    p_rec.add_argument("--pr", type=int, required=True)
    p_rec.add_argument("--repo", required=True)
    p_rec.add_argument("--head", required=True)
    p_rec.add_argument("--base", default="")
    p_rec.add_argument("--pushed-at", type=float, default=None)
    p_rec.add_argument("--ci-dir", type=Path, default=SCRIPTS_CI_DIR)
    p_rec.add_argument("--json", action="store_true")
    return p


def _load_lines_file(path: Path | None) -> list[str]:
    if path is None or not path.is_file():
        return []
    return [ln.strip() for ln in path.read_text(encoding="utf-8").splitlines() if ln.strip()]


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)

    if args.cmd == "list":
        items = [
            {
                "name": p["name"],
                "title": p["title"],
                "package_path": p["package_path"],
                "test_product": p["test_product"],
                "globs": list(p["globs"]),
                "filters": list(p["filters"]),
                "offscreen_proof": bool(p.get("offscreen_proof")),
            }
            for p in SWIFT_MATH_PROBES
        ]
        if args.json:
            print(json.dumps(items, indent=2))
        else:
            for item in items:
                print(f"{item['name']}: {item['title']} ({len(item['globs'])} globs, {len(item['filters'])} filters)")
        return 0

    if args.cmd == "plan-swift-math":
        files = list(args.files) + _load_lines_file(args.files_from)
        added = list(args.added_file) + _load_lines_file(args.added_files_from)
        if args.pr_files_json and args.pr_files_json.is_file():
            pr_files = json.loads(args.pr_files_json.read_text(encoding="utf-8"))
            if isinstance(pr_files, list):
                for entry in pr_files:
                    if not isinstance(entry, dict):
                        continue
                    fname = str(entry.get("filename") or "").strip()
                    if not fname:
                        continue
                    files.append(fname)
                    if str(entry.get("status") or "").strip().lower() == "added":
                        added.append(fname)
        route = evaluate_swift_math_eligibility(
            files,
            added_files=added,
            hot_verify_layers=args.layers,
            kind=args.kind,
            force_display=args.force_display or _parse_bool(args.force_display_str),
            proof_backend=args.proof_backend,
            pr_body=args.pr_body,
            pr_labels=args.pr_label,
        )
        if args.github_output:
            sys.stdout.write(format_github_outputs(route))
        elif args.json:
            print(json.dumps(route, indent=2))
        else:
            status = "ELIGIBLE" if route["eligible"] else "FALLBACK"
            print(f"{status} [{route['backend']}]: {route['reason']}")
        return 0

    if args.cmd == "run":
        probe_list = [x.strip() for x in args.probes.split(",") if x.strip() and x.strip() != "none"]
        if not probe_list and args.plan_json and args.plan_json.is_file():
            plan_doc = json.loads(args.plan_json.read_text(encoding="utf-8"))
            probe_list = list(plan_doc.get("probes") or [])
        changed = _load_lines_file(args.changed_file)
        res = run_swift_math_probes(
            probe_names=probe_list,
            out_dir=args.out,
            repo=args.repo,
            pr=args.pr,
            head_sha=args.head,
            base_sha=args.base,
            package_path=args.package_path,
            out_tar=args.out_tar,
            changed_files=changed,
            swift_bin=args.swift_bin,
            skip_build=args.skip_build,
            use_test_product=not args.no_test_product,
            timeout_s=args.timeout_s,
        )
        rec = res["record"]
        mp = rec.get("math_proof") or {}
        if args.json:
            print(json.dumps(res, indent=2))
        else:
            checked = mp.get("checked", 0)
            failed = mp.get("failed", 0)
            print(
                f"swift-math-proof: verdict={rec.get('verdict')} ({checked - failed}/{checked} invariants passed, "
                f"renders={len(mp.get('renders') or [])})"
            )
        if res["infra_fallback"]:
            return 2
        return 0 if rec.get("verdict") == "pass" else 1

    if args.cmd == "record":
        record, rendered = build_swift_math_record(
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
