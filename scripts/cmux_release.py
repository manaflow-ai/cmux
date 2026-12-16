#!/usr/bin/env python3
"""Idiot-proof one-command CLI for Stable/RC release preparation, verification, and publication.

Subcommands:
  prepare <tag> --from <ref> --variants <all|universal|split|arm64|x86_64>
      1. Verifies in <5 s that <tag> is not an already published release (hard fail) and
         catches any stale unpublished tag (prints exact delete command or deletes it with
         --replace-unpublished-tag).
      2. Runs fast read-only release_publish_preflight.py before dispatching any runner.
      3. Reuses an exact-SHA rc/<tag> branch (avoiding duplicate RC builds) or plans
         scripts/release/cut-rc.sh.
      4. Reuses or creates the exact-SHA private draft release so prepare_draft_id is
         always populated (eliminating unpinned prepare runs).
      5. Prints (dry-run by default) or dispatches release.yml with --execute.

  check <run-id> [--attempt N] [--execute]
  publish <run-id> [--attempt N] [--execute]
      1. Extracts the verified candidate JSON directly from the prepare run's signed
         receipts via .github/scripts/public_release_tag.py (zero manual JSON copy-paste).
      2. Verifies the version tag <tag> already points to the exact prepared source SHA
         (printing the exact git tag/push command if missing).
      3. Prints (dry-run by default) or dispatches publish-prepared-release.yml on main
         with mode=check or mode=publish.
"""
from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass, field
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys
from typing import Any, Callable, Sequence

ROOT = Path(__file__).resolve().parents[1]
REPO = "manaflow-ai/cmux"
TAG_RE = re.compile(r"^v[0-9]+(?:\.[0-9]+){2,3}$")
SHA_RE = re.compile(r"^[0-9a-f]{40}$")
VALID_VARIANTS = ("all", "universal", "split", "arm64", "x86_64")

sys.path.insert(0, str(ROOT / "scripts"))
import release_publish_preflight as publish_preflight  # noqa: E402


def _load_tag_module():
    path = ROOT / ".github/scripts/public_release_tag.py"
    spec = importlib.util.spec_from_file_location("public_release_tag", path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


@dataclass
class CommandResult:
    returncode: int
    stdout: str = ""
    stderr: str = ""


@dataclass
class ReleasePlan:
    action: str
    status: str  # OK | FAIL
    execute: bool
    summary: str
    commands: list[list[str]] = field(default_factory=list)
    details: dict[str, Any] = field(default_factory=dict)
    fix_command: str = ""
    exit_code: int = 0

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


def default_exec(argv: Sequence[str], *, input_text: str | None = None, timeout: int = 60) -> CommandResult:
    proc = subprocess.run(
        list(argv),
        input=input_text,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    return CommandResult(proc.returncode, proc.stdout, proc.stderr)


def default_gh_api(
    path: str,
    *,
    method: str = "GET",
    payload: dict[str, Any] | None = None,
    runner: Callable[..., CommandResult] = default_exec,
) -> tuple[int, Any]:
    argv = ["gh", "api", "--method", method, f"repos/{REPO}/{path}"]
    input_text = None
    if payload is not None:
        argv.extend(["--input", "-"])
        input_text = json.dumps(payload)
    res = runner(argv, input_text=input_text, timeout=60)
    if res.returncode != 0:
        return res.returncode, res.stderr.strip() or res.stdout.strip()
    text = res.stdout.strip()
    if not text:
        return 0, {}
    try:
        return 0, json.loads(text)
    except json.JSONDecodeError:
        return 0, text


def default_download_artifact(ident: int) -> bytes:
    return subprocess.check_output(
        ["gh", "api", "--method", "GET", f"repos/{REPO}/actions/artifacts/{ident}/zip"],
        timeout=60,
    )


def _resolve_git_sha(
    ref: str,
    runner: Callable[..., CommandResult],
) -> str:
    if SHA_RE.fullmatch(ref):
        return ref
    res = runner(["git", "-C", str(ROOT), "rev-parse", "--verify", f"{ref}^{{commit}}"], timeout=15)
    sha = res.stdout.strip()
    if res.returncode != 0 or not SHA_RE.fullmatch(sha):
        raise ValueError(f"cannot resolve commit for ref {ref!r}: {res.stderr.strip()}")
    return sha


def _resolve_tag_commit_sha(
    tag: str,
    api_call: Callable[..., tuple[int, Any]],
) -> str | None:
    rc, refs = api_call(f"git/matching-refs/tags/{tag}", method="GET")
    if rc != 0 or not isinstance(refs, list):
        return None
    for entry in refs:
        if entry.get("ref") != f"refs/tags/{tag}":
            continue
        obj = entry.get("object") or {}
        if obj.get("type") == "tag" and SHA_RE.fullmatch(str(obj.get("sha", ""))):
            trc, tag_obj = api_call(f"git/tags/{obj['sha']}", method="GET")
            if trc == 0 and isinstance(tag_obj, dict):
                obj = tag_obj.get("object") or {}
        sha = str(obj.get("sha", ""))
        if obj.get("type") == "commit" and SHA_RE.fullmatch(sha):
            return sha
        return sha or "unknown"
    return None


def _read_bundle_build_number(repo_root: Path = ROOT) -> str:
    pbx = repo_root / "cmux.xcodeproj/project.pbxproj"
    if pbx.is_file():
        m = re.search(r"CURRENT_PROJECT_VERSION\s*=\s*([0-9]+);", pbx.read_text(encoding="utf-8"))
        if m:
            return m.group(1)
    return "1"


def plan_prepare(
    *,
    tag: str,
    from_ref: str = "origin/feat-cmux-next",
    variants: str = "all",
    reuse_rc_helper: bool = False,
    replace_unpublished_tag: bool = False,
    skip_preflight: bool = False,
    ensure_tui: bool = True,
    tui_has_x86_64: Callable[[str, str], bool] | None = None,
    execute: bool = False,
    api_call: Callable[..., tuple[int, Any]] = default_gh_api,
    runner: Callable[..., CommandResult] = default_exec,
    repo_root: Path = ROOT,
    target_build: str | None = None,
) -> ReleasePlan:
    if not TAG_RE.fullmatch(tag):
        return ReleasePlan(
            action="prepare",
            status="FAIL",
            execute=execute,
            summary=f"invalid release tag {tag!r} (expected vX.Y.Z)",
            exit_code=2,
        )
    if variants not in VALID_VARIANTS:
        return ReleasePlan(
            action="prepare",
            status="FAIL",
            execute=execute,
            summary=f"unsupported variants {variants!r} (choose from {', '.join(VALID_VARIANTS)})",
            exit_code=2,
        )

    try:
        target_sha = _resolve_git_sha(from_ref, runner)
    except ValueError as exc:
        return ReleasePlan(action="prepare", status="FAIL", execute=execute, summary=str(exc), exit_code=2)

    # 1. Inspect existing releases for this tag (published release is an unconditional hard stop).
    rc_rel, releases_raw = api_call("releases?per_page=100", method="GET")
    if rc_rel != 0 or not isinstance(releases_raw, list):
        return ReleasePlan(
            action="prepare",
            status="FAIL",
            execute=execute,
            summary=f"failed to list repository releases: {releases_raw}",
            exit_code=2,
        )

    matching_releases = [r for r in releases_raw if isinstance(r, dict) and r.get("tag_name") == tag]
    published = [r for r in matching_releases if not r.get("draft")]
    if published:
        rel_id = published[0].get("id")
        return ReleasePlan(
            action="prepare",
            status="FAIL",
            execute=execute,
            summary=(
                f"tag {tag} is already a PUBLISHED GitHub release (id {rel_id}); "
                "refusing to overwrite or re-prepare a published version."
            ),
            fix_command="Bump to a new version tag (for example vX.Y.(Z+1)) instead of reusing a published tag.",
            details={"tag": tag, "published_release_id": rel_id},
            exit_code=2,
        )

    # 2. Check existing git tag pointing elsewhere (stale unpublished tag footgun).
    commands: list[list[str]] = []
    existing_tag_sha = _resolve_tag_commit_sha(tag, api_call)
    tag_deleted = False
    stale_tag = existing_tag_sha is not None and existing_tag_sha != target_sha
    if stale_tag:
        delete_cmd = ["git", "push", "origin", f":refs/tags/{tag}"]
        if not replace_unpublished_tag:
            return ReleasePlan(
                action="prepare",
                status="FAIL",
                execute=execute,
                summary=(
                    f"unpublished git tag {tag} already points to {existing_tag_sha[:12]} "
                    f"(expected {target_sha[:12]}). Delete it before preparing {tag}."
                ),
                fix_command=" ".join(delete_cmd) + "  # or pass --replace-unpublished-tag",
                details={"tag": tag, "existing_tag_sha": existing_tag_sha, "target_sha": target_sha},
                exit_code=2,
            )

    # 3. Check existing draft releases for this tag (reuse exact-SHA draft, block mismatched drafts).
    drafts = [r for r in matching_releases if r.get("draft")]
    if len(drafts) > 1:
        ids = sorted(int(d["id"]) for d in drafts if isinstance(d.get("id"), int))
        return ReleasePlan(
            action="prepare",
            status="FAIL",
            execute=execute,
            summary=f"multiple draft releases exist for {tag} (ids {ids}); delete duplicates before preparing.",
            details={"tag": tag, "duplicate_draft_ids": ids},
            exit_code=2,
        )

    # 4. Check whether rc/<tag> already points to target_sha so we avoid pushing a duplicate RC build.
    rc_branch = f"rc/{tag}"
    rc_ref_code, rc_ref_obj = api_call(f"git/ref/heads/{rc_branch}", method="GET")
    rc_head_sha = (
        str(((rc_ref_obj or {}).get("object") or {}).get("sha", ""))
        if rc_ref_code == 0 and isinstance(rc_ref_obj, dict)
        else ""
    )
    need_cut_rc = rc_head_sha != target_sha
    prepare_sha = target_sha

    if drafts:
        draft_obj = drafts[0]
        draft_sha = str(draft_obj.get("target_commitish", ""))
        if draft_sha != target_sha:
            return ReleasePlan(
                action="prepare",
                status="FAIL",
                execute=execute,
                summary=(
                    f"existing draft {draft_obj.get('id')} for {tag} targets {draft_sha[:12]}, "
                    f"not {target_sha[:12]}; refusing to create a second draft."
                ),
                fix_command=f"gh api --method DELETE repos/{REPO}/releases/{draft_obj.get('id')}",
                details={"tag": tag, "existing_draft_id": draft_obj.get("id"), "draft_sha": draft_sha},
                exit_code=2,
            )
        # cut-rc.sh creates a new commit even for an identical source tree.
        # An existing draft pins the commit, so it cannot follow a recut.
        if need_cut_rc:
            return ReleasePlan(
                action="prepare",
                status="FAIL",
                execute=execute,
                summary=(
                    f"existing draft {draft_obj.get('id')} pins {draft_sha}, but {rc_branch} "
                    f"is at {rc_head_sha or 'an unknown commit'}. A new cut would create a different commit."
                ),
                fix_command="Verify the protected RC head and private draft target before preparing.",
                details={"draft_sha": draft_sha, "rc_head_sha": rc_head_sha, "rc_branch": rc_branch},
                exit_code=2,
            )
        draft_id = str(draft_obj["id"])
        draft_action = "reused"
    else:
        draft_id = "<new-draft-id>"
        draft_action = "create"

    # 5. Fast <5 s publish safety preflight (skipped only with explicit --skip-preflight).
    preflight_summary = "skipped"
    if not skip_preflight:
        build_num = target_build or _read_bundle_build_number(repo_root)
        existing_tags = [tag] if (existing_tag_sha is not None and not replace_unpublished_tag) else []
        existing_rels = [
            {
                "tag_name": r.get("tag_name", ""),
                "draft": bool(r.get("draft")),
                "prerelease": bool(r.get("prerelease")),
                "assets": [a.get("name", "") for a in (r.get("assets") or []) if isinstance(a, dict)],
            }
            for r in releases_raw
            if isinstance(r, dict)
        ]
        pf = publish_preflight.run_preflight(
            channel="stable",
            variants_mode=variants,
            target_tag=tag,
            target_version=tag.lstrip("v"),
            target_build=build_num,
            existing_tags=existing_tags,
            existing_releases=existing_rels,
        )
        # Pre-build prepare runs before DMGs are built, so asset_completeness_and_channel_safety
        # is evaluated after build (in publish/check), while tag collision and Sparkle monotonicity
        # fail fast before any runner is queued.
        prebuild_failing = [
            f"{c.name}: {c.summary}"
            for c in pf.checks
            if c.status == "FAIL" and c.name != "asset_completeness_and_channel_safety"
        ]
        preflight_summary = "FAIL" if prebuild_failing else "PASS"
        if prebuild_failing:
            return ReleasePlan(
                action="prepare",
                status="FAIL",
                execute=execute,
                summary=f"release_publish_preflight failed: {'; '.join(prebuild_failing)}",
                details={"preflight": pf.to_dict()},
                exit_code=2,
            )

    # Finish all read-only checks before any requested stale tag replacement.
    if stale_tag and replace_unpublished_tag:
        commands.append(["gh", "api", "--method", "DELETE", f"repos/{REPO}/git/refs/tags/{tag}"])
        if execute:
            drc, derr = api_call(f"git/refs/tags/{tag}", method="DELETE")
            if drc != 0:
                return ReleasePlan(
                    action="prepare",
                    status="FAIL",
                    execute=execute,
                    summary=f"failed to delete stale unpublished tag {tag}: {derr}",
                    exit_code=2,
                )
            tag_deleted = True

    # 6. Cut rc/<tag> only when needed (reusing exact-SHA rc/<tag> avoids triggering a duplicate RC build).
    if need_cut_rc:
        cut_cmd = [str(repo_root / "scripts/release/cut-rc.sh"), tag, target_sha]
        commands.append(cut_cmd)
        if execute:
            cut_res = runner(cut_cmd, timeout=60)
            if cut_res.returncode != 0:
                return ReleasePlan(
                    action="prepare",
                    status="FAIL",
                    execute=execute,
                    summary=f"cut-rc.sh failed: {cut_res.stderr.strip() or cut_res.stdout.strip()}",
                    exit_code=2,
                )
            rc_code2, rc_obj2 = api_call(f"git/ref/heads/{rc_branch}", method="GET")
            new_sha = (
                str(((rc_obj2 or {}).get("object") or {}).get("sha", ""))
                if rc_code2 == 0 and isinstance(rc_obj2, dict)
                else ""
            )
            if not SHA_RE.fullmatch(new_sha):
                return ReleasePlan(
                    action="prepare",
                    status="FAIL",
                    execute=execute,
                    summary=f"cut-rc.sh succeeded but could not read refs/heads/{rc_branch}",
                    exit_code=2,
                )
            prepare_sha = new_sha

    # 7. Create exact-SHA private draft if one does not already exist.
    if draft_action == "create":
        draft_payload = {
            "tag_name": tag,
            "target_commitish": prepare_sha,
            "name": tag,
            "draft": True,
            "prerelease": False,
        }
        commands.append(["gh", "api", "--method", "POST", f"repos/{REPO}/releases", "--input", "-"])
        if execute:
            crc, created = api_call("releases", method="POST", payload=draft_payload)
            if crc != 0 or not isinstance(created, dict) or not created.get("id"):
                return ReleasePlan(
                    action="prepare",
                    status="FAIL",
                    execute=execute,
                    summary=f"failed to create private draft for {tag}: {created}",
                    exit_code=2,
                )
            draft_id = str(created["id"])
            draft_action = "created"

    # 7b. For latest-tip prepares requiring x86_64/universal, auto-kick cmux-tui-artifacts.yml
    # (rc_dry=intel) when Intel companions are not yet published for this commit/tree, so
    # preparing from a fresh feat-cmux-next tip stays a single frictionless command.
    dispatched_universal_tui = False
    if ensure_tui and variants != "arm64":
        has_intel = True
        if tui_has_x86_64 is not None:
            has_intel = bool(tui_has_x86_64(prepare_sha, rc_branch))
        if not has_intel:
            tui_cmd = [
                "gh", "workflow", "run", "cmux-tui-artifacts.yml",
                "--repo", REPO,
                "--ref", rc_branch,
                "-f", "rc_dry=intel",
            ]
            commands.append(tui_cmd)
            if execute:
                tres = runner(tui_cmd, timeout=60)
                if tres.returncode != 0:
                    return ReleasePlan(
                        action="prepare",
                        status="FAIL",
                        execute=execute,
                        summary=f"failed to dispatch cmux-tui-artifacts.yml (rc_dry=intel): {tres.stderr.strip() or tres.stdout.strip()}",
                        commands=commands,
                        exit_code=2,
                    )
            dispatched_universal_tui = True

    # 8. Dispatch release.yml with all pins explicitly bound.
    dispatch_cmd = [
        "gh", "workflow", "run", "release.yml",
        "--repo", REPO,
        "--ref", rc_branch,
        "-f", f"prepare_tag={tag}",
        "-f", f"prepare_sha={prepare_sha}",
        "-f", f"prepare_draft_id={draft_id}",
        "-f", f"variants={variants}",
        "-f", f"reuse_rc_helper={'true' if reuse_rc_helper else 'false'}",
    ]
    commands.append(dispatch_cmd)
    if execute:
        dres = runner(dispatch_cmd, timeout=60)
        if dres.returncode != 0:
            return ReleasePlan(
                action="prepare",
                status="FAIL",
                execute=execute,
                summary=f"failed to dispatch release.yml: {dres.stderr.strip() or dres.stdout.strip()}",
                commands=commands,
                exit_code=2,
            )

    verb = "Dispatched" if execute else "Dry-run plan for"
    return ReleasePlan(
        action="prepare",
        status="OK",
        execute=execute,
        summary=(
            f"{verb} release.yml on {rc_branch} for {tag} (sha={prepare_sha[:12]}, "
            f"draft={draft_id} [{draft_action}], variants={variants}, preflight={preflight_summary})"
        ),
        commands=commands,
        details={
            "tag": tag,
            "rc_branch": rc_branch,
            "prepare_sha": prepare_sha,
            "prepare_draft_id": draft_id,
            "draft_action": draft_action,
            "reused_rc_branch": not need_cut_rc,
            "deleted_stale_tag": tag_deleted,
            "variants": variants,
            "reuse_rc_helper": reuse_rc_helper,
            "preflight": preflight_summary,
            "dispatched_universal_tui_build": dispatched_universal_tui,
        },
        exit_code=0,
    )


def plan_publish_or_check(
    *,
    mode: str,
    run_id: int,
    attempt: int | None = None,
    execute: bool = False,
    api_call: Callable[..., tuple[int, Any]] = default_gh_api,
    download_artifact: Callable[[int], bytes] = default_download_artifact,
    runner: Callable[..., CommandResult] = default_exec,
) -> ReleasePlan:
    if mode not in ("check", "publish"):
        return ReleasePlan(action=mode, status="FAIL", execute=execute, summary=f"invalid mode {mode!r}", exit_code=2)
    if run_id <= 0:
        return ReleasePlan(action=mode, status="FAIL", execute=execute, summary="run_id must be positive", exit_code=2)

    if attempt is None:
        rrc, latest_run = api_call(f"actions/runs/{run_id}", method="GET")
        if rrc != 0 or not isinstance(latest_run, dict) or not isinstance(latest_run.get("run_attempt"), int):
            return ReleasePlan(
                action=mode,
                status="FAIL",
                execute=execute,
                summary=f"cannot read workflow run {run_id}: {latest_run}",
                exit_code=2,
            )
        attempt = int(latest_run["run_attempt"])

    arc, run_obj = api_call(f"actions/runs/{run_id}/attempts/{attempt}", method="GET")
    if arc != 0 or not isinstance(run_obj, dict):
        return ReleasePlan(
            action=mode,
            status="FAIL",
            execute=execute,
            summary=f"cannot read run {run_id} attempt {attempt}: {run_obj}",
            exit_code=2,
        )

    def _read_for_tag(path: str) -> Any:
        code, data = api_call(path, method="GET")
        if code != 0:
            raise ValueError(f"cannot read {path}: {data}")
        return data

    tag_mod = _load_tag_module()
    try:
        cand = tag_mod.candidate(run_obj, _read_for_tag, download_artifact)
    except Exception as exc:
        return ReleasePlan(
            action=mode,
            status="FAIL",
            execute=execute,
            summary=f"cannot extract verified candidate JSON from run {run_id} attempt {attempt}: {exc}",
            exit_code=2,
        )

    tag = cand["tag"]
    source_sha = cand["source"]
    existing_tag_sha = _resolve_tag_commit_sha(tag, api_call)
    if existing_tag_sha != source_sha:
        fix = f"git tag {tag} {source_sha} && git push origin refs/tags/{tag}"
        if existing_tag_sha:
            fix = f"git push origin :refs/tags/{tag} && {fix}"
        return ReleasePlan(
            action=mode,
            status="FAIL",
            execute=execute,
            summary=(
                f"tag {tag} does not point to prepared source {source_sha[:12]} "
                f"(live tag={existing_tag_sha[:12] if existing_tag_sha else 'missing'}); "
                "publish-prepared-release.yml refuses to publish until the authorized tag points to source."
            ),
            fix_command=fix,
            details={"candidate": cand, "existing_tag_sha": existing_tag_sha},
            exit_code=2,
        )

    compact_candidate = json.dumps(cand, sort_keys=True, separators=(",", ":"))
    dispatch_cmd = [
        "gh", "workflow", "run", "publish-prepared-release.yml",
        "--repo", REPO,
        "--ref", "main",
        "-f", f"mode={mode}",
        "-f", f"candidate={compact_candidate}",
    ]
    if execute:
        dres = runner(dispatch_cmd, timeout=60)
        if dres.returncode != 0:
            return ReleasePlan(
                action=mode,
                status="FAIL",
                execute=execute,
                summary=f"failed to dispatch publish-prepared-release.yml ({mode}): {dres.stderr.strip() or dres.stdout.strip()}",
                commands=[dispatch_cmd],
                details={"candidate": cand},
                exit_code=2,
            )

    verb = "Dispatched" if execute else "Dry-run plan for"
    return ReleasePlan(
        action=mode,
        status="OK",
        execute=execute,
        summary=(
            f"{verb} publish-prepared-release.yml (mode={mode}) on main for {tag} "
            f"(run={run_id} attempt={attempt} draft={cand['draft']} build={cand['build']} "
            f"variants={','.join(sorted(cand['receipts']))})"
        ),
        commands=[dispatch_cmd],
        details={"candidate": cand},
        exit_code=0,
    )


def format_plan(plan: ReleasePlan) -> str:
    lines = [f"CMUX RELEASE [{plan.status}] ({plan.action}): {plan.summary}"]
    if plan.fix_command:
        lines.append(f"  fix: {plan.fix_command}")
    for cmd in plan.commands:
        lines.append("  cmd: " + " ".join(cmd))
    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    p_prep = sub.add_parser("prepare", help="Preflight, create/reuse pinned draft, and dispatch release.yml")
    p_prep.add_argument("tag", help="Intended public version tag (e.g. v2.0.0)")
    p_prep.add_argument("--from", dest="from_ref", default="origin/feat-cmux-next", help="Source git ref or 40-hex SHA")
    p_prep.add_argument("--variants", choices=VALID_VARIANTS, default="all", help="macOS variant set")
    p_prep.add_argument("--reuse-rc-helper", action="store_true", help="Pass reuse_rc_helper=true to release.yml")
    p_prep.add_argument(
        "--replace-unpublished-tag",
        action="store_true",
        help="Delete a stale UNPUBLISHED tag pointing elsewhere before preparing (never touches published releases)",
    )
    p_prep.add_argument("--skip-preflight", action="store_true", help="Skip local release_publish_preflight.py check")
    p_prep.add_argument(
        "--no-ensure-tui",
        action="store_true",
        help="Do not auto-dispatch cmux-tui-artifacts.yml (rc_dry=intel) when Intel TUI companions are missing",
    )
    p_prep.add_argument("--execute", action="store_true", help="Perform writes/dispatches (default is read-only dry-run)")
    p_prep.add_argument("--json", action="store_true", dest="as_json", help="Emit structured JSON plan")

    for name in ("check", "publish"):
        p_pub = sub.add_parser(
            name,
            help=f"Extract candidate JSON from a prepare run and dispatch publish-prepared-release.yml ({name})",
        )
        p_pub.add_argument("run_id", type=int, help="GitHub Actions run ID of the completed release.yml preparation")
        p_pub.add_argument("--attempt", type=int, default=None, help="Run attempt (defaults to the run's latest attempt)")
        p_pub.add_argument("--execute", action="store_true", help="Dispatch publish-prepared-release.yml (default is dry-run)")
        p_pub.add_argument("--json", action="store_true", dest="as_json", help="Emit structured JSON plan")

    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.command == "prepare":
        plan = plan_prepare(
            tag=args.tag,
            from_ref=args.from_ref,
            variants=args.variants,
            reuse_rc_helper=args.reuse_rc_helper,
            replace_unpublished_tag=args.replace_unpublished_tag,
            skip_preflight=args.skip_preflight,
            ensure_tui=not args.no_ensure_tui,
            execute=args.execute,
        )
    else:
        plan = plan_publish_or_check(
            mode=args.command,
            run_id=args.run_id,
            attempt=args.attempt,
            execute=args.execute,
        )

    if args.as_json:
        print(json.dumps(plan.to_dict(), indent=2, sort_keys=True))
    else:
        print(format_plan(plan))
    return plan.exit_code


if __name__ == "__main__":
    sys.exit(main())
