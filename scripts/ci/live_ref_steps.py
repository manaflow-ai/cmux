#!/usr/bin/env python3
"""Put the "Run cmux-infra's CI scripts" step after every step of a cmux workflow that puts cmux's tree (and so its
copy of scripts/ci) in the workspace. Adjacent checkout and publication-tooling restore steps can share the overlay
after the restore. Consecutive copies of the same overlay in one job share the first step. A checkout can use the
previously overlaid scripts to replace the tree, so overlays separated by such a step are both needed.

Leo, 2026-12-09, on CI fixes that reach NIGHTLY only once the pin bump lands: "man ok i want us to not need ot rely on
this tho". The step body is STEP (one anchor, aliased after the first). Usage: live_ref_steps.py WORKFLOW.yml...

--check writes nothing and exits 1 naming each workflow with a missing or repeated step. cmux's nightly.yml lacked the step
after warm-checkout.sh hours after this generator learned it (#3394): nightly-next-one ran cmux's app-build-release.sh
without cmux-infra's --prepare-app-ffi and stopped on "CCmuxAppFFI has changed checksum" (run 48388771012).
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ANCHOR = "ci-infra-scripts"
# cmux NEXT nightly uses the checked-in, zero-network equivalent after d6f4a94b579.
# Treat that anchor as coverage too; both forms lay ci-infra scripts over the checkout.
OVERLAY_ANCHORS = frozenset({ANCHOR, "ci-infra-scripts-local"})
OVERLAY = Path(__file__).with_name("ci_infra_overlay.sh")
NAME = "Run cmux-infra's CI scripts at ci-stable (vars.CI_INFRA_PIN freezes it)"
# What puts cmux's scripts/ci in the workspace.
# nightly-steps/warm-checkout.sh moves a kept workspace to the build sha, so it puts that sha's scripts/ci back: run
# 48282852235's nightly-next-prebuild ran cmux's pinned nightly_build_state.py (359 commits behind ci-stable) after it.
TREE_RE = re.compile(r"actions/checkout@|\*a-checkout\b|&a-checkout\b|uses:\s*\./\.github/actions/mirror-checkout\b|unpack\.sh\" unpack"
                     r"|git checkout FETCH_HEAD -- |nightly-steps/warm-checkout\.sh")
RESTORE_PUBLISH_TOOLING = ('rm -rf "$GITHUB_WORKSPACE/.publish-tooling"'
                           ' && mv "$RUNNER_TEMP/publish-tooling" "$GITHUB_WORKSPACE/.publish-tooling"')
OTHER_REPO_RE = re.compile(r"^\s+repository:\s*(?!\$\{\{\s*github\.repository\s*\}\}|manaflow-ai/cmux\s*$)\S")
STEP_RE = re.compile(r"^(\s*)- (.*)$")
# --check is a ratchet: it enforces only the workflows already wired (basename). The step names no secret (cmux#79085:
# it reads cmux's public ci-infra/stable), so a fork or dependabot run takes it too; widen this list one workflow at a
# time, each in its own cmux PR. A listed workflow that still carries the anchor must have
# the step after every tree step, so removing a step from it goes red; one without the anchor yet is skipped (not wired
# on that ref: main has none until the feat-cmux-next wiring lands). Add a name here when its workflow is wired.
WIRED = ("nightly.yml",)
# cmux#78933 (Leo, 2026-12-09: "stop having these jobs have so much duplication"): in these workflows a job runs the
# overlay once, not after every tree step. The overlay lays ci-stable's scripts/ci over every cmux checkout in the
# workspace, so a job that puts cmux's tree there needs one overlay after its first tree step; a job without one gets
# it after its last tree step. A .publish-tooling restore lays a second copy of scripts/ci, so an overlay also follows
# the job's last restore. A job whose steps carry a "No live-ref step" comment (no secrets, a guest leg) is
# skipped. Consecutive repeats are still removed.
ONCE_PER_JOB = ("nightly.yml",)
# cmux#80393 moved the comment to a note the job links (`# Why: docs/ci/nightly-workflow-notes/...-no-live-ref-step-...md`).
OPT_OUT = re.compile(r"no[ -]live-ref[ -]step", re.I)
# cmux's signing claim, word for word (cmux tests/test_ci_signing_keychain_is_deleted_before_bundle_code.py
# CLAIM_COMMANDS). cmux's signing guard (tests/test_ci_signing_owned_mac.py rule 2) runs it before every step that
# names a secret, and this step names CI_INFRA_READ_TOKEN, so in a signing job the step comes right after the claim
# that follows the checkout: cmux#78155 put nightly-next-one's claim there and --check went red on every main run.
# Only a step whose keys are name and run, and whose run is one of these, sits between; anything else runs the tree's
# code before the overlay and gets the step before it.
CLAIM = "scripts/ci/signing-runner-claim.sh"
CLAIM_COMMANDS = frozenset({CLAIM, f"./{CLAIM}", f"bash {CLAIM}", f"bash .nightly-signing-control/{CLAIM}",
                            f"bash .publish-tooling/{CLAIM}"})
KEY_RE = re.compile(r"^\s*(?:- )?([\w-]+):\s*(.*?)\s*$")


# cmux#79019: nightly-next-one's claim runs only when the checkout put it there, else it echoes a fixed string. It runs
# nothing of the tree's but the claim, so it passes like the bare claim; any other guard, command or expansion does not.
GUARDED_CLAIM_RE = re.compile(r'if \[ -f (\S+) \]; then bash (\S+)\nelse echo "[^"$`\\]*"; fi')


GUARDED_RUN_RE = re.compile(r'if \[ -f (?P<f>\S+) \]; then bash (?P=f)\nelse echo "[^"$`\\]*"; fi\n')


def guarded_claim(lines: list[str]) -> bool:
    """A claim step whose run is the claim script when the tree has it, else one plain echo. cmux#79019 gave the
    signing job's early claim this form because no checkout has run yet on an owned Mac (run 48451980253 exited 127
    on the bare script); --check then went red on cmux's nightly.yml for every main and PR guards run. Only a name,
    shell: bash and that run qualify, the script being CLAIM, and the echo naming no variable or command."""
    body = [l for l in lines if l.strip() and not l.strip().startswith("#")]
    if len(body) == 5 and re.fullmatch(r"\s+shell: bash\s*", body[1]):
        del body[1]  # the step's shell is the runner's own bash either way
    if len(body) != 4:
        return False
    head = KEY_RE.match(body[0])
    if not head or head.group(1) != "name" or not re.fullmatch(r"\s+run: \|\s*", body[1]):
        return False
    m = GUARDED_RUN_RE.fullmatch("\n".join(l.strip() for l in body[2:]) + "\n")
    return bool(m) and m.group("f") in {CLAIM, f"./{CLAIM}"}


def bare_claim(lines: list[str]) -> bool:
    """Whether a step (its lines) is only a name and one of CLAIM_COMMANDS as its whole run, or cmux#79019's
    shell: bash step whose block run is that claim behind an if [ -f ] guard with a plain echo otherwise."""
    if guarded_claim(lines):
        return True
    keys, block, block_indent, in_block = {}, None, None, False
    for line in lines:
        s = line.strip()
        indent = len(line) - len(line.lstrip())
        if in_block and s:
            if block_indent is None:
                block_indent = indent
            if indent >= block_indent:
                block.append(line[block_indent:].rstrip())
                continue
            in_block = False
        if not s or s.startswith("#"):
            continue
        m = KEY_RE.match(line)
        if not m or m.group(1) in keys:
            return False
        keys[m.group(1)] = m.group(2)
        if m.group(1) == "run" and m.group(2) == "|":
            block, in_block = [], True
    if block is not None:
        g = GUARDED_CLAIM_RE.fullmatch("\n".join(block))
        return (set(keys) <= {"name", "shell", "run"} and keys.get("shell") == "bash" and g is not None
                and g.group(1) == g.group(2) and f"bash {g.group(2)}" in CLAIM_COMMANDS)
    return set(keys) <= {"name", "run"} and keys.get("run") in CLAIM_COMMANDS


def restores_publish_tooling(lines: list[str]) -> bool:
    """The standalone move puts a second copy of scripts/ci in the workspace without running its code."""
    body = [line.strip() for line in lines if line.strip() and not line.lstrip().startswith("#")]
    return (len(body) == 2 and body[0].startswith("- name: ")
            and body[1] == f"run: {RESTORE_PUBLISH_TOOLING}")


def step_text(indent: int, script: str, first: bool) -> list[str]:
    pad = " " * indent
    if not first:
        return [f"{pad}- *{ANCHOR}\n"]
    body = [f"{pad}- &{ANCHOR}\n",
            f"{pad}  name: {NAME}\n",
            f"{pad}  # Leo, 2026-12-09: \"man ok i want us to not need ot rely on this tho\" (the pin bump). cmux-infra's scripts/ci,\n",
            f"{pad}  # as publish_stable.py publishes them to this repo's public ci-infra/stable (RFD 0284), is laid over each cmux\n",
            f"{pad}  # checkout, so a CI fix there reaches this workflow with no cmux PR. Read anonymously: no secret in any job.\n",
            f"{pad}  # The ref is never a pull request's: ci-infra/stable, or vars.CI_INFRA_PIN (a full sha of it) to freeze it.\n",
            f"{pad}  # Generated by cmux-infra cmux/live_ref_steps.py from cmux/ci_infra_overlay.sh.\n",
            f"{pad}  timeout-minutes: 3\n",
            f"{pad}  working-directory: ${{{{ github.workspace }}}}\n",
            f"{pad}  shell: bash\n",
            f"{pad}  env:\n",
            f"{pad}    CI_INFRA_PIN: ${{{{ vars.CI_INFRA_PIN }}}}\n",
            f"{pad}  run: |\n"]
    body += [f"{pad}    {line}\n" if line else "\n" for line in script.rstrip("\n").split("\n")]
    return body


def steps(lines: list[str]):
    """(start, end, indent, steps key index) of each item under a `steps:` key."""
    out = []
    in_steps = None  # indent of the steps: key
    steps_start = None
    i = 0
    while i < len(lines):
        line = lines[i]
        stripped = line.strip()
        ind = len(line) - len(line.lstrip(" "))
        if stripped and not stripped.startswith("#") and in_steps is not None and ind <= in_steps \
                and not (ind == in_steps and stripped.startswith("- ")):
            in_steps = None
        # `steps: &prebuild-steps` too: nightly-next-prebuild's steps sit under an anchored key, and none got the step.
        if re.match(r"^\s*steps:\s*(&[\w-]+\s*)?(#.*)?$", line):
            in_steps = ind
            steps_start = i
            i += 1
            continue
        m = STEP_RE.match(line)
        if in_steps is not None and m and len(m.group(1)) in (in_steps, in_steps + 2):
            dash = len(m.group(1))
            j = i + 1
            while j < len(lines):
                s = lines[j].strip()
                d = len(lines[j]) - len(lines[j].lstrip(" "))
                if s and not s.startswith("#") and d <= dash:
                    break
                j += 1
            end = j
            while end > i + 1 and not lines[end - 1].strip():
                end -= 1
            out.append((i, end, dash, steps_start))
            i = j
            continue
        i += 1
    return out


def apply(text: str, script: str, once_per_job: bool = False) -> tuple[str, int]:
    lines = text.splitlines(keepends=True)
    tree_anchors: set[str] = set()
    found = steps(lines)
    restores = {start for start, end, _, _ in found if restores_publish_tooling(lines[start:end])}
    inserts: list[tuple[int, int]] = []
    duplicates: list[int] = []
    previous_overlay_job = None
    jobs: dict[int, dict] = {}  # steps key index -> first tree step, overlays, insert point after its last tree step
    overlay_aliases = {f"*{name}" for name in OVERLAY_ANCHORS}
    overlay_heads = {f"&{name}" for name in OVERLAY_ANCHORS} | overlay_aliases
    for index, (start, end, dash, steps_start) in enumerate(found):
        body = "".join(lines[start:end])
        head = lines[start].strip()[2:].strip()
        if head in overlay_aliases and previous_overlay_job == steps_start:
            duplicates.append(start)
        previous_overlay_job = steps_start if head in overlay_heads else None
        alias = re.fullmatch(r"\*([\w-]+)", head)
        anchor = re.match(r"&([\w-]+)", head)
        if alias:
            is_tree = alias.group(1) in tree_anchors
        else:
            is_tree = bool(TREE_RE.search(body)) and not any(OTHER_REPO_RE.match(l) for l in lines[start:end])
            if is_tree and anchor:
                tree_anchors.add(anchor.group(1))
        job = jobs.setdefault(steps_start, {"first": None, "overlays": [], "last": None, "end": end, "restore": None})
        job["end"] = end
        is_overlay = head in overlay_heads
        if is_overlay:
            job["overlays"].append(start)
        if is_tree and not is_overlay and job["first"] is None:
            job["first"] = start
        if start in restores:
            job["restore"] = start
        if not (is_tree or start in restores) or is_overlay:
            continue
        covered = False
        for next_index in range(index + 1, len(found)):
            next_start, next_end, _, next_steps_start = found[next_index]
            if next_steps_start != steps_start:
                break
            if next_start in restores or any(anchor in lines[next_start] for anchor in OVERLAY_ANCHORS):
                # The restore gets its own check. An overlay there covers both copies of scripts/ci.
                covered = True
                break
            if not bare_claim(lines[next_start:next_end]):
                break
            end = next_end
        if once_per_job:
            job["last"] = (end, dash)
        elif not covered:
            inserts.append((end, dash))
    if once_per_job:
        for steps_start, job in jobs.items():
            if job["first"] is None or job["last"] is None:
                continue
            if any(OPT_OUT.search(line) for line in lines[steps_start:job["end"]]):
                continue
            restore = job["restore"]
            if not any(at > job["first"] for at in job["overlays"]) or (
                    restore is not None and not any(at > restore for at in job["overlays"])):
                inserts.append(job["last"])
    has_def = any(f"- &{anchor}" in text for anchor in OVERLAY_ANCHORS)
    out = list(lines)
    for index in duplicates:
        out[index] = ""
    for k, (at, dash) in enumerate(sorted(inserts, reverse=True)):
        first = not has_def and k == len(inserts) - 1
        out[at:at] = step_text(dash, script, first)
    return "".join(out), len(inserts) + len(duplicates)


def main(argv: list[str]) -> int:
    script = OVERLAY.read_text()
    check = "--check" in argv
    missing = 0
    for name in (a for a in argv if a != "--check"):
        p = Path(name)
        if check and p.name not in WIRED:
            continue
        if check and not any(f"- &{anchor}" in p.read_text() for anchor in OVERLAY_ANCHORS):
            print(f"{name}: not wired on this ref yet; skipped")
            continue
        new, n = apply(p.read_text(), script, once_per_job=p.name in ONCE_PER_JOB)
        if check:
            if n:
                missing += n
                print(f"::error file={name}::{n} live-ref step(s) missing or repeated consecutively; "
                      f"run cmux-infra cmux/scripts/ci/live_ref_steps.py {name}")
            continue
        if n:
            p.write_text(new)
        print(f"{name}: {n} step(s) added or removed")
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
