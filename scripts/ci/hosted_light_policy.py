#!/usr/bin/env python3
"""The hosted light-job exception: which declared light jobs may run on hosted Ubuntu, and with which secrets.

`.github/runners.json` `hosted_light_jobs` and `portable_light_jobs` declare the few jobs that may take hosted
Ubuntu on attempt 1 and a measured retry after it. hosted_light_policy() checks each declaration never reaches a
release environment, a signing secret, hosted macOS or an undeclared label, and returns the exact `runs-on` lines
tests/test_ci_self_hosted_guard.sh exempts.

This was the security half of scripts/ci/runner_routing_table.py. It moved here unchanged (RFD 0106 removal row
R3) so the routing table can be deleted without dropping the credential guard.

Usage:
  python3 scripts/ci/hosted_light_policy.py hosted-light-lines
"""
# guard-inputs: .github/workflows/

from __future__ import annotations

import json
import re
import sys
from pathlib import Path
from typing import Any, Iterable

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

sys.path.append(str(Path(__file__).resolve().parents[2] / "tests"))
import workflow_jobs  # noqa: E402 - tests/workflow_jobs.py, the one reader of a job's runs-on

ROOT = Path(__file__).resolve().parents[2]
MAP_PATH = ROOT / ".github" / "runners.json"
WORKFLOWS = ROOT / ".github" / "workflows"

def nightly_reservation(term: str) -> bool:
    """The explicit all-nightly reservation, restricted to NEXT and attempt one.

    This exception is not a general permission to route a variable before fleet
    admission. The exact label is enabled only after its managed runner enrolls.
    """
    parts = [part.strip() for part in _split_top(term, "&&")]
    return (len(parts) == 5 and parts[0] == "github.repository == 'manaflow-ai/cmux'"
            and parts[1] in ("needs.decide.outputs.track == 'nightly-next'",
                             "github.ref == 'refs/heads/nightly-next'")
            and parts[2] == "github.run_attempt == 1"
            and parts[3] in [f"vars.CI_NIGHTLY_ONLY_RUNNER == '{label}'" for label in NIGHTLY_ONLY_LABELS]
            and parts[4] == "vars.CI_NIGHTLY_ONLY_RUNNER")


# The owned nightly-only pool, by its glaeda- name and its RFD 0185 version-free twin (cmux-ci#1663 issues both on
# every runner), so nightly.yml can move to mac-nightly-only. Leo, 2026-12-13: "we should deprecate the galeda naming
# things".
NIGHTLY_ONLY_LABELS = ("mac-nightly-only", "glaeda-nightly-only-m4pro")  # glaeda alias while runners carry it

# What a picker gives a runs-on: a picker or placement job's output, or a label the caller of a reusable
# workflow (or a dispatcher) chose. The capability map (`fromJSON(needs.runners.outputs.map).<key>`) is
# not one: it names one fixed label per key, whatever that label's queue holds.
PICKER_OUTPUT = re.compile(r"(?<![\w.])(?:needs\.[\w-]+\.outputs\.(?!map\b)[\w-]+|inputs\.[\w-]+)(?![\w-])")


# A value term that is a boolean, not a label: a negation, a comparison or a predicate call.
BOOLEAN_TERM = re.compile(r"^(?:!|(?:contains|startsWith|endsWith|always|success|failure|cancelled)\s*\()",
                          re.IGNORECASE)


COMPARISON = ("==", "!=", "<=", ">=", "<", ">")


def _picker_value_term(term: str) -> bool:
    """Whether a value term yields a picker's label: it reads a picker output, as itself or through an
    index or a call (`fromJSON(needs.p.outputs.runners)['label']`), and is not a boolean."""
    if BOOLEAN_TERM.match(term) or any(len(_split_top(term, op)) > 1 for op in COMPARISON):
        return False
    return PICKER_OUTPUT.search(re.sub(r"'(?:[^']|'')*'", "''", term)) is not None


EXPRESSION = gh_expressions.EXPRESSION  # a tokenizer: a `}}` in a string literal does not end it


CALL = re.compile(r"^([A-Za-z]\w*)\((.*)\)$", re.DOTALL)


def _split_top(text: str, operator: str) -> list[str]:
    """`text` split on `operator` outside parentheses, brackets and quotes."""
    parts, depth, quoted, start, index = [], 0, False, 0, 0
    while index < len(text):
        char = text[index]
        if char == "'":
            quoted = not quoted
        elif not quoted and char in "([":
            depth += 1
        elif not quoted and char in ")]":
            depth -= 1
        elif not quoted and depth == 0 and text.startswith(operator, index):
            parts.append(text[start:index])
            index += len(operator)
            start = index
            continue
        index += 1
    parts.append(text[start:])
    return parts


def _unwrap(text: str) -> str:
    text = text.strip()
    while text.startswith("(") and text.endswith(")") and len(_split_top(text[1:-1], ")")) == 1 \
            and _balanced(text[1:-1]):
        text = text[1:-1].strip()
    return text


def _balanced(text: str) -> bool:
    depth, quoted = 0, False
    for char in text:
        if char == "'":
            quoted = not quoted
        elif not quoted and char == "(":
            depth += 1
        elif not quoted and char == ")":
            depth -= 1
            if depth < 0:
                return False
    return depth == 0


def value_terms(expression: str) -> list[str]:
    """The terms of one GitHub expression that can become its value: the last `&&` operand of each `||`
    alternative, with groups opened and `fromJSON(...)` read through. A term used only as a condition
    (`needs.x.outputs.ok == 'true' && 'label'`) is not one."""
    terms = []
    for alternative in _split_top(_unwrap(expression), "||"):
        alternative = _unwrap(alternative)
        if len(_split_top(alternative, "||")) > 1:
            terms += value_terms(alternative)
            continue
        value = _unwrap(_split_top(alternative, "&&")[-1])
        if len(_split_top(value, "||")) > 1 or len(_split_top(value, "&&")) > 1:
            terms += value_terms(value)
            continue
        call = CALL.match(value)
        if call and call.group(1).lower() == "fromjson":
            terms += value_terms(call.group(2))
        else:
            terms.append(value)
    return terms


def action_expressions(text: str) -> Iterable[str]:
    """GitHub expressions, whose quoted strings may contain the closing token."""
    offset = 0
    while (start := text.find("${{", offset)) >= 0:
        index, quoted = start + 3, False
        while index < len(text):
            if text[index] == "'":
                if quoted and text[index:index + 2] == "''":
                    index += 2
                    continue
                quoted = not quoted
            elif not quoted and text[index:index + 2] == "}}":
                yield text[start + 3:index]
                offset = index + 2
                break
            index += 1
        else:
            raise ValueError("unterminated GitHub expression")


def referenced_secrets(value: Any) -> set[str]:
    """Literal secret references in expressions; reject dynamic/context-wide access."""
    if isinstance(value, dict):
        return set().union(*(referenced_secrets(v) for v in value.values())) if value else set()
    if isinstance(value, list):
        return set().union(*(referenced_secrets(v) for v in value)) if value else set()
    if not isinstance(value, str):
        return set()
    names: set[str] = set()
    for expression in action_expressions(value):
        # Keep quoted literals whole so text that merely says secrets.NAME is
        # not a credential access. GitHub escapes a quote by doubling it.
        tokens = re.findall(r"'(?:[^']|'')*'|[A-Za-z_][A-Za-z0-9_]*|[^\s]", expression)
        for index, token in enumerate(tokens):
            if token.lower() != "secrets" or index > 0 and tokens[index - 1] == ".":
                continue
            tail = tokens[index + 1:]
            if len(tail) >= 2 and tail[0] == "." and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", tail[1]):
                names.add(tail[1].upper())
            elif len(tail) >= 3 and tail[0] == "[" and tail[2] == "]" and re.fullmatch(r"'[A-Za-z_][A-Za-z0-9_]*'", tail[1]):
                names.add(tail[1][1:-1].upper())
            else:
                raise ValueError("secret references must name one literal declared secret")
    return names


FORK_PR_BLACKSMITH = re.compile(
    r"github\.event_name == 'pull_request' && github\.event\.pull_request\.head\.repo\.full_name != github\.repository"
    r" && 'blacksmith-\d+vcpu-ubuntu-2404'")


# The CI_TRUSTED_RUNNER selector (main's scripts/ci/validate-cla-policy.rb), split at its top-level `||`. A
# declared light job whose workflow cannot read RUNNER_POOLS may retry on it.
TRUSTED_SELECTOR_TAIL = [
    "contains(fromJSON('[\"blacksmith-2vcpu-ubuntu-2404\",\"blacksmith-4vcpu-ubuntu-2404\"]'), "
    "vars.CI_TRUSTED_RUNNER) && vars.CI_TRUSTED_RUNNER",
    "'blacksmith-4vcpu-ubuntu-2404'",
]


EPHEMERAL_MIRROR_TERM = re.compile(
    r"contains\(fromJSON\('\[\"blacksmith-\d+vcpu-ubuntu-2404\"(?:,\"blacksmith-\d+vcpu-ubuntu-2404\")*\]'\), "
    r"vars\.LINUX_RUNNER\) && vars\.LINUX_RUNNER")


# A pool read wrapped for forks, `(<fork pull request> && '<label>' || fromJSON(vars.RUNNER_POOLS).<pool>)`: a fork's
# run gets no variables, so it keeps the label; every other run reads the pool. Forks are outside this exception.
FORK_WRAPPED_POOL_READ = re.compile(
    r"\((?:" + FORK_PR_BLACKSMITH.pattern + r") \|\| (fromJSON\(vars\.RUNNER_POOLS\)\.[a-z0-9_]+)\)")


def _routing_environment(environment: object) -> bool:
    """No environment, `ci-routing-agent` (plain, or as {name, deployment: false}, which logs no deployment on the
    PR), or one expression whose only values are those two."""
    if environment in (None, "", "ci-routing-agent", {"name": "ci-routing-agent", "deployment": False}):
        return True
    if not isinstance(environment, str):
        return False
    expressions = EXPRESSION.findall(environment)
    if len(expressions) != 1 or EXPRESSION.sub("", environment).strip():
        return False
    values = value_terms(expressions[0].strip())
    return bool(values) and all(value in ("'ci-routing-agent'", "''") for value in values)


def hosted_light_policy(map_path: Path = MAP_PATH, workflows: Path = WORKFLOWS) -> tuple[list[str], list[str]]:
    """Validate the central light-job exception and emit exact shell-guard lines.

    Existing fork-only routes stay outside this exception. A declaration never
    permits a release environment, signing key, hosted Mac, or arbitrary label.
    """
    document = json.loads(map_path.read_text())
    declarations = document.get("hosted_light_jobs", {})
    bootstraps = document.get("portable_light_jobs", {})
    classes = document.get("job_classes", {})
    if not isinstance(declarations, dict) or not isinstance(bootstraps, dict):
        return ["hosted_light_jobs and portable_light_jobs must be objects"], []
    declarations = {**declarations, **bootstraps}
    problems, allowed, seen = [], [], set()
    fork = "github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04'"
    hosted = "github.run_attempt == 1 && 'ubuntu-24.04'"
    paid = {"'blacksmith-8vcpu-ubuntu-2404'", "'blacksmith-16vcpu-ubuntu-2404'", "'blacksmith-32vcpu-ubuntu-2404'",
            "fromJSON(vars.RUNNER_POOLS).linux_8", "fromJSON(vars.RUNNER_POOLS).linux_16",
            "fromJSON(vars.RUNNER_POOLS).linux_32"}
    sensitive = re.compile(r"secrets\.(?:APPLE|SIGN|CMUX_RELEASE|NOTARY)|codesign|notarytool|signing-keychain|gh release upload|softprops/action-gh-release", re.I)
    for path in sorted(workflows.glob("*.y*ml")):
        source = path.read_text()
        workflow = yaml.load(source, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader)) or {}
        for name, job in (workflow.get("jobs") or {}).items():
            key = f"{path.name}#{name}"
            if key not in declarations or key.startswith("$"):
                continue
            seen.add(key)
            entry = declarations[key]
            bootstrap = key in bootstraps
            issue = ""
            if not isinstance(entry, dict) or classes.get(entry.get("class"), {}).get("needs") != "any" or not entry.get("reason"):
                issue = "must declare a portable class and a reason"
            elif not isinstance(job, dict) or "uses" in job:
                issue = "must name a runnable lightweight job"
            elif (not _routing_environment(job.get("environment"))
                  or sensitive.search(json.dumps([workflow.get("env", {}), job]))):
                issue = "cannot authorize release/signing credentials or operations"
            elif re.search(r"(?:^|[-_])(sign|signer|signing|publish|promote|release)(?:[-_]|$)", str(name)) or str(name) in {"route-visual-gate-nightly", "published-in"}:
                issue = "cannot authorize release/signing or credentialed publication routes"
            if issue:
                problems.append(f"hosted_light_jobs[{key!r}] {issue}")
                continue
            permitted = entry.get("allowed_secrets", [])
            if (not isinstance(permitted, list)
                    or any(not isinstance(secret, str) or not re.fullmatch(r"[A-Z_][A-Z0-9_]*", secret)
                           for secret in permitted)):
                problems.append(f"hosted_light_jobs[{key!r}] allowed_secrets must list literal secret names")
                continue
            try:
                used = referenced_secrets([workflow.get("env", {}), job])
            except ValueError as error:
                problems.append(f"hosted_light_jobs[{key!r}] {error}")
                continue
            if any(re.match(r"(?:APPLE|SIGN|CMUX_RELEASE|NOTARY)", secret) for secret in used):
                problems.append(f"hosted_light_jobs[{key!r}] cannot authorize release/signing credentials")
                continue
            if used - set(permitted):
                problems.append(f"hosted_light_jobs[{key!r}] references undeclared secrets: {', '.join(sorted(used - set(permitted)))}")
                continue
            if bootstrap and (used or job.get("environment")
                    or not isinstance(job.get("permissions", {}), dict) or any(
                    value != "read" for value in job.get("permissions", {}).values())
                    or name != "portable-placement"):
                problems.append(f"portable_light_jobs[{key!r}] must be a secretless read-only placement bootstrap")
                continue
            items = workflow_jobs.runs_on_items(job)
            route = items[0] if len(items) == 1 and isinstance(items[0], str) else ""
            expressions = EXPRESSION.findall(route)
            if len(expressions) != 1:
                problems.append(f"hosted_light_jobs[{key!r}] must use an explicit attempt-aware runner expression")
                continue
            unwrapped = FORK_WRAPPED_POOL_READ.sub(r"\1", expressions[0].strip())
            alternatives = [part.strip() for part in _split_top(unwrapped, "||")]
            if alternatives and alternatives[0] == fork:
                alternatives = alternatives[1:]
            # A fork pull request's Blacksmith branch is outside this exception, like the fork branch above.
            if alternatives and FORK_PR_BLACKSMITH.fullmatch(alternatives[0]):
                alternatives = alternatives[1:]
            if path.name == "nightly.yml" and alternatives and nightly_reservation(alternatives[0]):
                alternatives = alternatives[1:]
            text = " || ".join(alternatives)
            if re.search(r"(?<![a-z-])macos-", text):
                problems.append(f"hosted_light_jobs[{key!r}] never permits hosted macOS")
                continue
            if "ubuntu-24.04'" not in text:
                # An existing declaration may precede a workflow routing change.
                # A new placement bootstrap must carry its verified fallback.
                if bootstrap:
                    problems.append(f"portable_light_jobs[{key!r}] must retain its hosted and Linux overflow routes")
                continue
            track_hosted = "needs.decide.outputs.track == 'nightly-next' && github.run_attempt == 1 && 'ubuntu-24.04'"
            # Nightlies never run on Blacksmith (Lawrence, 2026-10-30): a nightly.yml light job keeps hosted
            # Ubuntu on every attempt (a bare last term), or retries on the owned nightly-only pool.
            nightly = path.name == "nightly.yml"
            always_hosted = "'ubuntu-24.04'"
            owned_tails = [["vars.CI_NIGHTLY_ONLY_RUNNER", f"'{label}'"] for label in NIGHTLY_ONLY_LABELS]
            hosted_forms = (hosted, track_hosted, always_hosted) if nightly else (hosted, track_hosted)
            hosted_terms = [part for part in alternatives if part in hosted_forms]
            pool = "fromJSON(vars.RUNNER_POOLS).linux_2" if bootstrap else "fromJSON(vars.RUNNER_POOLS).linux"
            # Our own pool takes a job whether or not it holds a secret: forks never reach it (FORK_WRAPPED_POOL_READ,
            # tests/test_ci_fork_runner_routing.py), and the rest is our own code (Leo, 2026-11-19).
            pool_tail = alternatives[-1] == pool or alternatives[-2:] == TRUSTED_SELECTOR_TAIL
            ours = nightly and (alternatives[-1:] == [always_hosted] or alternatives[-2:] in owned_tails)
            if len(hosted_terms) != 1 or (not ours and alternatives[-1] not in paid and not pool_tail):
                problems.append(f"hosted_light_jobs[{key!r}] must use hosted Ubuntu on attempt 1 then measured paid retries")
                continue
            hosted_term = hosted_terms[0]
            # Track-gating is required when a declared resolver also runs on
            # non-NEXT tracks; a bare hosted branch would widen the exception.
            if hosted_term == hosted and "needs.decide.outputs.track == 'nightly-next'" in text:
                problems.append(f"hosted_light_jobs[{key!r}] must gate hosted Ubuntu to nightly-next")
                continue
            position = alternatives.index(hosted_term)
            tail = alternatives[position + 1:]
            measured16 = ("vars.LINUX_RUNNER == 'blacksmith-16vcpu-ubuntu-2404' && "
                          "'blacksmith-16vcpu-ubuntu-2404'")
            measured16_pool = ("vars.LINUX_RUNNER == 'blacksmith-16vcpu-ubuntu-2404' && "
                               "fromJSON(vars.RUNNER_POOLS).linux_16")
            # A retry may read the ephemeral LINUX_RUNNER mirror, bounded to Blacksmith labels
            # (main's tests/test_ci_runner_pool_reconcile.py), then the overflow switch's failover
            # (tests/test_ci_blacksmith_linux_failover.py), then the retry size.
            if tail and EPHEMERAL_MIRROR_TERM.fullmatch(tail[0]):
                tail = tail[1:]
            switched = (len(tail) == 2 and tail[1] in paid and tail[0].startswith("vars.CI_CLOUD_OVERFLOW_SAVED && ")
                        and tail[0].split(" && ", 1)[1] in paid)
            # Or the reconciled Linux pool's live member.
            pooled = tail == [pool]
            # Or, in a reusable workflow (which must not fromJSON a variable), the reviewed CI_TRUSTED_RUNNER
            # selector: its own allowlist, else one ephemeral label.
            trusted = tail == TRUSTED_SELECTOR_TAIL
            owned = nightly and (tail == [] and hosted_term == always_hosted or tail in owned_tails and hosted_term != always_hosted)
            if not (len(tail) == 1 and tail[0] in paid or switched or pooled or trusted or owned
                    or tail == [measured16, "'blacksmith-32vcpu-ubuntu-2404'"]
                    or tail == [measured16_pool, "fromJSON(vars.RUNNER_POOLS).linux_32"]):
                problems.append(f"hosted_light_jobs[{key!r}] contains an undeclared retry runner")
                continue
            if bootstrap:
                if alternatives[:position]:
                    problems.append(f"portable_light_jobs[{key!r}] must start with hosted Ubuntu; fixed labels cannot bootstrap placement")
                    continue
            elif any(not _picker_value_term(value) for part in alternatives[:position] for value in value_terms(part)):
                problems.append(f"hosted_light_jobs[{key!r}] has an unverified label before hosted overflow")
                continue
            current_attempt = ("needs.decide.outputs.early_attempt == format('{0}', github.run_attempt)",
                               "needs.portable-placement.outputs.placed_attempt == format('{0}', github.run_attempt)")
            if not bootstrap and any(not any(marker in part for marker in current_attempt) for part in alternatives[:position]):
                problems.append(f"hosted_light_jobs[{key!r}] must consume only current-attempt placement")
                continue
            if value_terms(text).count("'ubuntu-24.04'") != 1:
                problems.append(f"hosted_light_jobs[{key!r}] contains an extra hosted Ubuntu route")
                continue
            # Only the exact one-line runs-on under this declared job is exempt.
            current = None
            for number, line in enumerate(source.splitlines(), 1):
                match = re.fullmatch(r"  ([\w-]+):\s*", line)
                if match:
                    current = match[1]
                if current == name and line.startswith("    runs-on:") and line.split("runs-on:", 1)[1].strip() == route:
                    allowed.append(f"{path.resolve()}:{number}")
                    break
            else:
                problems.append(f"hosted_light_jobs[{key!r}] requires a one-line runs-on expression")
    for key in declarations:
        if not key.startswith("$") and key not in seen:
            problems.append(f"hosted_light_jobs[{key!r}] names a job that does not exist")
    return problems, allowed


def main(argv: list[str]) -> int:
    command = argv[1] if len(argv) > 1 else ""
    if command != "hosted-light-lines":
        print(__doc__, file=sys.stderr)
        return 2
    problems, lines = hosted_light_policy()
    if problems:
        print("\n".join(problems), file=sys.stderr)
        return 1
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
