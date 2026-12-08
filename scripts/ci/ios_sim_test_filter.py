#!/usr/bin/env python3
"""Fail a simulator test run whose filter selected no test.

`xcodebuild test -only-testing:X` runs nothing and exits 0 when X names no test
(a suite in another target, a typo), so a proof run can pass having run zero
tests. cmux-next-ios-sim.sh calls this after each filtered run with the result
bundle's test tree (`xcrun xcresulttool get test-results tests --compact`, which
keep_test_logs saves as NAME-tests.json) and the filter items it passed:

  python3 -I scripts/ci/ios_sim_test_filter.py TESTS_JSON [--also TESTS_JSON]... ITEM [ITEM...]

ITEM is TARGET, TARGET/SUITE or TARGET/SUITE/test (the -only-testing: form,
with or without that prefix). --also adds another run's tree of the same
step: the measured tests' own pass (ios_kit_measured_alone.py), whose tests
the main run skips. Exit 0 when every item matched at least one test case,
and at least one matched case ran (passed, failed or expected failure); exit 1
naming each item that matched none, when the tree is missing or holds no test
case at all, and when every matched case skipped itself (nothing ran).

An item whose tests all skipped themselves (XCTSkip in setUp, by design) is not a
filter miss: it prints "test filter: skipped: ITEM: ... (REASON)" and does not fail
the run by itself. ovn-75476, 2026-12-06: ui=HomeNewMessageUITests/
testTheMainChiefSendsToTheChiefRoot (setUp: XCTSkip "Cloud is removed from the
iPhone app (CloudGate)") turned a walk of 19 passed, 0 failed into exit 1.
"""

import json
import sys

PREFIX = "-only-testing:"
RAN = {"Passed", "Failed", "Expected Failure"}
BUNDLES = {"Unit test bundle", "UI test bundle"}


def cases(node, target=None, suites=(), ids=()):
    """Yield (target, suites, case name, result, id path) for every test case under node.

    suites are the nodes' names; a Swift Testing suite with a display name (`@Suite("Instant list perf: X")`)
    is named by it there, not by its type. The id path is the type path from xcresulttool's `nodeIdentifier`
    (`InstantPerfTests/SnapshotSaveGatePerfTests/gate()`), the form -only-testing: takes, nested suites and all.
    """
    kind = node.get("nodeType")
    name = node.get("name", "")
    ident = node.get("nodeIdentifier") or ""
    if kind in BUNDLES:
        target = name
    elif kind == "Test Suite":
        suites = suites + (name,)
        ids = tuple(ident.split("/")) if ident else ids + (name,)
    elif kind == "Test Case":
        path = tuple(ident.split("/")) if ident else ids + (name,)
        yield target, suites, name, node.get("result"), path, skip_reason(node)
        return
    for child in node.get("children") or []:
        yield from cases(child, target, suites, ids)


def skip_reason(node):
    """A skipped case's XCTSkip message (xcresulttool's "Skip Message" child, "Test skipped - REASON"), or ""."""
    said = []
    for child in node.get("children") or []:
        if child.get("nodeType") == "Skip Message":
            text = child.get("name", "")
            said.append(text[len("Test skipped - "):] if text.startswith("Test skipped - ") else text)
    return "; ".join(t for t in said if t)


def bare(part):
    return part.split("(")[0]


def matches(item, target, suites, case, path=()):
    parts = item.split("/")
    if parts[0] != target:
        return False
    rest = [bare(p) for p in parts[1:]]
    # By type path: SUITE, SUITE/test or OUTER/INNER (a nested suite, as `extension InstantPerfTests { struct X }`),
    # each a prefix of the case's id path. Read only as names, OUTER/INNER took INNER for a test and every display-
    # named suite matched nothing: both DSA benches ran and passed yet failed the step (2026-11-28).
    if rest and [bare(p) for p in path[: len(rest)]] == rest:
        return True
    if len(parts) >= 2 and parts[1] not in suites:
        return False
    if len(parts) == 3 and bare(case) != bare(parts[2]):
        return False
    return True


def check(tree, items):
    """Return (problems, skips), one line each. problems is empty when every item matched a test and a matched test
    ran; skips names each item whose tests all skipped themselves, with their reasons."""
    found = [c for root in (tree or {}).get("testNodes") or [] for c in cases(root)]
    if not found:
        return ["no test case ran at all (filter: %s)" % ",".join(items)], []
    problems, skips, ran = [], [], False
    for item in items:
        hit = [c for c in found if matches(item, c[0], c[1], c[2], c[4])]
        if not hit:
            targets = sorted({c[0] for c in found if c[0]})
            problems.append("%s matched no test (targets that ran: %s)" % (item, ", ".join(targets) or "none"))
        elif any(c[3] in RAN for c in hit):
            ran = True
        else:
            reasons = sorted({c[5] for c in hit if c[5]})
            skips.append("%s: %d test(s) skipped themselves%s" % (
                item, len(hit), " (%s)" % "; ".join(reasons) if reasons else " (no reason given)"))
    if skips and not ran and not problems:
        problems.append("nothing ran: every selected test skipped itself (%s)" % "; ".join(skips))
    return problems, skips


def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError) as error:
        print("ios_sim_test_filter: no readable test tree at %s (%s)" % (path, error), file=sys.stderr)
        return None


def main(argv):
    args = argv[2:]
    paths = [argv[1]] if len(argv) > 1 else []
    while len(args) >= 2 and args[0] == "--also":
        paths.append(args[1])
        args = args[2:]
    if not paths or not args:
        print("usage: ios_sim_test_filter.py TESTS_JSON [--also TESTS_JSON]... ITEM [ITEM...]", file=sys.stderr)
        return 2
    items = [a[len(PREFIX):] if a.startswith(PREFIX) else a for a in args]
    trees = [t for t in (load(p) for p in paths) if t]
    tree = {"testNodes": [n for t in trees for n in t.get("testNodes") or []]} if trees else None
    problems, skips = check(tree, items)
    for line in skips:
        print("test filter: skipped: " + line)
    for line in problems:
        print("test filter: FAIL: " + line)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
