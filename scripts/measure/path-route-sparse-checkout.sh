#!/usr/bin/env bash
# Compare ordinary NEXT PR sparse checkout profiles with the existing checkout-startup harness.
# Measures widening from shared local Git objects, without transport, and checks route parity.
# Run on managed Linux:
#   cmux-ci test --setup none --requires-linux --timeout 480 -- bash scripts/measure/path-route-sparse-checkout.sh
set -euo pipefail
test "$(uname -s)" = Linux
python3 tests/test_cmux_next_route.py -k scheme_inputs_keep_tracked_directories
python3 tests/test_ci_workflow_file_size.py
python3 -u - <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import time

def run(*args, cwd=None, input=None, env=None):
    return subprocess.run(args, cwd=cwd, input=input, env=env, text=True, check=True,
                          stdout=subprocess.PIPE).stdout.strip()

root = Path.cwd()
snap = run("git", "rev-parse", "HEAD")
tree = run("git", "rev-parse", "HEAD^{tree}")
objects = run("git", "rev-parse", "--path-format=absolute", "--git-path", "objects")
print(f"snapshot={snap} tree={tree}")
workflow = (root / ".github/workflows/cmux-next.yml").read_text()
step = workflow.split("      - name: Widen the sparse checkout with a parallel blob fetch\n", 1)[1]
body = textwrap.dedent(step.split("        run: |\n", 1)[1].split("      - name:", 1)[0])
helper = Path("scripts/ci/prefetch-sparse-checkout.sh")
catalog = Path("scripts/ci/path-route-sparse-checkout.txt")
full = (root / catalog).read_text().strip()
sparse = full.replace("\n/cmux-tui/\n", "\n/cmux-tui/**/Cargo.toml\n")
assert sparse != full
env = {**os.environ, "POOL_RUNNER": "false", "GITHUB_EVENT_NAME": "pull_request",
       "PR_BASE_REF": "feat-cmux-next", "CI_FULL_CI_ONE_SHOT": "1", "EVENT_ACTION": "synchronize",
       "EVENT_LABEL": "", "GH_TOKEN": ""}
cases = [
    ("ordinary", {}, sparse),
    ("retry ordinary with old label", {"GITHUB_RUN_ATTEMPT": "2"}, sparse),
    ("non-full label", {"EVENT_ACTION": "labeled", "EVENT_LABEL": "dev-build"}, sparse),
    ("explicit full-ci", {"EVENT_ACTION": "labeled", "EVENT_LABEL": "full-ci"}, full),
    ("full-ci one-shot opt-out", {"CI_FULL_CI_ONE_SHOT": "0"}, full),
    ("pool", {"POOL_RUNNER": "true"}, full),
    ("push", {"GITHUB_EVENT_NAME": "push", "PR_BASE_REF": ""}, full),
    ("dispatch", {"GITHUB_EVENT_NAME": "workflow_dispatch", "PR_BASE_REF": ""}, full),
    ("other branch", {"PR_BASE_REF": "main"}, full),
    ("case-sensitive branch", {"PR_BASE_REF": "Feat-cmux-next"}, full),
]
probe = """
import os
import sys
from pathlib import Path
sys.path.insert(0, "scripts/ci")
import json
import cmux_next_route as r
import fast_tier_cargo_route as cargo
root = Path.cwd()
if os.environ.get("LEGACY_XCODE_LOOKUP") == "1":
    def working_tree_scheme_inputs(root):
        text = (root / r.APP_PROJECT).read_text(encoding="utf-8")
        return sorted({entry + "/" if (root / entry).is_dir() else entry
                       for entry in r.PHASE_INPUT.findall(text)})

    r._scheme_phase_rust_inputs = working_tree_scheme_inputs
paths = ["cmux-tui/bindings/typescript/client.ts", "cmux-tui/vendor/example.txt",
         "cmux-tui/build-support/notices/toolchains/example.txt", "cmux-tui/Cargo.lock",
         "cmux-tui/crates/cmux-app-ffi/src/lib.rs", "cmux-tui/crates/acpmux/src/peer.rs",
         "scripts/cmux-next/perf-budgets.json", "README.md"]
print(json.dumps({"scheme": r._scheme_phase_rust_inputs(root), "ffi": r.app_ffi_inputs(root),
                  "cargo": cargo.inputs(root),
                  "route": {p: r.outputs(r.path_route(root, "pull_request", [p], set())) for p in paths}},
                 sort_keys=True))
"""
bootstrap = "/scripts/ci/prefetch-sparse-checkout.sh\n/scripts/ci/path-route-sparse-checkout.txt\n/.gitmodules\n"
baseline = "bash scripts/ci/prefetch-sparse-checkout.sh < scripts/ci/path-route-sparse-checkout.txt"
with tempfile.TemporaryDirectory(prefix="manifest-router-bench-", dir=os.environ.get("RUNNER_TEMP") or None) as directory:
    tmp = Path(directory)
    stub = tmp / "step"
    (stub / helper).parent.mkdir(parents=True)
    (stub / helper).write_text("cat\n")
    (stub / catalog).write_text(full + "\n")
    for case, overrides, expected in cases:
        assert run("bash", "-c", body, cwd=stub, env={**env, **overrides}) == expected, case
    print(f"workflow event and placement cases={len(cases)}")
    expected_routes = None
    for index, variant in enumerate(("baseline", "candidate")):
        repo = tmp / str(index)
        repo.mkdir()
        run("git", "init", "-q", "-b", "trial", str(repo))
        (repo / ".git/objects/info/alternates").write_text(objects + "\n")
        run("git", "update-ref", "HEAD", snap, cwd=repo)
        run("git", "sparse-checkout", "set", "--no-cone", "--stdin", cwd=repo, input=bootstrap)
        run("git", "reset", "-q", "--hard", snap, cwd=repo)
        start = time.monotonic()
        step_result = run("bash", "-c", baseline if variant == "baseline" else body, cwd=repo, env=env)
        duration = time.monotonic() - start
        count = sum(1 for entry in run("git", "ls-files", "-t", "-z", cwd=repo).split("\0")
                    if entry.startswith("H "))
        present_manifests = tuple(sorted(path.relative_to(repo).as_posix()
                                          for path in (repo / "cmux-tui").rglob("Cargo.toml")))
        if index == 0:
            expected_manifests = present_manifests
        assert present_manifests == expected_manifests
        routes = run(sys.executable, "-c", probe, cwd=repo)
        old_routes = run(sys.executable, "-c", probe, cwd=repo,
                         env={**env, "LEGACY_XCODE_LOOKUP": "1"})
        if expected_routes is None:
            expected_routes = routes
            assert old_routes == routes, "legacy lookup on a full checkout"
        assert routes == expected_routes, f"routing mismatch for {variant}"
        assert (repo / "cmux-tui/bindings/typescript").exists() == (variant == "baseline")
        print(f"{variant} trial {index + 1}: {duration:.3f}s {count} files {len(present_manifests)} manifests {step_result}")
        if index == 1:
            diff = set(json.loads(expected_routes)["scheme"]) - set(json.loads(old_routes)["scheme"])
            print(f"legacy working-tree lookup loses scheme directories in narrow checkout: {sorted(diff)}")
            assert "cmux-tui/bindings/typescript/" in diff

    adapter = tmp / "adapter"
    adapter.write_text(r"""#!/usr/bin/env python3
import json, subprocess, sys, time
from pathlib import Path
repo, commit, _, launcher, _, session = sys.argv[1:]
cwd = Path(session)
def run(*args, **kwargs):
    return subprocess.check_output(args, text=True, cwd=cwd, **kwargs).strip()
objects = run("git", "-C", repo, "rev-parse", "--path-format=absolute", "--git-path", "objects")
run("git", "init", "-q", "-b", "trial")
(cwd / ".git/objects/info/alternates").write_text(objects + "\n")
run("git", "update-ref", "HEAD", commit)
bootstrap = "/scripts/ci/prefetch-sparse-checkout.sh\n/scripts/ci/path-route-sparse-checkout.txt\n/.gitmodules\n"
run("git", "sparse-checkout", "set", "--no-cone", "--stdin", input=bootstrap)
run("git", "reset", "-q", "--hard", commit)
start = time.monotonic()
run("bash", launcher)
elapsed = time.monotonic() - start
paths = sum(p.startswith("H ") for p in run("git", "ls-files", "-t", "-z").split("\0"))
manifests = len(list((cwd / "cmux-tui").rglob("Cargo.toml")))
print(json.dumps({"widen_s": elapsed, "files": paths, "manifests": manifests}))
""")
    adapter.chmod(0o755)
    baseline_script, candidate_script = tmp / "baseline", tmp / "candidate"
    baseline_script.write_text(baseline + "\n")
    candidate_script.write_text(body)
    report = run(sys.executable, "scripts/measure/checkout-startup.py", "--repo", str(root), "--commit", snap,
                 "--adapter", str(adapter), "--before", str(baseline_script), "--after", str(candidate_script),
                 "--runs", "3", cwd=root, env=env)
    print(report)
    medians = json.loads(report.splitlines()[-1])["medians"]
    assert medians["after"]["files"] < medians["before"]["files"]
    assert medians["after"]["manifests"] == medians["before"]["manifests"]
    assert medians["after"]["widen_s"] < medians["before"]["widen_s"], "no improvement in cached-object widening"
PY
