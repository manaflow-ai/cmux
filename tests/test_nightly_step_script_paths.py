"""Every repository script a nightly step script runs exists in the cmux tree it runs in.

cmux-infra lays cmux/scripts/ci over each cmux checkout (ci-stable or vars.CI_INFRA_PIN), so a step script here can
call a cmux script that a cmux pull request has not landed yet. On 2026-12-09 prepare-thin-bundle.sh (cmux-infra#3159)
called scripts/cmux-next/drop-remote-browser-host-without-arch.sh, which only the open cmux#78428 adds; the nightly
compiled, then failed nightly-next-one with exit 127. run_guards.py runs this against cmux feat-cmux-next, so such a
call fails here on the pull request. A call the tree may lack on purpose sits behind `[[ -f PATH ]]` (or `-x`) naming
the same path in that file.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STEPS = ROOT / "scripts" / "ci" / "nightly-steps"
CALL = re.compile(r"(?:^|[\s;&|(])(?:\./|(?:bash|sh|python3|node|zsh)\s+(?:-\w+\s+)*)(scripts/[\w.+/-]+\.(?:sh|py|cjs|mjs|js))\b")


def missing_calls(root: Path, steps: Path) -> list[str]:
    problems = []
    for path in sorted(steps.glob("*")):
        if path.suffix not in (".sh", ".bash") or not path.is_file():
            continue
        text = path.read_text(errors="replace")
        code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
        for target in sorted(set(CALL.findall(code))):
            if (root / target).exists():
                continue
            guard = re.compile(r"-[fxe]\s+[\"']?(?:\./)?" + re.escape(target) + r"\b")
            if guard.search(code):
                continue
            problems.append(f"scripts/ci/nightly-steps/{path.name} runs {target}, which this cmux tree does not have")
    return problems


class NightlyStepScriptPaths(unittest.TestCase):
    def test_every_called_script_exists_or_is_guarded(self):
        self.assertTrue(STEPS.is_dir(), STEPS)
        self.assertEqual(missing_calls(ROOT, STEPS), [])

    def test_the_detector_finds_an_unguarded_call_and_passes_a_guarded_one(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            steps = root / "scripts" / "ci" / "nightly-steps"
            steps.mkdir(parents=True)
            (root / "scripts" / "here.sh").write_text("")
            (steps / "a.sh").write_text("./scripts/here.sh\n./scripts/gone.sh x\nbash scripts/ci/gone2.sh\n")
            self.assertEqual(missing_calls(root, steps), [
                "scripts/ci/nightly-steps/a.sh runs scripts/ci/gone2.sh, which this cmux tree does not have",
                "scripts/ci/nightly-steps/a.sh runs scripts/gone.sh, which this cmux tree does not have",
            ])
            (steps / "a.sh").write_text("./scripts/here.sh\nif [[ -f ./scripts/gone.sh ]]; then ./scripts/gone.sh x; fi\n"
                                        "# bash scripts/ci/gone2.sh in a comment\n")
            self.assertEqual(missing_calls(root, steps), [])


if __name__ == "__main__":
    unittest.main()
