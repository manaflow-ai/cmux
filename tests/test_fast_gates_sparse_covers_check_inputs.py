#!/usr/bin/env python3
"""Every file a webviews check script declares in INPUTS is in the fast gates' sparse checkout.

The web lint step in .github/workflows/cmux-next-fast-gates.yml runs webviews/package.json's check:* scripts on a
sparse checkout (the &gates-sparse block). A script that reads a file outside that list crashes on every run, the
base's included, so the gate reports it as "the base has it too" and the check stops guarding anything. This is how
check:motion-scale went dark: gen-motion-scale.py reads agent-chat/public/app.css, and the list carried only
/agent-chat/bun.lock (FileNotFoundError on every fast-gates run, 2026-11-29, e.g. run 46316604648).

The detector: for each python script a check:* entry runs, read its INPUTS tuple statically (string constants and
module-level names bound to strings) and match each literal path, globs included by their fixed prefix, against the
sparse patterns.

The same holds for the gates scripts/ci/cmux_next_fast_gates.py runs itself: every repository file a gate's
`[py, ...]` command names must be in the list. The static capabilities gate (#70786) named
tests/test_cmux_next_static_capability_runtime_only.py, which the list did not carry, so every fast-gates run failed
on "can't open file" (run 46603838286, 2026-12-01), the base's too.
"""
import ast
import fnmatch
import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = ROOT / ".github/workflows/cmux-next-fast-gates.yml"
PACKAGE = ROOT / "webviews/package.json"
GATES = ROOT / "scripts/ci/cmux_next_fast_gates.py"


def sparse_patterns():
    lines = WORKFLOW.read_text().splitlines()
    start = next(i for i, line in enumerate(lines) if "sparse-checkout: &gates-sparse |" in line)
    indent = None
    patterns = []
    for line in lines[start + 1:]:
        if not line.strip():
            break
        this = len(line) - len(line.lstrip())
        if indent is None:
            indent = this
        if this < indent:
            break
        text = line.strip()
        if not text.startswith("#"):
            patterns.append(text)
    return patterns


def covered(path, patterns):
    """Git's non-cone sparse rules, last match wins, for the subset the list uses."""
    included = False
    anchored = "/" + path
    for raw in patterns:
        negate = raw.startswith("!")
        pattern = raw[1:] if negate else raw
        if pattern == "/*":
            hit = "/" not in path
        elif pattern == "/*/":
            hit = "/" in path
        elif pattern.endswith("/"):
            hit = anchored.startswith(pattern)
        elif pattern.startswith("/"):
            hit = anchored == pattern
        else:
            hit = fnmatch.fnmatch(path.rsplit("/", 1)[-1], pattern)
        if hit:
            included = not negate
    return included


def check_scripts():
    scripts = json.loads(PACKAGE.read_text())["scripts"]
    found = set()
    for name, command in scripts.items():
        if name.startswith("check:"):
            for match in re.finditer(r"python3(?: -I)? \.\./(scripts/\S+\.py)", command):
                found.add(match.group(1))
    return sorted(found)


def declared_inputs(script):
    tree = ast.parse((ROOT / script).read_text())
    names = {}
    inputs = None
    for node in tree.body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            target = node.targets[0].id
            if isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
                names[target] = node.value.value
            if target == "INPUTS" and isinstance(node.value, (ast.Tuple, ast.List)):
                inputs = node.value.elts
    paths = []
    for element in inputs or ():
        if isinstance(element, ast.Constant) and isinstance(element.value, str):
            paths.append(element.value)
        elif isinstance(element, ast.Name) and element.id in names:
            paths.append(names[element.id])
    return paths


# Classic app folders that verify-local globs name only to select a check (localization-defaults, feature-flags).
# Checked out, they add the whole classic tree to every run; absent, those checks read the CmuxNext and web files the
# gate checks out, on the merge and BASE alike, and ci.yml's push-time job still runs the full recipe on all of them.
SELECTION_ONLY = {"Sources/", "CLI/", "ios/", "TunnelExtension/"}


def verify_local_recipe():
    """scripts/verify-local.py's CHECKS and CHECK_INPUTS, the recipe fast_gate_verify_local.py selects from."""
    import importlib.util
    import sys
    sys.path.insert(0, str(ROOT / "scripts"))
    spec = importlib.util.spec_from_file_location("verify_local", ROOT / "scripts/verify-local.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.CHECKS, module.CHECK_INPUTS


def fixed_part(path):
    """A glob's directory prefix, which the sparse list must include; a plain path is itself."""
    parts = []
    for part in path.split("/"):
        if any(ch in part for ch in "*?["):
            return "/".join(parts) + "/x" if parts else None
        parts.append(part)
    return path


def gate_files(source=None):
    """Repository files named in the gate script's `[py, ...]` commands, with their line numbers."""
    tree = ast.parse(source if source is not None else GATES.read_text())
    found = []
    for node in ast.walk(tree):
        if not (isinstance(node, ast.List) and node.elts and isinstance(node.elts[0], ast.Name)
                and node.elts[0].id == "py"):
            continue
        for element in node.elts[1:]:
            if (isinstance(element, ast.Constant) and isinstance(element.value, str) and "/" in element.value
                    and not element.value.startswith("-") and (ROOT / element.value).is_file()):
                found.append((element.value, element.lineno))
    return found


class SparseCoversCheckInputs(unittest.TestCase):
    def test_every_declared_input_is_checked_out(self):
        patterns = sparse_patterns()
        self.assertIn("/webviews/", patterns)
        missing = []
        scanned = 0
        for script in check_scripts():
            for path in declared_inputs(script):
                probe = fixed_part(path)
                if probe is None:
                    continue
                scanned += 1
                if not covered(probe, patterns):
                    missing.append("%s reads %s" % (script, path))
        self.assertGreater(scanned, 0, "no INPUTS read: the detector is not looking at anything")
        self.assertEqual(missing, [], "add these to &gates-sparse in %s" % WORKFLOW.relative_to(ROOT))

    def test_every_verify_local_input_is_checked_out(self):
        # cmux#71052, run 46610782492: the verify-local gate (#70786) selected package-groups for a Packages/ change,
        # and check-workspace-package-groups.py read cmux.xcworkspace/contents.xcworkspacedata, which the list left
        # out. BASE selected nothing, so the failure read as the pull request's own on every CmuxNext Swift change.
        # Each selected check's command script and declared input (a glob by its fixed prefix) must be on disk.
        patterns = sparse_patterns()
        missing = []
        scanned = 0
        checks, inputs = verify_local_recipe()
        for name, _, _, argv in checks:
            for path in [argv[1], *inputs.get(name, ())]:
                if path.split("/", 1)[0] + "/" in SELECTION_ONLY:
                    continue
                probe = fixed_part(path)
                if probe is None:
                    continue
                scanned += 1
                if not covered(probe, patterns):
                    missing.append("%s reads %s" % (name, path))
        self.assertGreater(scanned, 10, "verify-local's recipe read nothing: the detector is not looking")
        self.assertEqual(missing, [], "add these to &gates-sparse in %s" % WORKFLOW.relative_to(ROOT))

    def test_every_gate_script_is_checked_out(self):
        # A gate in scripts/ci/cmux_next_fast_gates.py runs a script by its repo path; outside the sparse list it
        # fails "can't open file" on every pull request: #70786 added the static capabilities gate with its test
        # under /tests/, which the list names file by file (runs 46602423669, 46604677639).
        patterns = sparse_patterns()
        tree = ast.parse((ROOT / "scripts/ci/cmux_next_fast_gates.py").read_text())
        paths = sorted({node.value for node in ast.walk(tree) if isinstance(node, ast.Constant)
                        and isinstance(node.value, str)
                        and re.fullmatch(r"(?:tests|scripts)/[\w./-]+\.(?:py|sh|mjs|ts)", node.value)})
        self.assertIn("tests/test_cmux_next_static_capability_runtime_only.py", paths)
        missing = [path for path in paths if not covered(path, patterns)]
        self.assertEqual(missing, [], "add these to &gates-sparse in %s" % WORKFLOW.relative_to(ROOT))

    def test_the_matcher_follows_the_lists_rules(self):
        patterns = ["/*", "!/*/", "/webviews/", "/agent-chat/bun.lock", "*.xcstrings"]
        self.assertTrue(covered("package.json", patterns))
        self.assertTrue(covered("webviews/src/a.ts", patterns))
        self.assertTrue(covered("agent-chat/bun.lock", patterns))
        self.assertFalse(covered("agent-chat/public/app.css", patterns))
        self.assertTrue(covered("Resources/Localizable.xcstrings", patterns))

    def test_every_file_a_gate_runs_is_checked_out(self):
        patterns = sparse_patterns()
        files = gate_files()
        self.assertGreater(len(files), 5, "no gate command read: the detector is not looking at anything")
        missing = ["%s:%d runs %s" % (GATES.relative_to(ROOT), line, path) for path, line in files
                   if not covered(path, patterns)]
        self.assertEqual(missing, [], "add these to &gates-sparse in %s" % WORKFLOW.relative_to(ROOT))

    def test_the_gate_reader_finds_a_test_outside_the_list(self):
        source = 'def table(py):\n    return [("x", [py, "tests/test_fast_gates_sparse_covers_check_inputs.py"])]\n'
        files = gate_files(source)
        self.assertEqual(files, [("tests/test_fast_gates_sparse_covers_check_inputs.py", 2)])
        self.assertFalse(covered(files[0][0], ["/*", "!/*/", "/scripts/", "/tests/workflow_jobs.py"]))

    def test_motion_scale_reads_agent_chat_css(self):
        self.assertIn("agent-chat/public/app.css", declared_inputs("scripts/cmux-next/gen-motion-scale.py"))


if __name__ == "__main__":
    unittest.main()
