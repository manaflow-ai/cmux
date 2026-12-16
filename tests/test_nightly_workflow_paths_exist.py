"""Every repo path hardcoded by nightly/release workflows and helper build scripts exists.

A PR that deletes or renames a crate, directory, or script that nightly.yml, release.yml,
cmux-tui-artifacts.yml, or the nightly helper build scripts expect (or adds a nonexistent
sparse-checkout / run path to those workflows) must fail in <100 ms before merge instead of
breaking a live nightly or Mac live-update publish.
"""
from __future__ import annotations

import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW_NAMES = ("nightly.yml", "release.yml", "cmux-tui-artifacts.yml")
HELPER_BUILD_SCRIPTS = (
    "scripts/cmux-next/build-screen-sharing-helper.sh",
    "scripts/cmux-next/build-mobile-host.sh",
    "scripts/cmux-next/build-optchat-chief.sh",
)
YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)

SCRIPT_CALL_RE = re.compile(
    r"(?:^|[\s;&|(])(?:\./|(?:bash|sh|python3|node|zsh)\s+(?:-\w+\s+)*)"
    r"((?:scripts|\.github/scripts)/[\w.+/-]+\.(?:sh|py|cjs|mjs|js))\b"
)
CRATE_OR_SRC_RE = re.compile(
    r"(?<![A-Za-z0-9_./-])((?:cmux-tui/crates|cmux-next-ios|Native)/[\w.+/-]+)"
)
CRATE_ASSIGN_RE = re.compile(r'^(?:crate|dir)="\$repo_root/([^"$*]+)"', re.M)
INPUTS_ARRAY_RE = re.compile(r"^(?:inputs|stub_inputs)=\(([^)]*)\)", re.M)

BUILD_OUTPUT_MARKERS = (
    "/.build",
    "/target",
    "/build/",
    "DerivedData",
    ".xcframework",
    ".app",
    ".dmg",
    ".zip",
    ".pkg",
)


def _strip_comments(text: str) -> str:
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def _is_sparse_checkout(root: Path) -> bool:
    git_dir = root / ".git"
    if not git_dir.exists():
        return False
    probe = subprocess.run(
        ["git", "-C", str(root), "config", "--bool", "core.sparseCheckout"],
        capture_output=True,
        text=True,
    )
    return probe.returncode == 0 and probe.stdout.strip() == "true"


class _RepoPathIndex:
    """Fast O(1) disk check, falling back to `git ls-tree HEAD` only inside sparse checkouts."""

    def __init__(self, root: Path) -> None:
        self.root = root
        self._sparse: bool | None = None
        self._git_paths: set[str] | None = None

    def exists(self, rel: str) -> bool:
        if (self.root / rel).exists():
            return True
        if self._sparse is None:
            self._sparse = _is_sparse_checkout(self.root)
        if not self._sparse:
            return False
        if self._git_paths is None:
            out = subprocess.check_output(
                ["git", "-C", str(self.root), "ls-tree", "-r", "--name-only", "HEAD"],
                text=True,
            )
            paths: set[str] = set()
            for entry in out.splitlines():
                paths.add(entry)
                parts = entry.split("/")
                for i in range(1, len(parts)):
                    paths.add("/".join(parts[:i]))
            self._git_paths = paths
        return rel in self._git_paths


def missing_workflow_paths(root: Path) -> list[str]:
    problems: list[str] = []
    index = _RepoPathIndex(root)
    wf_dir = root / ".github" / "workflows"

    for wf_name in WORKFLOW_NAMES:
        wf_path = wf_dir / wf_name
        if not wf_path.is_file():
            continue
        doc = yaml.load(wf_path.read_text(encoding="utf-8", errors="replace"), Loader=YAML_LOADER)
        if not isinstance(doc, dict):
            continue
        jobs = doc.get("jobs") or {}
        if not isinstance(jobs, dict):
            continue
        for job_id, job in sorted(jobs.items()):
            if not isinstance(job, dict):
                continue
            for step in job.get("steps") or ():
                if not isinstance(step, dict):
                    continue
                with_map = step.get("with")
                if isinstance(with_map, dict):
                    for key in ("sparse-checkout", "sparse_checkout", "sparse"):
                        val = with_map.get(key)
                        if not isinstance(val, str):
                            continue
                        raw_lines = [
                            line.strip()
                            for line in val.splitlines()
                            if line.strip() and not line.strip().startswith("#")
                        ]
                        for entry in raw_lines:
                            if "${{" in entry or "$" in entry or "*" in entry or entry.startswith("!"):
                                continue
                            norm = entry.strip("/")
                            if not norm:
                                continue
                            if norm == "rust-toolchain.toml" and "**/rust-toolchain.toml" in raw_lines:
                                continue
                            if not index.exists(norm):
                                problems.append(
                                    f".github/workflows/{wf_name} ({job_id}): sparse-checkout path {norm} is missing"
                                )
                run_block = step.get("run")
                if not isinstance(run_block, str):
                    continue
                code = _strip_comments(run_block)
                for target in sorted(set(SCRIPT_CALL_RE.findall(code))):
                    if "$" in target or index.exists(target):
                        continue
                    if re.search(r"-[fxe]\s+[\"']?(?:\./)?" + re.escape(target) + r"\b", code):
                        continue
                    problems.append(
                        f".github/workflows/{wf_name} ({job_id}): script {target} is missing"
                    )
                for raw_target in sorted(set(CRATE_OR_SRC_RE.findall(code))):
                    target = raw_target.rstrip("/.,:;)'\"")
                    if not target or "$" in target or "*" in target:
                        continue
                    if any(marker in target for marker in BUILD_OUTPUT_MARKERS):
                        continue
                    if index.exists(target):
                        continue
                    if re.search(r"-[dfxe]\s+[\"']?(?:\./)?" + re.escape(target) + r"\b", code):
                        continue
                    problems.append(
                        f".github/workflows/{wf_name} ({job_id}): path {target} is missing"
                    )

    for rel_script in HELPER_BUILD_SCRIPTS:
        script_path = root / rel_script
        if not script_path.is_file():
            continue
        code = _strip_comments(script_path.read_text(encoding="utf-8", errors="replace"))
        declared: set[str] = set()
        for match in CRATE_ASSIGN_RE.findall(code):
            declared.add(match.strip("/"))
        for block in INPUTS_ARRAY_RE.findall(code):
            for token in block.split():
                clean = token.strip("\"'/")
                if clean and "$" not in clean and "*" not in clean:
                    declared.add(clean)
        for target in sorted(declared):
            if not index.exists(target):
                problems.append(f"{rel_script}: declared input path {target} is missing")

    return sorted(set(problems))


class NightlyWorkflowPathsExistTests(unittest.TestCase):
    def test_real_tree_nightly_and_release_workflow_paths_exist(self) -> None:
        self.assertEqual(missing_workflow_paths(ROOT), [])

    def test_mutation_missing_cmux_rd_host_fails_clearly(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            wf_dir = root / ".github" / "workflows"
            wf_dir.mkdir(parents=True)
            (root / "cmux-tui" / "crates" / "cmux-rd-host").mkdir(parents=True)
            (root / "cmux-tui" / "crates" / "cmux-rd-host" / "Cargo.toml").write_text("", encoding="utf-8")
            (root / "scripts" / "cmux-next").mkdir(parents=True)
            (root / "scripts" / "cmux-next" / "build-screen-sharing-helper.sh").write_text(
                "#!/usr/bin/env bash\n"
                'crate="$repo_root/cmux-tui/crates/cmux-rd-host"\n'
                "inputs=(cmux-tui/crates/cmux-rd-host)\n",
                encoding="utf-8",
            )
            (wf_dir / "cmux-tui-artifacts.yml").write_text(
                "jobs:\n"
                "  point-mac-live-channel:\n"
                "    steps:\n"
                "      - uses: actions/checkout@v6\n"
                "        with:\n"
                "          sparse-checkout: |\n"
                "            cmux-tui/crates/cmux-rd-host/Cargo.toml\n",
                encoding="utf-8",
            )
            self.assertEqual(missing_workflow_paths(root), [])

            shutil.rmtree(root / "cmux-tui" / "crates" / "cmux-rd-host")
            self.assertEqual(
                missing_workflow_paths(root),
                [
                    ".github/workflows/cmux-tui-artifacts.yml (point-mac-live-channel): "
                    "sparse-checkout path cmux-tui/crates/cmux-rd-host/Cargo.toml is missing",
                    "scripts/cmux-next/build-screen-sharing-helper.sh: "
                    "declared input path cmux-tui/crates/cmux-rd-host is missing",
                ],
            )

    def test_mutation_nonexistent_script_in_nightly_or_release_fails_and_guarded_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            wf_dir = root / ".github" / "workflows"
            wf_dir.mkdir(parents=True)
            (root / "scripts" / "ci").mkdir(parents=True)
            (root / "scripts" / "ci" / "present.sh").write_text("", encoding="utf-8")
            (wf_dir / "nightly.yml").write_text(
                "jobs:\n"
                "  build:\n"
                "    steps:\n"
                "      - uses: actions/checkout@v6\n"
                "        with:\n"
                "          sparse-checkout: |\n"
                "            scripts/ci/present.sh\n"
                "            scripts/ci/missing-sparse.sh\n"
                "      - run: |\n"
                "          bash scripts/ci/present.sh\n"
                "          bash scripts/ci/missing-run.sh\n"
                "          if [[ -f scripts/ci/optional.sh ]]; then bash scripts/ci/optional.sh; fi\n",
                encoding="utf-8",
            )
            (wf_dir / "release.yml").write_text(
                "jobs:\n"
                "  ship:\n"
                "    steps:\n"
                "      - run: python3 scripts/ci/missing-release.py\n",
                encoding="utf-8",
            )
            self.assertEqual(
                missing_workflow_paths(root),
                [
                    ".github/workflows/nightly.yml (build): script scripts/ci/missing-run.sh is missing",
                    ".github/workflows/nightly.yml (build): sparse-checkout path scripts/ci/missing-sparse.sh is missing",
                    ".github/workflows/release.yml (ship): script scripts/ci/missing-release.py is missing",
                ],
            )


if __name__ == "__main__":
    unittest.main()
