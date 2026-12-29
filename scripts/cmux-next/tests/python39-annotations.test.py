#!/usr/bin/env python3
"""Guard that scripts/cmux-next/ Python files and inline heredocs using PEP 604 `X | Y`
type annotations declare `from __future__ import annotations`, so macOS system
`/usr/bin/python3` (Python 3.9) never crashes with:
  TypeError: unsupported operand type(s) for |: 'type' and 'NoneType'
"""
from __future__ import annotations

import ast
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HEREDOC_RE = re.compile(r"python3\b[^\n]*<<'?([A-Za-z_][A-Za-z0-9_]*)'?[^\n]*\n(.*?)\n\1(?:\n|$)", re.S)


def _uses_pep604_annotation(tree: ast.AST) -> bool:
    for node in ast.walk(tree):
        anns = []
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            if node.returns is not None:
                anns.append(node.returns)
            for arg in (*node.args.posonlyargs, *node.args.args, *node.args.kwonlyargs):
                if arg.annotation is not None:
                    anns.append(arg.annotation)
            if node.args.vararg and node.args.vararg.annotation:
                anns.append(node.args.vararg.annotation)
            if node.args.kwarg and node.args.kwarg.annotation:
                anns.append(node.args.kwarg.annotation)
        elif isinstance(node, ast.AnnAssign) and node.annotation is not None:
            anns.append(node.annotation)
        for ann in anns:
            for sub in ast.walk(ann):
                if isinstance(sub, ast.BinOp) and isinstance(sub.op, ast.BitOr):
                    return True
    return False


def _has_future_annotations(tree: ast.Module) -> bool:
    for node in tree.body:
        if isinstance(node, ast.ImportFrom) and node.module == "__future__":
            if any(a.name == "annotations" for a in node.names):
                return True
    return False


class Python39AnnotationsGuardTest(unittest.TestCase):
    def test_py_files_with_pep604_annotations_import_future_annotations(self) -> None:
        offenders = []
        for path in sorted(ROOT.rglob("*.py")):
            src = path.read_text(encoding="utf-8", errors="ignore")
            tree = ast.parse(src, filename=str(path))
            if _uses_pep604_annotation(tree) and not _has_future_annotations(tree):
                offenders.append(str(path.relative_to(ROOT.parent.parent)))
        self.assertEqual(offenders, [], f"Missing 'from __future__ import annotations': {offenders}")

    def test_sh_python_heredocs_with_pep604_annotations_import_future_annotations(self) -> None:
        offenders = []
        for path in sorted(ROOT.rglob("*.sh")):
            txt = path.read_text(encoding="utf-8", errors="ignore")
            for idx, m in enumerate(HEREDOC_RE.finditer(txt), 1):
                body = m.group(2)
                try:
                    tree = ast.parse(body, filename=f"{path}#heredoc{idx}")
                except SyntaxError:
                    continue
                if _uses_pep604_annotation(tree) and not _has_future_annotations(tree):
                    offenders.append(f"{path.relative_to(ROOT.parent.parent)}#heredoc{idx}")
        self.assertEqual(offenders, [], f"Missing 'from __future__ import annotations' in heredoc: {offenders}")


if __name__ == "__main__":
    unittest.main()
