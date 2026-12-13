"""Regression tests for nightly-sim lint rules."""
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import hazards  # noqa: E402
import lint  # noqa: E402

SKIP = "runner.environment != 'self-hosted'"
WARM = "runner.environment == 'self-hosted'"


def wf(*steps):
    return {"jobs": {"j": {"runs-on": "x", "steps": list(steps)}}}


def rules(w):
    return [f["rule"] for f in lint.lint(w, ROOT, None)]


def test_profile_decode_requires_a_keychain_or_an_openssl_fallback():
    decode = 'security cms -D -i "$profile"'
    fallback = 'openssl smime -verify -noverify -inform der -in "$profile"'
    w = wf({"run": decode})
    assert [f["rule"] for f in hazards.hazards(w, ROOT)] == ["cms-default-keychain"]
    w = wf(
        {"run": decode + ' -k "$keychain"'},
        {"run": decode + ' \\\n  || ' + fallback},
        {"run": f"if ! {decode}; then\n  {fallback}\nfi"},
    )
    assert hazards.hazards(w, ROOT) == []


def test_git_network_reads_need_a_command_or_step_timeout():
    read = 'git -C "$repo" fetch "$url" "$ref"'
    w = wf({"run": read})
    assert [f["rule"] for f in hazards.hazards(w, ROOT)] == ["git-net-unbounded"]
    w = wf({"run": "timeout 60 " + read}, {"run": read, "timeout-minutes": 1})
    assert hazards.hazards(w, ROOT) == []


def test_profile_decode_in_an_invoked_script_is_checked():
    import tempfile

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        script = root / "scripts/ci/profile.sh"
        script.parent.mkdir(parents=True)
        script.write_text('security cms -D -i "$profile"\n', encoding="utf-8")
        found = hazards.hazards(wf({"name": "Decode", "run": "bash scripts/ci/profile.sh"}), root)
    assert len(found) == 1, found
    assert found[0]["rule"] == "cms-default-keychain"
    assert found[0]["message"].startswith("scripts/ci/profile.sh:")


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


def test_script_path_is_resolved_from_the_step_working_directory():
    import tempfile

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        bindings = root / "webviews/scripts/check-duplicate-bindings.mjs"
        bindings.parent.mkdir(parents=True)
        bindings.write_text("", encoding="utf-8")
        w = wf({
            "name": "Checkout",
            "uses": "actions/checkout@v6",
        }, {
            "name": "Check webviews bindings",
            "working-directory": "${{ github.workspace }}/webviews",
            "run": "node scripts/check-duplicate-bindings.mjs",
        })
        assert not [f for f in lint.lint(w, root, None) if f["rule"] == "script-missing"]

        w["jobs"]["j"]["steps"][-1]["run"] = "node scripts/missing-check.mjs"
        found = [f for f in lint.lint(w, root, None) if f["rule"] == "script-missing"]
        assert len(found) == 1, found
        assert "scripts/missing-check.mjs" in found[0]["message"]


def test_sparse_checkout_checks_the_resolved_working_directory_path():
    checkout = {
        "name": "Checkout",
        "uses": "actions/checkout@v6",
        "with": {
            "sparse-checkout": "/webviews/package.json\n",
            "sparse-checkout-cone-mode": False,
        },
    }
    run = {
        "name": "Check webviews bindings",
        "working-directory": "${{ github.workspace }}/webviews",
        "run": "node scripts/check-duplicate-bindings.mjs",
    }
    assert list(lint.not_checked_out(wf(checkout, run)["jobs"]["j"]))

    checkout["with"]["sparse-checkout"] += "/webviews/scripts/check-duplicate-bindings.mjs\n"
    assert not list(lint.not_checked_out(wf(checkout, run)["jobs"]["j"]))


def test_cone_mode_directory_and_full_checkout_pass():
    w = wf({"name": "Checkout", "uses": "actions/checkout@v6", "with": {"sparse-checkout": "scripts/ci"}},
           {"name": "R", "run": INLINE01})
    assert "script-not-checked-out" not in rules(w)
    w = wf({"name": "Checkout", "uses": "actions/checkout@v6", "with": {"sparse-checkout": "web"}},
           {"name": "R", "run": INLINE01})
    assert "script-not-checked-out" in rules(w)


def test_a_ci_stable_lay_after_a_sparse_checkout_supplies_scripts_ci():
    # RFD 0284 step 3: cmux tracks no scripts/ci; the job lays cmux-infra's ci-stable copy after its checkout
    # (swift-linux-packages.yml mac-fallback, whose sparse list names only scripts/ci).
    lay = {"name": "Lay ci-stable scripts/ci (RFD 0284)", "uses": "actions/download-artifact@v7",
           "with": {"pattern": "ci-infra-overlay-*", "merge-multiple": True, "path": "scripts/ci"}}
    sparse = {"name": "Checkout", "uses": "actions/checkout@v6", "with": {"sparse-checkout": "web"}}
    assert "script-not-checked-out" not in rules(wf(sparse, lay, {"name": "R", "run": INLINE01}))
    composite = {"name": "Lay ci-stable scripts/ci (RFD 0284)", "uses": "./.github/actions/ci-infra-stable"}
    assert "script-not-checked-out" not in rules(wf(sparse, composite, {"name": "R", "run": INLINE01}))
    elsewhere = {**lay, "with": {**lay["with"], "path": "other"}}
    assert "script-not-checked-out" in rules(wf(sparse, elsewhere, {"name": "R", "run": INLINE01}))
    assert "script-not-checked-out" in rules(wf(sparse, {"name": "R", "run": INLINE01}, lay))
def test_cone_mode_exact_file_and_dynamic_full_checkout_pass():
    w = wf({"name": "Checkout", "uses": "actions/checkout@v6", "with": {
                "sparse-checkout": "scripts/ci/package-test-lane.sh",
            }}, {"name": "R", "run": "bash scripts/ci/package-test-lane.sh"})
    assert "script-not-checked-out" not in rules(w)

    w = wf({"name": "Checkout", "uses": "actions/checkout@v6", "with": {
                "sparse-checkout": "${{ env.VIA_STEP == '1' && 'scripts/ci' || '' }}",
            }}, {"name": "R", "run": "bash scripts/ci/package-test-lane.sh"})
    assert "script-not-checked-out" not in rules(w)


def test_prefetch_widens_a_sparse_checkout_for_later_scripts():
    w = wf({"name": "Checkout", "uses": "actions/checkout@v6", "with": {
                "sparse-checkout": "/scripts/ci/prefetch-sparse-checkout.sh\n",
                "sparse-checkout-cone-mode": False,
            }},
           {"name": "Widen", "run": "bash scripts/ci/prefetch-sparse-checkout.sh < scripts/ci/path-route-sparse-checkout.txt"},
           {"name": "Later", "run": "bash scripts/ci/reset-stale-submodules.sh"})
    assert "script-not-checked-out" not in rules(w)


def test_working_directory_resolves_scripts_and_artifact_checkouts():
    w = wf({"name": "Checkout", "uses": "actions/checkout@v6"},
           {"name": "Build", "working-directory": "cmux-next-ios/rust", "run": "./scripts/build-linux-ffi.sh"})
    assert "script-missing" not in rules(w)

    w = wf({"name": "Checkout", "uses": "actions/checkout@v6", "with": {"path": ".ui-shells-scenes"}},
           {"name": "Check", "working-directory": ".ui-shells-scenes",
            "run": "python3 scripts/cmux-next/check-ui-shell-scenes.py"})
    assert "script-missing" not in rules(w)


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


def test_sibling_yaml_checks_paths_without_running_full_graph_lint():
    from tempfile import TemporaryDirectory
    from unittest.mock import patch

    with TemporaryDirectory() as folder:
        root = Path(folder)
        workflows = root / ".github" / "workflows"
        workflows.mkdir(parents=True)
        (workflows / "nightly-main.yml").write_text("jobs: {}\n")
        (workflows / "nightly-sign.yaml").write_text(
            "jobs:\n  sign:\n    runs-on: mac\n    steps:\n"
            "      - run: bash scripts/ci/gone.sh\n"
            "      - uses: ./.github/actions/gone\n"
        )
        (workflows / "nightly-not-a-workflow.txt").write_text("[")
        with patch.object(lint, "lint", side_effect=AssertionError("full lint is unnecessary here")):
            findings = lint.sibling_findings(root, workflows / "nightly-main.yml")
        assert [(item["rule"], item["job"]) for item in findings] == [
            ("script-missing", "nightly-sign.yaml:sign"),
            ("action-missing", "nightly-sign.yaml:sign"),
        ], findings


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



def test_nightly_decide_keeps_git_until_saved_data_guard_finishes():
    # 48816147688 spent three fetch attempts in safe_storage_keys.py after
    # the preceding always() cleanup removed the mirror-borrowing .git.
    workflow = lint.sim.load_yaml(ROOT / ".github/workflows/nightly.yml")
    steps = workflow["jobs"]["decide"]["steps"]
    guard, = (index for index, step in enumerate(steps) if step.get("id") == "saved-data")
    cleanup, = (index for index, step in enumerate(steps)
                if step.get("name") == "Drop the mirror-borrowing git store")
    assert guard < cleanup, "the cookie/password guard needs the Git checkout for both revisions"
    assert "always()" in steps[cleanup]["if"], "failed guard runs still need mirror cleanup"


def test_lay_step_after_sparse_checkout_supplies_scripts_ci():
    # RFD 0284: a sparse checkout followed by "Lay ci-stable scripts/ci" (download-artifact into scripts/ci)
    # has scripts/ci at run time; nightly-sim flagged 27 of these in cmux-next.yml (cmux#80527).
    co = {"uses": "actions/checkout@v6", "with": {"sparse-checkout": "/scripts/ci/one.sh\n", "sparse-checkout-cone-mode": "false"}}
    lay = {"name": "Lay ci-stable scripts/ci (RFD 0284)", "uses": "actions/download-artifact@v7",
           "with": {"pattern": "ci-infra-overlay-*", "merge-multiple": True, "path": "scripts/ci"}}
    run = {"run": "bash scripts/ci/other.sh"}
    job = {"steps": [co, lay, run]}
    assert not list(lint.not_checked_out(job)), "the lay step lays scripts/ci"
    job = {"steps": [co, run]}
    assert list(lint.not_checked_out(job)), "without the lay step scripts/ci/other.sh is missing"
    job = {"steps": [co, {**lay, "with": {**lay["with"], "path": "elsewhere"}}, run]}
    assert list(lint.not_checked_out(job)), "a lay elsewhere does not cover scripts/ci"


def test_verify_signed_nightly_uses_ranged_download_with_rc_budget():
    import expr
    import yaml

    wf_data = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())
    job = wf_data["jobs"]["verify-signed-nightly"]
    steps = job["steps"]
    ranged_idx = next(
        (i for i, s in enumerate(steps) if isinstance(s, dict) and s.get("id") == "fetch-signed-app"),
        None,
    )
    fallback_idx = next(
        (i for i, s in enumerate(steps) if isinstance(s, dict) and s.get("name") == "Download signed app"),
        None,
    )
    assert ranged_idx is not None and fallback_idx is not None and ranged_idx < fallback_idx, (ranged_idx, fallback_idx)
    ranged, fallback = steps[ranged_idx], steps[fallback_idx]
    assert ranged.get("continue-on-error") is True, ranged
    assert "fetch_run_artifact.py" in str((ranged.get("with") or {}).get("script") or ""), ranged
    assert (ranged.get("env") or {}).get("ARTIFACT") == (fallback.get("with") or {}).get("name")
    assert (ranged.get("env") or {}).get("FETCH_DEST") == (fallback.get("with") or {}).get("path")
    assert "steps.fetch-signed-app.outcome != 'success'" in str(fallback.get("if") or ""), fallback
    for track in ("rc", "nightly-next", "classic"):
        ev = expr.Evaluator({"needs": {"decide": {"outputs": {"track": track}}}}, {})
        job_minutes = int(expr.render(job["timeout-minutes"], ev))
        step_minutes = int(expr.render(ranged["timeout-minutes"], ev))
        if track == "rc":
            assert step_minutes >= 18, (track, step_minutes)
            assert job_minutes - step_minutes >= 25, (track, job_minutes, step_minutes)
        else:
            assert step_minutes == 5 and job_minutes == 40, (track, job_minutes, step_minutes)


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


def test_missing_script_can_be_supplied_by_a_prior_ci_overlay():
    from tempfile import TemporaryDirectory

    checkout = {"uses": "actions/checkout@v6"}
    lay = {"uses": "actions/download-artifact@v7",
           "with": {"pattern": "ci-infra-overlay-*", "path": "scripts/ci"}}
    run = {"run": "python3 scripts/ci/delta_since_green.py"}

    nested_lay = {"uses": "manaflow-ai/cmux/.github/actions/ci-infra-lay@sha",
                  "with": {"path": "other/scripts/ci"}}
    nested_run = {**run, "working-directory": "other"}
    with TemporaryDirectory() as directory:
        root = Path(directory)
        for steps, expected in (([checkout, lay, run], 0), ([checkout, run, lay], 1),
                                ([checkout, lay, checkout, run], 1)):
            findings = lint.lint(wf(*steps), root, None)
            assert sum(f["rule"] == "script-missing" for f in findings) == expected, findings
        job = {"steps": [checkout, nested_lay, nested_run]}
        assert not list(lint.missing_scripts(job, nested_run, 2, root))
        assert list(lint.missing_scripts(job, run, 2, root))


def test_script_under_a_working_directory_resolves_from_it():
    # ci-web.yml runs ./scripts/run-tests.sh with working-directory: web; it is web/scripts/run-tests.sh.
    step = {"name": "web tests", "working-directory": "web", "run": "./scripts/run-tests.sh"}
    assert not list(lint.missing_scripts({}, step, 0, ROOT)), "web/scripts/run-tests.sh is in the tree"
    job = {"defaults": {"run": {"working-directory": "webviews"}}}
    step = {"name": "bindings", "run": "node scripts/check-duplicate-bindings.mjs"}
    assert not list(lint.missing_scripts(job, step, 0, ROOT)), "job defaults.run applies"
    step = {"name": "gone", "working-directory": "web", "run": "./scripts/no-such-script.sh"}
    assert list(lint.missing_scripts({}, step, 0, ROOT)), "a script missing under the directory is still flagged"
    # pr-router's route job checks the repo out into .ci-sparse/pr-router-route and runs there: the repo root.
    co = {"uses": "actions/checkout@v6", "with": {"path": ".ci-sparse/pr-router-route"}}
    job = {"steps": [co]}
    step = {"name": "Route", "working-directory": ".ci-sparse/pr-router-route", "run": "python3 -I scripts/ci/pr_router.py route"}
    assert not list(lint.missing_scripts(job, step, 0, ROOT)), "a checkout path is the repo root"
    step = {**step, "run": "python3 -I scripts/ci/no_such_router.py"}
    assert list(lint.missing_scripts(job, step, 0, ROOT)), "still flags a script gone from the checkout"


def test_publish_nightly_variant_parallel_download_has_rc_budget():
    """publish-nightly downloads 3 variants (~2.8 GB) on rc; 10m times out mid-download (run 48783133945 attempt 4)."""
    import expr
    import yaml

    wf_data = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())
    job = wf_data["jobs"]["publish-nightly"]
    steps = job["steps"]
    ranged_idx = next(
        (i for i, s in enumerate(steps) if isinstance(s, dict) and s.get("name") == "Download nightly variant artifacts (parallel)"),
        None,
    )
    fallback_idx = next(
        (i for i, s in enumerate(steps) if isinstance(s, dict) and s.get("name") == "Download nightly variant artifacts"),
        None,
    )
    assert ranged_idx is not None and fallback_idx is not None and ranged_idx < fallback_idx, (ranged_idx, fallback_idx)
    ranged, fallback = steps[ranged_idx], steps[fallback_idx]
    assert ranged.get("continue-on-error") is True, ranged
    assert "steps.variants-parallel.outcome != 'success'" in str(fallback.get("if") or ""), fallback
    for track in ("rc", "nightly-next", "classic"):
        ev = expr.Evaluator({"needs": {"decide": {"outputs": {"track": track}}}}, {})
        job_minutes = int(expr.render(job["timeout-minutes"], ev))
        step_minutes = int(expr.render(ranged["timeout-minutes"], ev))
        if track == "rc":
            assert step_minutes >= 35, (track, step_minutes)
            assert job_minutes - step_minutes >= 120, (track, job_minutes, step_minutes)
        else:
            assert step_minutes == 10, (track, step_minutes)

if __name__ == "__main__":
    import time

    _start = time.monotonic()
    _count = 0
    for _n, _f in sorted(globals().items()):
        if _n.startswith("test_"):
            _f()
            _count += 1
            print("pass", _n)
    if not _count:
        raise SystemExit("no nightly lint tests ran")
    print(f"Ran {_count} tests in {time.monotonic() - _start:.3f}s")
    print("OK")
