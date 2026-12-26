#!/usr/bin/env python3
"""A CI step lists the scripts it calls: a change to one of them runs the step (ci/steps.toml, ci/steps.d).

A step runs only when a change touches its `inputs`. A script its `run` calls but `inputs` does not cover can break the
step without the pull request that broke it running it. The names are read from the text of `run`: every tracked
script it spells, from the root or from a folder it changes into.
"""
from __future__ import annotations

import pathlib
import re
import subprocess
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402

SCRIPT = re.compile(r"[\w.@+-]*(?:/[\w.@+-]+)*\.(?:sh|bash|py|mjs|cjs|js|ts)\b")
FOLDER = re.compile(r"\bcd\s+[\"']?([\w./@+-]+)")
VARIABLE = re.compile(r"\$\{?\w+\}?/")
COMMENT = re.compile(r"(?m)^\s*#.*$")

# (step, script): why a change to the script need not run the step.
ALLOWED: dict[tuple[str, str], str] = {
    ("swift-canary", "scripts/ci/fleet_compile_result.py"): "stays off pull requests: it waits up to 25 min on the "
                                                            "build fleet (NEVER_ON_A_PULL_REQUEST, test_ci_step_table)",
    ("swift-canary", "scripts/ci/mac_tiers.py"): "stays off pull requests, as above",
    ("wire-files-landing", "scripts/cmux-next/base-autofix.sh"): "only named in the message of a red, never run",
}


def tracked(root: pathlib.Path = ROOT) -> frozenset[str]:
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, text=True, check=True).stdout
    return frozenset(out.split("\0"))


def called(run: str, files: frozenset[str]) -> set[str]:
    """The tracked scripts RUN names, from the root or from a folder it changes into."""
    text = VARIABLE.sub("/", COMMENT.sub("", run))
    folders = ["", *(f.strip("/") for f in FOLDER.findall(text))]
    found = set()
    for name in SCRIPT.findall(text):
        name = name.lstrip("/")
        for folder in folders:
            parts: list[str] = []
            for part in f"{folder}/{name}".split("/"):
                if part == ".." and parts:
                    parts.pop()
                elif part not in ("", ".", ".."):
                    parts.append(part)
            if "/".join(parts) in files:
                found.add("/".join(parts))
                break
    return found


def missing(steps: dict, files: frozenset[str]) -> list[tuple[str, str]]:
    """(step, script) for each script a step calls whose change does not run it. A manual step is run by name alone."""
    return sorted((name, script) for name, step in steps.items() if step.tier != "manual"
                  for script in called(step.run, files) if not ci_steps.routed(step, [script]))


class StepsListTheirScriptsTest(unittest.TestCase):
    def test_a_change_to_a_script_a_step_calls_runs_the_step(self) -> None:
        got = missing(ci_steps.load(ROOT / "ci" / "steps.toml").steps, tracked())
        new = [pair for pair in got if pair not in ALLOWED]
        self.assertEqual(new, [], "add each script to its step's `inputs`, or to ALLOWED with the reason:\n"
                         + "\n".join(f"  {name}: {script}" for name, script in new))
        self.assertEqual([pair for pair in ALLOWED if pair not in got], [], "no longer needed in ALLOWED")

    def test_called_reads_the_folder_and_skips_comments(self) -> None:
        files = frozenset({"scripts/a.sh", "web/scripts/b.py", "scripts/c.sh"})
        run = "# scripts/c.sh is not run\nbash scripts/a.sh\ncd web\npython3 scripts/b.py\n./missing.sh\n"
        self.assertEqual(called(run, files), {"scripts/a.sh", "web/scripts/b.py"})
        self.assertEqual(called("cd web\nbash ../scripts/a.sh\n", files), {"scripts/a.sh"})
        self.assertEqual(called('bash "$root/scripts/a.sh"\n', files), {"scripts/a.sh"})

    def test_missing_names_an_unlisted_script_only(self) -> None:
        def step(name: str, inputs: tuple[str, ...], **more: str) -> ci_steps.Step:
            doc = {"step": {name: {"job": "linux", "title": name, "about": name, "run": "bash scripts/a.sh\n",
                                   "timeout": 60, "inputs": list(inputs), **more}}, "jobs": {"linux": "x"}}
            return ci_steps.parse(doc).steps[name]

        files = frozenset({"scripts/a.sh"})
        steps = {s.name: s for s in (step("lists-it", ("scripts/a.sh",)), step("glob", ("scripts/**",)),
                                     step("forgot", ("web/**",)), step("by-hand", ("web/**",), tier="manual"))}
        self.assertEqual(missing(steps, files), [("forgot", "scripts/a.sh")])


if __name__ == "__main__":
    unittest.main()
