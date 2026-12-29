#!/usr/bin/env python3
"""The required status checks per branch (main's first), and the two ways this copy goes stale.

GitHub holds the real list in a repository ruleset. It is not in this tree, and
nobody who edits this file can see it change. `REQUIRED_CHECKS` below is a
mirror, and a mirror drifts in two directions that are each invisible on their
own:

  settings -> tree   an admin adds a required check and no pull request updates
                     the tuple. `tests/test_ci_merge_queue_required_checks.py`
                     keeps passing, because it only ever reads the tuple. Every
                     pull request afterwards sits on "Expected - Waiting for
                     status to be reported" for a context nothing produces,
                     and no check anywhere is red to say why.
  tree -> reality    a pull request renames the job behind a required check.
                     The tuple and the ruleset still agree with each other;
                     both now name something that no longer reports.

Only GitHub can answer either question, so this runs from
`.github/workflows/required-checks-drift.yml` on a schedule rather than from
the offline guard lane. Two endpoints answer it:

  GET /repos/{owner}/{repo}/rules/branches/{branch}
      the contexts the branch actually requires. This is the rulesets
      endpoint, not `branches/{branch}/protection/required_status_checks`:
      the protection endpoint needs `administration: read`, which pull request
      CI must not have, while this one reads with the repository's ordinary
      read scope and needs no token at all on a public repository.
  GET /repos/{owner}/{repo}/commits/{sha}/{check-runs,status}
      for the heads of recently merged pull requests, what actually reported
      there. A required context that reported on none of them is a name
      nothing produces, whatever the settings say.

Everything that decides is a pure function over already-fetched JSON; the
client at the bottom only fetches. Every one of those functions raises
`DriftCheckError` when it cannot establish an answer, and `main` treats that as
a failure. Reporting success from a reconciliation that could not read its
source would reintroduce exactly the silence this exists to break.
"""

from __future__ import annotations

import concurrent.futures
import dataclasses
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Iterable, Mapping
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_http  # noqa: E402  (a 403 rate limit, 429, 5xx or network error is asked again)


API = "https://api.github.com"
# How long one read may wait out a rate limit that names its end (the job's timeout-minutes is 10).
RATE_LIMIT_WAIT_S = 420.0
BRANCH = "main"

# A mirror of the `required_status_checks` rule on BRANCH. Regenerate with:
#   gh api repos/manaflow-ai/cmux/rules/branches/main \
#     --jq '[.[] | select(.type=="required_status_checks")
#            | .parameters.required_status_checks[].context] | sort'
REQUIRED_CHECKS = (
    "CLA Assistant",
    "CLA policy guard",
    "backend migrations applied",
    "web / Web status",
)

# Required checks are per branch: each branch's ruleset requires its own list, and a
# guard checks the list of the branch its checkout targets (checkout_branch below).
# Regenerate an entry with the command above, BRANCH replaced by the key.
REQUIRED_CHECKS_BY_BRANCH: dict[str, tuple[str, ...]] = {
    "main": REQUIRED_CHECKS,
    # feat-cmux-next's ruleset has no required_status_checks rule (its rules on
    # 2026-12-12: deletion, non_fast_forward, pull_request). It deleted the CLA
    # workflows (cmux#49088, cmux#75664), and nothing there requires web / Web status.
    "feat-cmux-next": (),
}

# The checked-in name of the branch a tree targets, beside the workflows. It is not
# under scripts/ci, so the ci-stable overlay never lays one branch's answer over another.
# Its .yml suffix (a bare YAML string) places it as data for the CI helper walk by suffix
# (_GITHUB_TABLE_SUFFIXES in detect_ci_change_areas.py): a _NON_RUNNING_FILES line there is
# under scripts/ci too, so the overlaid detector of the fleet and of CI never sees it.
BRANCH_MARKER = ".github/required-checks-branch.yml"
# Set to a REQUIRED_CHECKS_BY_BRANCH key to check that branch's list from any tree.
BRANCH_OVERRIDE_ENV = "CMUX_REQUIRED_CHECKS_BRANCH"
# The repository whose GITHUB_BASE_REF / GITHUB_REF name the tree's branch.
CMUX_REPOSITORY = "manaflow-ai/cmux"


def _branch_of_ref(ref: str | None) -> str | None:
    """The branch in GITHUB_REF: refs/heads/X, or the X of a merge queue's
    refs/heads/gh-readonly-queue/X/pr-N-SHA."""
    if not ref or not ref.startswith("refs/heads/"):
        return None
    name = ref.removeprefix("refs/heads/")
    if name.startswith("gh-readonly-queue/"):
        name = name.removeprefix("gh-readonly-queue/").rsplit("/", 1)[0]
    return name


def checkout_branch(root: Path | str, environ: Mapping[str, str] | None = None) -> str:
    """The branch whose required checks apply to the tree at ROOT.

    In order: CMUX_REQUIRED_CHECKS_BRANCH (an unknown name raises); in a
    manaflow-ai/cmux Actions run, a pull request's GITHUB_BASE_REF and a push's or
    merge queue's GITHUB_REF, each only when it names a branch in
    REQUIRED_CHECKS_BY_BRANCH (a stacked base such as lane/x falls through; another
    repository's run, cmux-infra's guards, names its own branches, not the tree's);
    the tree's BRANCH_MARKER (an unknown name raises); else main.
    """
    environ = os.environ if environ is None else environ
    override = (environ.get(BRANCH_OVERRIDE_ENV) or "").strip()
    if override:
        if override not in REQUIRED_CHECKS_BY_BRANCH:
            raise DriftCheckError(
                f"{BRANCH_OVERRIDE_ENV}={override!r} names no branch in REQUIRED_CHECKS_BY_BRANCH "
                f"({', '.join(sorted(REQUIRED_CHECKS_BY_BRANCH))})"
            )
        return override
    if environ.get("GITHUB_REPOSITORY") == CMUX_REPOSITORY:
        for candidate in (environ.get("GITHUB_BASE_REF"), _branch_of_ref(environ.get("GITHUB_REF"))):
            if candidate in REQUIRED_CHECKS_BY_BRANCH:
                return candidate
    try:
        marked = (Path(root) / BRANCH_MARKER).read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        return BRANCH
    if marked not in REQUIRED_CHECKS_BY_BRANCH:
        raise DriftCheckError(
            f"{BRANCH_MARKER} names {marked!r}, which REQUIRED_CHECKS_BY_BRANCH does not list"
        )
    return marked


def required_checks_for(root: Path | str, environ: Mapping[str, str] | None = None) -> tuple[str, ...]:
    """The required contexts of the branch the tree at ROOT targets."""
    return REQUIRED_CHECKS_BY_BRANCH[checkout_branch(root, environ)]

# How many recently merged pull request heads to ask about production. Each
# reads both paginated check endpoints. A required check reported on every one of these heads
# before its pull request could merge, so a context absent from all of them is
# strong evidence that nothing produces it -- while a single absence is not,
# since a path-filtered check legitimately skips most merges.
MERGED_PULL_SAMPLE = 10


class DriftCheckError(RuntimeError):
    """The reconciliation could not establish an answer. Never swallow this."""


def required_contexts(payload: Any) -> frozenset[str]:
    """Every context the rules endpoint's response requires; empty when no
    required_status_checks rule applies (feat-cmux-next's ruleset). An error body or
    a malformed rule still raises."""
    if not isinstance(payload, list):
        raise DriftCheckError(
            f"the rules endpoint answered with {type(payload).__name__}, not a list of rules: "
            f"{_excerpt(payload)}"
        )
    contexts: set[str] = set()
    for rule in payload:
        if not isinstance(rule, Mapping) or rule.get("type") != "required_status_checks":
            continue
        parameters = rule.get("parameters")
        required = parameters.get("required_status_checks") if isinstance(parameters, Mapping) else None
        if not isinstance(required, list):
            raise DriftCheckError(
                f"a required_status_checks rule has no list of checks: {_excerpt(rule)}"
            )
        for check in required:
            if not isinstance(check, Mapping) or not isinstance(check.get("context"), str):
                raise DriftCheckError(f"unrecognised required check entry: {_excerpt(check)}")
            contexts.add(check["context"])
    return frozenset(contexts)


def contexts_from_rules(payload: Any) -> frozenset[str]:
    """The contexts a branch requires, from the rules endpoint's response.

    Several rulesets can apply to one branch and each may require checks, so
    the contexts are unioned. An error body, a branch with no required-checks
    rule, or a rule requiring nothing all raise: each means protection is not
    what this file claims, and none of them is an answer.
    """
    if not isinstance(payload, list):
        raise DriftCheckError(
            f"the rules endpoint answered with {type(payload).__name__}, not a list of rules: "
            f"{_excerpt(payload)}"
        )
    contexts: set[str] = set()
    rules_seen = 0
    for rule in payload:
        if not isinstance(rule, Mapping) or rule.get("type") != "required_status_checks":
            continue
        rules_seen += 1
        parameters = rule.get("parameters")
        required = parameters.get("required_status_checks") if isinstance(parameters, Mapping) else None
        if not isinstance(required, list):
            raise DriftCheckError(
                f"a required_status_checks rule has no list of checks: {_excerpt(rule)}"
            )
        for check in required:
            if not isinstance(check, Mapping) or not isinstance(check.get("context"), str):
                raise DriftCheckError(f"unrecognised required check entry: {_excerpt(check)}")
            contexts.add(check["context"])
    if not rules_seen:
        raise DriftCheckError(
            f"no required_status_checks rule applies to {BRANCH}. Either protection was "
            "removed or this is reading the wrong branch; both need a human."
        )
    if not contexts:
        raise DriftCheckError(f"{BRANCH} has a required_status_checks rule that requires nothing")
    return frozenset(contexts)


def reported_contexts(check_runs: Any, statuses: Any) -> frozenset[str]:
    """What reported on one commit, across both kinds of check GitHub accepts.

    A required context can be an Actions check run or a legacy commit status.
    Reading only one endpoint would report every context of the other kind as
    a phantom, so both are unioned. A commit with neither is empty, not an
    error; a response that is not either shape is an error.
    """
    names: set[str] = set()
    runs = check_runs.get("check_runs") if isinstance(check_runs, Mapping) else None
    if not isinstance(runs, list):
        raise DriftCheckError(f"the check-runs endpoint answered with no run list: {_excerpt(check_runs)}")
    for run in runs:
        if isinstance(run, Mapping) and isinstance(run.get("name"), str):
            names.add(run["name"])
    reported = statuses.get("statuses") if isinstance(statuses, Mapping) else None
    if not isinstance(reported, list):
        raise DriftCheckError(f"the status endpoint answered with no status list: {_excerpt(statuses)}")
    for status in reported:
        if isinstance(status, Mapping) and isinstance(status.get("context"), str):
            names.add(status["context"])
    return frozenset(names)


@dataclasses.dataclass(frozen=True)
class Drift:
    """What disagrees, in the three ways it can."""

    unmirrored: tuple[str, ...]
    stale: tuple[str, ...]
    unproduced: tuple[str, ...]
    sampled: int

    def ok(self) -> bool:
        return not (self.unmirrored or self.stale or self.unproduced)

    def report(self) -> str:
        script = "scripts/ci/required_status_checks.py"
        if self.ok():
            return (
                f"PASS: {script} matches the {BRANCH} ruleset, and every required check "
                f"reported on the {self.sampled} merged pull request heads sampled."
            )
        lines = [f"FAIL: the required status checks on {BRANCH} and {script} disagree."]
        if self.unmirrored:
            lines += [
                "",
                f"  Required by GitHub, missing from REQUIRED_CHECKS: {', '.join(self.unmirrored)}",
                "    Every pull request now waits on these unless a workflow already produces",
                f"    them. Add them to {script} and give each one a producing job.",
            ]
        if self.stale:
            lines += [
                "",
                f"  In REQUIRED_CHECKS, no longer required by GitHub: {', '.join(self.stale)}",
                f"    Remove them from {script}; the merge-queue guard is spending an",
                "    assertion on a check that gates nothing.",
            ]
        if self.unproduced:
            lines += [
                "",
                f"  Required, and reported on none of the {self.sampled} sampled merged heads: "
                f"{', '.join(self.unproduced)}",
                "    Nothing produces this name. Either a producing job was renamed, or the",
                "    required context is a typo. Pull requests will hang on it.",
            ]
        return "\n".join(lines)


def findings(
    *,
    live: Iterable[str],
    committed: Iterable[str],
    reported_by_commit: Mapping[str, frozenset[str]],
) -> Drift:
    """Compare the live contexts against the tuple and against what reports.

    An empty sample raises. "No merged pull requests to look at, so nothing is
    wrong" is a verdict this function is not entitled to reach.
    """
    if not reported_by_commit:
        raise DriftCheckError(
            "no merged pull request heads were sampled, so whether each required check is "
            "produced could not be established"
        )
    live = frozenset(live)
    committed_set = frozenset(committed)
    ever_reported: set[str] = set()
    for names in reported_by_commit.values():
        ever_reported |= set(names)
    return Drift(
        unmirrored=tuple(sorted(live - committed_set)),
        stale=tuple(sorted(committed_set - live)),
        unproduced=tuple(sorted(live - ever_reported)),
        sampled=len(reported_by_commit),
    )


def _excerpt(payload: Any) -> str:
    text = json.dumps(payload, default=str)
    return text if len(text) <= 300 else text[:300] + "..."


def rate_limit_refusal(status: int, headers: Any, body: bytes) -> str | None:
    """"rate limited until HH:MMZ" when answer STATUS is GitHub's rate limit, never a permission refusal.

    cmux run 48988833293 (PR #81339, 2026-12-12 15:02Z) failed on "GET .../check-runs failed with HTTP 403":
    an installation limit worded like a permission 403, so it was read as the PR's own red. A real 403
    returns None and stays "failed with HTTP 403"."""
    if status not in (403, 429):
        return None
    until = gh_http.limited_until(headers)
    if until:
        return f"rate limited until {until}"
    lowered = body.lower()
    if status == 429 or b"rate limit" in lowered or b"abuse" in lowered:
        return "rate limited (GitHub named no reset)"
    return None


class GitHub:
    """Fetch only. A failed request raises rather than returning a default.

    `token` is the cmux-bot App's, with its own budget; a refused read (401, 403, 429) is asked once more as
    `fallback_token` (github.token), so the repository's shared GITHUB_TOKEN pool is only the fallback. The
    read token gives up on a named rate limit at once (rate_budget_s 0); only the last token waits it out."""

    REFUSED = (401, 403, 429)

    def __init__(self, repo: str, token: str | None, fallback_token: str | None = None) -> None:
        self.repo = repo
        self.token = token
        self.fallback_token = fallback_token if fallback_token and fallback_token != token else None

    def get(self, path: str) -> Any:
        tokens = [self.token] + ([self.fallback_token] if self.fallback_token else [])
        for index, token in enumerate(tokens):
            last = index == len(tokens) - 1
            status, body, resp_headers = self._read(path, token, RATE_LIMIT_WAIT_S if last else 0.0)
            if status < 400:
                try:
                    return json.loads(body.decode("utf-8"))
                except json.JSONDecodeError as error:
                    raise DriftCheckError(f"GET {path} failed: {error}") from error
            text = body.decode("utf-8", "replace")[:300]
            if not last and status in self.REFUSED:
                print(f"GET {path} refused on the read token (HTTP {status}); asking again with the workflow token")
                continue
            limited = rate_limit_refusal(status, resp_headers, body)
            if limited:
                raise DriftCheckError(
                    f"GET {path} {limited} (HTTP {status}): GitHub never served this read, so nothing was "
                    f"reconciled; rerun after the reset. Not a permission refusal: {text}"
                )
            raise DriftCheckError(f"GET {path} failed with HTTP {status}: {text}")
        raise AssertionError("unreachable")

    def _read(self, path: str, token: str | None, rate_budget_s: float) -> tuple[int, bytes, Any]:
        headers = {
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "cmux-required-checks-drift",
        }
        if token:
            headers["Authorization"] = f"Bearer {token}"
        request = urllib.request.Request(API + path, headers=headers, method="GET")
        # Through gh_http: cmux#79672's PR run (48976409048) went red on one 403 "API rate limit exceeded for
        # installation" that reset 5 min later. A rate limit that names its end is waited out within
        # RATE_LIMIT_WAIT_S (the job's timeout-minutes is 10); only a refusal that outlasts it is a failure.
        try:
            status, body, resp_headers = gh_http.request(request, 30, rate_budget_s=rate_budget_s)
        except (urllib.error.URLError, TimeoutError, ConnectionError, OSError) as error:
            raise DriftCheckError(f"GET {path} failed: {error}") from error
        return status, body, resp_headers

    def branch_rules(self, branch: str) -> Any:
        return self.get(f"/repos/{self.repo}/rules/branches/{urllib.parse.quote(branch)}")

    def _pages(self, path: str, key: str | None = None) -> Iterable[list[Any]]:
        # Bound the scheduled probe to 1,000 entries per endpoint. Raise rather
        # than silently truncate; increase the ceiling if production reaches it.
        for page in range(1, 11):
            payload = self.get(path if page == 1 else f"{path}&page={page}")
            items = payload if key is None else (
                payload.get(key) if isinstance(payload, Mapping) else None
            )
            if not isinstance(items, list):
                raise DriftCheckError(f"GET {path} answered with no list: {_excerpt(payload)}")
            yield items
            if len(items) < 100:
                return
        raise DriftCheckError(f"GET {path} exceeded the 10-page sample limit")

    def merged_heads(self, branch: str, limit: int) -> list[str]:
        query = urllib.parse.urlencode(
            {"state": "closed", "base": branch, "sort": "updated", "direction": "desc", "per_page": 100}
        )
        heads: list[str] = []
        for pulls in self._pages(f"/repos/{self.repo}/pulls?{query}"):
            for pull in pulls:
                if not isinstance(pull, Mapping) or not pull.get("merged_at"):
                    continue
                head = pull.get("head")
                sha = head.get("sha") if isinstance(head, Mapping) else None
                if isinstance(sha, str) and sha not in heads:
                    heads.append(sha)
                if len(heads) >= limit:
                    return heads
        if not heads:
            raise DriftCheckError(f"no merged pull requests into {branch} were found to sample")
        return heads

    def reported_on(self, sha: str) -> frozenset[str]:
        def fetch_runs() -> list[Any]:
            return [run for page in self._pages(
                f"/repos/{self.repo}/commits/{sha}/check-runs?per_page=100", "check_runs"
            ) for run in page]

        def fetch_statuses() -> list[Any]:
            return [status for page in self._pages(
                f"/repos/{self.repo}/commits/{sha}/status?per_page=100", "statuses"
            ) for status in page]

        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as executor:
            runs_fut = executor.submit(fetch_runs)
            statuses_fut = executor.submit(fetch_statuses)
            runs = runs_fut.result()
            statuses = statuses_fut.result()
        return reported_contexts({"check_runs": runs}, {"statuses": statuses})


def _summarise(report: str) -> None:
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary:
        return
    with open(summary, "a", encoding="utf-8") as handle:
        handle.write(f"## Required status checks on {BRANCH}\n\n```\n{report}\n```\n")


def main() -> int:
    repo = os.environ.get("GH_REPO") or os.environ.get("GITHUB_REPOSITORY")
    if not repo:
        print("FAIL: set GH_REPO (or GITHUB_REPOSITORY) to the owner/name to reconcile")
        return 1
    github = GitHub(
        repo, os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN"), os.environ.get("GH_FALLBACK_TOKEN")
    )
    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as executor:
            rules_fut = executor.submit(github.branch_rules, BRANCH)
            heads_fut = executor.submit(github.merged_heads, BRANCH, MERGED_PULL_SAMPLE)
            live = contexts_from_rules(rules_fut.result())
            heads = heads_fut.result()
        if len(heads) <= 1:
            reported = {sha: github.reported_on(sha) for sha in heads}
        else:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(heads))) as executor:
                results = list(executor.map(github.reported_on, heads))
            reported = dict(zip(heads, results))
        drift = findings(live=live, committed=REQUIRED_CHECKS, reported_by_commit=reported)
    except DriftCheckError as error:
        report = (
            f"FAIL: could not reconcile the required status checks on {BRANCH}: {error}\n"
            "  This is a failure, not a skip. Until it is readable, a required check could "
            "have been added with nothing in this repository able to notice."
        )
        print(report)
        _summarise(report)
        return 1
    report = drift.report()
    print(report)
    _summarise(report)
    return 0 if drift.ok() else 1


if __name__ == "__main__":
    sys.exit(main())
