#!/usr/bin/env python3
"""Workflow guards for two base reds of 2026-12-08.

- resolve-dispatch-ref.yml answers the run's own branch, named bare or as
  refs/heads/..., with no GitHub API call: frame pacing passes 'feat-cmux-next'
  and the call 403'd on a rate-limited token (run 48188583902).
- `lipo -verify_arch` takes one arch per call: llvm-lipo on the cv2 VM images,
  even as /usr/bin/lipo, reads a second arch as a second input file
  (Release macOS app, run 48193442812).
"""

from __future__ import annotations

import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS_DIR = ROOT / ".github" / "workflows"
MANUAL_REF_RESOLVER = WORKFLOWS_DIR / "resolve-dispatch-ref.yml"


def _resolver_step_script(step_id: str, workflow: Path = MANUAL_REF_RESOLVER) -> str:
    resolver = workflow.read_text(encoding="utf-8")
    start = resolver.index(f"        id: {step_id}\n")
    body = resolver[resolver.index("        run: |\n", start) + len("        run: |\n") :]
    lines = []
    for line in body.splitlines():
        if line and not line.startswith("          "):
            break
        lines.append(line[10:])
    return "\n".join(lines) + "\n"


def _run_resolver_step(step_id: str, requested: str, github_ref: str, tmp: Path,
                       workflow: Path = MANUAL_REF_RESOLVER) -> tuple[int, str]:
    # A python3 that records being run: any call is a GitHub API request.
    fake_bin = tmp / "bin"
    fake_bin.mkdir(exist_ok=True)
    marker = tmp / "api-called"
    fake = fake_bin / "python3"
    fake.write_text(f"#!/bin/sh\ntouch '{marker}'\nexit 1\n", encoding="utf-8")
    fake.chmod(0o755)
    output = tmp / "out"
    output.write_text("", encoding="utf-8")
    sha = "a" * 40
    env = {
        "PATH": f"{fake_bin}:/usr/bin:/bin",
        "REQUESTED_REF": requested,
        "GITHUB_REF": github_ref,
        "GITHUB_REPOSITORY": "manaflow-ai/cmux",
        "GITHUB_TOKEN": "unused",
        "DEFAULT_SHA": sha,
        "SHA": sha,
        "GITHUB_OUTPUT": str(output),
    }
    script = tmp / f"{step_id}.sh"
    script.write_text(_resolver_step_script(step_id, workflow), encoding="utf-8")
    done = subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True)
    called = marker.exists()
    if called:
        marker.unlink()
    return done.returncode, output.read_text(encoding="utf-8") + ("API" if called else "")


def test_resolver_reads_the_runs_own_branch_without_the_api() -> None:
    # Frame pacing passes the bare 'feat-cmux-next' on a feat-cmux-next run; the
    # API call that name made 403'd on a rate-limited token (run 48188583902).
    with tempfile.TemporaryDirectory() as raw:
        tmp = Path(raw)
        for requested in ("feat-cmux-next", "refs/heads/feat-cmux-next"):
            code, out = _run_resolver_step("resolve", requested, "refs/heads/feat-cmux-next", tmp)
            assert code == 0 and out == f"sha={'a' * 40}\n", (requested, code, out)
            code, out = _run_resolver_step("trust", requested, "refs/heads/feat-cmux-next", tmp)
            assert code == 0 and out == "trusted_ref=true\n", (requested, code, out)
        # Another branch still asks the API (and fails closed here).
        code, out = _run_resolver_step("resolve", "main", "refs/heads/feat-cmux-next", tmp)
        assert code != 0 and out.endswith("API"), (code, out)
        code, out = _run_resolver_step("trust", "main", "refs/heads/feat-cmux-next", tmp)
        assert out.endswith("API"), (code, out)

def test_resolvers_take_a_full_sha_without_the_api() -> None:
    # dev-build-try dispatches reload-build with a full SHA (a PR-only commit, 4fb62db7544...); the commits API call
    # 403'd on a token with 0 core requests left (run 48303801120). Every "Resolve requested revision" step answers a
    # full SHA itself; a short SHA or another ref still asks the API.
    full = "4fb62db7544e2bf1b6191d99daa323cf703b7f02"
    resolvers = [(MANUAL_REF_RESOLVER, "resolve"), (WORKFLOWS_DIR / "test-ios.yml", "target")]
    with tempfile.TemporaryDirectory() as raw:
        tmp = Path(raw)
        for workflow, step in resolvers:
            for requested in (full, full.upper()):
                code, out = _run_resolver_step(step, requested, "refs/heads/feat-cmux-next", tmp, workflow)
                assert code == 0 and out == f"sha={full}\n", (workflow.name, requested, code, out)
            code, out = _run_resolver_step(step, full[:11], "refs/heads/feat-cmux-next", tmp, workflow)
            assert code != 0 and out.endswith("API"), (workflow.name, code, out)


def test_every_resolve_step_has_the_full_sha_shortcut() -> None:
    # The class: a workflow that resolves a requested ref through the commits API must answer a full SHA first.
    offenders = []
    for path in sorted(WORKFLOWS_DIR.glob("*.y*ml")):
        text = path.read_text(encoding="utf-8")
        if "/commits/{encoded_ref}" in text and "^[0-9a-fA-F]{40}$" not in text:
            offenders.append(str(path.relative_to(ROOT)))
    assert not offenders, "answer a full 40-character SHA without the commits API:\n" + "\n".join(offenders)


# `-verify_arch A B`: two or more arch words after the flag on one line.
MULTI_ARCH_VERIFY = re.compile(r"-verify_arch\s+(arm64|x86_64|arm64e|i386)\s+(arm64|x86_64|arm64e|i386)\b")


def test_lipo_verify_arch_names_one_arch_per_call() -> None:
    offenders = []
    for path in sorted(WORKFLOWS_DIR.glob("*.y*ml")):
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if line.lstrip().startswith("#"):
                continue
            if MULTI_ARCH_VERIFY.search(line):
                offenders.append(f"{path.relative_to(ROOT)}:{number}: {line.strip()}")
    assert not offenders, "one arch per `lipo -verify_arch` call (llvm-lipo):\n" + "\n".join(offenders)


def main() -> int:
    test_resolver_reads_the_runs_own_branch_without_the_api()
    test_resolvers_take_a_full_sha_without_the_api()
    test_every_resolve_step_has_the_full_sha_shortcut()
    test_lipo_verify_arch_names_one_arch_per_call()
    print("PASS: resolver own-branch shortcut and one-arch lipo checks")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
