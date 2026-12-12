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
# A MACOS_RUNNER_* variable may name an owned pull request Mac pool: the guard's owned shape
# (glaeda-std-xcode-26.6), its GUI pool (glaeda-gui-std-xcode-26.6) or the iOS simulator pool (glaeda-ios-sim).
# Or the same pools under glaeda's version-free labels (cmuxterm-hq RFD 0185; Leo, 2026-11-27: "install xcode 27.2
# across everything and not bother with the old versions again and unify labels to simplify things"): mac-std,
# mac-light, mac-gui, mac-sim. glaeda folds a mini's root, side and pool runners into mac-std (and mac-light), so
# under those labels a MACOS_RUNNER_* variable and a side lane variable name the same runners; what still holds is
# never a runner name (glaeda-runner-*), a versioned side lane label (glaeda-side-*), a trusted pool's label
# (glaeda-trusted-*, mac-trusted-*) or a GitHub-hosted image. Every job that reads one of these on a pull request
# keeps forks off it with its own guard (head.repo.full_name).
MACOS_RUNNER_PREFIX = "MACOS_RUNNER_"
OWNED_MAC_LABEL = re.compile(
    r"glaeda-(aws-)?(gui-)?(xl|std|light)-xcode-[0-9]+(\.[0-9]+)*|glaeda-ios-sim|mac-(?:std|light|gui|sim)")
# The version-free labels, by who may hold them. The guard script's `owned` pattern (_owned_pattern()) stays the
# versioned shape: it judges workflow text, and these labels reach a job only through a variable's value. The whole
# set mirrors scripts/ci/pr_runner_pool.py VERSION_FREE_LABEL (the pickers' reading of the same labels).
SIDE_MAC_LABEL = re.compile(r"mac-(?:std|light)")
TRUSTED_MAC_LABEL = re.compile(r"mac-trusted-(?:xl|std|light|gui)")
GATEWAY_MAC_LABEL = "mac-gateway"
GATEWAY_VARIABLE = re.compile(r"CI_[A-Z0-9_]+_GATEWAY")
VERSION_FREE_LABEL = re.compile(
    r"mac-(?:std|light|gui|gateway|sim|trusted-(?:xl|std|light|gui)|(?:nightly|dev|fast)(?:-(?:xl|light))?)")
# Anything spelled like one of them (GitHub matches labels without regard to case). `mac-mini` and `mac4` are the
# guard's own single-host labels and never get here as fine: forbidden_reason() refuses them first or after.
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

    `allowed` is the variable's own set (None: any version-free label that is not a trusted pool's). The guard's
    fleet pattern knows nothing of the mac-* names, so without this every runner variable would take any of them:
    a trusted pool's label in a pull request variable, or a label no runner carries (mac-xl), which queues forever.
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


def pool_order_reason(order: str) -> str | None:
    """Why CI_PR_POOL_ORDER is not allowed, or None when it is fine.

    The one variable that may name an owned pool: scripts/ci/pr_runner_pool.py
    reads it for same-repository pull request runs only, and drops owned labels
    unless CI_PR_POOL_OWNED is 1. Every other entry is held to the workflow
    policy, so the order cannot smuggle in a label the guard refuses.
    """
    for label in (entry.strip() for entry in order.split(",")):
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


# cmuxterm-hq RFD 0185 section 5, the need vocabulary that replaces the glaeda-* labels (Leo, 2026-12-06: "Stop having
# the Glaeda labels; we're retiring them in favour of better easier ones"): a Mac job asks `cmux-mac`, one size word and
# capability words, as a JSON array. It mirrors scripts/ci/pr_runner_pool.py need_class().
NEED_SIZE_WORDS = frozenset({"cmux-s", "cmux-m", "cmux-l", "cmux-xl", "cmux-hm"})
NEED_CAPABILITY_WORDS = frozenset({"cmux-gui", "cmux-sim", "cmux-sign", "cmux-gateway", "cmux-secret", "cmux-docker",
                                   "cmux-perf", "cmux-vm", "cmux-fleet"})


def need_class_reason(value: str, *, needs: frozenset[str] = frozenset()) -> str | None:
    """Why `value` is not a Mac need class asking every word in `needs`, or None when it is one: a JSON array of
    `cmux-mac`, exactly one size word and capability words, each once."""
    try:
        words = json.loads(value)
    except (TypeError, ValueError):
        return "is not a JSON array of need words"
    if not isinstance(words, list) or not all(isinstance(word, str) for word in words):
        return "is not a JSON array of need words"
    if len(set(words)) != len(words):
        return "names a word twice"
    if "cmux-mac" not in words:
        return "does not ask cmux-mac"
    rest = [word for word in words if word != "cmux-mac"]
    if len([word for word in rest if word in NEED_SIZE_WORDS]) != 1:
        return f"must ask exactly one size word ({', '.join(sorted(NEED_SIZE_WORDS))})"
    unknown = [word for word in rest if word not in NEED_SIZE_WORDS | NEED_CAPABILITY_WORDS]
    if unknown:
        return f"`{unknown[0]}` is not an RFD 0185 need word"
    missing = sorted(needs - set(words))
    if missing:
        return f"must ask {', '.join(missing)}"
    return None


SIDE_LANE_VARIABLE = "CI_SIDE_LANE_RUNNER"
# The light minis' side label for the smallest side-lane jobs (attempt 1);
# held to the same rule as CI_SIDE_LANE_RUNNER.
LIGHT_LANE_VARIABLE = "CI_LIGHT_LANE_RUNNER"
SIDE_LANE_VARIABLES = (SIDE_LANE_VARIABLE, LIGHT_LANE_VARIABLE)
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
    for prefix in (SIDE_LANE_PREFIX,):
        if label.startswith(prefix):
            candidate = "glaeda-" + label[len(prefix):]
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
    if value.strip().startswith('["cmux-mac"'):
        # An RFD 0185 need class: shared Macs only, so no trust word.
        reason = need_class_reason(value.strip())
        if reason is None and {"cmux-sign", "cmux-secret", "cmux-gateway"} & set(json.loads(value)):
            reason = "asks a trust word (cmux-sign, cmux-secret, cmux-gateway); a side lane runs pull request code"
        return reason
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


NIGHTLY_SLOT_VARIABLE = "CI_NIGHTLY_NEXT_BUILD_RUNNER"
NIGHTLY_SLOT_PREFIX = "glaeda-nightly-"


def nightly_slot_reason(label: str) -> str | None:
    """Why CI_NIGHTLY_NEXT_BUILD_RUNNER is not allowed, or None when it is fine.

    The nightly slot: glaeda's one runner per mini whose hook admits only nightly jobs, labelled
    glaeda-nightly-<class>-xcode-<version>. nightly.yml's decide and the scheduled nightly-next canary and
    launch smoke take it whole as runs-on behind a startsWith('glaeda-nightly-') bound, and their failure jobs
    hold Actions and issues write tokens, so any other owned or self-hosted label is refused here. Empty is
    fine (those jobs take Blacksmith).
    """
    if not label:
        return None
    if label.startswith('["cmux-mac"'):
        # RFD 0185 section 5.5: the nightly slot becomes `cmux-mac <size> cmux-sign`, which the canary and launch
        # smoke take whole (fromJSON) behind a bound that asks for both words.
        return need_class_reason(label, needs=frozenset({"cmux-sign"}))
    if label.startswith(NIGHTLY_SLOT_PREFIX) and _owned_pattern().fullmatch(
        "glaeda-" + label[len(NIGHTLY_SLOT_PREFIX):]
    ):
        return None
    return (f"`{label}` is not a nightly slot label "
            f"({NIGHTLY_SLOT_PREFIX}<class>-xcode-<version>)")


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


# A GitHub-hosted macOS image (macos-15, macos-latest, macos-15-intel, ...). No
# runner variable may hold one: a variable routes around the workflow guard
# (tests/test_ci_no_github_hosted_macos.py). Leo, 2026-10-27: "THE GITHUB
# HOSTED MACS / ARE THE SLOWEST THINGS / THEY PREVIOUSLY WREN'T EVEN UNDER
# CONSIDERATINO".
HOSTED_MACOS_LABEL = re.compile(
    r"(?<![a-z0-9_.-])macos-(?:latest|[0-9]+)(?:-(?:intel|large|xlarge|arm64))?(?![a-z0-9_.-])"
)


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
    if HOSTED_MACOS_LABEL.search(label.lower()):
        return "names a GitHub-hosted Mac; route owned first, then Blacksmith"
    return None


# The classic nightly's one-mini switch (Lawrence, 2026-11-04: nightlies build on a single Mac mini): each may
# name only its cmux15 label, which no other runner carries (cmuxterm-hq build-fleet/nightly_mini_policy_test.py).
CLASSIC_NIGHTLY_MINI_VARIABLES = {
    "CI_CLASSIC_NIGHTLY_MINI": "glaeda-nightly-mini",
}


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
        if name == POOL_ORDER_VARIABLE:
            reason = pool_order_reason(value.strip())
        elif name in CLASSIC_NIGHTLY_MINI_VARIABLES:
            # The classic one-mini nightly (tests/test_classic_nightly_one_mini.py): only cmux15's own label.
            label = CLASSIC_NIGHTLY_MINI_VARIABLES[name]
            reason = (None if value.strip() in ("", label) else
                      f"must name the one nightly mini's label ({label}) or be unset")
        elif name in SIDE_LANE_VARIABLES:
            reason = side_lane_reason(value.strip())
        elif name == SIDE_LANE_LABELS_VARIABLE:
            reason = side_lane_labels_reason(value)
        elif name in (TRUSTED_POOL_VARIABLE, "CI_NIGHTLY_NEXT_TRUSTED_POOL"):
            reason = trusted_pool_reason(value.strip())
        elif name == NIGHTLY_SLOT_VARIABLE:
            reason = nightly_slot_reason(value.strip())
        elif name in (NIGHTLY_RUNNER_VARIABLE, "CI_NIGHTLY_NEXT_TRUSTED_RUNNER"):
            reason = nightly_runner_reason(value.strip())
        elif "RUNNER" not in name:
            # A gateway variable (CI_*_GATEWAY) is checked for what a pull request job's runs-on must never be
            # (ci-macos.yml reads CI_SWIFT_PACKAGE_TESTS_STEP_GATEWAY as one): a runner's name, a trusted pool's
            # label in either spelling, or a mac-* label no runner carries (mac-gateway is the one its jobs want).
            # Every other value of it, and every other variable, is not this report's to judge.
            if not GATEWAY_VARIABLE.fullmatch(name) or value.strip() == GATEWAY_MAC_LABEL:
                continue
            reason = gateway_reason(value.strip())
        elif name.startswith(MACOS_RUNNER_PREFIX) and OWNED_MAC_LABEL.fullmatch(value.strip()):
            # Owned Macs first is the settled routing (Leo, 2026-11-19: Linux first, then owned Macs; the cloud
            # is an overflow switch nothing depends on). A signing job's variable is still held to an ephemeral
            # label by check_repo_variables.py (signing_runner_variables.allowed_value).
            reason = None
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
