#!/usr/bin/env python3
"""Regression guards for Step-Results Wave 24 false-hit closures and audit-flake fixes."""

from __future__ import annotations

import fnmatch
import re
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STEPS_TOML = ROOT / "ci/steps.toml"
STEPS_DIR = ROOT / "ci/steps.d"


def _load_step(name: str) -> dict:
    for path in (STEPS_TOML, STEPS_DIR / f"{name}.toml"):
        if not path.is_file():
            continue
        doc = tomllib.loads(path.read_text(encoding="utf-8"))
        if name in doc.get("step", {}):
            return doc["step"][name]
    raise KeyError(name)


def _is_covered(rel: str, inputs: list[str]) -> bool:
    for pattern in inputs:
        if pattern == rel:
            return True
        if pattern.endswith("/**"):
            prefix = pattern[:-3]
            if rel == prefix or rel.startswith(prefix + "/"):
                return True
        if fnmatch.fnmatch(rel, pattern):
            return True
    return False


def _trace_runtime_ts(entry_paths: list[str], alias_root: str | None = None) -> list[str]:
    visited: set[Path] = set()
    queue = [ROOT / p for p in entry_paths]
    found: set[str] = set()
    root_resolved = ROOT.resolve()
    import_re = re.compile(r"""(?:from|import|require\()\s*['"]([^'"]+)['"]""")
    while queue:
        path = queue.pop().resolve()
        if path in visited or not path.is_file():
            continue
        visited.add(path)
        try:
            rel = path.relative_to(root_resolved).as_posix()
        except ValueError:
            continue
        found.add(rel)
        for raw_line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
            line = raw_line.strip()
            if line.startswith("import type ") or line.startswith("export type "):
                continue
            for match in import_re.finditer(line):
                imp = match.group(1)
                candidates: list[Path] = []
                if imp.startswith("."):
                    base = path.parent / imp
                    candidates = [
                        base,
                        base.with_suffix(".ts"),
                        base.with_suffix(".tsx"),
                        base.with_suffix(".js"),
                        base.with_suffix(".mjs"),
                        base.with_suffix(".json"),
                        base / "index.ts",
                        base / "index.tsx",
                    ]
                elif imp.startswith("@/") and alias_root:
                    base = ROOT / alias_root / imp[2:]
                    candidates = [
                        base,
                        base.with_suffix(".ts"),
                        base.with_suffix(".tsx"),
                        base.with_suffix(".js"),
                        base.with_suffix(".json"),
                        base / "index.ts",
                        base / "index.tsx",
                    ]
                for cand in candidates:
                    if cand.is_file():
                        queue.append(cand)
                        break
    return sorted(found)


class StepResultsWave24Tests(unittest.TestCase):
    def test_webviews_checks_disables_reuse_and_lists_helper_imports(self) -> None:
        step = _load_step("webviews-checks")
        self.assertIs(step.get("reuse"), False)
        inputs = set(step["inputs"])
        self.assertIn("scripts/ci/ci_scratch.py", inputs)
        self.assertIn("scripts/ci/ci_process_tree.py", inputs)

    def test_wire_files_landing_disables_reuse(self) -> None:
        step = _load_step("wire-files-landing")
        self.assertIs(step.get("reuse"), False)

    def test_runnable_link_unit_covers_transitive_ts_imports(self) -> None:
        step = _load_step("runnable-link-unit")
        inputs = step["inputs"]
        deps = _trace_runtime_ts(["scripts/cmux-next/runnable-link.test.ts"])
        missing = [rel for rel in deps if not _is_covered(rel, inputs)]
        self.assertEqual(missing, [], f"missing runnable-link-unit inputs: {missing}")

    def test_cloud_vm_guest_install_unit_covers_transitive_ts_imports_and_timeout(self) -> None:
        step = _load_step("cloud-vm-guest-install-unit")
        inputs = step["inputs"]
        deps = _trace_runtime_ts(
            [
                "web/tests/vm-guest-install.test.ts",
                "web/tests/vm-guest-install-runtime.test.ts",
                "web/tests/vm-guest-install-deadline.test.ts",
                "web/tests/vm-guest-create-response.test.ts",
            ],
            alias_root="web",
        )
        missing = [rel for rel in deps if not _is_covered(rel, inputs)]
        self.assertEqual(missing, [], f"missing cloud-vm-guest-install-unit inputs: {missing}")
        self.assertIn("--timeout 30000", step["run"])

    def test_shell_guards_reading_changes_lists_init_submodule_helper(self) -> None:
        step = _load_step("shell-guards-reading-changes")
        self.assertIn("scripts/ci/init-submodule.sh", step["inputs"])

    def test_mux_uses_extended_bun_test_timeout(self) -> None:
        step = _load_step("mux")
        self.assertIn("bun test --timeout 30000", step["run"])


if __name__ == "__main__":
    unittest.main()
