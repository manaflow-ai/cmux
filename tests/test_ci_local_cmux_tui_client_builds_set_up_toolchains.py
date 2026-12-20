#!/usr/bin/env python3
"""A CI job that builds the cmux-tui client set on its runner sets up Rust and the tree's pinned Zig first.

scripts/cmux-next/build-cmux-tui-client.sh compiles cmux-tui with cargo, and ghostty-vt-sys's build.rs runs
`zig build` in ghostty-next with the Zig its build.zig.zon pins (0.17.0). A pool Mac's runner PATH may carry no
cargo and only an older zig (Homebrew's 0.16.0). The live code seed (cmux-next-live-code-seed.yml) built the client
with neither set up and failed on the Mac it reached: "cargo is required to build cmux-tui" (job 150769796949,
8e0d901d8bd7) and "ghostty-next pins Zig 0.17.0 ... no zig of that series was found" (job 150776456697,
c1f0f3c49463), while cloud-chat-proof.yml, cmux-next-pair-e2e-vm.yml and screen-share-remote-commands-timing.yml
install both before the same call.

Each job step that runs build-cmux-tui-client.sh must come after, or itself run first, a Rust setup
(scripts/install-rust-ci.sh or the setup-cmux-tui-rust action) and a pinned Zig install (scripts/install-zig-ci.sh,
scripts/ci/media_pinned_zig.sh or mlugg/setup-zig).
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

BUILDS = re.compile(r"(?m)^(?!\s*#).*scripts/cmux-next/build-cmux-tui-client\.sh")
RUST = re.compile(r"(?m)^(?!\s*#).*scripts/install-rust-ci\.sh")
ZIG = re.compile(r"(?m)^(?!\s*#).*(?:scripts/install-zig-ci\.sh|scripts/ci/media_pinned_zig\.sh)")


def step_sets_up(step: dict, pattern: re.Pattern[str], action: str) -> bool:
    return str(step.get("uses", "")).startswith(action) or bool(pattern.search(str(step.get("run", ""))))


def before_build(run: str, pattern: re.Pattern[str]) -> bool:
    """The setup runs in the build's own step, on a line before its first build-cmux-tui-client.sh."""
    build = BUILDS.search(run)
    found = pattern.search(run)
    return bool(build and found and found.start() < build.start())


def problems(doc: dict, name: str) -> list[str]:
    out = []
    for job_id, job in (doc.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        rust = zig = False
        for step in job.get("steps") or []:
            if not isinstance(step, dict):
                continue
            run = str(step.get("run", ""))
            if BUILDS.search(run):
                label = step.get("name") or "a run step"
                if not (rust or before_build(run, RUST)):
                    out.append(f"{name}: {job_id}: {label} builds the cmux-tui client with no Rust setup before it")
                if not (zig or before_build(run, ZIG)):
                    out.append(f"{name}: {job_id}: {label} builds the cmux-tui client with no pinned Zig before it")
            rust = rust or step_sets_up(step, RUST, "./.github/actions/setup-cmux-tui-rust")
            zig = zig or step_sets_up(step, ZIG, "mlugg/setup-zig@")
    return out


class LocalClientBuildsSetUpToolchainsTest(unittest.TestCase):
    def test_every_local_client_build_sets_up_rust_and_zig_first(self) -> None:
        found = []
        scanned = 0
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            text = path.read_text(encoding="utf-8")
            if not BUILDS.search(text):
                continue
            scanned += 1
            found += problems(_safe_load_yaml(text) or {}, path.name)
        self.assertGreater(scanned, 1, "the scan found the workflows that build the client")
        self.assertEqual(found, [])

    def test_a_missing_setup_is_named(self) -> None:
        doc = {"jobs": {"seed": {"steps": [{"name": "Build", "run": "scripts/cmux-next/build-cmux-tui-client.sh --print-path"}]}}}
        self.assertEqual(
            problems(doc, "w.yml"),
            [
                "w.yml: seed: Build builds the cmux-tui client with no Rust setup before it",
                "w.yml: seed: Build builds the cmux-tui client with no pinned Zig before it",
            ],
        )

    def test_setup_in_an_earlier_step_or_earlier_in_the_same_step_counts(self) -> None:
        earlier = {"jobs": {"j": {"steps": [
            {"uses": "./.github/actions/setup-cmux-tui-rust"},
            {"run": "./scripts/install-zig-ci.sh"},
            {"run": "scripts/cmux-next/build-cmux-tui-client.sh"},
        ]}}}
        same = {"jobs": {"j": {"steps": [{"run": "./scripts/install-rust-ci.sh\n"
                                                  "CMUX_ZIG=\"$(scripts/ci/media_pinned_zig.sh .)\"\n"
                                                  "scripts/cmux-next/build-cmux-tui-client.sh"}]}}}
        after = {"jobs": {"j": {"steps": [{"run": "scripts/cmux-next/build-cmux-tui-client.sh\n"
                                                   "./scripts/install-rust-ci.sh\n./scripts/install-zig-ci.sh"}]}}}
        self.assertEqual(problems(earlier, "w"), [])
        self.assertEqual(problems(same, "w"), [])
        self.assertEqual(len(problems(after, "w")), 2)


if __name__ == "__main__":
    unittest.main()
