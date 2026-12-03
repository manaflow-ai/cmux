#!/usr/bin/env python3
"""Which runner labels this repository may use, applied to values rather than text.

`tests/test_ci_self_hosted_guard.sh` already decides this for workflow *text*:
`check_no_self_hosted_fleet_runners` refuses a `runs-on:` naming a physical
fleet host, a Tart VM, or a paid label outside the approved set. Every guard in
this repository works the same way, on files.

Runner choice does not live in files. It lives in `MACOS_RUNNER_*` repository
variables, and a variable's value never appears in a diff, so none of those
guards can see it. `warp-macos-26-arm64-12x` sat in the release and large-nightly runner
variables from 2026-09-20 to 2026-09-23 even though
the guard rejects that exact label on sight -- it matches the `macos-26` fleet
pattern and is absent from the allow-list.

This module applies the guard's own patterns to a label value. It does not keep
a second copy of them: it reads them out of the guard script, and
`tests/test_runner_label_policy.py` fails if that read stops working, so the
two cannot drift apart.
"""

from __future__ import annotations

import datetime as dt
import json
import re
from functools import cache
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
GUARD_SCRIPT = ROOT / "tests" / "test_ci_self_hosted_guard.sh"


class PolicyUnreadable(RuntimeError):
    """The guard script no longer declares a pattern this module needs.

    Raised rather than falling back to a built-in copy: a silently stale
    pattern would report "no drift" forever, which is worse than not running.
    """


GUARD_FUNCTION = "check_no_self_hosted_fleet_runners"


def _guard_function(source: str) -> str:
    """The body of the guard function that owns the patterns.

    Reading only this body is what stops a same-named local elsewhere in the
    2000-line script from being taken for the policy.
    """
    match = re.search(rf"^{GUARD_FUNCTION}\(\) \{{\n(.*?)^\}}", source, re.M | re.S)
    if match is None:
        raise PolicyUnreadable(
            f"{GUARD_SCRIPT.name} no longer defines `{GUARD_FUNCTION}`; "
            f"runner label policy cannot be read from it"
        )
    return match.group(1)


def _shell_local(body: str, name: str) -> str:
    """The single-quoted value of the one `local <name>='...'` in a function.

    Any other assignment to the name (`name+=...`, a second `local`) raises:
    reading only the first piece of a pattern built in several steps would
    narrow the policy without anything failing.
    """
    assignments = re.findall(rf"^\s*(?:local\s+)?{re.escape(name)}\+?=", body, re.M)
    match = re.search(rf"^\s*local {re.escape(name)}='([^']*)'\s*$", body, re.M)
    if match is None or len(assignments) != 1:
        raise PolicyUnreadable(
            f"{GUARD_SCRIPT.name} no longer declares `{name}` as exactly one "
            f"`local {name}='...'` in {GUARD_FUNCTION}; runner label policy "
            f"cannot be read from it"
        )
    return match.group(1)


@cache
def _patterns() -> tuple[re.Pattern[str], re.Pattern[str], re.Pattern[str]]:
    """The guard's fleet, allowed and self-hosted patterns, compiled.

    A guard file that cannot be read or a pattern Python cannot compile raises
    PolicyUnreadable like any other unreadable policy, so the report says so
    instead of failing outright.
    """
    try:
        body = _guard_function(GUARD_SCRIPT.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError) as error:
        raise PolicyUnreadable(f"{GUARD_SCRIPT.name} could not be read: {error}") from error
    compiled = []
    for name in ("fleet", "allowed", "selfhosted"):
        try:
            compiled.append(re.compile(f"({_shell_local(body, name)})"))
        except re.error as error:
            raise PolicyUnreadable(
                f"{GUARD_SCRIPT.name} declares a `{name}` pattern Python cannot compile: {error}"
            ) from error
    return compiled[0], compiled[1], compiled[2]


@cache
def _owned_pattern() -> re.Pattern[str]:
    """The guard's owned pool label shape (glaeda-std-xcode-26.6), compiled."""
    try:
        body = _guard_function(GUARD_SCRIPT.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError) as error:
        raise PolicyUnreadable(f"{GUARD_SCRIPT.name} could not be read: {error}") from error
    try:
        return re.compile(f"({_shell_local(body, 'owned')})")
    except re.error as error:
        raise PolicyUnreadable(
            f"{GUARD_SCRIPT.name} declares an `owned` pattern Python cannot compile: {error}"
        ) from error


POOL_ORDER_VARIABLE = "CI_PR_POOL_ORDER"


def pool_order_reason(order: str) -> str | None:
    """Why CI_PR_POOL_ORDER is not allowed, or None when it is fine.

    The one variable that may name an owned pool: scripts/ci/pr_runner_pool.py
    reads it for same-repository pull request runs only, and drops owned labels
    unless CI_PR_POOL_OWNED is 1. Every other entry is held to the workflow
    policy, so the order cannot smuggle in a label the guard refuses.
    """
    for label in (entry.strip() for entry in order.split(",")):
        if label.lower().startswith(AWS_SIDE_PREFIX):
            # The glaeda-aws pools have no runners; minis first, Blacksmith overflow.
            return f"`{label}` is a {AWS_SIDE_PREFIX}* pool, which has no runners"
        if not label or _owned_pattern().fullmatch(label):
            continue
        if _owned_pattern().fullmatch(label.lower()):
            # pr_runner_pool.py matches owned labels exactly, so this entry
            # would turn the whole preference off instead of naming the pool.
            return f"`{label}` is an owned pool label in the wrong case; write it in lowercase"
        reason = forbidden_reason(label)
        if reason is not None:
            return f"`{label}` {reason}"
    return None


# glaeda's version-free labels (cmuxterm-hq RFD 0185; Leo, 2026-11-27: "install xcode 27.2 across everything and not
# bother with the old versions again and unify labels to simplify things"), by who may hold them. glaeda folds a
# mini's root, side and pool runners into mac-std (and mac-light), so under those labels a MACOS_RUNNER_* variable
# and a side lane variable name the same runners; what still holds is never a trusted pool's label
# (glaeda-trusted-*, mac-trusted-*) outside a trusted pool variable. Every job that reads one of these on a pull
# request keeps forks off it with its own guard (head.repo.full_name). The guard script's fleet pattern knows
# nothing of the mac-* names (they reach a job only through a variable's value), so the rule for them is here.
# The whole set mirrors scripts/ci/pr_runner_pool.py VERSION_FREE_LABEL on main.
MACOS_RUNNER_PREFIX = "MACOS_RUNNER_"
SIDE_MAC_LABEL = re.compile(r"mac-(?:std|light)")
TRUSTED_MAC_LABEL = re.compile(r"mac-trusted-(?:xl|std|light|gui)")
GATEWAY_MAC_LABEL = "mac-gateway"
GATEWAY_VARIABLE = re.compile(r"CI_[A-Z0-9_]+_GATEWAY")
VERSION_FREE_LABEL = re.compile(
    r"mac-(?:std|light|gui|gateway|sim|trusted-(?:xl|std|light|gui)|(?:nightly|dev|fast)(?:-(?:xl|light))?)")
# Anything spelled like one of them (GitHub matches labels without regard to case).
MAC_NAMESPACE = re.compile(r"mac-[a-z0-9._-]*", re.I)


GATEWAY_REFUSED = re.compile(r"glaeda-(?:runner|trusted)-.*", re.I)


def gateway_reason(label: str) -> str | None:
    """Why a gateway variable may not name this label, or None. Additive to what it took before: the versioned
    gateway label (glaeda-gateway-xcode-<v>), mac-gateway, a cloud label and an unset value all stay fine."""
    if GATEWAY_REFUSED.fullmatch(label):
        return "is a runner's name or a trusted pool's label, which a gateway variable never names"
    return version_free_reason(label, None, "a gateway variable")


def version_free_reason(label: str, allowed: re.Pattern[str] | None, holder: str) -> str | None:
    """Why a mac-* label is not allowed in this variable, or None when the label is fine or is not a mac-* label.

    `allowed` is the variable's own set (None: any version-free label that is not a trusted pool's). Without this
    a runner variable would take any of them: a trusted pool's label in a pull request variable, or a label no
    runner carries (mac-xl), which queues forever.
    """
    if not MAC_NAMESPACE.fullmatch(label):
        return None
    if allowed is not None:
        return None if allowed.fullmatch(label) else (
            f"is not a version-free label {holder} may name ({allowed.pattern})")
    if label.lower().startswith("mac-trusted"):
        return "is a trusted pool's label, which only a trusted pool variable may name"
    if not VERSION_FREE_LABEL.fullmatch(label):
        return f"is not a version-free owned Mac label ({VERSION_FREE_LABEL.pattern}); no runner carries it"
    return None


SIDE_LANE_VARIABLE = "CI_SIDE_LANE_RUNNER"
# The light minis' side label for the smallest side-lane jobs (attempt 1);
# held to the same rule as CI_SIDE_LANE_RUNNER.
LIGHT_LANE_VARIABLE = "CI_LIGHT_LANE_RUNNER"
# The owned-mini member the no-kernel Linux gates (ci.yml admission, preflight and status gates, ci-web.yml's webview jobs) take
# ahead of Blacksmith when set: a side label too, for a Blacksmith backlog (2026-11-01).
LINUX_GATE_OWNED_VARIABLE = "CI_LINUX_GATE_OWNED_RUNNER"
SIDE_LANE_VARIABLES = (SIDE_LANE_VARIABLE, LIGHT_LANE_VARIABLE, LINUX_GATE_OWNED_VARIABLE)
SIDE_LANE_PREFIX = "glaeda-side-"


def side_lane_reason(label: str) -> str | None:
    """Why CI_SIDE_LANE_RUNNER or CI_LIGHT_LANE_RUNNER is not allowed, or None when it is fine.

    The picker-less side lanes (ci-owned-pool-rescue.yml lists them) read these
    variables as their whole runs-on, so they are the runner variables that may
    name an owned side label, glaeda-side-<class>-xcode-<version>: the side
    runners a pool keeps beside its root runners. Or the version-free mac-std
    or mac-light (SIDE_MAC_LABEL), where glaeda folds those side runners in
    with the root and pool runners; no other mac-* label. Anything else is
    held to the workflow policy like every other runner variable.
    """
    if SIDE_MAC_LABEL.fullmatch(label):
        return None
    reason = version_free_reason(label, SIDE_MAC_LABEL, "a side lane variable")
    if reason is not None:
        return reason
    if label.startswith(SIDE_LANE_PREFIX):
        candidate = "glaeda-" + label[len(SIDE_LANE_PREFIX):]
        if _owned_pattern().fullmatch(candidate):
            return None
    return forbidden_reason(label)


# The side lane as what a job needs, not one pool: a JSON label array that every runs-on reading
# vars.CI_SIDE_LANE_RUNNER takes first, when set (tests/test_ci_side_lane_capability_labels.py keeps every
# reader on it). It holds one side pool label (glaeda-side-<class>-xcode-<v>, or glaeda-side-xcode-<v>: every
# side runner with that Xcode, whatever its class; or the version-free mac-std or mac-light, which carry no Xcode
# version at all) and the capability tiers the job needs. GitHub gives a job
# a runner carrying every label, so `["glaeda-side-xcode-26.6", "glaeda-ram-48"]` reaches any 48 GiB+ side
# runner with Xcode 26.6. The tiers are the ones cmuxterm-hq build-fleet/mini-ops/runner_labels.py
# CAPABILITY_LABELS gives every root, side, gui and session runner from its host's measured shape.
SIDE_LANE_LABELS_VARIABLE = "CI_SIDE_LANE_LABELS"
SHARED_SIDE_LABEL = re.compile(r"glaeda-side-xcode-[0-9]+(?:\.[0-9]+)*")
CAPABILITY_LABEL = re.compile(r"glaeda-(?:ram-(?:16|48|96)|cores-(?:10|12|14|30)|display)")


def side_lane_labels_reason(value: str) -> str | None:
    """Why a CI_SIDE_LANE_LABELS value is not allowed, or None when it is fine (empty is off)."""
    if not value.strip():
        return None
    try:
        labels = json.loads(value)
    except (TypeError, ValueError):
        return "is not valid JSON; it must be a JSON array of runner labels"
    if not isinstance(labels, list) or not labels or not all(isinstance(label, str) for label in labels):
        return "must be a non-empty JSON array of runner label strings"
    if len(set(labels)) != len(labels):
        return "names a label twice"
    pools = [label for label in labels if SHARED_SIDE_LABEL.fullmatch(label) or SIDE_MAC_LABEL.fullmatch(label) or (
        label.startswith(SIDE_LANE_PREFIX) and side_lane_reason(label) is None)]
    if len(pools) != 1:
        return ("must name exactly one side pool label (glaeda-side-<class>-xcode-<version>, "
                f"glaeda-side-xcode-<version>, mac-std or mac-light), not {len(pools)}")
    for label in labels:
        if label not in pools and not CAPABILITY_LABEL.fullmatch(label):
            return (f"`{label}` is not a capability label every host of a tier carries "
                    "(glaeda-ram-16|48|96, glaeda-cores-10|12|14|30, glaeda-display)")
    return None


NIGHTLY_NEXT_BUILD_VARIABLE = "CI_NIGHTLY_NEXT_BUILD_RUNNER"


def nightly_next_build_reason(label: str) -> str | None:
    """Why CI_NIGHTLY_NEXT_BUILD_RUNNER is not allowed, or None when it is fine.

    nightly.yml's nightly-next app build reads it first, for every event and
    attempt. It may name an owned side or dev label (glaeda-side-<class>-... or
    glaeda-dev-<class>-...), the same trust as CI_SIDE_LANE_RUNNER, which that
    build already takes, or glaeda's nightly slot (glaeda-nightly-<class>-...,
    glaeda#1684): one runner per owned mini whose hook admits only nightly jobs.
    Anything else is held to the workflow policy. Empty is fine (off).
    """
    for prefix in (SIDE_LANE_PREFIX, "glaeda-dev-", "glaeda-nightly-"):
        if label.startswith(prefix) and _owned_pattern().fullmatch("glaeda-" + label[len(prefix):]):
            return None
    return forbidden_reason(label)


# nightly.yml's signing jobs and their pickers queue on this one label after their picker branch
# (signing_runner.SIGNER_LABEL): the signer's label, which only a trusted-only mini (no pull request job) carries.
# Anything else, a label nightly builds or PR side lanes share most of all, would hand the jobs' signing secrets to
# a mini that runs pull request jobs. Empty is fine (the workflow's literal).
# CI_NIGHTLY_SIGN_RUNNER, the signing jobs' nightly-next push (and one-mini) route, is held to the same label. This
# is a drift report (ci-health-report.yml, ci-repo-variables.yml), not enforcement: a drifted value is reported, and
# the routes still read it.
NIGHTLY_SIGNING_POOL_VARIABLE = "CI_NIGHTLY_SIGNING_POOL"
NIGHTLY_SIGNING_POOL_LABEL = re.compile(r"glaeda-trusted-next-signing")


FAST_LANE_VARIABLE = "CI_FAST_LANE_RUNNER"
FAST_LANE_PREFIX = "glaeda-fast-"


def fast_lane_reason(label: str) -> str | None:
    """Why CI_FAST_LANE_RUNNER is not allowed, or None when it is fine.

    cmux-next.yml's fast tier reads it after its fork clause, for its own
    reserved runner on each owned mini, glaeda-fast-<class>-xcode-<version>.
    Anything else is held to the workflow policy. Empty is fine (off).
    """
    if label.startswith(FAST_LANE_PREFIX):
        candidate = "glaeda-" + label[len(FAST_LANE_PREFIX):]
        if _owned_pattern().fullmatch(candidate):
            return None
    return forbidden_reason(label)


SESSION_LANE_VARIABLE = "CI_SESSION_LANE_RUNNER"
SESSION_LANE_PREFIX = "glaeda-session-"


def session_lane_reason(label: str) -> str | None:
    """Why CI_SESSION_LANE_RUNNER is not allowed, or None when it is fine.

    cmux-next.yml's generated-files job reads it after its fork clause, for the
    owned minis' session runners, glaeda-session-<class>-xcode-<version>.
    Anything else is held to the workflow policy. Empty is fine (off).
    """
    if label.startswith(SESSION_LANE_PREFIX):
        candidate = "glaeda-" + label[len(SESSION_LANE_PREFIX):]
        if _owned_pattern().fullmatch(candidate):
            return None
    return forbidden_reason(label)


DEV_COMPILE_VARIABLE = "CI_DEV_COMPILE_RUNNER"
DEV_COMPILE_PREFIX = "glaeda-dev-"


def dev_compile_reason(label: str) -> str | None:
    """Why CI_DEV_COMPILE_RUNNER is not allowed, or None when it is fine.

    cmux-next.yml's macos-placement reads it as the freshness slot's label
    (FRESH_LABEL, default glaeda-dev-std-xcode-26.6): one dev instance on the
    owned minis, glaeda-dev-<class>-xcode-<version>, whose hook admits only
    trusted pushes and dispatches. Anything else is held to the workflow
    policy. Empty is fine (the default label).
    """
    if label.startswith(DEV_COMPILE_PREFIX):
        candidate = "glaeda-" + label[len(DEV_COMPILE_PREFIX):]
        if _owned_pattern().fullmatch(candidate):
            return None
    return forbidden_reason(label)


AWS_SIDE_VARIABLE = "CI_AWS_SIDE_RUNNER"
AWS_SIDE_PREFIX = "glaeda-aws-"


def aws_side_reason(label: str) -> str | None:
    """Why CI_AWS_SIDE_RUNNER is not allowed, or None when it is fine.

    It named the glaeda-aws pools, which no longer have runners (their Macs
    serve cmux-next only), and no workflow reads it any more: attempt 1 of
    those jobs takes CI_SIDE_LANE_RUNNER. Only empty is fine, so a leftover
    value shows as drift until it is deleted.
    """
    if not label:
        return None
    return f"is retired (the {AWS_SIDE_PREFIX}* pools have no runners); delete the variable"


TRUSTED_POOL_VARIABLE = "CI_SEED_TRUSTED_POOL"
TRUSTED_POOL_PREFIX = "glaeda-trusted-"


def trusted_pool_reason(label: str) -> str | None:
    """Why CI_SEED_TRUSTED_POOL is not allowed, or None when it is fine.

    seed-derived-data.yml seeds on this pool and nightly.yml's app build asks
    for it beside CI_NIGHTLY_TRUSTED_RUNNER on attempt 1, both with the
    ci-cache-writer R2 keys, and the app build's product is signed and shipped. So it may name only the trusted
    owned pool, glaeda-trusted-<class>-xcode-<version>, or its version-free
    name mac-trusted-<class> (TRUSTED_MAC_LABEL): minis with no pull
    request runners, whose hook admits only main's push and schedule jobs.
    A pull request pool label (glaeda-std-..., mac-std) would put those credentials and
    that build on machines that run pull request code. Empty is fine (off).
    """
    if not label or TRUSTED_MAC_LABEL.fullmatch(label):
        return None
    if label.startswith(TRUSTED_POOL_PREFIX) and _owned_pattern().fullmatch(
        "glaeda-" + label[len(TRUSTED_POOL_PREFIX):]
    ):
        return None
    return (f"`{label}` is not a trusted owned pool label "
            f"({TRUSTED_POOL_PREFIX}<class>-xcode-<version> or mac-trusted-<class>)")


NIGHTLY_RUNNER_VARIABLE = "CI_NIGHTLY_TRUSTED_RUNNER"
# glaeda-cmux-runner's runner_label(): the static label only the runner
# registered under that name carries (lowercase, [a-z0-9._-]).
RUNNER_NAME_LABEL = re.compile(r"glaeda-runner-[a-z0-9][a-z0-9._-]*")


def nightly_runner_reason(label: str) -> str | None:
    """Why CI_NIGHTLY_TRUSTED_RUNNER is not allowed, or None when it is fine.

    nightly.yml's app build asks for this label together with
    CI_SEED_TRUSTED_POOL (`["<trusted pool>", "<this>"]`), so it lands only on
    the one trusted runner both name (cmux15-glaeda): a runner's own
    glaeda-runner-<name> label. A pull request runner's name label can match
    no runner here, since those runners never carry the trusted pool label.
    The shape also keeps the value safe inside the JSON runs-on array. Empty
    is fine (Blacksmith).
    """
    if not label or RUNNER_NAME_LABEL.fullmatch(label):
        return None
    return f"`{label}` is not a runner name label (glaeda-runner-<runner name>, lowercase)"


def forbidden_reason(label: str) -> str | None:
    """Why this runner label is not allowed, or None when it is fine.

    Mirrors the guard exactly: strip the approved cloud labels first, then look
    for a forbidden pattern in what is left. Stripping first is what lets
    `blacksmith-6vcpu-macos-26` through while `warp-macos-26-arm64-12x` is
    caught, even though both contain `macos-26`.
    """
    if not label:
        return None
    fleet, allowed, selfhosted = _patterns()
    remainder = allowed.sub("", label)
    # GitHub matches runner labels without regard to case, so the fleet and
    # cloud patterns do too; the bare self-hosted labels are case-sensitive
    # on purpose (`macOS`, not the `macos` inside cloud labels).
    if fleet.search(allowed.sub("", label.lower())):
        return (
            "names the self-hosted fleet or a macOS image outside the approved "
            "cloud labels"
        )
    if selfhosted.search(remainder):
        return "targets a self-hosted runner directly"
    return None


# Runner variables the nightly, promote and DEV paths read
# (tests/test_ci_nightly_no_hosted_mac.py keeps this complete). They never hold
# a GitHub-hosted Mac. Leo, 2026-10-27: "THE GITHUB HOSTED MACS / ARE THE
# SLOWEST THINGS / THEY PREVIOUSLY WREN'T EVEN UNDER CONSIDERATINO".
NO_HOSTED_MAC_VARIABLES = frozenset({
    "CI_CONTROL_RUNNER", "CI_IOS_INTERNAL_RUNNER", "CI_NIGHTLY_NEXT_BUILD_RUNNER", "CI_SIDE_LANE_RUNNER",
    "LINUX_RUNNER", "CI_NIGHTLY_ONLY_RUNNER", "CI_NIGHTLY_ONLY_BUILDER_RUNNER", "CI_NIGHTLY_SIGN_RUNNER",
    "CI_NIGHTLY_MINI", "CI_NIGHTLY_MINI_BUILDER",
    "RUNNER_POOLS",
    "MACOS_RUNNER_15", "MACOS_RUNNER_26", "NIGHTLY_NEXT_TRAIN_RUNNER",
})
HOSTED_MAC_LABEL = re.compile(r"macos-(?:latest|\d+)(?:-[a-z0-9]+)*")
# Any GitHub-hosted image label. On 2026-11-18/19 GitHub-hosted Ubuntu started no manaflow-ai/cmux job for hours:
# the jobs a RUNNER_POOLS value of `ubuntu-24.04` had routed sat queued 444 min, holding the webview verdict on
# PRs and three nightly jobs (Leo: "just dont use github for private"). Only a pool .github/runners.json declares
# `"hosted": true` (with its `hosted_why`) may name one; every runner variable and every other pool takes owned
# labels, then Blacksmith.
HOSTED_LABEL = re.compile(r"(?:ubuntu|windows|macos)-(?:latest|\d+(?:\.\d+)?)(?:-[a-z0-9]+)*")


@cache
def declared_hosted_pools() -> frozenset[str]:
    """Pools .github/runners.json marks `"hosted": true`: the only ones that may hold a GitHub-hosted label."""
    try:
        pools = json.loads((ROOT / ".github" / "runners.json").read_text(encoding="utf-8")).get("pools") or {}
    except (OSError, ValueError):
        return frozenset()
    return frozenset(name for name, pool in pools.items() if isinstance(pool, dict) and pool.get("hosted") is True)


def _iso_time(value: str) -> bool:
    """VALUE is an ISO 8601 time with a zone, as RUNNER_POOLS' timestamps are ("2026-11-21T00:02:24Z")."""
    try:
        moment = dt.datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return False
    return moment.tzinfo is not None


def runner_pools_reason(value: str) -> str | None:
    """Validate the label values in the structured RUNNER_POOLS variable.

    RUNNER_POOLS is JSON rather than a scalar runner label.  Its `_dead`
    metadata is timestamps and is deliberately ignored; every other pool
    member is a runner label and must not smuggle in a hosted Mac or a
    self-hosted fleet label.
    """
    if not value.strip():
        return None
    try:
        pools = json.loads(value)
    except (TypeError, ValueError):
        return "is not valid JSON, so its runner labels cannot be checked"
    if not isinstance(pools, dict):
        return "is not a JSON object of runner pool labels"

    def check(pool: object, value: object) -> str | None:
        if isinstance(value, str):
            if not value.strip():
                return None
            original = value.strip()
            if pool in declared_hosted_pools():
                return None  # declared hosted in .github/runners.json, with its reason
            if HOSTED_MAC_LABEL.fullmatch(original.lower()):
                return f"pool `{pool}` names a GitHub-hosted Mac `{original}`"
            if HOSTED_LABEL.fullmatch(original.lower()):
                return (f"pool `{pool}` names the GitHub-hosted runner `{original}`; only a pool .github/runners.json "
                        "declares hosted may, the rest take owned labels, then Blacksmith")
            reason = forbidden_reason(original)
            return f"pool `{pool}` {reason}" if reason is not None else None
        if isinstance(value, dict):
            for key, child in value.items():
                if key == "_dead":
                    continue
                reason = check(pool, child)
                if reason is not None:
                    return reason
            return None
        if isinstance(value, list):
            for child in value:
                reason = check(pool, child)
                if reason is not None:
                    return reason
            return None
        return f"pool `{pool}` is not a string runner label"

    for pool, label in pools.items():
        if pool in ("_dead", "_admission", "_updated"):
            # Metadata: label -> time, the expected-wait verdict (scripts/ci/expected_wait.py: label -> counts),
            # and when the routing last changed. No runs-on reads any of them as a label.
            continue
        if pool in ("_spill", "_raw_home"):
            # pool -> {from, to, since, running} (scripts/ci/linux_pool_spill.py) and variable -> {home, to}
            # (main's runner_pools.py): only the labels in them are routing, so only those are checked.
            if not isinstance(label, dict):
                return f"`{pool}` is not an object"
            for name, entry in label.items():
                if not isinstance(entry, dict):
                    return f"`{pool}.{name}` is not an object"
                for key in ("from", "to", "home"):
                    if key in entry:
                        reason = check(f"{pool}.{name}.{key}", entry[key])
                        if reason is not None:
                            return reason
            continue
        if pool == "hosted_saturated":
            # true/false (expected_wait.py), or the time the earlier hosted-first valve (#45861) marked it.
            if not isinstance(label, bool) and not (isinstance(label, str) and _iso_time(label)):
                return ("`hosted_saturated` is not true, false or an ISO time "
                        "(scripts/ci/expected_wait.py)")
            continue
        reason = check(pool, label)
        if reason is not None:
            return reason
    return None


def drifted_runner_variables(
    variables: dict[str, str],
) -> list[tuple[str, str, str]]:
    """(name, value, reason) for every runner variable holding a bad label.

    Sorted by name so the report is stable between windows and a reader can
    diff two reports without spurious reordering.
    """
    drifted = []
    for name, value in variables.items():
        if not isinstance(value, str):
            continue
        if name == "RUNNER_POOLS":
            reason = runner_pools_reason(value)
            if reason is not None:
                drifted.append((name, value.strip(), reason))
            continue
        if name in NO_HOSTED_MAC_VARIABLES and HOSTED_MAC_LABEL.fullmatch(value.strip().lower()):
            drifted.append((name, value.strip(), "names a GitHub-hosted Mac; the nightly path takes the fleet, then Blacksmith"))
            continue
        if HOSTED_LABEL.fullmatch(value.strip().lower()):
            drifted.append((name, value.strip(), "names a GitHub-hosted runner, which can sit queued for hours; "
                            f"set an owned label or Blacksmith (gh variable set {name} --body blacksmith-2vcpu-ubuntu-2404 "
                            "for a Linux one)"))
            continue
        if name == POOL_ORDER_VARIABLE:
            reason = pool_order_reason(value.strip())
        elif name == "CI_NIGHTLY_ONLY_RUNNER":
            reason = (None if value.strip() in ("", "glaeda-nightly-only-m4pro") else
                      "must name the enrolled all-nightly reservation or be unset")
        elif name == "CI_NIGHTLY_ONLY_BUILDER_RUNNER":
            reason = (None if value.strip() in ("", "glaeda-nightly-only-m4pro-builder") else
                      "must name the all-nightly reservation's warm builder or be unset")
        elif name == "CI_NIGHTLY_MINI":
            # The one-mini nightly (tests/test_nightly_one_mini.py): only the nightly mini's own label.
            reason = (None if value.strip() in ("", "glaeda-nightly-mini") else
                      "must name the one nightly mini's label (glaeda-nightly-mini) or be unset")
        elif name == "CI_NIGHTLY_MINI_BUILDER":
            reason = (None if value.strip() in ("", "glaeda-nightly-mini-builder") else
                      "must name the one nightly mini's warm builder label (glaeda-nightly-mini-builder) or be unset")
        elif name in SIDE_LANE_VARIABLES:
            reason = side_lane_reason(value.strip())
        elif name == SIDE_LANE_LABELS_VARIABLE:
            reason = side_lane_labels_reason(value)
        elif name == NIGHTLY_NEXT_BUILD_VARIABLE:
            reason = nightly_next_build_reason(value.strip())
        elif name in (NIGHTLY_SIGNING_POOL_VARIABLE, "CI_NIGHTLY_SIGN_RUNNER"):
            reason = (None if not value.strip() or NIGHTLY_SIGNING_POOL_LABEL.fullmatch(value.strip()) else
                      "must name the signer's label (glaeda-trusted-next-signing) or be unset")
        elif name == FAST_LANE_VARIABLE:
            reason = fast_lane_reason(value.strip())
        elif name == SESSION_LANE_VARIABLE:
            reason = session_lane_reason(value.strip())
        elif name == DEV_COMPILE_VARIABLE:
            reason = dev_compile_reason(value.strip())
        elif name == AWS_SIDE_VARIABLE:
            reason = aws_side_reason(value.strip())
        elif name in (TRUSTED_POOL_VARIABLE, "CI_NIGHTLY_NEXT_TRUSTED_POOL"):
            reason = trusted_pool_reason(value.strip())
        elif name in (NIGHTLY_RUNNER_VARIABLE, "CI_NIGHTLY_NEXT_TRUSTED_RUNNER", "CI_IOS_INTERNAL_RUNNER"):
            reason = nightly_runner_reason(value.strip())
        elif "RUNNER" not in name:
            # A gateway variable (CI_*_GATEWAY) is checked for what a pull request job's runs-on must never be
            # (ci-macos.yml reads CI_SWIFT_PACKAGE_TESTS_STEP_GATEWAY as one): a runner's name, a trusted pool's
            # label in either spelling, or a mac-* label no runner carries (mac-gateway is the one its jobs want).
            # Every other value of it, and every other variable, is not this report's to judge.
            if not GATEWAY_VARIABLE.fullmatch(name) or value.strip() == GATEWAY_MAC_LABEL:
                continue
            reason = gateway_reason(value.strip())
        elif name.startswith(MACOS_RUNNER_PREFIX):
            # Of the mac-* labels: never a trusted pool's, never one no runner carries. The rest of the
            # version-free set (mac-gateway, mac-nightly, ...) is as it was before these labels were named here.
            reason = (version_free_reason(value.strip(), None, "a MACOS_RUNNER_* variable")
                      or forbidden_reason(value.strip()))
        else:
            reason = forbidden_reason(value.strip())
        if reason is not None:
            drifted.append((name, value.strip(), reason))
    return sorted(drifted)
