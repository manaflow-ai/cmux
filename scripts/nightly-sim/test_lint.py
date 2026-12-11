"""nightly-sim lint: script-before-checkout (inline-25 exited 127 on a self-hosted signer)."""
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import lint  # noqa: E402

SKIP = "runner.environment != 'self-hosted'"
WARM = "runner.environment == 'self-hosted'"


def wf(*steps):
    return {"jobs": {"j": {"runs-on": "x", "steps": list(steps)}}}


def rules(w):
    return [f["rule"] for f in lint.lint(w, ROOT, None)]


def test_bare_script_before_the_warm_checkout_is_flagged():
    w = wf({"name": "Checkout build ref", "if": SKIP, "uses": "actions/checkout@v6"},
           {"name": "Adopt", "run": "bash scripts/ci/nightly-steps/inline-25-adopt-the-nightly-build-source.sh"},
           {"name": "Checkout build ref (warm)", "if": WARM, "run": "bash .publish-tooling/scripts/ci/x.sh"})
    assert "script-before-checkout" in rules(w)


def test_publish_tooling_path_and_guard_pass():
    w = wf({"name": "Checkout build ref", "if": SKIP, "uses": "actions/checkout@v6"},
           {"name": "A", "run": "bash .publish-tooling/scripts/ci/nightly-steps/inline-25-adopt-the-nightly-build-source.sh"},
           {"name": "B", "run": "if [ -f scripts/ci/signing-runner-claim.sh ]; then bash scripts/ci/signing-runner-claim.sh; fi"})
    assert "script-before-checkout" not in rules(w)


def test_after_the_warm_checkout_passes():
    w = wf({"name": "Checkout build ref", "if": SKIP, "uses": "actions/checkout@v6"},
           {"name": "Checkout build ref (warm)", "if": WARM, "run": "bash .publish-tooling/scripts/ci/x.sh"},
           {"name": "Build", "run": "bash scripts/ci/nightly-steps/inline-25-adopt-the-nightly-build-source.sh"})
    assert "script-before-checkout" not in rules(w)


def test_unconditional_checkout_passes():
    w = wf({"name": "Checkout", "uses": "actions/checkout@v6"},
           {"name": "Build", "run": "bash scripts/ci/nightly-steps/inline-25-adopt-the-nightly-build-source.sh"})
    assert "script-before-checkout" not in rules(w)


def test_nightly_yml_is_clean():
    import yaml
    w = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())
    bad = [f for f in lint.lint(w, ROOT, None) if f["rule"] == "script-before-checkout"]
    assert not bad, bad


NEXT = "github.ref == 'refs/heads/nightly-next'"
NOT_NEXT = "github.ref != 'refs/heads/nightly-next'"
INLINE01 = "bash scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh"


def decide(sparse):
    return wf({"name": "Check out the revision under consideration", "if": NOT_NEXT, "uses": "actions/checkout@v6"},
              {"name": "Check out the NEXT decision helper", "if": NEXT, "uses": "actions/checkout@v6",
               "with": {"sparse-checkout": sparse, "sparse-checkout-cone-mode": False}},
              {"name": "Read the Node pins", "id": "node-pins", "run": INLINE01})


def test_script_left_out_of_a_sparse_checkout_is_flagged():
    # Run 48679416459 (2026-12-11): decide's nightly-next sparse checkout had no inline-01: exit 127.
    w = decide("/scripts/ci/nightly-steps/decide.cjs\n/.node-version\n")
    assert "script-not-checked-out" in rules(w)


def test_script_in_the_sparse_list_passes():
    w = decide("/scripts/ci/nightly-steps/decide.cjs\n/scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh\n")
    assert "script-not-checked-out" not in rules(w)
    w = decide("/scripts/ci/nightly-steps/\n")
    assert "script-not-checked-out" not in rules(w)


def test_cone_mode_directory_and_full_checkout_pass():
    w = wf({"name": "Checkout", "uses": "actions/checkout@v6", "with": {"sparse-checkout": "scripts/ci"}},
           {"name": "R", "run": INLINE01})
    assert "script-not-checked-out" not in rules(w)
    w = wf({"name": "Checkout", "uses": "actions/checkout@v6", "with": {"sparse-checkout": "web"}},
           {"name": "R", "run": INLINE01})
    assert "script-not-checked-out" in rules(w)


def test_nightly_workflows_have_every_started_script_checked_out():
    import yaml
    bad = []
    for f in sorted((ROOT / ".github/workflows").glob("nightly*.yml")):
        w = yaml.safe_load(f.read_text())
        bad += [(f.name, x) for x in lint.lint(w, ROOT, None) if x["rule"] == "script-not-checked-out"]
    assert not bad, bad


def test_removed_script_in_a_sibling_nightly_workflow_fails(tmp_path=None):
    import tempfile
    d = Path(tempfile.mkdtemp())
    (d / ".github/workflows").mkdir(parents=True)
    (d / "scripts/ci").mkdir(parents=True)
    (d / "scripts/ci/there.sh").write_text("#!/bin/bash\n")
    body = "jobs:\n  j:\n    runs-on: x\n    steps:\n      - uses: ./.github/actions/gone\n      - run: bash scripts/ci/{}\n"
    (d / ".github/workflows/nightly-sign.yml").write_text(body.format("gone.sh"))
    found = lint.sibling_findings(d, d / ".github/workflows/nightly.yml")
    assert {f["rule"] for f in found} == {"script-missing", "action-missing"}, found
    (d / ".github/workflows/nightly-sign.yml").write_text(body.format("there.sh"))
    assert {f["rule"] for f in lint.sibling_findings(d, d / ".github/workflows/nightly.yml")} == {"action-missing"}


def test_every_nightly_workflow_starts_only_scripts_in_the_tree():
    bad = lint.sibling_findings(ROOT, ROOT / ".github/workflows/nightly.yml")
    assert not bad, bad


def test_comment_and_quoted_text_are_not_script_invocations():
    # cmux-tui-artifacts.yml tree-preflight mentions (scripts/release/cut-rc.sh) in a # comment and
    # inside a double-quoted echo "::error::..." string; neither executes the script.
    w = decide("/scripts/ci/nightly-steps/decide.cjs\n")
    w["jobs"]["j"]["steps"][-1] = {
        "name": "Advise",
        "run": (
            "# Cut with (scripts/release/cut-rc.sh makes one)\n"
            'echo "::error::cut with (scripts/release/cut-rc.sh)"\n'
            "echo 'hint: (scripts/release/cut-rc.sh)'\n"
        ),
    }
    found = lint.lint(w, ROOT, None)
    assert not any(f["rule"] in {"script-not-checked-out", "script-missing"} for f in found), found

    # Command substitutions inside double quotes and directly quoted script paths still count.
    w_exec = decide("/scripts/ci/nightly-steps/decide.cjs\n")
    w_exec["jobs"]["j"]["steps"][-1] = {
        "name": "Exec",
        "run": (
            'out="$(bash scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh)"\n'
            'bash "scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh"\n'
        ),
    }
    exec_found = [f for f in lint.lint(w_exec, ROOT, None) if f["rule"] == "script-not-checked-out"]
    assert len(exec_found) == 2, exec_found


def test_reusable_workflow_call_outputs_satisfy_needs_output_check():
    import tempfile
    d = Path(tempfile.mkdtemp())
    (d / ".github/workflows").mkdir(parents=True)
    (d / ".github/workflows/callee.yml").write_text(
        "on:\n  workflow_call:\n    outputs:\n      built:\n        value: ${{ jobs.b.outputs.built }}\n"
        "jobs:\n  b:\n    runs-on: x\n    outputs:\n      built: true\n    steps:\n      - run: echo ok\n"
    )
    ok_wf = {
        "jobs": {
            "call": {"uses": "./.github/workflows/callee.yml"},
            "down": {
                "needs": "call",
                "if": "needs.call.outputs.built == 'true'",
                "runs-on": "x",
                "steps": [{"run": "echo ${{ needs.call.outputs.built }}"}],
            },
        }
    }
    assert not [f for f in lint.lint(ok_wf, d, None) if f["rule"] == "output-undefined"]

    bad_wf = {
        "jobs": {
            "call": {"uses": "./.github/workflows/callee.yml"},
            "down": {
                "needs": "call",
                "if": "needs.call.outputs.nope == 'true'",
                "runs-on": "x",
                "steps": [{"run": "echo ${{ needs.call.outputs.also_nope }}"}],
            },
        }
    }
    bad = [f for f in lint.lint(bad_wf, d, None) if f["rule"] == "output-undefined"]
    assert len(bad) == 2, bad



def test_script_under_a_working_directory_default_is_read_there():
    """ci-web.yml's web-tests runs ./scripts/run-tests.sh under defaults.run.working-directory: web."""
    import tempfile
    d = Path(tempfile.mkdtemp())
    (d / "web/scripts").mkdir(parents=True)
    (d / "web/scripts/run-tests.sh").write_text("#!/bin/bash\n")
    step = {"run": "./scripts/run-tests.sh --shard 1/4"}
    job = {"runs-on": "x", "defaults": {"run": {"working-directory": "web"}}, "steps": [step]}
    assert not [f for f in lint.lint({"jobs": {"j": job}}, d, None) if f["rule"] == "script-missing"]
    # the workflow-level default and the step's own key are read the same way
    assert not [f for f in lint.lint({"defaults": {"run": {"working-directory": "web"}},
                                      "jobs": {"j": {"runs-on": "x", "steps": [step]}}}, d, None)
                if f["rule"] == "script-missing"]
    assert not [f for f in lint.lint(wf(dict(step, **{"working-directory": "./web"})), d, None)
                if f["rule"] == "script-missing"]
    # a script missing from that directory is still a finding, and so is one with no default
    gone = {"run": "./scripts/gone.sh"}
    job_gone = {"runs-on": "x", "defaults": {"run": {"working-directory": "web"}}, "steps": [gone]}
    assert [f["rule"] for f in lint.lint({"jobs": {"j": job_gone}}, d, None)] == ["script-missing"]
    assert [f["rule"] for f in lint.lint(wf(step), d, None)] == ["script-missing"]
    # a working directory the job checked the repository out into reads from the root again
    (d / "scripts/ci").mkdir(parents=True)
    (d / "scripts/ci/x.py").write_text("")
    src = {"runs-on": "x", "steps": [{"uses": "actions/checkout@v4", "with": {"path": ".src"}},
                                     {"working-directory": ".src", "run": "python3 scripts/ci/x.py"}]}
    assert not [f for f in lint.lint({"jobs": {"j": src}}, d, None) if f["rule"] == "script-missing"]
    # a working directory decided at run time is no claim either way
    dyn = {"working-directory": "${{ env.ROOT }}/webviews", "run": "bash scripts/gone.sh"}
    assert not [f for f in lint.lint(wf(dyn), d, None) if f["rule"] == "script-missing"]


if __name__ == "__main__":
    for _n, _f in sorted(globals().items()):
        if _n.startswith("test_"):
            _f()
            print("pass", _n)
