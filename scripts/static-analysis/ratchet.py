#!/usr/bin/env python3
"""zizmor and gitleaks as a CI check: a change fails only on a real security hole it adds itself.

zizmor.sh and gitleaks.sh report and always exit 0 when their tool ran. This runs one of them on the change
(a pull request's merge commit against its first parent, a push against the previous tip, a local branch against
where it meets origin/feat-cmux-next or origin/main) and judges what the change adds:

  ratchet.py zizmor     zizmor over every workflow and composite action the change adds or edits, at the base and
                        at the head; a finding is new when the head has more of its file, audit, severity and
                        confidence than the base. A new finding in ZIZMOR_HOLES (a root .github/ file, severity
                        High, the audit's own condition) is ::error and fails; every other new finding is a
                        ::warning. Then the whole repository's totals, report-only.
  ratchet.py gitleaks   gitleaks over the change's commits (each first-parent diff), values redacted. The scope is
                        the change, so every finding is new. It fails the change unless it is the shape-only
                        rule (generic-api-key) in a test file, which is a ::warning: test fixtures are full of
                        made-up keys. A provider's own token pattern fails anywhere. A known non-secret takes a
                        `gitleaks:allow` comment on its line or goes into gitleaks/gitleaks.toml's allowlist; a
                        real one is rotated.

The decision (the interim coordinator, for Leo, 2026-11-22): "make them fail a PR only on findings
that PR introduces and that are a real security hole: a leaked secret, untrusted input reaching a privileged
workflow, a poisoned cache that later jobs trust. Everything already on base, and lower-severity findings, stays
report-only." CMUX_STATIC_ANALYSIS_BLOCKING=0 makes the holes warnings too (the switch, top of ci-guards.yml).

--base SHA and --head REV judge any pair of commits (the backtest over merged pull requests); --head skips the
whole-repository totals. zizmor runs offline (no token), so a finding does not depend on the network.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import re
import subprocess
import sys
import tempfile
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CRASH = "zizmor-could-not-audit"
AUDITED = re.compile(r"(^\.github/workflows/[^/]+\.ya?ml$|(^|/)action\.ya?ml$)")

# The zizmor audits that fail a change that adds one: each a way for untrusted input to reach a privileged
# workflow, a poisoned cache a later job trusts, or a credential left where a later step or artifact leaks it.
# Only at severity High, and only in the repository's own .github/ (an action.yml elsewhere is a test fixture
# GitHub never runs). Any audit not named here, at any severity, is report-only.
ZIZMOR_HOLES: dict[str, str] = {
    "template-injection": "an attacker-controllable ${{ }} expands into a run: script",
    "dangerous-triggers": "pull_request_target or workflow_run that checks out the pull request's head",
    "cache-poisoning": "a release or publish workflow restores a cache a less trusted run can write",
    "artipacked": "checkout credentials persisted where an uploaded artifact carries them (high confidence)",
    "insecure-commands": "ACTIONS_ALLOW_UNSECURE_COMMANDS lets step output set env and PATH",
    "hardcoded-container-credentials": "a container registry password in the workflow text",
    "bot-conditions": "a spoofable bot-actor check guards a privileged trigger",
}

# An actions/checkout (or a git or gh command) that takes the pull request's own head: with a privileged trigger,
# the head's code then runs with the base's token and secrets.
HEAD_REF = r"(pull_request\.head\.(sha|ref)|workflow_run\.head_(sha|branch)|github\.head_ref|refs/pull/)"
_HEAD_REF_RE = re.compile(HEAD_REF)
SHELL_HEAD_CHECKOUT = re.compile(r"\b(git\s+(checkout|switch|worktree\s+add)|gh\s+pr\s+checkout)\b.*" + HEAD_REF)
_CHECKOUT_USES_RE = re.compile(r"^(\s*)(-\s+)?uses:\s*['\"]?actions/checkout@")
_REF_LINE_RE = re.compile(r"^\s*ref:")
_PARENT_RE = re.compile(r"^parent ([0-9a-f]{40})$", re.M)
_SHA40_RE = re.compile(r"[0-9a-f]{40}")
_ZIZMOR_FAIL_RE = re.compile(r"^zizmor failed: (.+) \(exit \d+\)$", re.M)

# gitleaks rules that match a shape (a name like "key" next to a random-looking string), not one provider's token
# format. In a test file they are a warning. Measured on feat-cmux-next pull requests, 2026-11-22 17:00Z to
# 2026-11-23 03:00Z: 11 of the 17 failed security-holes jobs read failed on gitleaks alone, and all 10 findings
# whose lines were read were fixtures in test files (a workspace UUID under "key", "sk-test-...", "sk-gw-01...").
GITLEAKS_SHAPE_RULES = frozenset({"generic-api-key"})
TEST_FILE = re.compile(
    r"(^|/)(tests?|Tests|__tests__|fixtures|testdata)/"
    r"|_tests?\.(rs|go|py)$|(^|/)test_[^/]+\.py$|\.(test|spec)\.[cm]?[jt]sx?$|Tests?\.swift$")


def gitleaks_fails(finding: dict) -> bool:
    """A gitleaks finding fails the change unless it is a shape-only rule in a test file."""
    return not (finding.get("RuleID") in GITLEAKS_SHAPE_RULES and TEST_FILE.search(finding.get("File", "")))


class ToolDidNotRun(Exception):
    pass


def blocking() -> bool:
    """A hole fails the job unless CMUX_STATIC_ANALYSIS_BLOCKING is 0."""
    return os.environ.get("CMUX_STATIC_ANALYSIS_BLOCKING", "1") != "0"


def annotate(level: str, file: str, message: str, line: int | None = None) -> str:
    where = f"file={file}" + (f",line={line}" if line else "")
    return f"::{level} {where}::{message}"


def summarize(lines: list[str]) -> None:
    """Append to the GitHub step summary when there is one (CI)."""
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n\n")


def git(*args: str) -> str:
    return subprocess.run(["git", *args], cwd=ROOT, check=True, capture_output=True, text=True).stdout.strip()


def git_ok(*args: str) -> bool:
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True).returncode == 0


def has_commit(rev: str) -> bool:
    return git_ok("cat-file", "-e", f"{rev}^{{commit}}")


def fetch_commit(sha: str) -> None:
    """A depth-1 checkout lacks the base; its trees come now and its blobs on demand (partial clone)."""
    if not has_commit(sha):
        shallow = git("rev-parse", "--is-shallow-repository") == "true"
        git("fetch", "--quiet", "--no-tags", *(["--depth=1"] if shallow else []), "--filter=blob:none", "origin", sha)


def resolve_base(head: str) -> str | None:
    """Where the change starts: a merge commit's first parent (a pull request's synthetic merge), else
    CMUX_GUARDS_BASE_SHA (a push's previous tip), else in CI the first parent, else locally where the branch meets
    the closer of origin/feat-cmux-next and origin/main. None when there is nothing to compare with."""
    parents = _PARENT_RE.findall(git("cat-file", "-p", f"{head}^{{commit}}"))
    if len(parents) > 1:
        fetch_commit(parents[0])
        return parents[0]
    env_base = os.environ.get("CMUX_GUARDS_BASE_SHA", "")
    if _SHA40_RE.fullmatch(env_base) and env_base.strip("0"):
        try:
            fetch_commit(env_base)
        except subprocess.CalledProcessError:
            env_base = ""
        if env_base:
            return env_base
    if os.environ.get("GITHUB_ACTIONS") == "true" and parents:
        fetch_commit(parents[0])
        return parents[0]
    best: tuple[int, str] | None = None
    for ref in ("origin/feat-cmux-next", "origin/main"):
        if not has_commit(ref):
            continue
        try:
            mb = git("merge-base", ref, head)
            n = int(git("rev-list", "--count", f"{mb}..{head}"))
        except subprocess.CalledProcessError:
            continue
        if best is None or n < best[0]:
            best = (n, mb)
    return best[1] if best else None


def run_tool(script: str, out_dir: Path, extra_env: dict[str, str]) -> None:
    env = {k: v for k, v in os.environ.items() if k not in ("GH_TOKEN", "GITHUB_TOKEN")}
    env.update(extra_env)
    env["FAST_CHECKS_OUT"] = str(out_dir)
    proc = subprocess.run(["bash", str(HERE / script)], cwd=ROOT, env=env,
                          stdout=subprocess.PIPE if extra_env.get("ZIZMOR_TREE") else None, text=True)
    if proc.returncode != 0:
        if proc.stdout:
            print(proc.stdout)
        raise ToolDidNotRun(f"ratchet: {script} did not run (exit {proc.returncode}); see its output above")


def finding_key(finding: dict) -> tuple[str, str, int]:
    """(path|audit|severity|confidence, path, 1-based line) of a finding's primary location."""
    locs = finding.get("locations") or ()
    location = next((loc for loc in locs if loc["symbolic"]["kind"] == "Primary"), locs[0])
    path = location["symbolic"]["key"]["Local"]["verbatim_path"]
    d = finding["determinations"]
    row = location.get("concrete", {}).get("location", {}).get("start_point", {}).get("row", 0)
    return f"{path}|{finding['ident']}|{d['severity']}|{d.get('confidence', '-')}", path, row + 1


def zizmor_counts(findings: list[dict], report_text: str) -> Counter:
    """Findings per file, audit, severity and confidence, not per line, so moving a line keeps its finding's key."""
    counts: Counter = Counter(finding_key(f)[0] for f in findings)
    if "zizmor failed: " in report_text:
        for path in _ZIZMOR_FAIL_RE.findall(report_text):
            counts[f"{path}|{CRASH}|-|-"] += 1
    return counts


def new_findings(base: Counter, head: Counter, renames: dict[str, str]) -> dict[str, tuple[int, int]]:
    """key -> (base count, head count) for each key the head has more of. renames maps a base path to its head path."""
    moved: Counter = Counter()
    for key, n in base.items():
        path, rest = key.split("|", 1)
        moved[f"{renames.get(path, path)}|{rest}"] += n
    return {k: (moved.get(k, 0), n) for k, n in sorted(head.items()) if n > moved.get(k, 0)}


def checks_out_head(workflow_text: str) -> bool:
    """Whether a workflow takes the pull request's head into its workspace: an actions/checkout whose ref: names it,
    or a git checkout/switch/worktree add or gh pr checkout of it. Reading the head's sha for an API call is not."""
    if not _HEAD_REF_RE.search(workflow_text):
        return False
    lines = workflow_text.splitlines()
    for i, line in enumerate(lines):
        if ("git" in line or "gh" in line) and SHELL_HEAD_CHECKOUT.search(line):
            return True
        if "actions/checkout@" not in line:
            continue
        m = _CHECKOUT_USES_RE.match(line)
        if not m:
            continue
        indent = len(m.group(1))
        for nxt in lines[i + 1:]:
            stripped = nxt.lstrip()
            if stripped and (len(nxt) - len(stripped) <= indent or stripped.startswith("- ")):
                break
            if "ref:" in nxt and _REF_LINE_RE.match(nxt) and _HEAD_REF_RE.search(nxt):
                return True
    return False


def is_hole(key: str, head_text: str) -> bool:
    """Whether a new zizmor finding fails the change (ZIZMOR_HOLES)."""
    path, ident, severity, confidence = key.split("|")
    if not path.startswith(".github/") or ident not in ZIZMOR_HOLES or severity != "High":
        return False
    if ident == "artipacked":
        return confidence == "High"
    if ident == "dangerous-triggers":
        return checks_out_head(head_text)
    return True


def changed_audited(base: str, head: str) -> tuple[list[str], dict[str, str], list[str]]:
    """(head paths zizmor audits that the change adds or edits, base path -> head path for renames, their base paths)."""
    out = subprocess.run(["git", "diff", "--name-status", "-z", "-M", base, head], cwd=ROOT, check=True,
                         capture_output=True, text=True).stdout.split("\0")
    head_paths, renames, base_paths = [], {}, []
    i = 0
    while i < len(out) - 1:
        status = out[i]
        if status[:1] in "RC":
            old, new = out[i + 1], out[i + 2]
            i += 3
        else:
            old = new = out[i + 1]
            i += 2
        if status[:1] == "D" or not AUDITED.search(new):
            continue
        head_paths.append(new)
        if status[:1] == "R":
            renames[old] = new
        if status[:1] in "MR" and AUDITED.search(old):
            base_paths.append(old)
    return head_paths, renames, base_paths


def _batch_git_blobs(rev: str, paths: list[str]) -> dict[str, bytes]:
    """Read all `rev:path` blobs in one `git cat-file --batch` subprocess instead of N `git show` forks."""
    if not paths:
        return {}
    if any("\n" in path or "\r" in path for path in paths):
        return {path: subprocess.run(
            ["git", "show", f"{rev}:{path}"], cwd=ROOT, check=True, capture_output=True,
        ).stdout for path in paths}
    stdin_bytes = "".join(f"{rev}:{p}\n" for p in paths).encode("utf-8")
    proc = subprocess.run(
        ["git", "cat-file", "--batch"],
        cwd=ROOT, input=stdin_bytes, capture_output=True, check=True,
    )
    out = proc.stdout
    pos = 0
    blobs: dict[str, bytes] = {}
    for p in paths:
        nl = out.find(b"\n", pos)
        if nl == -1:
            raise subprocess.CalledProcessError(1, ["git", "cat-file", "--batch"], output=out)
        header = out[pos:nl].decode("utf-8", errors="replace")
        pos = nl + 1
        parts = header.split(" ")
        if len(parts) != 3 or parts[1] != "blob":
            raise subprocess.CalledProcessError(
                128, ["git", "show", f"{rev}:{p}"],
                stderr=f"fatal: path '{p}' does not exist in '{rev}'".encode("utf-8"),
            )
        size = int(parts[2])
        blobs[p] = out[pos:pos + size]
        pos += size + 1
    return blobs


def _zizmor_at_with_blobs(rev: str, paths: list[str], tmp: Path) -> tuple[list[dict], str, dict[str, bytes]]:
    """zizmor over these files as they are at rev, from a tree of only them, returning (findings, txt, blobs)."""
    if not paths:
        return [], "no workflow or action files\n", {}
    blobs = _batch_git_blobs(rev, paths)
    tree = tmp / "tree"
    made_dirs: set[Path] = set()
    for p, data in blobs.items():
        target = tree / p
        parent = target.parent
        if parent not in made_dirs:
            parent.mkdir(parents=True, exist_ok=True)
            made_dirs.add(parent)
        target.write_bytes(data)
    out = tmp / "out"
    run_tool("zizmor.sh", out, {"ZIZMOR_PERSONA": "regular", "ZIZMOR_TREE": str(tree), "ZIZMOR_SKIP_PLAIN": "1"})
    return json.loads((out / "zizmor.json").read_text()), (out / "zizmor.txt").read_text(), blobs


def zizmor_at(rev: str, paths: list[str], tmp: Path) -> tuple[list[dict], str]:
    """zizmor over these files as they are at rev, from a tree of only them, so each keeps its repository path."""
    findings, txt, _ = _zizmor_at_with_blobs(rev, paths, tmp)
    return findings, txt


def zizmor(base: str, head: str, whole_repo: bool) -> int:
    head_paths, renames, base_paths = changed_audited(base, head)
    holes: list[str] = []
    print(f"ratchet: zizmor over the {len(head_paths)} workflows and actions {head[:12]} adds or edits against {base[:12]}")
    if head_paths:
        with tempfile.TemporaryDirectory() as b, tempfile.TemporaryDirectory() as h:
            if base_paths:
                with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                    fut_base = pool.submit(_zizmor_at_with_blobs, base, base_paths, Path(b))
                    fut_head = pool.submit(_zizmor_at_with_blobs, head, head_paths, Path(h))
                    base_findings, base_txt, _ = fut_base.result()
                    head_findings, head_txt, head_blobs = fut_head.result()
            else:
                base_findings, base_txt = [], "no workflow or action files\n"
                head_findings, head_txt, head_blobs = _zizmor_at_with_blobs(head, head_paths, Path(h))
        base_counts, head_counts = zizmor_counts(base_findings, base_txt), zizmor_counts(head_findings, head_txt)
        print(f"ratchet: in those files the base has {sum(base_counts.values())} findings, the head "
              f"{sum(head_counts.values())}")
        new = new_findings(base_counts, head_counts, renames)
        lines: dict[str, list[int]] = {}
        if new:
            for f in head_findings:
                key, _, line = finding_key(f)
                if key in new:
                    lines.setdefault(key, []).append(line)
        texts: dict[str, str] = {}
        for key in new:
            path, ident, severity, _ = key.split("|")
            if ident == "dangerous-triggers" and severity == "High" and path.startswith(".github/") and path not in texts:
                raw = head_blobs.get(path)
                if raw is not None:
                    texts[path] = raw.decode("utf-8", errors="replace")
        summary = ["### zizmor: findings this change adds", "",
                   "| File | Audit | Severity | Confidence | Base | Now | Verdict |",
                   "| --- | --- | --- | --- | --- | --- | --- |"]
        for key, (was, now) in new.items():
            path, ident, severity, confidence = key.split("|")
            hole = is_hole(key, texts.get(path, ""))
            if hole:
                holes.append(key)
            level = "error" if hole and blocking() else "warning"
            why = f": {ZIZMOR_HOLES[ident]}" if hole else " (report-only)"
            at = sorted(lines.get(key, []))
            print(annotate(level, path, f"zizmor {severity} {ident} ({confidence} confidence): {now} here, {was} on the "
                           f"base{why}; lines {at} (https://docs.zizmor.sh/audits/#{ident})", at[0] if at else None))
            summary.append(f"| `{path}` | {ident} | {severity} | {confidence} | {was} | {now} | "
                           f"{'fails: a security hole' if hole else 'report-only'} |")
        if new:
            summarize(summary)
        print(f"ratchet: {len(new)} new zizmor findings, {len(holes)} of them security holes "
              f"(ZIZMOR_HOLES: {', '.join(ZIZMOR_HOLES)})")
    if whole_repo:
        print("ratchet: the whole repository, report-only (findings already on the base never fail):")
        with tempfile.TemporaryDirectory() as out:
            run_tool("zizmor.sh", Path(out), {"ZIZMOR_PERSONA": "regular"})
    return verdict(holes)


def verdict(holes: list, how_to_excuse: str = "an `# zizmor: ignore[<audit>]` comment on its line, with the reason") -> int:
    if not holes:
        return 0
    if blocking():
        print(f"ratchet: this change adds a security hole (above); fix it. A reviewed false positive: {how_to_excuse}")
        return 1
    print("ratchet: CMUX_STATIC_ANALYSIS_BLOCKING=0, so the holes above do not fail the job")
    return 0


def gitleaks(base: str, head: str) -> int:
    log_range = f"-m --first-parent {base}..{head}"
    with tempfile.TemporaryDirectory() as out:
        out_dir = Path(out)
        run_tool("gitleaks.sh", out_dir, {"GITLEAKS_RANGE": log_range})
        findings = json.loads((out_dir / "gitleaks.json").read_text())
    if not findings:
        return 0
    summary = [f"### gitleaks: {len(findings)} possible secrets in this change's commits (values redacted)", "",
               "| File | Line | Rule | Commit |", "| --- | --- | --- | --- |"]
    holes = []
    is_blocking = blocking()
    for f in findings:
        fails = gitleaks_fails(f)
        if fails:
            holes.append(f)
        print(annotate("error" if fails and is_blocking else "warning", f["File"],
                       f"gitleaks {f['RuleID']} in commit {f['Commit'][:12]} (value redacted)"
                       + ("" if fails else "; a made-up key in a test file is fine, this does not fail the change"),
                       f["StartLine"]))
        summary.append(f"| `{f['File']}` | {f['StartLine']} | {f['RuleID']} | {f['Commit'][:12]} |"
                       + ("" if fails else " warning only: shape rule in a test file"))
    if holes:
        print("ratchet: a real secret: rotate it, then drop it from the commits. A known non-secret: put a "
              "`gitleaks:allow` comment on its line, or add it to scripts/static-analysis/gitleaks/gitleaks.toml's "
              "allowlist")
    summarize(summary)
    return verdict(holes, "a `gitleaks:allow` comment on its line, or its fingerprint or path in "
                          "scripts/static-analysis/gitleaks/gitleaks.toml's allowlist")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("tool", choices=("zizmor", "gitleaks"))
    parser.add_argument("--base", help="the commit the change starts from (default: see resolve_base)")
    parser.add_argument("--head", help="the change's commit (default HEAD; given, the whole-repository totals are skipped)")
    args = parser.parse_args()
    head = args.head or "HEAD"
    try:
        base = args.base or resolve_base(head)
        if not base:
            print("::warning::ratchet: no base to compare this change with (no merge parent, CMUX_GUARDS_BASE_SHA "
                  "or origin/feat-cmux-next or origin/main); nothing judged")
            return 0
        base, head = git("rev-parse", f"{base}^{{commit}}", f"{head}^{{commit}}").splitlines()
        return zizmor(base, head, args.head is None) if args.tool == "zizmor" else gitleaks(base, head)
    except (ToolDidNotRun, subprocess.CalledProcessError, OSError, ValueError) as err:
        # A tool that could not run is not this change's hole: say so, never red (an outage would red every PR).
        detail = getattr(err, "stderr", None)
        if isinstance(detail, bytes):
            detail = detail.decode("utf-8", errors="replace")
        print(f"::warning::{err}{': ' + detail.strip() if isinstance(detail, str) and detail else ''}")
        summarize([f"### {args.tool}: did not run", "", str(err)])
        return 0


if __name__ == "__main__":
    sys.exit(main())
