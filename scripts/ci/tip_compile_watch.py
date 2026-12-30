#!/usr/bin/env python3
"""The feat-cmux-next tip compile watch (cmux-next-tip-compile.yml): does the merged head compile, and when it
does not, which merge was the first that did not.

    tip_compile_watch.py watch --repo DIR --good SHA [--known-culprit SHA] --out FILE
    tip_compile_watch.py comment --result FILE --repo OWNER/NAME --run-url URL

Why: nothing compiled the merged head. A pull request's Rust compile runs at the land tier only, so a merge made
without the label lands with it skipped, and a compile that ran judged the pull request merged with the base it saw.
On 2026-12-01 the cmux-tui workspace did not compile on feat-cmux-next from 13:01Z to 16:03Z (cmux#71869, cmux#72029,
cmux#72025 and cmux#72047, each merged with its Rust compile skipped); each red was found by a later pull request's
own compile, and the one-line fix pull requests each stayed red on another's error until cmux#72198. Leo, 2026-12-01:
"why dont we run fast compile checks in PARALLEL to compiles?"

watch runs the whole-workspace compile at the tip (the command in $TIP_COMPILE_COMMAND; the workflow passes
cmux-tui-clippy-changed.py's whole-workspace run, the same units the clippy base seed holds warm). Green: done. Red:
it bisects the first-parent merges since the last green tip (--good, read from the ref the workflow records) that
touch a Rust input, each probe an in-place checkout and the same compile in the same warm target, and names the
first red one. A compile that fails with no rustc error under it (a killed compiler, a failed download) is no
verdict: nothing is named and nobody is told. A tip still red on a culprit an earlier run named (--known-culprit)
is not bisected again.

comment tells the culprit's pull request once (a marker comment), with the first errors and the two ways out.
It reports and holds nothing: no status is posted on any pull request and no merge waits on it.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Any, Callable, Optional
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

# The paths whose change can break the cmux-tui workspace's compile. A merge that touches none is never a suspect.
RUST_INPUTS = ("cmux-tui", "Native", "ghostty-next", ":(glob)**/*.rs", ":(glob)**/Cargo.toml", ":(glob)**/Cargo.lock")
# rustc's rendered error always has its `--> file:line:col` line under it; cargo's own `error:` lines (a killed
# compiler, a failed build script, a registry that did not answer) do not (fixit_handoff.py RED_MARK).
RED_MARK = re.compile(r"^error(\[E\d{4}\])?: [^\n]*\n\s*--> [^\n]*", re.M)
MAX_SUSPECTS = 64
MARKER = "<!-- tip-compile-watch:{sha} -->"
PR_IN_SUBJECT = re.compile(r"\(#(\d+)\)\s*$")

GREEN, RED, NO_VERDICT = "green", "red", "no-verdict"
# rustc's E0463 (can't find crate for `x`) and E0460 (found possibly newer version of crate `x`) are a target
# directory whose artifacts do not match: one the seed restore left half-written when its step was killed at its
# bound, or mixed builds. Never a source error a merge made: a crate the code names but does not depend on is E0432 or
# E0433. 2026-12-06/07: 6 of the 7 feat-cmux-next tip compile reds were these (runs 47713183681, 47754395166,
# 47787930244, 47801629777, 47832965190, 47854416097, each after "Seed the target from the base's clippy build has
# timed out after 8 minutes"), and each was bisected in that same target to an innocent merge.
STALE_TARGET = re.compile(r"^error\[E046[03]\]: ", re.M)


def classify(rc: int, text: str) -> str:
    """green on exit 0; red only when rustc itself reported an error in a target whose artifacts match; anything
    else (a killed compiler, a stale or half-written target) is no verdict."""
    if rc == 0:
        return GREEN
    if STALE_TARGET.search(text):
        return NO_VERDICT
    return RED if RED_MARK.search(text) else NO_VERDICT


def first_errors(text: str, limit: int = 5) -> list[str]:
    """The first distinct rustc errors, each as `error[E0000]: message` and its ` --> file:line:col` line."""
    seen: list[str] = []
    for match in RED_MARK.finditer(text):
        lines = [line.strip() for line in match.group(0).splitlines()]
        entry = f"{lines[0]}\n  {lines[-1]}"
        if entry not in seen:
            seen.append(entry)
        if len(seen) == limit:
            break
    return seen


def bisect(suspects: list[str], probe: Callable[[str], str]) -> tuple[Optional[str], str]:
    """The first red commit of SUSPECTS (oldest first; the commit before the first is green, the last is red), found
    with about log2(n) probes. A probe with no verdict ends the search with nothing named."""
    low, high = 0, len(suspects) - 1  # the culprit is in suspects[low..high]
    while low < high:
        middle = (low + high) // 2
        verdict = probe(suspects[middle])
        if verdict == NO_VERDICT:
            return None, f"the compile at {suspects[middle][:12]} gave no verdict"
        if verdict == RED:
            high = middle
        else:
            low = middle + 1
    return suspects[low], ""


def pr_of(subject: str) -> Optional[int]:
    """The pull request a squash merge's subject names: `title (#123)`."""
    match = PR_IN_SUBJECT.search(subject.strip())
    return int(match.group(1)) if match else None


def git(repo: Path, *args: str, check: bool = True) -> str:
    done = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True)
    if check and done.returncode:
        raise RuntimeError(f"git {' '.join(args)}: {done.stderr.strip()[:300]}")
    return done.stdout.strip()


def is_ancestor(repo: Path, older: str, newer: str) -> bool:
    return subprocess.run(["git", "-C", str(repo), "merge-base", "--is-ancestor", older, newer],
                          capture_output=True).returncode == 0


def suspects_since(repo: Path, good: str, tip: str) -> list[str]:
    """The first-parent commits after GOOD up to TIP that touch a Rust input, oldest first."""
    out = git(repo, "log", "--first-parent", "--reverse", "--format=%H", f"{good}..{tip}", "--", *RUST_INPUTS)
    return [line for line in out.splitlines() if line]


def compile_here(repo: Path, log: Path) -> tuple[int, str]:
    """Run $TIP_COMPILE_COMMAND in REPO, its output to the job log and to LOG."""
    command = os.environ.get("TIP_COMPILE_COMMAND") or \
        "cd cmux-tui && cargo check --locked --keep-going --workspace --all-targets"
    chunks: list[str] = []
    with log.open("w", encoding="utf-8", errors="replace") as sink:
        child = subprocess.Popen(["bash", "-c", command], cwd=repo, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 text=True, errors="replace", start_new_session=True)
        assert child.stdout is not None
        try:
            for line in child.stdout:
                sink.write(line)
                sys.stdout.write(line)
                chunks.append(line)
        finally:
            child.stdout.close()
        rc = child.wait()
    return rc, "".join(chunks)


def watch(args: argparse.Namespace) -> int:
    repo = Path(args.repo).resolve()
    logs = Path(args.logs)
    logs.mkdir(parents=True, exist_ok=True)
    tip = git(repo, "rev-parse", "HEAD")
    result: dict = {"tip": tip, "verdict": "", "culprit": "", "good": "", "pr": None, "subject": "", "errors": [],
                    "reason": "", "probes": 0, "suspects": 0}

    def finish() -> int:
        Path(args.out).write_text(json.dumps(result, indent=1, sort_keys=True) + "\n", encoding="utf-8")
        output = os.environ.get("GITHUB_OUTPUT")
        if output:
            with open(output, "a", encoding="utf-8") as sink:
                for key in ("verdict", "culprit", "good", "tip"):
                    sink.write(f"{key}={result[key]}\n")
                sink.write(f"pr={result['pr'] or ''}\n")
        summary = os.environ.get("GITHUB_STEP_SUMMARY")
        if summary:
            with open(summary, "a", encoding="utf-8") as sink:
                sink.write(summary_text(result) + "\n")
        print(summary_text(result), flush=True)
        return 0  # the job's own red comes from the step after, so the result is always written

    print(f"::group::compile the tip {tip[:12]}", flush=True)
    rc, text = compile_here(repo, logs / "tip.log")
    print("::endgroup::", flush=True)
    result["verdict"] = classify(rc, text)
    if result["verdict"] != RED:
        if result["verdict"] == NO_VERDICT:
            result["reason"] = f"the compile exited {rc} with no rustc error under it (a killed compiler or a failed setup)"
        return finish()
    result["errors"] = first_errors(text)

    good, known = args.good.strip(), args.known_culprit.strip()
    good_valid = bool(re.fullmatch(r"[0-9a-f]{40}", good))
    known_valid = bool(re.fullmatch(r"[0-9a-f]{40}", known))
    if not good_valid:
        result["reason"] = "no green tip is recorded on this branch yet, so there is no range to bisect"
        return finish()
    if known_valid:
        with ThreadPoolExecutor(max_workers=3) as pool:
            f_good_tip = pool.submit(is_ancestor, repo, good, tip)
            f_known_tip = pool.submit(is_ancestor, repo, known, tip)
            f_known_good = pool.submit(is_ancestor, repo, known, good)
            good_is_anc = f_good_tip.result()
            known_in_tip = f_known_tip.result()
            known_in_good = f_known_good.result()
    else:
        good_is_anc = is_ancestor(repo, good, tip)
        known_in_tip = False
        known_in_good = False
    if not good_is_anc:
        result["reason"] = "no green tip is recorded on this branch yet, so there is no range to bisect"
        return finish()
    result["good"] = good
    if known_valid and known_in_tip and not known_in_good:
        result["culprit"] = known
        result["reason"] = "still red on the culprit an earlier run named; not bisected again"
    else:
        suspects = suspects_since(repo, good, tip)
        result["suspects"] = len(suspects)
        if not suspects:
            result["reason"] = f"no merge since the last green tip {good[:12]} touches a Rust input"
            return finish()
        if len(suspects) > MAX_SUSPECTS:
            result["reason"] = f"{len(suspects)} Rust merges since the last green tip {good[:12]}; over {MAX_SUSPECTS}, not bisected"
            return finish()

        def probe(sha: str) -> str:
            result["probes"] += 1
            print(f"::group::bisect: compile {sha[:12]} {git(repo, 'log', '-1', '--format=%s', sha)}", flush=True)
            git(repo, "checkout", "--quiet", "--force", "--detach", sha)
            subprocess.run(["bash", "scripts/ci/init-submodule.sh", "ghostty-next"], cwd=repo, check=False)
            code, said = compile_here(repo, logs / f"probe-{sha[:12]}.log")
            print("::endgroup::", flush=True)
            verdict = classify(code, said)
            print(f"bisect: {sha[:12]} is {verdict}", flush=True)
            return verdict

        try:
            culprit, why = bisect(suspects, probe)
        finally:
            git(repo, "checkout", "--quiet", "--force", "--detach", tip, check=False)
        if culprit is None:
            result["reason"] = why
            return finish()
        result["culprit"] = culprit
    result["subject"] = git(repo, "log", "-1", "--format=%s", result["culprit"])
    result["pr"] = pr_of(result["subject"])
    return finish()


def summary_text(result: dict) -> str:
    tip = result["tip"][:12]
    if result["verdict"] == GREEN:
        return f"tip compile: {tip} compiles."
    if result["verdict"] == NO_VERDICT:
        return f"tip compile: no verdict at {tip}: {result['reason']}."
    lines = [f"tip compile: {tip} does not compile."]
    if result["culprit"]:
        lines.append(f"First red merge: {result['culprit'][:12]} {result['subject']}"
                     f" ({result['probes']} probes over {result['suspects']} Rust merges since the last green tip"
                     f" {result['good'][:12]})." + (f" {result['reason']}." if result["reason"] else ""))
    else:
        lines.append(f"First red merge not named: {result['reason']}.")
    lines += ["", "```", *result["errors"], "```"]
    return "\n".join(lines)


def comment_body(result: dict, run_url: str) -> str:
    sha = result["culprit"]
    errors = "\n".join(result["errors"]) or "(see the run)"
    return "\n".join([
        MARKER.format(sha=sha),
        f"The cmux-tui workspace stopped compiling on `feat-cmux-next` at this pull request's merge, `{sha[:12]}`"
        f" (the tip compile watch: the last green tip was `{result['good'][:12]}`, the tip `{result['tip'][:12]}` is red).",
        "",
        "```",
        errors,
        "```",
        "",
        "Its own checks passed on the base it was tested with; the merged head is what does not compile. Every pull"
        " request that reaches these crates is red on this until it is fixed, so one of:",
        "",
        "- fix forward: one pull request that fixes every error above, landed as soon as it compiles;",
        f"- revert: `gh pr revert {result['pr']}`.",
        "",
        f"Run: {run_url}",
    ])


def gh(*args: str, stdin: Optional[str] = None) -> subprocess.CompletedProcess:
    return run_bounded(["gh", *args], input=stdin, capture_output=True, text=True, timeout=120)


def gh_json(url: str) -> Any:
    """One `gh api` GET, parsed; a failed call raises RuntimeError with gh's stderr."""
    done = gh("api", url)
    if done.returncode:
        raise RuntimeError(done.stderr.strip())
    return json.loads(done.stdout)


def comment_bodies(repo: str, number: str) -> list[str]:
    """Every comment body on the pull request, one bounded page per `gh api` call (scripts/ci/gh_pages.py): the gh
    quota wrapper refuses an unbounded paginating call. Imported here, not at the top: watch runs from a copy of this
    file outside the tree, and only comment's job checks gh_pages.py out beside it."""
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import gh_pages  # noqa: E402

    return [str(c.get("body") or "") for c in gh_pages.items(gh_json, f"repos/{repo}/issues/{number}/comments")]


def comment(args: argparse.Namespace) -> int:
    result = json.loads(Path(args.result).read_text(encoding="utf-8"))
    if result.get("verdict") != RED or not result.get("culprit") or not result.get("pr"):
        print("tip compile: no culprit pull request to tell")
        return 0
    number, marker = str(result["pr"]), MARKER.format(sha=result["culprit"])
    try:
        seen = comment_bodies(args.repo, number)
    except (RuntimeError, ValueError, TypeError, AttributeError) as error:  # gh_pages.PageCapError is a ValueError
        print(f"::warning::tip compile: the comments of #{number} could not be read ({str(error)[:200]}); not told")
        return 0
    if any(marker in body for body in seen):
        print(f"tip compile: #{number} was already told of {result['culprit'][:12]}")
        return 0
    body = json.dumps({"body": comment_body(result, args.run_url)})
    sent = gh("api", "-X", "POST", f"repos/{args.repo}/issues/{number}/comments", "--input", "-", stdin=body)
    if sent.returncode:
        print(f"::warning::tip compile: the comment on #{number} failed ({sent.stderr.strip()[:200]})")
        return 0
    print(f"tip compile: told #{number} that {result['culprit'][:12]} is the first red merge")
    return 0


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="mode", required=True)
    one = sub.add_parser("watch")
    one.add_argument("--repo", default=".")
    one.add_argument("--good", default="")
    one.add_argument("--known-culprit", default="")
    one.add_argument("--out", required=True)
    one.add_argument("--logs", default=os.environ.get("RUNNER_TEMP", "/tmp") + "/tip-compile-logs")
    one.set_defaults(run=watch)
    two = sub.add_parser("comment")
    two.add_argument("--result", required=True)
    two.add_argument("--repo", required=True)
    two.add_argument("--run-url", default="")
    two.set_defaults(run=comment)
    args = parser.parse_args(argv)
    return args.run(args)


if __name__ == "__main__":
    sys.exit(main())
