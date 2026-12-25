#!/usr/bin/env python3
"""Fast (<10 s), strictly read-only Linux pre-flight gate for release.yml cmux-tui slices.

Runs in resolve-release-cmux-tui-client BEFORE any macOS signing job is queued, so
missing arm64 or x86_64 cmux-tui companion binaries fail in seconds on Linux instead of
40+ minutes into a macOS signing job.

When the initial commit's manifest.json is ARM-only (e.g. first published from a non-RC
branch) and x86_64/universal variants are requested, follows:
  1. <base_url>/<commit>/manifest-universal.json (same-commit universal supplement), and
  2. <base_url>/tree/<key>/universal.json -> its pinned "commit" -> <universal_commit>/<manifest>
so all 7/7 aarch64 + 7/7 x86_64 companions are verified and the effective universal commit
is exported via GITHUB_OUTPUT (`commit=<effective_commit>`) for build-sign-notarize.
"""
from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass, field
import json
import os
from pathlib import Path
import re
import sys
import time
from typing import Any, Callable, Mapping, Sequence
import urllib.error
import urllib.request


SCHEMA_VERSION = "cmux-release-tui-slice-preflight/v1"
DEFAULT_BASE_URL = "https://files.cmux.com/cmux-tui"
DEFAULT_BUDGET_SECONDS = 30.0
DEFAULT_ATTEMPT_TIMEOUT_SECONDS = 8.0
DEFAULT_MAX_ATTEMPTS = 3
DEFAULT_RETRY_BACKOFF_SECONDS = 0.5

REQUIRED_BINARIES: tuple[str, ...] = (
    "cmux-tui",
    "cmux-tui-app-host",
    "cmux-tui-cloud-server",
    "cmux-tui-browser-host",
    "cmux-tui-host",
    "cmux-tui-holder",
    "cmux-tui-agent-screen-detection",
)

ALLOWED_MANIFEST_NAMES: frozenset[str] = frozenset({"manifest.json", "manifest-universal.json"})
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
COMMIT_RE = re.compile(r"^[0-9a-f]{40}$")


@dataclass
class ArchCheckResult:
    target: str
    status: str  # PASS | WARN | FAIL
    present: list[str] = field(default_factory=list)
    missing: list[str] = field(default_factory=list)
    invalid_sha256: list[str] = field(default_factory=list)
    source: str = ""


@dataclass
class PreflightResult:
    schema: str
    status: str  # PASS | WARN | FAIL
    commit: str
    resolved_commit: str
    key: str
    variants: list[str]
    required_targets: list[str]
    arm64_only: bool
    within_budget: bool
    elapsed_ms: int
    budget_ms: int
    arch_results: list[ArchCheckResult]
    summary: str
    fix_command: str
    exit_code: int
    manifest: str = "manifest.json"

    def to_dict(self) -> dict[str, Any]:
        return {
            "schema": self.schema,
            "status": self.status,
            "commit": self.commit,
            "resolved_commit": self.resolved_commit,
            "manifest": self.manifest,
            "key": self.key,
            "variants": self.variants,
            "required_targets": self.required_targets,
            "arm64_only": self.arm64_only,
            "within_budget": self.within_budget,
            "elapsed_ms": self.elapsed_ms,
            "budget_ms": self.budget_ms,
            "arch_results": [asdict(a) for a in self.arch_results],
            "summary": self.summary,
            "fix_command": self.fix_command,
            "exit_code": self.exit_code,
        }


def expand_variants(raw: str) -> list[str]:
    text = raw.strip()
    if not text or text == "all":
        return ["arm64", "x86_64", "universal"]
    if text == "split":
        return ["arm64", "x86_64"]
    tokens = [tok for tok in re.split(r"[\s,]+", text) if tok]
    valid = {"arm64", "x86_64", "universal"}
    unknown = [t for t in tokens if t not in valid]
    if unknown:
        raise ValueError(f"unsupported release variant(s): {unknown}")
    return tokens


def required_targets_for_variants(variants: Sequence[str]) -> list[str]:
    targets: list[str] = []
    if any(v in ("arm64", "universal") for v in variants):
        targets.append("aarch64-apple-darwin")
    if any(v in ("x86_64", "universal") for v in variants):
        targets.append("x86_64-apple-darwin")
    return targets


def _extract_sha256(entry: Any) -> str:
    if isinstance(entry, str):
        return entry.strip().lower().removeprefix("sha256:")
    if isinstance(entry, Mapping):
        for field_name in ("sha256", "digest"):
            val = entry.get(field_name)
            if isinstance(val, str) and val.strip():
                return val.strip().lower().removeprefix("sha256:")
    return ""


def _evaluate_target(
    target: str,
    primary_binaries: Mapping[str, Any],
    supplement_binaries: Mapping[str, Any],
    *,
    primary_label: str = "manifest.json",
    supplement_label: str = "universal.json",
) -> ArchCheckResult:
    present: list[str] = []
    missing: list[str] = []
    invalid_sha: list[str] = []
    used_supplement = False

    for name in REQUIRED_BINARIES:
        bin_key = f"{name}-{target}"
        if bin_key in primary_binaries and primary_binaries[bin_key] is not None:
            entry = primary_binaries[bin_key]
        elif bin_key in supplement_binaries and supplement_binaries[bin_key] is not None:
            entry = supplement_binaries[bin_key]
            used_supplement = True
        else:
            missing.append(bin_key)
            continue

        sha = _extract_sha256(entry)
        if not SHA256_RE.fullmatch(sha):
            invalid_sha.append(bin_key)
        else:
            present.append(bin_key)

    status = "PASS" if (not missing and not invalid_sha) else "FAIL"
    source = f"{primary_label}+{supplement_label}" if used_supplement else primary_label
    return ArchCheckResult(
        target=target,
        status=status,
        present=present,
        missing=missing,
        invalid_sha256=invalid_sha,
        source=source,
    )


def fetch_json_url(url: str, timeout: float) -> dict[str, Any]:
    req = urllib.request.Request(url, headers={"User-Agent": "cmux-release-tui-slice-preflight/1"})
    with urllib.request.urlopen(req, timeout=max(0.5, timeout)) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    if not isinstance(data, dict):
        raise ValueError(f"expected JSON object from {url}")
    return data


def _is_retryable_fetch_error(exc: BaseException) -> bool:
    if isinstance(exc, urllib.error.HTTPError):
        return exc.code in (408, 429) or 500 <= exc.code < 600
    if isinstance(exc, (TimeoutError, urllib.error.URLError)):
        return True
    if isinstance(exc, OSError):
        return "404" not in str(exc)
    return False


def _fetch_json_with_retry(
    fetcher: Callable[[str, float], dict[str, Any]],
    url: str,
    deadline: float,
    clock: Callable[[], float],
    *,
    sleep: Callable[[float], None] = time.sleep,
    max_attempts: int = DEFAULT_MAX_ATTEMPTS,
    attempt_timeout_seconds: float = DEFAULT_ATTEMPT_TIMEOUT_SECONDS,
    retry_backoff_seconds: float = DEFAULT_RETRY_BACKOFF_SECONDS,
) -> dict[str, Any]:
    attempts = max(1, max_attempts)
    last_exc: BaseException | None = None
    for attempt in range(1, attempts + 1):
        remaining = deadline - clock()
        if remaining <= 0:
            if last_exc is not None:
                raise last_exc
            raise TimeoutError(f"budget exceeded before reading {url}")
        per_attempt_timeout = min(attempt_timeout_seconds, remaining)
        try:
            doc = fetcher(url, per_attempt_timeout)
            if not isinstance(doc, dict):
                raise ValueError(f"expected JSON object from {url}")
            return doc
        except (urllib.error.URLError, TimeoutError, OSError, ValueError) as exc:
            last_exc = exc
            if attempt >= attempts or not _is_retryable_fetch_error(exc):
                raise
            remaining_after = deadline - clock()
            if remaining_after <= 0:
                raise
            delay = min(retry_backoff_seconds * attempt, remaining_after)
            if delay > 0:
                sleep(delay)
    assert last_exc is not None
    raise last_exc


def _try_fetch_json(
    fetcher: Callable[[str, float], dict[str, Any]],
    url: str,
    deadline: float,
    clock: Callable[[], float],
    *,
    sleep: Callable[[float], None] = time.sleep,
    max_attempts: int = DEFAULT_MAX_ATTEMPTS,
    attempt_timeout_seconds: float = DEFAULT_ATTEMPT_TIMEOUT_SECONDS,
    retry_backoff_seconds: float = DEFAULT_RETRY_BACKOFF_SECONDS,
) -> dict[str, Any] | None:
    try:
        return _fetch_json_with_retry(
            fetcher,
            url,
            deadline,
            clock,
            sleep=sleep,
            max_attempts=max_attempts,
            attempt_timeout_seconds=attempt_timeout_seconds,
            retry_backoff_seconds=retry_backoff_seconds,
        )
    except (urllib.error.URLError, TimeoutError, OSError, ValueError):
        return None


def run_preflight(
    *,
    commit: str,
    key: str,
    variants_raw: str,
    event_name: str = "workflow_dispatch",
    prepare_tag: str = "",
    base_url: str = DEFAULT_BASE_URL,
    budget_seconds: float = DEFAULT_BUDGET_SECONDS,
    attempt_timeout_seconds: float = DEFAULT_ATTEMPT_TIMEOUT_SECONDS,
    max_attempts: int = DEFAULT_MAX_ATTEMPTS,
    retry_backoff_seconds: float = DEFAULT_RETRY_BACKOFF_SECONDS,
    fetcher: Callable[[str, float], dict[str, Any]] = fetch_json_url,
    clock: Callable[[], float] = time.monotonic,
    sleep: Callable[[float], None] = time.sleep,
) -> PreflightResult:
    started = clock()
    deadline = started + budget_seconds

    variants = expand_variants(variants_raw)
    targets = required_targets_for_variants(variants)
    effective_commit = commit
    effective_manifest = "manifest.json"
    base = base_url.rstrip("/")

    def _fail(
        summary: str,
        fix_command: str,
        arch_results: list[ArchCheckResult] | None = None,
        eff_commit: str = commit,
        eff_manifest: str = "manifest.json",
    ) -> PreflightResult:
        elapsed_s = max(0.0, clock() - started)
        return PreflightResult(
            schema=SCHEMA_VERSION,
            status="FAIL",
            commit=eff_commit,
            resolved_commit=commit,
            key=key,
            variants=variants,
            required_targets=targets,
            arm64_only=False,
            within_budget=elapsed_s <= budget_seconds,
            elapsed_ms=int(round(elapsed_s * 1000)),
            budget_ms=int(round(budget_seconds * 1000)),
            arch_results=arch_results or [],
            summary=summary,
            fix_command=fix_command,
            exit_code=2,
            manifest=eff_manifest,
        )

    if not COMMIT_RE.fullmatch(commit):
        return _fail(
            f"invalid cmux-tui commit {commit!r} (expected 40-hex SHA)",
            "Ensure resolve-release-cmux-tui-client resolved a valid 40-hex commit before preflight.",
        )

    manifest_url = f"{base}/{commit}/manifest.json"
    try:
        manifest = _fetch_json_with_retry(
            fetcher,
            manifest_url,
            deadline,
            clock,
            sleep=sleep,
            max_attempts=max_attempts,
            attempt_timeout_seconds=attempt_timeout_seconds,
            retry_backoff_seconds=retry_backoff_seconds,
        )
    except (urllib.error.URLError, TimeoutError, OSError, ValueError) as exc:
        return _fail(
            f"failed to fetch cmux-tui manifest {manifest_url}: {exc}",
            f"Verify cmux-tui-artifacts published {commit} before queueing macOS release builds.",
        )

    primary_binaries = manifest.get("binaries")
    if not isinstance(primary_binaries, Mapping):
        return _fail(
            f"cmux-tui manifest {manifest_url} has no valid 'binaries' map",
            f"Re-publish cmux-tui tree {key or commit} via cmux-tui-artifacts.yml.",
        )

    primary_label = "manifest.json"
    supplement_binaries: Mapping[str, Any] = {}
    supplement_label = "universal.json"
    need_x64 = "x86_64-apple-darwin" in targets

    if need_x64:
        initial_x64 = _evaluate_target("x86_64-apple-darwin", primary_binaries, {})
        if initial_x64.status != "PASS":
            # 1. Check same-commit manifest-universal.json (matches install-cmux-tui-client.sh).
            same_uni = _try_fetch_json(
                fetcher,
                f"{base}/{commit}/manifest-universal.json",
                deadline,
                clock,
                sleep=sleep,
                max_attempts=max_attempts,
                attempt_timeout_seconds=attempt_timeout_seconds,
                retry_backoff_seconds=retry_backoff_seconds,
            )
            if same_uni and isinstance(same_uni.get("binaries"), Mapping):
                same_uni_commit = str(same_uni.get("commit") or "").strip()
                same_uni_commit_ok = (not same_uni_commit) or (same_uni_commit == commit)
                same_uni_bins = same_uni["binaries"]
                if (
                    same_uni_commit_ok
                    and _evaluate_target("x86_64-apple-darwin", primary_binaries, same_uni_bins).status == "PASS"
                ):
                    supplement_binaries = same_uni_bins
                    supplement_label = "manifest-universal.json"
                    effective_manifest = "manifest-universal.json"

            # 2. If still incomplete, follow tree/<key>/universal.json and its pinned "commit" manifest.
            if _evaluate_target("x86_64-apple-darwin", primary_binaries, supplement_binaries).status != "PASS" and key:
                uni_doc = _try_fetch_json(
                    fetcher,
                    f"{base}/tree/{key}/universal.json",
                    deadline,
                    clock,
                    sleep=sleep,
                    max_attempts=max_attempts,
                    attempt_timeout_seconds=attempt_timeout_seconds,
                    retry_backoff_seconds=retry_backoff_seconds,
                )
                if uni_doc is not None:
                    uni_key = str(uni_doc.get("key") or "").strip()
                    key_matches = (not uni_key) or (uni_key == key)
                    if key_matches:
                        uni_commit = str(uni_doc.get("commit") or "").strip()
                        uni_manifest_name = str(uni_doc.get("manifest") or "manifest.json").strip()
                        followed_ok = False
                        if (
                            COMMIT_RE.fullmatch(uni_commit)
                            and uni_manifest_name in ALLOWED_MANIFEST_NAMES
                            and (uni_commit != commit or uni_manifest_name != "manifest.json")
                        ):
                            uni_manifest = _try_fetch_json(
                                fetcher,
                                f"{base}/{uni_commit}/{uni_manifest_name}",
                                deadline,
                                clock,
                                sleep=sleep,
                                max_attempts=max_attempts,
                                attempt_timeout_seconds=attempt_timeout_seconds,
                                retry_backoff_seconds=retry_backoff_seconds,
                            )
                            if uni_manifest is not None:
                                manifest_commit = str(uni_manifest.get("commit") or "").strip()
                                commit_matches = (not manifest_commit) or (manifest_commit == uni_commit)
                                uni_manifest_bins = uni_manifest.get("binaries")
                                if commit_matches and isinstance(uni_manifest_bins, Mapping):
                                    candidate_results = [
                                        _evaluate_target(t, uni_manifest_bins, {}) for t in targets
                                    ]
                                    if all(r.status == "PASS" for r in candidate_results):
                                        primary_binaries = uni_manifest_bins
                                        supplement_binaries = {}
                                        effective_commit = uni_commit
                                        effective_manifest = uni_manifest_name
                                        primary_label = f"universal.json->{uni_commit[:12]}/{uni_manifest_name}"
                                        followed_ok = True
                        if not followed_ok and isinstance(uni_doc.get("binaries"), Mapping):
                            supplement_binaries = uni_doc["binaries"]
                            supplement_label = "universal.json"

    arch_results = [
        _evaluate_target(
            t,
            primary_binaries,
            supplement_binaries,
            primary_label=primary_label,
            supplement_label=supplement_label,
        )
        for t in targets
    ]
    by_target = {r.target: r for r in arch_results}

    elapsed_s = max(0.0, clock() - started)
    within_budget = elapsed_s <= budget_seconds

    arm_res = by_target.get("aarch64-apple-darwin")
    x64_res = by_target.get("x86_64-apple-darwin")

    if not within_budget:
        return _fail(
            f"preflight exceeded {budget_seconds:.2f}s budget ({elapsed_s:.2f}s)",
            "Check files host latency before queueing macOS runners.",
            arch_results=arch_results,
            eff_commit=effective_commit,
            eff_manifest=effective_manifest,
        )

    if arm_res is not None and arm_res.status != "PASS":
        problems = arm_res.missing + [f"{b} (invalid sha256)" for b in arm_res.invalid_sha256]
        return _fail(
            f"cmux-tui tree {key or commit} is missing/invalid arm64 binaries: {', '.join(problems)}",
            f"gh workflow run cmux-tui-artifacts.yml --ref feat-cmux-next (wait until all 7 arm64 binaries publish for tree {key or commit})",
            arch_results=arch_results,
            eff_commit=effective_commit,
            eff_manifest=effective_manifest,
        )

    arm64_only = False
    if x64_res is not None and x64_res.status != "PASS":
        problems = x64_res.missing + [f"{b} (invalid sha256)" for b in x64_res.invalid_sha256]
        strict_intel = (
            event_name != "workflow_dispatch"
            or bool(prepare_tag.strip())
            or "x86_64" in variants
        )
        if strict_intel:
            return _fail(
                f"cmux-tui tree {key or commit} is missing/invalid x86_64-apple-darwin binaries: {', '.join(problems)}",
                f"Tag or dispatch a commit pushed to main or rc/** so cmux-tui-artifacts.yml builds all 7 x86_64-apple-darwin companions (tree {key or commit}).",
                arch_results=arch_results,
                eff_commit=effective_commit,
                eff_manifest=effective_manifest,
            )
        x64_res.status = "WARN"
        arm64_only = True
        return PreflightResult(
            schema=SCHEMA_VERSION,
            status="WARN",
            commit=effective_commit,
            resolved_commit=commit,
            key=key,
            variants=variants,
            required_targets=targets,
            arm64_only=True,
            within_budget=within_budget,
            elapsed_ms=int(round(elapsed_s * 1000)),
            budget_ms=int(round(budget_seconds * 1000)),
            arch_results=arch_results,
            summary=(
                f"cmux-tui tree {key or commit} has no complete x86_64-apple-darwin build ({', '.join(problems)}); "
                "dry run proceeds arm64-only"
            ),
            fix_command="Push the commit to rc/** so cmux-tui-artifacts.yml publishes x86_64-apple-darwin binaries.",
            exit_code=0,
            manifest=effective_manifest,
        )

    redirect_note = f" (redirected from {commit[:12]} via universal.json)" if effective_commit != commit else ""
    return PreflightResult(
        schema=SCHEMA_VERSION,
        status="PASS",
        commit=effective_commit,
        resolved_commit=commit,
        key=key,
        variants=variants,
        required_targets=targets,
        arm64_only=arm64_only,
        within_budget=within_budget,
        elapsed_ms=int(round(elapsed_s * 1000)),
        budget_ms=int(round(budget_seconds * 1000)),
        arch_results=arch_results,
        summary=(
            f"verified all {len(REQUIRED_BINARIES)} cmux-tui binaries for "
            f"{', '.join(targets)} (commit {effective_commit[:12]}/{effective_manifest}{redirect_note}) before queueing macOS runners"
        ),
        fix_command="",
        exit_code=0,
        manifest=effective_manifest,
    )


def format_report(result: PreflightResult) -> str:
    lines = [
        f"TUI SLICE PREFLIGHT [{result.status}] commit={result.commit[:12]} manifest={result.manifest} variants={','.join(result.variants)} "
        f"elapsed={result.elapsed_ms}ms/{result.budget_ms}ms"
    ]
    for arch in result.arch_results:
        detail = f"{len(arch.present)}/{len(REQUIRED_BINARIES)} ok ({arch.source})"
        if arch.missing:
            detail += f" missing={','.join(arch.missing)}"
        if arch.invalid_sha256:
            detail += f" bad_sha256={','.join(arch.invalid_sha256)}"
        lines.append(f"  [{arch.status}] {arch.target}: {detail}")
    lines.append(f"  summary: {result.summary}")
    if result.fix_command:
        lines.append(f"  fix: {result.fix_command}")
    return "\n".join(lines)


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--commit", default=os.environ.get("CMUX_TUI_CLIENT_COMMIT", ""))
    parser.add_argument("--key", default=os.environ.get("CMUX_TUI_CLIENT_KEY", ""))
    parser.add_argument("--variants", default=os.environ.get("RELEASE_VARIANTS", "all"))
    parser.add_argument("--event-name", default=os.environ.get("GITHUB_EVENT_NAME", "workflow_dispatch"))
    parser.add_argument("--prepare-tag", default=os.environ.get("PREPARE_TAG", ""))
    parser.add_argument("--base-url", default=os.environ.get("CMUX_TUI_BASE_URL", DEFAULT_BASE_URL))
    parser.add_argument("--budget-seconds", type=float, default=DEFAULT_BUDGET_SECONDS)
    parser.add_argument("--json", action="store_true", dest="as_json")
    args = parser.parse_args(argv)

    result = run_preflight(
        commit=args.commit,
        key=args.key,
        variants_raw=args.variants,
        event_name=args.event_name,
        prepare_tag=args.prepare_tag,
        base_url=args.base_url,
        budget_seconds=args.budget_seconds,
    )

    if args.as_json:
        print(json.dumps(result.to_dict(), indent=2, sort_keys=True))
    else:
        print(format_report(result))

    if result.status == "FAIL":
        print(f"::error title=Release cmux-tui preflight failed::{result.summary}", file=sys.stderr)
    elif result.arm64_only:
        print(f"::warning title=arm64-only CLI::{result.summary}", file=sys.stderr)

    gh_output = os.environ.get("GITHUB_OUTPUT")
    if gh_output:
        with open(gh_output, "a", encoding="utf-8") as fh:
            fh.write(f"status={result.status}\n")
            fh.write(f"commit={result.commit}\n")
            fh.write(f"manifest={result.manifest}\n")
            fh.write(f"arm64_only={'1' if result.arm64_only else '0'}\n")

    gh_summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if gh_summary:
        with open(gh_summary, "a", encoding="utf-8") as fh:
            fh.write("### Fast Linux cmux-tui Slice Preflight\n\n")
            fh.write(f"- **Status:** `{result.status}` (`{result.elapsed_ms} ms`)\n")
            fh.write(f"- **Effective commit:** `{result.commit}` (`{result.manifest}`)\n")
            fh.write(f"- **Variants:** `{', '.join(result.variants)}`\n")
            fh.write(f"- **Summary:** {result.summary}\n")
            if result.fix_command:
                fh.write(f"- **Fix:** `{result.fix_command}`\n")
            fh.write("\n")

    return result.exit_code


if __name__ == "__main__":
    sys.exit(main())
