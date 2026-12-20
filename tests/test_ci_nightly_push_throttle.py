#!/usr/bin/env python3
"""Behavioral contract for the Nightly build decision in nightly.yml `decide`.

Runs the real `decide` github-script under Node with a mocked GitHub API and
checks that only pushes to main are throttled, by the age of the commit the
`nightly` tag points at; that a push whose changed paths cannot reach the app
skips the build; and that every lookup failure builds. The build-input check
runs the real `scripts/ci/nightly_build_inputs.py`, so the classification it
asserts is the one the workflow gets.
"""

import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def _safe_load_yaml(stream):
    import yaml  # noqa: PLC0415

    return yaml.load(stream, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from nightly_workflow_text import expand as nightly_expand  # noqa: E402  (moved step scripts back inline)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "nightly.yml"

HEAD_SHA = "a" * 40
TAG_SHA = "b" * 40


def comparison(paths, **overrides):
    """A complete `nightly`...HEAD comparison touching `paths`."""
    data = {
        "status": "ahead",
        "merge_base_commit": {"sha": TAG_SHA},
        "total_commits": 1,
        "commits": [{"sha": HEAD_SHA}],
        "files": [{"filename": path, "status": "modified"} for path in paths],
    }
    data.update(overrides)
    return data


# The default for every other test: the app itself changed, so the build
# decision is the one the throttle and the publish gates make.
APP_CHANGE = comparison(["Sources/AppDelegate.swift"])
# Two merges that cannot reach the app: the web deployment and a Linux guard.
NEUTRAL_CHANGE = comparison(["web/app/page.tsx", "tests/test_ci_change_areas.py"])

HARNESS = r"""
const scenario = JSON.parse(process.env.SCENARIO);
Date.now = () => scenario.nowMs;
const outputs = {};
const notices = [];
const warnings = [];
const tables = [];
const summary = {
  addHeading: () => summary,
  addTable: (rows) => { tables.push(rows); return summary; },
  write: () => summary,
};
const core = {
  setOutput: (k, v) => { outputs[k] = v; },
  setFailed: (message) => { outputs.failed = message; },
  notice: (m) => notices.push(m),
  warning: (m) => warnings.push(m),
  summary,
};
const context = {
  ref: scenario.ref,
  sha: scenario.headSha,
  eventName: scenario.eventName,
  payload: { schedule: scenario.schedule },
  repo: { owner: 'manaflow-ai', repo: 'cmux' },
};
const notFound = () => Object.assign(new Error('Not Found'), { status: 404 });
const github = { rest: {
  git: {
    getRef: async () => {
      if (!scenario.tagSha) throw notFound();
      return { data: { object: { type: 'commit', sha: scenario.tagSha } } };
    },
    getTag: async () => { throw new Error('unexpected annotated tag'); },
    getCommit: async () => {
      if (scenario.getCommitFails) throw new Error('boom');
      const date = new Date(Date.now() - scenario.tagAgeHours * 3600000).toISOString();
      return { data: { committer: { date } } };
    },
  },
  repos: {
    compareCommitsWithBasehead: async ({ basehead }) => {
      if (!scenario.compare) throw new Error('comparison unavailable');
      if (basehead !== `${scenario.tagSha}...${scenario.headSha}`) {
        throw new Error(`expected a cumulative comparison, got ${basehead}`);
      }
      return { data: scenario.compare };
    },
  },
} };
// limitedFor: {'group.method': seconds}. Each named read is rate limited (primary
// quota dry) for that long after its first call; setTimeout advances the clock.
const waits = [];
if (scenario.limitedFor) {
  global.setTimeout = (resolve, ms) => { waits.push(ms); scenario.nowMs += ms; resolve(); };
  github.hook = { wrap: (_event, wrapper) => {
    for (const [name, seconds] of Object.entries(scenario.limitedFor)) {
      const [group, method] = name.split('.');
      const original = github.rest[group][method];
      let resetMs = null;
      github.rest[group][method] = (...args) => wrapper(async () => {
        if (resetMs === null) resetMs = Date.now() + seconds * 1000;
        if (Date.now() < resetMs) {
          throw Object.assign(new Error('API rate limit exceeded for installation'), {
            status: 403,
            response: { headers: { 'x-ratelimit-remaining': '0', 'x-ratelimit-reset': String(resetMs / 1000) } },
          });
        }
        return original(...args);
      }, { method: 'GET', url: name });
    }
  } };
}
// Classify with the real script in the real checkout, so the workflow and this
// contract cannot disagree about what reaches the app.
const exec = { getExecOutput: async (command, args, options) => {
  const child = require('node:child_process');
  const result = scenario.classifier
    ? child.spawnSync('bash', ['-c', scenario.classifier],
        { cwd: scenario.root, input: options?.input, encoding: 'utf8' })
    : child.spawnSync(command, args,
        { cwd: scenario.root, input: options?.input, encoding: 'utf8' });
  if (result.error) throw result.error;
  if (result.status !== 0 && !options?.ignoreReturnCode) {
    throw new Error(`The process ${command} failed with exit code ${result.status}`);
  }
  return { exitCode: result.status, stdout: result.stdout, stderr: result.stderr };
} };
const run = new Function('github', 'context', 'core', 'process', 'exec',
  `return (async () => {\n${scenario.script}\n})();`);
run(github, context, core, process, exec).then(() => {
  console.log(JSON.stringify({ outputs, notices, warnings, tables, waits }));
}).catch((e) => { console.error(e); process.exit(1); });
"""


def decide_script() -> str:
    lines = nightly_expand(WORKFLOW.read_text(encoding="utf-8")).splitlines()
    start = lines.index("      - name: Decide whether a nightly build is needed")
    script_at = next(
        i for i in range(start, len(lines)) if lines[i].strip() == "script: |"
    )
    body = []
    for line in lines[script_at + 1 :]:
        if line.strip() and not line.startswith(" " * 12):
            break
        body.append(line[12:])
    return "\n".join(body)


def env_value(name: str) -> str:
    text = nightly_expand(WORKFLOW.read_text(encoding="utf-8"))
    marker = f"          {name}: "
    return next(l for l in text.splitlines() if l.startswith(marker))[len(marker) :]


def run_decide(
    *,
    event: str,
    ref: str = "refs/heads/main",
    tag_sha=TAG_SHA,
    tag_age_hours: float = 0.5,
    interval: str = "2",
    get_commit_fails: bool = False,
    limited_for=None,
    schedule: str = "47 8 * * *",
    extra_env=None,
    comparison=None,
    classifier=None,
):
    env = {
        "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
        "FORCE_BUILD": "false",
        "FAST_BUILD": "false",
        "BUILD_ONLY": "false",
        "SEED_ONLY": "false",
        "COLD_CACHE": "false",
        "PUSH_MIN_INTERVAL_HOURS": interval,
        # The live repository value; a test that checks the writer gate overrides it.
        "NIGHTLY_NEXT_WRITER": "mac",
        "SCENARIO": json.dumps(
            {
                "script": decide_script(),
                "nowMs": 1700000000000,
                "ref": ref,
                "headSha": HEAD_SHA,
                "eventName": event,
                "tagSha": tag_sha,
                "tagAgeHours": tag_age_hours,
                "getCommitFails": get_commit_fails,
                "limitedFor": limited_for,
                "schedule": schedule,
                "compare": APP_CHANGE if comparison is None else comparison,
                "classifier": classifier,
                "root": str(ROOT),
            }
        ),
    }
    env.update(extra_env or {})
    result = subprocess.run(
        [shutil.which("node") or "node", "-e", HARNESS],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    return json.loads(result.stdout)


def should_build(result) -> bool:
    return result["outputs"]["should_build"] == "true"


def summary_values(result) -> dict:
    return {row[0]["data"]: row[1] for row in result["tables"][0]}


def ci_scripts():
    """Import the CI scripts without leaving `scripts/ci` on the import path.

    `main()` runs every test in this file in one process, so an entry left
    behind here would sit in front of the import path for the tests after it.
    Nothing in `scripts/ci` shadows a module they import today; restoring the
    path is what keeps that true. `nightly_build_inputs` prepends the same
    directory when it is imported, so put the whole list back rather than
    dropping one copy of the entry.
    """
    original_path = sys.path.copy()
    try:
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import detect_ci_change_areas as detect
        import nightly_build_inputs as nightly
    finally:
        sys.path[:] = original_path
    return detect, nightly


def test_decide_waits_once_through_an_hourly_reset() -> None:
    # Run 44849687076: the core budget was dry for 29 minutes; the old 20-minute
    # cap gave up first. One read limited for 50 minutes now waits it out.
    result = run_decide(event="workflow_dispatch", limited_for={"git.getRef": 3000})
    assert sum(result["waits"]) >= 3000 * 1000
    assert should_build(result)


def test_decide_rate_limit_waits_share_one_decision_window() -> None:
    # A push reads the tag, then compares paths. Each read is limited for 50
    # minutes: 100 minutes of waiting with a cap per request. With one 65-minute
    # window for the decision, the comparison gives up when it closes, and a
    # failed lookup builds, as before.
    result = run_decide(event="push", tag_age_hours=3,
                        limited_for={"git.getRef": 3000,
                                     "repos.compareCommitsWithBasehead": 3000})
    assert sum(result["waits"]) <= 65 * 60 * 1000, result["waits"]
    assert should_build(result)


def test_decision_summary_distinguishes_push_throttle_from_manual_build() -> None:
    push = run_decide(event="push", tag_age_hours=0.5)
    assert summary_values(push)["app build selected"] == "false"
    assert summary_values(push)["publish app this run"] == "false"
    assert summary_values(push)["push minimum commit age (hours)"] == "2"
    assert "Skipping this push" in summary_values(push)["reason"]
    manual = run_decide(event="workflow_dispatch", tag_age_hours=0.5)
    assert should_build(manual)
    assert summary_values(manual)["app build selected"] == "true"
    assert "bypasses the push throttle" in summary_values(manual)["reason"]


def test_manual_same_commit_explains_force_without_changing_the_guard() -> None:
    same = run_decide(event="workflow_dispatch", tag_sha=HEAD_SHA)
    assert not should_build(same)
    assert "already published" in summary_values(same)["reason"]
    assert "force=true" in same["notices"][0]
    forced = run_decide(event="workflow_dispatch", tag_sha=HEAD_SHA,
                        extra_env={"FORCE_BUILD": "true"})
    assert should_build(forced)
    assert summary_values(forced)["app build selected"] == "true"


def test_cache_only_modes_explain_why_no_app_is_built() -> None:
    seed = run_decide(event="workflow_dispatch", extra_env={"SEED_ONLY": "true"})
    assert not should_build(seed)
    assert "cache-only" in summary_values(seed)["reason"]
    warm = run_decide(event="schedule", schedule="17 */6 * * *")
    # Keep the existing output: downstream schedule conditions own routing.
    assert should_build(warm)
    assert warm["outputs"]["should_publish"] == "true"
    assert summary_values(warm)["app build selected"] == "false"
    assert summary_values(warm)["publish app this run"] == "false"
    assert "cache warmup" in summary_values(warm)["reason"]
    daily = run_decide(event="schedule", schedule="47 8 * * *")
    assert summary_values(daily)["app build selected"] == "true"


def test_push_skips_when_no_changed_path_reaches_the_app() -> None:
    result = run_decide(event="push", interval="0", comparison=NEUTRAL_CHANGE)
    assert not should_build(result)
    assert summary_values(result)["app build selected"] == "false"
    assert summary_values(result)["app build inputs changed"] == "false"
    assert "nothing that reaches the app changed" in summary_values(result)["reason"]
    assert "force=true" in result["notices"][0]
    assert not result["warnings"]


def test_paths_that_reach_the_app_still_build() -> None:
    for path in [
        "Sources/AppDelegate.swift",
        "Resources/bin/open-app",
        "cmux.xcodeproj/project.pbxproj",
        "package.json",
        # The app bundles skills/cmux-computer-use as a folder resource, so its
        # Markdown ships while other skills' Markdown does not.
        "skills/cmux-computer-use/SKILL.md",
        # Nightly signs and publishes; those helpers run in no PR lane.
        "scripts/sign-cmux-bundle.sh",
        "scripts/sparkle_generate_appcast.sh",
        ".github/workflows/nightly.yml",
        # Bundled into cmux.app and published beside it; no pull-request
        # macOS lane builds either, so the router alone calls them neutral.
        "cmux-tui/src/main.rs",
        "daemon/remote/src/lib.rs",
        # An unrecognized path is never assumed neutral.
        "unknown/new-directory/file.txt",
    ]:
        built = run_decide(event="push", interval="0", comparison=comparison([path]))
        assert should_build(built), f"{path} must rebuild the app"
        assert summary_values(built)["app build inputs changed"] == "true"
    mixed = run_decide(event="push", interval="0",
                       comparison=comparison(["web/app/page.tsx", "Sources/AppDelegate.swift"]))
    assert should_build(mixed)


def test_skill_markdown_outside_the_bundled_skill_is_neutral() -> None:
    assert not should_build(run_decide(event="push", interval="0",
                                       comparison=comparison(["skills/cmux-testing/SKILL.md"])))


def test_paths_no_build_reads_are_neutral() -> None:
    """The Cloud VM image roll (images/cmux-vm/inputs.lock.json, about 100 commits a day on
    feat-cmux-next) and the other paths cmux_next_route.NO_APP_INPUT proves no build reads publish
    no new app; a path the workflow or the bundle names still builds."""
    _, nightly = ci_scripts()
    for path in ["images/cmux-vm/inputs.lock.json", "services/example/main.go", ".claude/settings.json"]:
        changed, reason = nightly.build_inputs_changed([path])
        assert not changed, f"{path} reaches no build but rebuilt the app: {reason}"
    roll = run_decide(event="push", interval="0",
                      comparison=comparison(["images/cmux-vm/inputs.lock.json", "workers/cmux-vm/wrangler.jsonc"]))
    assert not should_build(roll)
    assert nightly.build_inputs_changed(["images/cmux-vm/inputs.lock.json", "Sources/AppDelegate.swift"])[0]


def test_renames_are_classified_by_both_names() -> None:
    moved_out = comparison(["docs/moved.md"], files=[
        {"filename": "docs/moved.md", "status": "renamed",
         "previous_filename": "Sources/Moved.swift"},
    ])
    assert should_build(run_decide(event="push", interval="0", comparison=moved_out))
    moved_in = comparison([], files=[
        {"filename": "Sources/Moved.swift", "status": "renamed",
         "previous_filename": "docs/moved.md"},
    ])
    assert should_build(run_decide(event="push", interval="0", comparison=moved_in))


def test_force_and_manual_dispatch_bypass_the_input_check() -> None:
    forced = run_decide(event="push", interval="0", comparison=NEUTRAL_CHANGE,
                        extra_env={"FORCE_BUILD": "true"})
    assert should_build(forced)
    manual = run_decide(event="workflow_dispatch", interval="0", comparison=NEUTRAL_CHANGE)
    assert should_build(manual)
    assert summary_values(manual)["app build inputs changed"] == "(not checked)"


def test_the_daily_catch_up_still_builds_as_a_backstop() -> None:
    """One build a day bounds the cost of a path this check gets wrong."""
    daily = run_decide(event="schedule", schedule="47 8 * * *", interval="0",
                       comparison=NEUTRAL_CHANGE)
    assert should_build(daily)
    assert summary_values(daily)["app build inputs changed"] == "(not checked)"
    # Nothing at all changed: the published-commit check skips it as before.
    idle = run_decide(event="schedule", schedule="47 8 * * *", interval="0",
                      tag_sha=HEAD_SHA)
    assert not should_build(idle)
    assert "already published" in summary_values(idle)["reason"]
    warm = run_decide(event="schedule", schedule="17 */6 * * *", interval="0",
                      comparison=NEUTRAL_CHANGE)
    assert should_build(warm), "the cache warmup keeps its routing output"
    assert summary_values(warm)["app build inputs changed"] == "(not checked)"


def test_what_the_nightly_ships_is_read_back_from_the_project() -> None:
    """The bundled set is derived, not listed, so a new resource cannot slip."""
    detect, nightly = ci_scripts()

    # The cmux-next target bundles built products, package resources and a
    # few SOURCE_ROOT resources. Every bundled path must exist and rebuild.
    bundled = nightly.bundled_paths(ROOT)
    for path in bundled:
        assert (ROOT / path).exists(), f"{path} is bundled but missing"
        assert nightly.build_inputs_changed([path])[0], f"{path} is bundled but does not rebuild"

    # The resolver's path list decides which client gets bundled.
    tui = nightly.tui_client_paths(ROOT)
    assert {"cmux-tui", ".github/workflows/cmux-tui-artifacts.yml",
            ".github/workflows/cmux-tui-build-package.yml"} <= tui
    for path in (".github/workflows/cmux-tui-artifacts.yml", "cmux-tui/src/main.rs"):
        assert nightly.build_inputs_changed([path])[0], f"{path} must rebuild"

    consumer = "scripts/build_remote_daemon_release_assets.sh"
    assert nightly.NIGHTLY_SHIPPED_SOURCES == ("daemon/remote/",)
    assert consumer in nightly_expand(WORKFLOW.read_text(encoding="utf-8")), (
        f"the Nightly no longer runs {consumer}; drop daemon/remote/"
    )
    assert not detect.classify_files(["daemon/remote/src/lib.rs"]).release_build
    assert nightly.build_inputs_changed(["daemon/remote/src/lib.rs"])[0]


def test_an_embedded_package_product_is_not_a_bundled_file() -> None:
    """A copy-files entry for a Swift package product (productRef, no fileRef) is built from package sources.

    81b17999 (CMUX-629) embeds CmuxNextApp.framework that way; reading every entry as a file reference
    raised "missing pbx field fileRef" and broke every nightly input decision on feat-cmux-next.
    """
    _, nightly = ci_scripts()
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        project = (ROOT / "cmux.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
        (root / "cmux.xcodeproj").mkdir()
        (root / "cmux.xcodeproj/project.pbxproj").write_text(project, encoding="utf-8")
        bundled = nightly.bundled_paths(root)
    assert "CmuxNextApp" not in " ".join(bundled), bundled


def test_decide_checks_out_before_it_classifies() -> None:
    """Without the checkout the gate silently never fires."""
    import yaml

    steps = _safe_load_yaml(nightly_expand(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["decide"]["steps"]
    names = [step.get("id") or step.get("uses", "") for step in steps]
    checkout = next(i for i, n in enumerate(names) if n.startswith("actions/checkout@"))
    assert checkout < names.index("decide"), "decide must classify a checked-out tree"


def test_next_decide_checks_out_only_its_executable_dependencies() -> None:
    """NEXT needs only its controls; other branches still classify the full tree."""
    import yaml

    steps = _safe_load_yaml(nightly_expand(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["decide"]["steps"]
    checkouts = [step for step in steps if step.get("uses", "").startswith("actions/checkout@")]
    assert len(checkouts) == 2
    sparse = next(step for step in checkouts if "sparse-checkout" in step["with"])
    full = next(step for step in checkouts if "sparse-checkout" not in step["with"])
    assert sparse["if"] == (
        "github.ref == 'refs/heads/nightly-next' && steps.mirror.outputs.served != 'true'"
    )
    assert full["if"] == "github.ref != 'refs/heads/nightly-next'"
    assert sparse["with"]["sparse-checkout-cone-mode"] is False
    for checkout in checkouts:
        assert checkout["with"]["ref"] == "${{ github.sha }}"
        assert checkout["with"]["fetch-depth"] == 1
        assert checkout["with"]["persist-credentials"] is False
        assert steps.index(checkout) < next(i for i, step in enumerate(steps) if step.get("id") == "decide")

    # Execute from precisely the declared files, without the full checkout on sys.path.
    paths = sparse["with"]["sparse-checkout"].split()
    # /.gitmodules: actions/checkout's submodule foreach reads it (test_sparse_checkout_keeps_gitmodules.py).
    # The shadow app-input digest step runs decide-shadow-app-input-digest.sh, which bounds
    # scripts/ci/app_input_digest.py (stdlib only) through scripts/ci/timeout.sh.
    # decide's github-script runs scripts/ci/nightly-steps/decide.cjs (moved out to keep nightly.yml under its size limit).
    # The saved-data step runs scripts/cmux-next/safe_storage_keys.py nightly: it reads the live feed with
    # nightly_version.py, fetches through net-retry.sh (git_fetch_retry.py), then checks; all stdlib only.
    # The "Read the Node pins" step reads the Node pins (.node-version*) the build jobs install.
    assert paths == ["/scripts/ci/nightly-publication-marker.py", "/scripts/ci/app_input_digest.py",
                     "/scripts/ci/result_key.py",
                     "/scripts/ci/nightly-steps/decide-shadow-app-input-digest.sh",
                     "/scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh",
                     "/scripts/ci/nightly-steps/net-retry.sh",
                     "/scripts/ci/nightly-steps/decide.cjs",
                     "/scripts/ci/git_fetch_retry.py",
                     "/scripts/ci/nightly_version.py", "/scripts/cmux-next/safe_storage_keys.py",
                     "/scripts/ci/timeout.sh",
                     "/.node-version", "/.node-version-22", "/.gitmodules", "/scripts/ci/"]
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        for path in paths:
            relative = path.lstrip("/")
            source = ROOT / relative
            target = root / relative
            if source.is_dir():
                # The checkout's pattern takes the whole directory (scripts/ci/), so the copy does too:
                # the ci-infra lay's helpers import their scripts/ci siblings (ci_process_tree).
                shutil.copytree(source, target, dirs_exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, target)
        marker = subprocess.run(
            [sys.executable, "scripts/ci/nightly-publication-marker.py"],
            cwd=root, input=f"<!-- cmux-published-sha: {HEAD_SHA} -->", text=True,
            capture_output=True, check=True,
        )
        assert marker.stdout.strip() == HEAD_SHA
        # The saved-data step's helpers start from the sparse copy alone (no import from the rest of the tree).
        for helper in ("scripts/cmux-next/safe_storage_keys.py", "scripts/ci/nightly_version.py",
                       "scripts/ci/git_fetch_retry.py"):
            ran = subprocess.run([sys.executable, "-I", helper, "--help"], cwd=root, capture_output=True, text=True)
            assert ran.returncode == 0, f"{helper} --help exited {ran.returncode}: {ran.stderr[-2000:]}"
        subprocess.run(["bash", "-n", "scripts/ci/nightly-steps/net-retry.sh"], cwd=root, check=True)


def test_next_decide_refuses_an_update_that_drops_saved_data() -> None:
    """A nightly-next build that could make Chromium delete saved cookies or passwords never builds.

    The step (scripts/cmux-next/safe_storage_keys.py nightly; tests/test_cmux_next_safe_storage_keys.py) fails the job, and
    decide's should_build turns false, so the jobs gated on always() (the push retry) skip it too (#77869).
    """
    import yaml

    job = _safe_load_yaml(nightly_expand(WORKFLOW.read_text(encoding="utf-8")))["jobs"]["decide"]
    steps = job["steps"]
    guard = next(step for step in steps if step.get("id") == "saved-data")
    cleanup = next(step for step in steps if step.get("name") == "Drop the mirror-borrowing git store")
    assert steps.index(guard) < steps.index(cleanup), "the mirror git store stays through the saved-data check"
    assert steps.index(guard) > next(i for i, step in enumerate(steps) if step.get("id") == "decide")
    assert guard["run"] == "python3 scripts/cmux-next/safe_storage_keys.py nightly"
    assert "|| true" not in guard["run"], "the check fails closed"
    assert "github.ref == 'refs/heads/nightly-next'" in guard["if"]
    assert "steps.decide.outputs.should_build == 'true'" in guard["if"]
    assert "continue-on-error" not in guard, "a refusal must fail the nightly"
    assert guard["env"]["HEAD_SHA"] == "${{ steps.decide.outputs.head_sha }}"
    assert guard["env"]["FEEDS"] == "${{ steps.decide.outputs.feeds }}"
    # #75579 added the unchanged-app-input skip; #80723 dropped the RC duplicate-run term.
    assert job["outputs"]["should_build"] == (
        "${{ steps.app-input-digest.outputs.skip_unchanged != 'true' && steps.saved-data.outcome != 'failure' "
        "&& steps.decide.outputs.should_build || 'false' }}")


def test_a_failing_classifier_builds() -> None:
    """The PR claims a fail-open here; drive it rather than assume it."""
    for command in ("false", "printf 'not json\\n'"):
        result = run_decide(event="push", interval="0", comparison=NEUTRAL_CHANGE,
                            classifier=command)
        assert should_build(result), f"{command} must rebuild the app"
        assert result["warnings"]


def test_an_unproven_comparison_builds() -> None:
    for unusable in [
        # Not a fast-forward from the published commit, so the file list does
        # not describe the whole gap.
        comparison(["web/app/page.tsx"], status="diverged"),
        comparison(["web/app/page.tsx"], merge_base_commit={"sha": "c" * 40}),
        # GitHub truncates the list past 300 files.
        comparison(["web/app/page.tsx"] * 300),
        # No file list at all, or a comparison the API would not return.
        comparison([], files=None),
        comparison([]),
        {},
        # The comparison request itself failed.
        False,
    ]:
        result = run_decide(event="push", interval="0", comparison=unusable)
        assert should_build(result), f"{unusable} must rebuild the app"
    assert run_decide(event="push", interval="0", comparison=False)["warnings"]


def test_default_interval_is_two_hours_and_overridable() -> None:
    assert env_value("PUSH_MIN_INTERVAL_HOURS") == (
        "${{ vars.NIGHTLY_PUSH_MIN_INTERVAL_HOURS || '2' }}"
    )


def test_push_to_main_skips_while_published_commit_is_young() -> None:
    result = run_decide(event="push", tag_age_hours=0.5)
    assert not should_build(result)
    assert result["outputs"]["should_publish"] == "true"
    assert result["outputs"]["head_sha"] == HEAD_SHA
    assert len(result["notices"]) == 1 and "Skipping this push" in result["notices"][0]


def test_push_to_main_builds_once_published_commit_is_old_enough() -> None:
    assert not should_build(run_decide(event="push", tag_age_hours=1.999))
    assert should_build(run_decide(event="push", tag_age_hours=2))
    assert should_build(run_decide(event="push", tag_age_hours=2.5))


def test_non_default_interval_changes_the_push_decision() -> None:
    assert should_build(run_decide(event="push", tag_age_hours=2.5, interval="2"))
    assert not should_build(run_decide(event="push", tag_age_hours=2.5, interval="3"))


def test_zero_or_invalid_interval_restores_publish_every_push() -> None:
    assert should_build(run_decide(event="push", interval="0"))
    assert should_build(run_decide(event="push", interval="not-a-number"))


def test_lookup_failures_build() -> None:
    result = run_decide(event="push", get_commit_fails=True)
    assert should_build(result)
    assert result["warnings"]
    assert should_build(run_decide(event="push", tag_sha=None))


def test_same_commit_still_skips_as_before() -> None:
    assert not should_build(
        run_decide(event="push", tag_sha=HEAD_SHA, tag_age_hours=2.5)
    )


def test_schedule_dispatch_and_rc_are_not_throttled() -> None:
    assert should_build(run_decide(event="schedule", tag_age_hours=0.1))
    assert should_build(run_decide(event="workflow_dispatch", tag_age_hours=0.1))
    assert should_build(
        run_decide(event="push", ref="refs/heads/rc/v1.2.3", tag_age_hours=0.1)
    )


NEXT_ENV = {"NIGHTLY_NEXT_FEED_BASE": "https://files-next.cmux.com/nightly-next", "NIGHTLY_NEXT_WRITER": "mac"}


def test_nightly_next_builds_for_publication_only_as_the_mac_writer() -> None:
    # cx-f76kf: one writer, NIGHTLY_NEXT_WRITER (mac, linux or none). A
    # nightly-next run that publishes builds only while it is mac; the main
    # track ignores it. publish-nightly reads it again live.
    for writer in ("linux", "none", " mac-mini"):
        result = run_decide(event="push", ref="refs/heads/nightly-next", tag_age_hours=0.1,
                            extra_env=dict(NEXT_ENV, NIGHTLY_NEXT_WRITER=writer))
        assert not should_build(result), writer
    padded = run_decide(event="push", ref="refs/heads/nightly-next", tag_age_hours=0.1,
                        extra_env=dict(NEXT_ENV, NIGHTLY_NEXT_WRITER=" mac\n"))
    assert should_build(padded)
    # Unset is mac. The vars context gives '' for a variable that does not
    # exist, so decide cannot tell it from an empty value; the final gate,
    # which reads the variable live, refuses an empty one before any write.
    unset = run_decide(event="push", ref="refs/heads/nightly-next", tag_age_hours=0.1,
                       extra_env=dict(NEXT_ENV, NIGHTLY_NEXT_WRITER=""))
    assert should_build(unset)
    main_track = run_decide(event="push", tag_age_hours=2.5, extra_env=dict(NEXT_ENV, NIGHTLY_NEXT_WRITER="linux"))
    assert should_build(main_track)


def test_nightly_next_publishes_its_own_track() -> None:
    # A push to nightly-next (moved only by the promote workflow) builds and
    # publishes the cmux-next track: signed once as cmux NIGHTLY, the app the
    # team runs, with its Developer ID profile (hq#7156), on its own release,
    # feed and environment, and no main push throttle.
    result = run_decide(event="push", ref="refs/heads/nightly-next",
                        tag_age_hours=0.1, extra_env=NEXT_ENV)
    outputs = result["outputs"]
    assert should_build(result)
    assert outputs["should_publish"] == "true"
    assert outputs["track"] == "nightly-next"
    assert outputs["channel"] == "nightly"
    assert outputs["environment"] == "release-next"
    assert outputs["bundle_id"] == "com.cmuxterm.app.nightly"
    assert outputs["app_name"] == "cmux NIGHTLY"
    assert outputs["url_scheme"] == "cmux-nightly"
    assert outputs["entitlements"] == "cmux.nightly.entitlements"
    assert outputs["sign_channel"] == "nightly"
    assert outputs["profile_channel"] == "NIGHTLY"
    assert outputs["release_tag"] == "nightly-next"
    assert outputs["dmg_prefix"] == "cmux-nightly-next-macos"
    assert outputs["feed_base"] == "https://files-next.cmux.com/nightly-next"
    # The same commit is not rebuilt.
    assert not should_build(run_decide(event="push", ref="refs/heads/nightly-next",
                                       tag_sha=HEAD_SHA, extra_env=NEXT_ENV))


def test_nightly_next_summary_ignores_the_retired_hold_and_explains_the_notary_exemption() -> None:
    held = run_decide(
        event="push",
        ref="refs/heads/nightly-next",
        extra_env={
            **NEXT_ENV,
            "NIGHTLY_NEXT_HOLD": "1",
            "NIGHTLY_NEXT_BROWSER_DATA_IMPORT": "compiled-out",
        },
    )
    assert should_build(held)
    held_summary = summary_values(held)
    assert "publication hold" not in held_summary
    assert "deterministic checks" in held_summary["required hold verification"]
    assert not any("SIGTRAP" in warning for warning in held["warnings"]), held["warnings"]

    compiled_out = run_decide(
        event="push",
        ref="refs/heads/nightly-next",
        extra_env={
            **NEXT_ENV,
            "NIGHTLY_NEXT_NOTARY_PAUSED": "1",
            "NIGHTLY_NEXT_BROWSER_DATA_IMPORT": "compiled-out",
        },
    )
    assert should_build(compiled_out)
    assert compiled_out["outputs"]["notary_paused"] == "false"
    assert "bypassed" in summary_values(compiled_out)["NIGHTLY_NEXT_NOTARY_PAUSED"]


def test_main_and_rc_keep_the_release_environment_and_feeds() -> None:
    main_outputs = run_decide(event="push", tag_age_hours=2.5, extra_env=NEXT_ENV)["outputs"]
    assert main_outputs["track"] == "nightly"
    assert main_outputs["environment"] == "release"
    assert main_outputs["feed_base"] == "https://files.cmux.com/nightly"
    assert main_outputs["release_tag"] == "nightly"
    rc_outputs = run_decide(event="push", ref="refs/heads/rc/v1.2.3", extra_env=NEXT_ENV)["outputs"]
    assert rc_outputs["environment"] == "release"
    assert rc_outputs["feed_base"] == "https://files.cmux.com/rc"
    # Any other branch is an unpublished dogfood run.
    other = run_decide(event="workflow_dispatch", ref="refs/heads/feat-cmux-next", extra_env=NEXT_ENV)["outputs"]
    assert other["should_publish"] == "false"
    assert other["environment"] == "release"


def main() -> None:
    for name, value in sorted(globals().items()):
        if name.startswith("test_") and callable(value):
            value()
    print("PASS: nightly push throttle")


if __name__ == "__main__":
    main()
