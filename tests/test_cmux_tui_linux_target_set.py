"""RFD 0200, tier 4: which Linux musl targets a cmux-tui artifacts run builds, publishes and may reuse.

A lane run needs x86_64 only; a publication on a trunk ref needs both. The tree key never names the target set, so
a published tree is reused when it covers the run's targets (a subset hits), a missing target builds only that
target, and the marker that records it merges with the one the tree already had.
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
try:
    import cmux_tui_tree_linux as tree_linux  # noqa: E402
except ModuleNotFoundError:  # the cmux-infra script copy has not reached this checkout yet
    tree_linux = None
import pytest  # noqa: E402

needs_infra_scripts = pytest.mark.skipif(tree_linux is None, reason="scripts/ci/cmux_tui_tree_linux.py not in this checkout yet")

LANE_REFS = ("refs/heads/lane/cmux-tui-x", "refs/heads/some-feature", "refs/heads/ios-next/x")
TRUNK_REFS = (
    "refs/heads/main",
    "refs/heads/feat-cmux-next",
    "refs/heads/nightly-next",
    "refs/heads/release-next",
    "refs/heads/rc/1.2",
    "refs/heads/next-batch/7",
    "refs/heads/cmux-tui-pin-abc",
)


def _evaluate(expression: str, ref: str, *, arm64_only: str = "") -> str:
    """The one GitHub expression subset these two fields use, as Python (&& and || return an operand, as there)."""
    text = expression.strip()
    text = re.sub(r"fromJSON\(needs\.tree-preflight\.outputs\.build_profiles\)\.shipped\.linux_target_set", "'linux'", text)
    text = text.replace("needs.tree-preflight.outputs.arm64_only", "arm64_only").replace("github.ref", "github_ref")
    text = text.replace("&&", " and ").replace("||", " or ")
    assert not re.search(r"\b(github|needs|env|inputs|secrets)\.", text), text
    return str(eval(text, {"__builtins__": {}}, {  # noqa: S307 - the expression is this repository's own workflow
        "github_ref": ref, "arm64_only": arm64_only, "startsWith": lambda value, prefix: value.startswith(prefix)}))


def _expression(value: str) -> str:
    found = workflow_jobs.expressions(value)
    assert len(found) == 1, value
    return found[0]


def _workflow() -> dict:
    return workflow_jobs.document(WORKFLOW)


def test_a_lane_run_builds_x86_64_only_and_a_trunk_ref_builds_both() -> None:
    target_set = _expression(_workflow()["jobs"]["build-linux"]["with"]["target_set"])
    for ref in LANE_REFS:
        assert _evaluate(target_set, ref) == "linux-x86_64", ref
    for ref in TRUNK_REFS:
        assert _evaluate(target_set, ref) == "linux", ref
    # A trunk run on a tree that already holds x86_64 builds the missing target alone.
    assert _evaluate(target_set, "refs/heads/feat-cmux-next", arm64_only="true") == "linux-aarch64"


def test_publication_reads_the_same_ref_set_as_the_build() -> None:
    document = _workflow()
    flag = _expression(document["env"]["CMUX_TUI_LINUX_ARM64"])
    target_set = _expression(document["jobs"]["build-linux"]["with"]["target_set"])
    for ref in (*LANE_REFS, *TRUNK_REFS):
        assert bool(_evaluate(flag, ref)) == (_evaluate(target_set, ref) == "linux"), ref
    assert not _evaluate(flag, "refs/heads/lane/cmux-tui-x")
    assert _evaluate(flag, "refs/heads/feat-cmux-next") == "1"


def test_the_publish_pass_requires_aarch64_only_when_the_flag_is_set() -> None:
    text = WORKFLOW.read_text()
    # Every aarch64 musl requirement is gated on the flag, so a lane's x86_64-only artifacts pass.
    for line in text.splitlines():
        stripped = line.strip()
        if "--require-artifact" in stripped and "aarch64-unknown-linux-musl" in stripped:
            assert stripped.startswith("${CMUX_TUI_LINUX_ARM64:+--require-artifact "), stripped
        if stripped.startswith("--machine-target aarch64-unknown-linux-musl"):
            raise AssertionError(f"ungated machine target: {stripped}")
    publish = _workflow()["jobs"]["publish-tree"]
    download = next(step for step in publish["steps"] if step.get("id") == "dl-linux-arm64")
    assert download["if"] == "env.CMUX_TUI_LINUX_ARM64 != ''"


def test_the_publisher_is_told_the_target_set() -> None:
    text = WORKFLOW.read_text()
    assert text.count('--list-companions --linux-targets "$LINUX_TARGETS"') == 2
    assert '--linux-targets "$LINUX_TARGETS" \\' in text
    assert "export LINUX_TARGETS=all" in text and "|| LINUX_TARGETS=x86_64" in text


@needs_infra_scripts
def test_a_tree_that_holds_the_x86_64_targets_is_reused_by_a_lane_run() -> None:
    linux = {n: "a" * 64 for n in tree_linux.X86_REQUIRED}
    assert tree_linux.verdict(linux, None, want_arm64=False) == "ok"


@needs_infra_scripts
def test_a_tree_without_aarch64_builds_only_aarch64_for_a_trunk_run() -> None:
    linux = {n: "a" * 64 for n in tree_linux.X86_REQUIRED}
    assert tree_linux.verdict(linux, None, want_arm64=True) == "arm64-missing"
    assert tree_linux.verdict(linux, {}, want_arm64=True) == "arm64-missing"


@needs_infra_scripts
def test_the_aarch64_marker_merges_with_the_linux_marker() -> None:
    linux = {n: "a" * 64 for n in tree_linux.X86_REQUIRED}
    addition = {n: "b" * 64 for n in tree_linux.ARM64_REQUIRED}
    assert tree_linux.verdict(linux, addition, want_arm64=True) == "ok"
    assert tree_linux.verdict(linux, addition, want_arm64=False) == "ok"
    assert tree_linux.verdict({n: "a" * 64 for n in tree_linux.ARM64_REQUIRED}, None, want_arm64=True) == "x86-missing"


@needs_infra_scripts
def test_a_tree_published_before_the_linux_targets_stays_complete() -> None:
    assert tree_linux.verdict(None, None, want_arm64=True) == "ok"


@needs_infra_scripts
def test_the_check_command_reads_the_marker_files(tmp_path: Path, capsys) -> None:
    linux = tmp_path / "linux.json"
    linux.write_text(json.dumps({"key": "k", "binaries": {n: "a" * 64 for n in tree_linux.X86_REQUIRED}}))
    assert tree_linux.main(["check", "--linux", str(linux), "--aarch64", str(tmp_path / "absent.json"), "--want-arm64"]) == 0
    assert capsys.readouterr().out.strip() == "arm64-missing"
    assert tree_linux.main(["check", "--linux", str(linux), "--aarch64", str(tmp_path / "absent.json")]) == 0
    assert capsys.readouterr().out.strip() == "ok"


def test_the_addition_job_is_waited_on_by_the_commit_manifest_adoption() -> None:
    jobs = _workflow()["jobs"]
    assert "complete-tree-arm64" in jobs["adopt-commit-manifest"]["needs"]
    assert jobs["complete-tree-arm64"]["needs"] == ["tree-preflight", "build-linux"]
    assert "arm64_only == 'true'" in jobs["complete-tree-arm64"]["if"]
    assert "arm64_only == 'true'" in jobs["build-linux"]["if"]


@needs_infra_scripts
def test_adoption_merges_the_aarch64_marker_into_the_commit_manifest() -> None:
    import hashlib
    import importlib.util

    spec = importlib.util.spec_from_file_location("adopt_cmux_tui_commit", ROOT / "scripts/ci/adopt_cmux_tui_commit.py")
    assert spec and spec.loader
    adopt = importlib.util.module_from_spec(spec)
    sys.path.insert(0, str(ROOT / "scripts" / "ci"))
    spec.loader.exec_module(adopt)

    key, publisher, sha = "b" * 40, "a" * 40, "c" * 40
    x86 = b"x86 bytes"
    arm = b"arm bytes"
    x86_name, arm_name = "cmux-tui-x86_64-unknown-linux-musl", "cmux-tui-aarch64-unknown-linux-musl"
    digest = lambda data: hashlib.sha256(data).hexdigest()  # noqa: E731
    base = adopt.BASE
    objects = {
        f"{base}/tree/{key}/completion.json": json.dumps({"key": key, "binaries": {}}).encode(),
        f"{base}/tree/{key}/source.json": json.dumps({"key": key, "commit": publisher, "binaries": {}}).encode(),
        f"{base}/{publisher}/manifest.json": json.dumps(
            {"commit": publisher, "sourceCommit": publisher, "binaries": {x86_name: digest(x86)}}).encode(),
        f"{base}/{publisher}/{x86_name}": x86,
        f"{base}/tree/{key}/{arm_name}": arm,
    }

    def fetch(url: str) -> bytes:
        if url not in objects:
            raise adopt.NotPublished(url)
        return objects[url]

    import tempfile
    with tempfile.TemporaryDirectory() as tmp:
        # No marker: the lane's x86_64-only tree is adopted as it is.
        manifest = adopt.adopt(sha, key, Path(tmp) / "a", commit_time="2026-12-10T00:00:00+00:00", run_url="r", fetch=fetch)
        assert sorted(manifest["binaries"]) == [x86_name]
        # With the marker: the aarch64 binary, read from the tree, joins the manifest.
        objects[f"{base}/tree/{key}/completion-linux-aarch64.json"] = json.dumps(
            {"key": key, "binaries": {arm_name: digest(arm)}}).encode()
        manifest = adopt.adopt(sha, key, Path(tmp) / "b", commit_time="2026-12-10T00:00:00+00:00", run_url="r", fetch=fetch)
        assert sorted(manifest["binaries"]) == sorted([x86_name, arm_name])
        assert (Path(tmp) / "b" / arm_name).read_bytes() == arm
