#!/usr/bin/env python3
"""`e2e_runner_pool.py --requested auto` answers with a pool, as its callers' gates expect.

Its gates (iroh-release-gate.yml, the iOS suites) ask it for a runner with
`--requested auto` and take an owned Mac only when it answers with a glaeda
label. cmux-next-frame-pacing.yml asked too until CI v2 step 9 (cmux#75263):
its bench now asks RFD 0185's mac-gui (#81072, #81279), checked below. A merge from main brought back a `ui_run(args.test_filter)` check whose
function and flag feat-cmux-next had removed, so every auto pick raised
NameError, the gates read the empty answer as "no owned Mac free", and the
frame pacing bench never ran (cx-v9hdp).

The live pool read (simple_pool_picker.observe) is stubbed: the test drives
main() as the gate's command line does and reads what it prints.
"""

from __future__ import annotations

import contextlib
import io
import json
import sys
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import e2e_runner_pool  # noqa: E402
import simple_pool_picker  # noqa: E402

GUI = "glaeda-gui-std-xcode-26.6"


def auto_pick(label: str) -> tuple[int, str]:
    observe = simple_pool_picker.observe
    pick = simple_pool_picker.pick
    simple_pool_picker.observe = lambda **_: simple_pool_picker.State(jobs=1)
    simple_pool_picker.pick = lambda _state: simple_pool_picker.Choice(label=label, reason="test", owned=bool(label))
    out = io.StringIO()
    try:
        with contextlib.redirect_stdout(out):
            code = e2e_runner_pool.main(
                ["--requested", "auto", "--owned", "1", "--owned-slots", f'{{"{GUI}": 1}}',
                 "--pr-xcode-app", "/Applications/Xcode_26.6.app"],
                env={"GH_REPO": "manaflow-ai/cmux", "ROUTE_TOKEN": "token"},
            )
    finally:
        simple_pool_picker.observe = observe
        simple_pool_picker.pick = pick
    return code, out.getvalue().strip()


def test_an_auto_pick_with_an_owned_mac_free_names_it() -> None:
    assert auto_pick(GUI) == (0, GUI)


def test_an_auto_pick_with_no_owned_mac_free_names_a_blacksmith_pool() -> None:
    code, label = auto_pick("")
    assert code == 0 and label and not label.startswith("glaeda-"), (code, label)


AWS = "glaeda-aws-std-xcode-26.6"
MINI = "glaeda-std-xcode-26.6"
GUI_GRANT = "mac-gui"
FRAME_PACING = ROOT / ".github/workflows/cmux-next-frame-pacing.yml"


def gui_suite_pick(labels: list[str], *, busy: tuple[str, ...] = (), fork: bool = False,
                   full_suite: bool = True) -> str:
    """Drive a GUI suite's pick (RUN_FULL_SUITE, State.gui_required) through the real observer and picker."""
    env = {"GH_REPO": "manaflow-ai/cmux", "GITHUB_REPOSITORY": "manaflow-ai/cmux",
           "ROUTE_TOKEN": "fixture", "FORK_PULL_REQUEST": str(fork).lower()}
    if full_suite:
        env["RUN_FULL_SUITE"] = "true"
    runners = [{"name": label, "status": "online", "busy": label in busy,
                "labels": [{"name": label}]} for label in labels]
    with mock.patch.object(simple_pool_picker.LiveState, "runners", return_value=runners), \
         mock.patch.object(simple_pool_picker.LiveState, "snapshot", return_value={}), \
         contextlib.redirect_stdout(io.StringIO()) as out:
        code = e2e_runner_pool.main(
            ["--requested", "auto", "--owned", "1", "--owned-slots", json.dumps(dict.fromkeys(labels, 1)),
             "--pr-xcode-app", "/Applications/Xcode_26.6.app"], env=env)
    assert code == 0
    return out.getvalue().strip()


def test_a_gui_suite_skips_an_idle_headless_pool() -> None:
    label = gui_suite_pick([AWS])
    assert not label.startswith("glaeda-"), label


def test_a_gui_suite_selects_available_gui_pool_beside_headless_pool() -> None:
    assert gui_suite_pick([AWS, MINI]) == MINI


def test_a_gui_suite_skips_when_gui_pool_is_busy_even_with_headless_capacity() -> None:
    label = gui_suite_pick([AWS, MINI], busy=(MINI,))
    assert not label.startswith("glaeda-"), label


def test_a_fork_never_selects_owned_pool() -> None:
    label = gui_suite_pick([AWS, MINI], fork=True)
    assert not label.startswith("glaeda-"), label


def test_non_gui_work_can_still_select_headless_capacity() -> None:
    assert gui_suite_pick([AWS], full_suite=False) == AWS


def bench_runs_on(*, owned: str = "1", attempt: int = 1, owner: str = "manaflow-ai") -> str:
    """cmux#75263 (CI v2 step 9) and #81072/#81279: the frame pacing gate no longer picks a pool; the bench asks
    RFD 0185's mac-gui (GUI-session runners only, never a headless or AWS pool) on attempt 1 with owned Macs on."""
    sys.path.insert(0, str(ROOT / "tests"))
    from test_seed_derived_data import evaluate, github_context
    pools = json.loads((ROOT / ".github" / "runners.json").read_text(encoding="utf-8"))["pools"]
    expression = yaml.safe_load(FRAME_PACING.read_text())["jobs"]["bench"]["runs-on"]
    expression = expression.replace("fromJSON(vars.RUNNER_POOLS).macos_26", f"'{pools['macos_26']['members'][0]}'")
    context = github_context("push", ref="refs/heads/feat-cmux-next", CI_PR_POOL_OWNED=owned)
    context["vars"].pop("MACOS_RUNNER_26", None)
    context["github"].update(repository="manaflow-ai/cmux", repository_owner=owner, run_attempt=attempt)
    return evaluate(expression, context)


def test_frame_pacing_bench_takes_only_the_gui_label() -> None:
    assert bench_runs_on() == GUI_GRANT
    gate = yaml.safe_load(FRAME_PACING.read_text())["jobs"]["gate"]
    assert "e2e_runner_pool" not in json.dumps(gate), "the gate picks no pool: the CI controller places the bench"


def test_frame_pacing_bench_never_takes_a_headless_or_aws_pool() -> None:
    for label in (bench_runs_on(), bench_runs_on(attempt=2), bench_runs_on(owned="0"), bench_runs_on(owner="someone")):
        assert not label.startswith("glaeda-") and "aws" not in label, label
    assert bench_runs_on(owner="someone") == "macos-26"
    assert bench_runs_on(attempt=2) != GUI_GRANT and bench_runs_on(owned="0") != GUI_GRANT


def load_tests(loader, tests, pattern):
    """unittest.main() below runs this file's test_ functions too, each its own case: a direct run judges every one."""
    import unittest
    tests.addTests(unittest.FunctionTestCase(f) for n, f in sorted(globals().items())
                   if n.startswith("test_") and callable(f) and not isinstance(f, type))
    return tests


if __name__ == "__main__":
    import unittest

    unittest.main()
