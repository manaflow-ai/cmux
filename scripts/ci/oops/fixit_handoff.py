#!/usr/bin/env python3
"""fixit-handoff: a base or nightly type check that fixit-compile could not fix is reverted, not left for a fix agent.

    fixit_handoff.py signal [--dir DIR]                     `nofix=true|false` for $GITHUB_OUTPUT (the red's record)
    fixit_handoff.py find --red SHA --check web|webviews|cargo   a machine fix on the tip, else the culprit and its revert
    fixit_handoff.py land --culprit SHA --tip SHA --clear true|false [--patch FILE] ...   push it, or open its pull request

Leo, 2026-11-22: "should've been caught and fixed faster. hell, maybe even should've been automatic. how are our fixit
type things for lint errors and random nonsense?" and, at 06:01Z: "if the fix is clear i think you guys should be able
to unilaterally push commits directly." #49052 broke the webview type check on feat-cmux-next; fixit-compile saw the
error from 02:10Z in the nightly, logged "the red is left for a fix agent", and nothing picked it up until a human
pushed the fix at 05:06Z.

fixit_compile.py now writes a record (FIXIT_HANDOFF_OUT, else $RUNNER_TEMP/fixit-handoff) when a type check fails with
no machine fix. `signal` reads it in the job that ran the check; a separate job with only actions: write dispatches
.github/workflows/fixit-handoff.yml on feat-cmux-next (the nightly, the post-merge batch's web suite). There:

  find  (read-only job) the tip first: green means someone fixed it, and nothing happens. Otherwise, from the red
        commit back along feat-cmux-next's first parents, the type check at 1, 2, 4, ... commits back until one is
        green (at most --max-back), then a bisect between: the culprit is the first red commit after the last green.
        Then the culprit's revert on the tip, checked again. `clear` = one commit (not a merge), the revert applies
        cleanly and the type check is green with it.
  land  (the job with the routing App's token) commits the same revert on the same tip. Clear, not a teammate's
        (post_merge_batch.TEAMMATES) and FIXIT_HANDOFF not `pr`: a plain push to the branch (never forced, never
        retried another way). A refused push (a ruleset, a moved tip) is quoted in the summary with the rulesets
        that cover the branch, and the revert goes to its own pull request instead. Not clear, or a teammate's: the
        revert's own pull request (revert/pr-N, the post-merge batch's name, so the two never open two), held with
        TEAMMATE_HOLD for a teammate, for next-autoland to land pinned. A revert that conflicts opens nothing.

cargo (the cmux-tui-lib check, `cargo check --locked -p cmux-tui-lib --lib --tests`). Leo, 2026-11-29: "a lot of these
should be deterministic/should honestly block changes from going in, like this is lint level stuff you would've seen
block scompiles and thereforeshouldnt merge". #67401 made `error[E0365]: ChatName is private` on feat-cmux-next at
11:48Z and no fixer existed for a Rust red; a person fixed it in #67967 3 h 2 min later. For cargo, find first tries
the machine fixes on the tip (PATCHERS: fixit_compile's MachineApplicable plan, then clippy --fix): the first patch
that makes the check green is kept (`patched`), and land commits it on the tip instead of a revert. The bisect still
names the culprit for the message. Setup (the ghostty-next submodule, the crates) runs apart from the check, and a
nonzero exit with no compiler error (RED_MARK: a build script, a missing zig) is a ProbeError, never a red.

FIXIT_HANDOFF=0 (repository variable vars.FIXIT_HANDOFF) turns the whole hand-off off; `pr` keeps it but never pushes
to the branch directly.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import post_merge_batch as pmb  # noqa: E402

BRANCH = "feat-cmux-next"
WORKFLOW = "fixit-handoff.yml"
# The type check each check name runs in a probe worktree, from the directory named: (directory, setup, check).
# The setup (an install: a probe commit can change the lockfile; webviews also writes its gitignored page strings,
# as fast_gate_webviews_checks) is kept apart from the check, so a download that fails is never read as a red type
# check: a setup that fails twice stops the search with no culprit (ProbeError).
CHECKS = {
    "webviews": ("webviews", "bun install --frozen-lockfile >/dev/null && "
                             "{ [ ! -f scripts/pages/gen-strings.mjs ] || bun scripts/pages/gen-strings.mjs --best-effort "
                             ">/dev/null 2>&1 || true; }",
                 "bun run typecheck"),
    "web": ("web", "bun install --frozen-lockfile >/dev/null", "bun run typecheck"),
    # The Rust compile the base build jobs run (cmux-tui artifacts' "Build cmux-tui (Linux cross)", the machine
    # channel, the journey stub leg), as one cargo check of the crate that pulls in the workspace. Leo, 2026-11-29:
    # "this is lint level stuff you would've seen block scompiles". The setup is the probe commit's ghostty-next pin
    # (libghostty-vt for ghostty-vt-sys) and its locked crates; the target dir stays between probes (ignored by git
    # clean), so each probe after the first is an incremental check.
    "cargo": ("cmux-tui",
              "( cd .. && bash scripts/ci/init-submodule.sh ghostty-next >/dev/null 2>&1 ) && "
              "cargo fetch --locked >/dev/null 2>&1",
              "cargo check --locked -p cmux-tui-lib --lib --tests"),
}
# The checks whose red stops a build. cargo is the Rust compile the base build jobs run; webviews and web are
# source type checks only: the app build runs `vp build` with --skip-checks (scripts/build-webviews-app.sh), so a
# type error there never stops a build or the NIGHTLY. Leo, 2026-12-04, on a revert of #68753 for exactly such a
# red: "do we really need to reert 68753? if it's red but nonblocknig why not just... imrpove ti?". A red outside
# this set gets a fix-forward issue for the culprit's author, not a revert. FIXIT_REVERT_NONBLOCKING=1 restores
# the revert for every check.
BUILD_BLOCKING = {"cargo"}
FIX_FORWARD_LABEL = "fixit-fix-forward"
# A red the check must show to count as red: a cargo check killed for memory, or a toolchain download that failed
# inside it, prints no compiler error and is no verdict on the commit (ProbeError), not a culprit.
# rustc's rendered error always has its `--> file:line:col` line under it; cargo's own `error: failed to run custom
# build command` (an empty ghostty-next submodule, a missing zig) has none, and is a probe that could not run.
RED_MARK = {"cargo": re.compile(r"^error(\[E\d{4}\])?: [^\n]*\n\s*--> ", re.M)}
# The machine fixes tried at the red tip before any bisect, in order, for a check that has them. The first whose patch
# makes the whole check green on the tip is kept: the compiler's own MachineApplicable fix-its (fixit_compile.py,
# every error answered by exactly one), then clippy's --fix (the same applicability, lints included). Either one
# clears every error, so it adds none; it touches only what rustc itself rewrites.
PATCHERS = {
    "cargo": (
        ("fixit-compile", "python3 -I {here}/fixit_compile.py run --kind cargo --root {tree} --out {out} "
                          "--name tip --keep -- {check}"),
        ("clippy-fix", "cargo clippy --fix --allow-dirty --allow-staged --allow-no-vcs --locked -p cmux-tui-lib "
                       "--lib --tests"),
    ),
}
MAX_BACK = 64
BOT = ("cmux fixit-handoff", "41898282+github-actions[bot]@users.noreply.github.com")
RULESET_REFUSAL = re.compile(r"GH0\d\d|rule violation|protected branch|ruleset", re.I)


def mode() -> str:
    """FIXIT_HANDOFF: 0 (off), pr (a pull request only), else on."""
    value = (os.environ.get("FIXIT_HANDOFF") or "").strip().lower()
    return "off" if value in {"0", "off", "false"} else "pr" if value == "pr" else "on"


def handoff_dir() -> Path | None:
    if os.environ.get("FIXIT_HANDOFF_OUT"):
        return Path(os.environ["FIXIT_HANDOFF_OUT"])
    if os.environ.get("RUNNER_TEMP"):
        return Path(os.environ["RUNNER_TEMP"]) / "fixit-handoff"
    return None


def git(*argv: str, cwd: Path) -> str:
    return pmb.git(*argv, cwd=cwd)


def say(text: str, summary_path: str | None = None) -> None:
    pmb.summary(summary_path, f"fixit-handoff: {text}")


# ---- find -----------------------------------------------------------------------------------------------------------

class ProbeError(RuntimeError):
    """A probe whose setup (the install) failed: no verdict on that commit, so no culprit is chosen."""


class Prober:
    """One worktree the type check runs in, moved from commit to commit (node_modules stays, ignored by git clean)."""

    def __init__(self, repo: Path, check_dir: str, command: str, setup: str = "", red_mark: re.Pattern | None = None):
        self.repo, self.check_dir, self.command, self.setup = repo, check_dir, command, setup
        self.red_mark = red_mark
        self.holder = Path(tempfile.mkdtemp(prefix="fixit-handoff-"))
        self.tree = self.holder / "tree"
        self.results: dict[str, bool] = {}
        self.log: list[str] = []

    def __enter__(self) -> "Prober":
        return self

    def __exit__(self, *_exc) -> None:
        subprocess.run(["git", "-C", str(self.repo), "worktree", "remove", "--force", str(self.tree)],
                       capture_output=True)
        shutil.rmtree(self.holder, ignore_errors=True)

    def _goto(self, sha: str) -> None:
        if not self.tree.exists():
            git("worktree", "add", "--quiet", "--detach", str(self.tree), sha, cwd=self.repo)
        else:
            git("checkout", "--quiet", "--force", "--detach", sha, cwd=self.tree)
            git("clean", "-fdq", cwd=self.tree)

    def run(self) -> bool:
        """True green, False a red type check. The setup runs first, twice at most; a setup that still fails raises
        ProbeError instead of counting as red (a failed download must not name a healthy commit the culprit)."""
        cwd = self.tree / self.check_dir
        if self.setup:
            for attempt in (1, 2):
                setup = subprocess.run(["bash", "-c", self.setup], cwd=cwd, capture_output=True, text=True)
                if setup.returncode == 0:
                    break
            else:
                head = git("rev-parse", "HEAD", cwd=self.tree).strip()
                tail = (setup.stderr + setup.stdout).strip()[-400:]
                raise ProbeError(f"the type check's setup failed twice at {head[:12]} (exit {setup.returncode}): "
                                 f"{tail}")
        out = subprocess.run(["bash", "-c", self.command], cwd=cwd, capture_output=True, text=True)
        if out.returncode and self.red_mark is not None and not self.red_mark.search(out.stderr + out.stdout):
            head = git("rev-parse", "HEAD", cwd=self.tree).strip()
            tail = (out.stderr + out.stdout).strip()[-400:]
            raise ProbeError(f"the check failed at {head[:12]} (exit {out.returncode}) with no compiler error: {tail}")
        return out.returncode == 0

    def patch(self, tip: str, patchers, out_dir: Path) -> tuple[str, str]:
        """(name, git diff) of the first patcher whose edits make the check green on the tip, else ("", "").
        Each starts from the clean tip; the tree is put back to the tip after each."""
        cwd = self.tree / self.check_dir
        for name, template in patchers:
            self._goto(tip)
            command = template.format(here=HERE, tree=self.tree, out=out_dir, check=self.command)
            env = {**os.environ, "FIXIT_HANDOFF_OUT": str(out_dir / "records"), "FIXIT_COMPILE": "1"}
            env.pop("GITHUB_STEP_SUMMARY", None)
            subprocess.run(["bash", "-c", command], cwd=cwd, capture_output=True, text=True, env=env)
            diff = git("diff", "--binary", "--no-color", cwd=self.tree)
            green = bool(diff.strip()) and self.run()
            self.log.append(f"{name} at {tip[:12]}: {'green' if green else 'no fix' if not diff.strip() else 'red'}")
            print(f"fixit-handoff: {name} at {tip[:12]}: {self.log[-1].split(': ', 1)[1]}", flush=True)
            if green:
                self._goto(tip)
                return name, diff
        self._goto(tip)
        return "", ""

    def green(self, sha: str) -> bool:
        if sha not in self.results:
            self._goto(sha)
            self.results[sha] = self.run()
            self.log.append(f"{sha[:12]} {'green' if self.results[sha] else 'red'}")
            print(f"fixit-handoff: type check at {sha[:12]}: {'green' if self.results[sha] else 'red'}", flush=True)
        return self.results[sha]

    def revert_green(self, tip: str, culprit: str) -> tuple[bool, bool]:
        """(applies, green): the culprit's revert committed on the tip, then the type check."""
        self._goto(tip)
        parents = git("rev-list", "--parents", "-n1", culprit, cwd=self.tree).split()[1:]
        mainline = ["-m", "1"] if len(parents) > 1 else []
        done = subprocess.run(["git", "-c", f"user.name={BOT[0]}", "-c", f"user.email={BOT[1]}", "revert", "--no-edit",
                               *mainline, culprit], cwd=self.tree, capture_output=True, text=True)
        if done.returncode:
            subprocess.run(["git", "revert", "--abort"], cwd=self.tree, capture_output=True)
            return False, False
        return True, self.run()


def find_culprit(prober: Prober, chain: list[str]) -> tuple[str, str] | None:
    """(good, culprit) along CHAIN (the red commit first, then its first parents, newest to oldest): the newest green
    found 1, 2, 4, ... back, then a bisect to the first red after it. None: nothing green within CHAIN."""
    red_at, step = 0, 1
    good_at = None
    while step < len(chain):
        if prober.green(chain[step]):
            good_at = step
            break
        red_at, step = step, step * 2
    if good_at is None:
        last = len(chain) - 1
        if last <= red_at or not prober.green(chain[last]):
            return None
        good_at = last
    # chain[red_at] is red, chain[good_at] green; narrow to adjacent.
    while good_at - red_at > 1:
        mid = (red_at + good_at) // 2
        if prober.green(chain[mid]):
            good_at = mid
        else:
            red_at = mid
    return chain[good_at], chain[red_at]


def pr_number(subject: str) -> str:
    match = pmb.PR_RE.search(subject)
    return match.group(1) if match else ""


def find(repo: Path, branch_tip: str, red: str, check: str, command: str | None, max_back: int,
         setup: str | None = None, patchers=None, patch_out: Path | None = None) -> dict:
    """The machine patch at the tip, if one clears the check; the culprit (see find_culprit) and its revert's verdict.
    A probe that cannot run (ProbeError) names no culprit (a patch found before it stands: it was checked green)."""
    check_dir, default_setup, default_cmd = CHECKS[check]
    if setup is None:
        setup = "" if command else default_setup  # a custom --check-cmd brings its own setup
    if patchers is None:
        patchers = PATCHERS.get(check, ())
    result = {"culprit": "", "good": "", "tip": branch_tip, "pr": "", "subject": "", "clear": "false",
              "verified": "false", "reason": "", "patch": "", "patcher": ""}
    with Prober(repo, check_dir, command or default_cmd, setup, RED_MARK.get(check)) as prober:
        try:
            return _find(repo, branch_tip, red, check, max_back, prober, result, patchers, patch_out)
        except ProbeError as err:
            result.update(culprit="", good="", pr="", subject="", clear="false", verified="false",
                          reason=f"a probe could not run, so no culprit is named: {err}",
                          probes=", ".join(prober.log))
            return result


def _chain(repo: Path, branch_tip: str, red: str, max_back: int, prober: Prober) -> list[str]:
    """The commits to search, newest first: from the reported red commit (the tip when it is not on the branch, or
    checks green here) back along first parents."""
    on_branch = subprocess.run(["git", "merge-base", "--is-ancestor", red, branch_tip], cwd=repo).returncode == 0
    start = red if on_branch else branch_tip
    if start != branch_tip and prober.green(start):
        start = branch_tip  # the reported red commit checks green here: start from the tip, which is red
    return git("rev-list", "--first-parent", f"--max-count={max_back + 1}", start, cwd=repo).split()


def _find(repo: Path, branch_tip: str, red: str, check: str, max_back: int, prober: Prober, result: dict,
          patchers=(), patch_out: Path | None = None) -> dict:
    if prober.green(branch_tip):
        result["reason"] = f"the {check} type check is green at the tip {branch_tip[:12]}: already fixed"
        return result
    if patchers:
        # A fix forward the compiler itself writes beats a revert: nobody's change is undone. Tried at the tip
        # before any bisect; the bisect still runs, to name whose change it fixes.
        with tempfile.TemporaryDirectory(prefix="fixit-handoff-patch-") as scratch:
            patcher, diff = prober.patch(branch_tip, patchers, Path(scratch))
        if diff:
            path = patch_out or (prober.holder.parent / f"fixit-handoff-{branch_tip[:12]}.patch")
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(diff)
            result.update(patch=str(path), patcher=patcher, clear="true", verified="true",
                          reason=f"{patcher}'s patch on the tip {branch_tip[:12]} makes the {check} check green")
            try:
                found = find_culprit(prober, _chain(repo, branch_tip, red, max_back, prober))
            except ProbeError:
                found = None
            if found:
                good, culprit = found
                subject = git("log", "-1", "--format=%s", culprit, cwd=repo).strip()
                result.update(culprit=culprit, good=good, pr=pr_number(subject), subject=subject)
                result["reason"] += f"; the red came in with {culprit[:12]} (last green {good[:12]})"
            result["probes"] = ", ".join(prober.log)
            return result
    chain = _chain(repo, branch_tip, red, max_back, prober)
    found = find_culprit(prober, chain)
    if found is None:
        result["reason"] = f"no green {check} type check in the {len(chain) - 1} commits before {chain[0][:12]}"
        result["probes"] = ", ".join(prober.log)
        return result
    good, culprit = found
    subject = git("log", "-1", "--format=%s", culprit, cwd=repo).strip()
    parents = git("rev-list", "--parents", "-n1", culprit, cwd=repo).split()[1:]
    applies, green = prober.revert_green(branch_tip, culprit)
    result.update(culprit=culprit, good=good, pr=pr_number(subject), subject=subject,
                  verified="true" if green else "false")
    if len(parents) > 1:
        result["reason"] = f"{culprit[:12]} is a merge commit: not a one-commit revert"
    elif not applies:
        result["reason"] = f"reverting {culprit[:12]} conflicts with the tip {branch_tip[:12]}"
    elif not green:
        result["reason"] = f"the {check} type check is still red with {culprit[:12]} reverted on the tip"
    else:
        result["clear"] = "true"
        result["reason"] = (f"{culprit[:12]} is the first red commit after {good[:12]}; its revert on the tip "
                            f"{branch_tip[:12]} is green")
    result["applies"] = "true" if applies else "false"
    result["probes"] = ", ".join(prober.log)
    return result


def cmd_find(args: argparse.Namespace) -> int:
    repo = Path(args.repo_dir).resolve()
    tip = git("rev-parse", args.tip or "HEAD", cwd=repo).strip()
    red = git("rev-parse", args.red or tip, cwd=repo).strip()
    if mode() == "off":
        say("FIXIT_HANDOFF=0: off", args.summary)
        pmb.write_outputs(args.github_output, {"culprit": ""})
        return 0
    patch_out = Path(args.patch_out) if args.patch_out else (
        Path(os.environ["RUNNER_TEMP"]) / "fixit-handoff-patch" / "fix.patch" if os.environ.get("RUNNER_TEMP") else None)
    patchers = () if args.no_patch else None
    result = find(repo, tip, red, args.check, args.check_cmd, args.max_back, patchers=patchers, patch_out=patch_out)
    result["patched"] = "true" if result.get("patch") else "false"
    say(f"{args.check} type check red at {red[:12]}: {result['reason']}", args.summary)
    if result.get("probes"):
        say(f"probes: {result['probes']}", args.summary)
    pmb.write_outputs(args.github_output, {k: v for k, v in result.items() if k != "probes"})
    print(json.dumps(result, sort_keys=True))
    return 0


# ---- land -----------------------------------------------------------------------------------------------------------

def redact(text: str, token: str) -> str:
    text = re.sub(r"x-access-token:[^@\s]+@", "x-access-token:***@", text)
    return text.replace(token, "***") if token else text


def rulesets(repo: str, branch: str, api=pmb.gh_api) -> list[str]:
    """The rulesets that cover BRANCH, by name, with their rule types (best effort: a read that fails says so)."""
    try:
        rules = api(f"repos/{repo}/rules/branches/{branch}") or []
    except RuntimeError as err:
        return [f"(the branch's rules could not be read: {str(err)[-200:]})"]
    by_id: dict[int, list[str]] = {}
    for rule in rules:
        by_id.setdefault(rule.get("ruleset_id"), []).append(rule.get("type", "?"))
    def _ruleset_label(item: tuple[int, list[str]]) -> str:
        rid, types = item
        try:
            name = (api(f"repos/{repo}/rulesets/{rid}") or {}).get("name") or "?"
        except RuntimeError:
            name = "?"
        return f"{name} (ruleset {rid}: {', '.join(sorted(set(types)))})"

    items = list(by_id.items())
    if len(items) > 1:
        with ThreadPoolExecutor(max_workers=min(8, len(items))) as pool:
            return list(pool.map(_ruleset_label, items))
    return [_ruleset_label(item) for item in items]


def direct_push(push_url: str, branch: str, cwd: Path, run=subprocess.run) -> tuple[bool, str]:
    """One plain push of HEAD to the branch: never forced, never retried."""
    out = run(["git", "push", "--porcelain", push_url, f"HEAD:refs/heads/{branch}"], cwd=cwd, capture_output=True,
              text=True)
    return out.returncode == 0, (out.stderr + out.stdout).strip()


def revert_body(args: argparse.Namespace, author: str, who: str, pushed_refusal: str) -> str:
    land = (f"This revert is {author}'s to land or close; no agent lands it." if author else
            "The base-break rule restores the base first: next-autoland lands this pinned; reland the change with "
            "its fix.")
    verified = (f"Its revert on the tip `{args.tip[:12]}` makes the {args.check} type check green."
                if args.verified == "true" else
                f"The {args.check} type check was not green with only this revert on the tip `{args.tip[:12]}` "
                f"({args.reason}); look before landing.")
    parts = ([pmb.TEAMMATE_HOLD.format(login=author)] if author else []) + [
        f"Reverts {who} (`{args.culprit}`): the {args.check} type check went red on {args.branch} with it "
        f"(last green `{args.good[:12] or '?'}`), and fixit-compile found no machine fix ({args.origin or 'run unknown'}). "
        + verified,
        land + " If the red is not this change's, close this and say so.",
    ]
    if pushed_refusal:
        parts.append("The direct push of this revert to the branch was refused:\n\n```\n" + pushed_refusal + "\n```")
    parts.append("Opened by .github/workflows/fixit-handoff.yml (scripts/ci/oops/fixit_handoff.py land).")
    return "\n\n".join(parts)


def culprit_owner(repo: str, culprit: str, pr: str, api=pmb.gh_api) -> str:
    """The teammate whose change the culprit is ("" when it is nobody's on TEAMMATES), so their revert opens held.
    With a PR number, its author (post_merge_batch.merged_by_teammate). Without one (a commit pushed straight to the
    branch, no `(#N)`), the commit's own GitHub author and committer. A commit whose author cannot be read or has no
    GitHub login counts as a teammate's: a held revert costs a human glance, a pushed one can break the rule."""
    if pr:
        return pmb.merged_by_teammate(repo, pr, api=api)
    try:
        commit = api(f"repos/{repo}/commits/{culprit}") or {}
    except RuntimeError:
        return "the culprit's author (unread)"
    author = (commit.get("author") or {}).get("login") or ""
    committer = (commit.get("committer") or {}).get("login") or ""
    for login in (author, committer):
        if login in pmb.TEAMMATES:
            return login
    return "" if author else "the culprit's author (unknown)"


def land_patch(args: argparse.Namespace, cwd: Path, out: dict, api=pmb.gh_api, push=direct_push,
               start=pmb.start_branch, push_branch=pmb.push_branch) -> dict:
    """The machine patch find checked green on the tip, committed on that tip: pushed to the branch directly (it
    undoes nobody's change, so no teammate holds it), else (FIXIT_HANDOFF=pr, a refused push) its own pull request
    fixit/<check>-<tip>."""
    patcher = args.patcher or "a machine fix"
    culprit = args.culprit
    subject = git("log", "-1", "--format=%s", culprit, cwd=cwd).strip() if culprit else ""
    pr = pr_number(subject)
    who = f"#{pr}" if pr else (f"`{culprit[:12]}`" if culprit else "")
    branch_name = f"fixit/{args.check}-{args.tip[:12]}"
    owner = args.repo.split("/")[0]
    existing = api(f"repos/{args.repo}/pulls?state=open&head={owner}:{branch_name}") or []
    if existing:
        out.update(action="exists", url=existing[0].get("html_url", ""))
        return out
    git("checkout", "--quiet", "--force", "--detach", args.tip, cwd=cwd)
    applied = subprocess.run(["git", "apply", "--index", str(Path(args.patch).resolve())], cwd=cwd,
                             capture_output=True, text=True)
    if applied.returncode:
        out.update(action="conflict", note=f"the {patcher} patch does not apply on {args.tip[:12]}: "
                                           f"{applied.stderr.strip()[-300:]}")
        return out
    title = (f"fixit-handoff: {patcher} fixes the {args.check} check on {args.branch}"
             + (f" (red since {who})" if who else ""))
    message = (f"{title}\n\nThe {args.check} check went red on {args.branch}"
               + (f" with {who} (`{culprit}`, last green `{args.good[:12]}`)" if culprit else "")
               + f". {patcher}'s patch on the tip `{args.tip[:12]}` makes it green; no change is reverted. "
               + f"{args.reason}. {args.origin}".rstrip())
    git("-c", f"user.name={BOT[0]}", "-c", f"user.email={BOT[1]}", "commit", "--quiet", "-m", message, cwd=cwd)
    refusal = ""
    if mode() == "on":
        ok, text = push(args.push_url, args.branch, cwd)
        text = redact(text, os.environ.get("PUSH_TOKEN", ""))
        if ok:
            out.update(action="pushed", pushed=git("rev-parse", "HEAD", cwd=cwd).strip(), kind="patch")
            return out
        refusal = text[-3000:]
        if RULESET_REFUSAL.search(text):
            names = rulesets(args.repo, args.branch, api=api)
            refusal += "\n\nRulesets on " + args.branch + ": " + ("; ".join(names) or "none read")
        out["refusal"] = refusal
    start(args.repo, branch_name, args.tip)
    push_branch(args.push_url, f"+HEAD:refs/heads/{branch_name}")
    body = [message.split("\n\n", 1)[1],
            "next-autoland lands this pinned; the fix is the compiler's own (MachineApplicable), checked green on "
            "the tip before it was opened."]
    if refusal:
        body.append("The direct push of this fix to the branch was refused:\n\n```\n" + refusal + "\n```")
    body.append("Opened by .github/workflows/fixit-handoff.yml (scripts/ci/oops/fixit_handoff.py land --patch).")
    created = api(f"repos/{args.repo}/pulls", method="POST",
                  fields={"head": branch_name, "base": args.branch, "title": title, "body": "\n\n".join(body)}) or {}
    label_nightly(args.repo, created, api=api)
    out.update(action="pr", url=created.get("html_url", ""), kind="patch")
    return out


def fix_forward(args: argparse.Namespace, out: dict, pr: str, who: str, subject: str, api=pmb.gh_api) -> dict:
    """A red that stops no build: no revert. One open issue (never a second for the same change) tells the culprit's
    author to fix it forward, and is assigned to them when their login is readable."""
    title = f"fixit-handoff: fix forward the {args.check} type check on {args.branch} ({who})"
    open_issues = api(f"repos/{args.repo}/issues?state=open&labels={FIX_FORWARD_LABEL}&per_page=100") or []
    for issue in open_issues:
        if issue.get("title") == title and "pull_request" not in issue:
            out.update(action="exists", url=issue.get("html_url", ""))
            return out
    author = ""
    if pr:
        try:
            author = ((api(f"repos/{args.repo}/pulls/{pr}") or {}).get("user") or {}).get("login") or ""
        except RuntimeError:
            author = ""
    body = (f"The {args.check} type check went red on {args.branch} at {who} (`{args.culprit}`, \"{subject}\"). It "
            f"stops no build and no NIGHTLY (the app build runs `vp build` only), so it is not reverted: fix it forward "
            f"in a pull request, keeping the change's behaviour, with no `any` and no check disabled.\n\n"
            f"Leo, 2026-12-04: \"if it's red but nonblocknig why not just... imrpove ti?\"\n\n"
            f"{args.reason}. {args.origin}".rstrip())
    fields = {"title": title, "body": body, "labels": [FIX_FORWARD_LABEL]}
    if author:
        fields["assignees"] = [author]
    try:
        created = api(f"repos/{args.repo}/issues", method="POST", fields=fields) or {}
    except RuntimeError as error:
        # An agent author (a coding agent's PR) cannot be assigned with the App's installation token: GitHub answers
        # 403 "Assigning agents is not supported with GitHub App installation tokens", and the land job went red on
        # feat-cmux-next (2026-12-09, runs 48271640273, 48289009068). The issue still opens, naming the author.
        if "assignees" not in fields or "ssign" not in str(error):
            raise
        print(f"fixit-handoff: assigning {author} refused ({str(error)[-160:]}); opening the issue unassigned",
              file=sys.stderr)
        fields.pop("assignees")
        fields["body"] = f"{body}\n\nAuthor: `{author}` (not assignable with the App's token)."
        created = api(f"repos/{args.repo}/issues", method="POST", fields=fields) or {}
    out.update(action="fix-forward", url=created.get("html_url", ""), author=author)
    return out


def label_nightly(repo: str, created: dict, api=pmb.gh_api) -> None:
    """The opened fix or revert unblocks the NIGHTLY (a red feat-cmux-next holds it): label it pmb.NIGHTLY_LABEL, so an
    App approves its head at compile-green (leo-workspace tools/review_approve.py). Leo, 2026-12-04: "we cant have
    approval holds for these. we need to remove these in thsi case". A refused label is one stderr line."""
    number = str(created.get("number") or str(created.get("html_url") or "").rstrip("/").rsplit("/", 1)[-1])
    if not number.isdigit():
        return
    try:
        api(f"repos/{repo}/issues/{number}/labels", method="POST", fields={"labels": [pmb.NIGHTLY_LABEL]})
    except RuntimeError as err:
        print(f"label {pmb.NIGHTLY_LABEL} on #{number}: {err}", file=sys.stderr)


def land(args: argparse.Namespace, api=pmb.gh_api, push=direct_push, start=pmb.start_branch,
         push_branch=pmb.push_branch) -> dict:
    """Commit the revert on the tested tip, then push it or open its pull request. Returns what happened."""
    cwd = Path(args.repo_dir).resolve()
    out = {"action": "none", "url": "", "pushed": "", "refusal": ""}
    if mode() != "off" and getattr(args, "patch", ""):
        return land_patch(args, cwd, out, api=api, push=push, start=start, push_branch=push_branch)
    if mode() == "off" or not args.culprit:
        out["note"] = "off" if args.culprit else "no culprit"
        return out
    meta = git("log", "-1", "--format=%P%n%s", args.culprit, cwd=cwd).splitlines()
    parents = meta[0].split() if meta else []
    subject = meta[1].strip() if len(meta) > 1 else ""
    pr = pr_number(subject)
    who = f"#{pr}" if pr else f"`{args.culprit[:12]}`"
    branch_name = f"revert/pr-{pr}" if pr else f"revert/fixit-{args.culprit[:12]}"
    owner = args.repo.split("/")[0]
    existing = api(f"repos/{args.repo}/pulls?state=open&head={owner}:{branch_name}") or []
    if existing:
        out.update(action="exists", url=existing[0].get("html_url", ""))
        return out
    if args.check not in BUILD_BLOCKING and os.environ.get("FIXIT_REVERT_NONBLOCKING") != "1":
        return fix_forward(args, out, pr, who, subject, api=api)
    git("checkout", "--quiet", "--force", "--detach", args.tip, cwd=cwd)
    mainline = ["-m", "1"] if len(parents) > 1 else []
    done = subprocess.run(["git", "-c", f"user.name={BOT[0]}", "-c", f"user.email={BOT[1]}", "revert", "--no-edit",
                           *mainline, args.culprit], cwd=cwd, capture_output=True, text=True)
    if done.returncode:
        subprocess.run(["git", "revert", "--abort"], cwd=cwd, capture_output=True)
        out.update(action="conflict", note=f"reverting {args.culprit[:12]} conflicts with {args.tip[:12]}")
        return out
    message = git("log", "-1", "--format=%B", "HEAD", cwd=cwd).rstrip()
    message += (f"\n\nfixit-handoff: the {args.check} type check went red on {args.branch} at {who}; fixit-compile found "
                f"no machine fix. {args.reason}. {args.origin}".rstrip())
    git("-c", f"user.name={BOT[0]}", "-c", f"user.email={BOT[1]}", "commit", "--quiet", "--amend", "-m", message,
        cwd=cwd)
    author = culprit_owner(args.repo, args.culprit, pr, api=api)
    refusal = ""
    if args.clear == "true" and not author and mode() == "on":
        ok, text = push(args.push_url, args.branch, cwd)
        text = redact(text, os.environ.get("PUSH_TOKEN", ""))
        if ok:
            out.update(action="pushed", pushed=git("rev-parse", "HEAD", cwd=cwd).strip())
            return out
        refusal = text[-3000:]
        if RULESET_REFUSAL.search(text):
            names = rulesets(args.repo, args.branch, api=api)
            refusal += "\n\nRulesets on " + args.branch + ": " + ("; ".join(names) or "none read")
        out["refusal"] = refusal
    title = f'Revert "{subject}" (fixit-handoff: {args.check} type check red on {args.branch})'
    start(args.repo, branch_name, args.tip)
    push_branch(args.push_url, f"+HEAD:refs/heads/{branch_name}")
    created = api(f"repos/{args.repo}/pulls", method="POST",
                  fields={"head": branch_name, "base": args.branch, "title": title,
                          "body": revert_body(args, author, who, refusal)}) or {}
    if not author:  # a teammate's held revert is theirs: no agent labels it (post_merge_batch TEAMMATE_HOLD)
        label_nightly(args.repo, created, api=api)
    out.update(action="held" if author else "pr", url=created.get("html_url", ""), author=author)
    return out


def cmd_land(args: argparse.Namespace) -> int:
    out = land(args)
    action = out["action"]
    if out.get("kind") == "patch" or (args.patch and action in {"exists", "conflict"}):
        what = f"the {args.patcher or 'machine'} fix"
        if action == "pushed":
            say(f"pushed {what} to {args.branch} directly: `{out['pushed'][:12]}` ({args.reason})", args.summary)
        elif action == "pr":
            if out["refusal"]:
                say(f"the direct push to {args.branch} was refused:\n\n```\n{out['refusal']}\n```", args.summary)
            say(f"fix pull request: {out['url']}", args.summary)
        elif action == "exists":
            say(f"a fix pull request is already open: {out['url']}", args.summary)
        else:
            say(f"nothing pushed or opened: {out.get('note', action)}", args.summary)
    elif action == "pushed":
        say(f"pushed the revert of `{args.culprit[:12]}` to {args.branch} directly: `{out['pushed'][:12]}` "
            f"({args.reason})", args.summary)
    elif action in {"pr", "held"}:
        if out["refusal"]:
            say(f"the direct push to {args.branch} was refused:\n\n```\n{out['refusal']}\n```", args.summary)
        say(f"revert pull request{' (held: ' + out.get('author', '') + ')' if action == 'held' else ''}: {out['url']}",
            args.summary)
    elif action == "fix-forward":
        say(f"the {args.check} red stops no build, so no revert: fix-forward issue {out['url']}", args.summary)
    elif action == "exists":
        say(f"a revert pull request or fix-forward issue is already open: {out['url']}", args.summary)
    else:
        say(f"nothing pushed or opened: {out.get('note', action)}", args.summary)
    pmb.write_outputs(args.github_output, {k: str(v) for k, v in out.items() if k != "refusal"})
    return 0


# ---- signal ---------------------------------------------------------------------------------------------------------

def cmd_signal(args: argparse.Namespace) -> int:
    where = Path(args.dir) if args.dir else handoff_dir()
    records = sorted(where.glob("*.json")) if where and where.is_dir() else []
    print(f"nofix={'true' if records else 'false'}")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("signal")
    p.add_argument("--dir")
    p.set_defaults(func=cmd_signal)

    def common(p: argparse.ArgumentParser) -> None:
        p.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"))
        p.add_argument("--repo-dir", default=".")
        p.add_argument("--branch", default=BRANCH)
        p.add_argument("--check", choices=sorted(CHECKS), default="webviews")
        p.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT"))
        p.add_argument("--summary", default=os.environ.get("GITHUB_STEP_SUMMARY"))

    p = sub.add_parser("find")
    common(p)
    p.add_argument("--red", default="")
    p.add_argument("--tip", default="")
    p.add_argument("--check-cmd", default=None, help="the type check (bash), run in the check's directory")
    p.add_argument("--max-back", type=int, default=MAX_BACK)
    p.add_argument("--patch-out", default="", help="where a machine patch that clears the check is written "
                                                    "(default $RUNNER_TEMP/fixit-handoff-patch/fix.patch)")
    p.add_argument("--no-patch", action="store_true", help="skip the machine patch; bisect and revert only")
    p.set_defaults(func=cmd_find)

    p = sub.add_parser("land")
    common(p)
    p.add_argument("--culprit", default="")
    p.add_argument("--tip", required=True)
    p.add_argument("--good", default="")
    p.add_argument("--clear", default="false")
    p.add_argument("--verified", default="false")
    p.add_argument("--reason", default="")
    p.add_argument("--origin", default="")
    p.add_argument("--push-url", default="origin")
    p.add_argument("--patch", default="", help="a machine patch find checked green on the tip: committed instead of "
                                               "the revert")
    p.add_argument("--patcher", default="")
    p.set_defaults(func=cmd_land)

    args = parser.parse_args(argv)
    pmb.API_WAIT_BUDGET["seconds"] = 300.0
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
