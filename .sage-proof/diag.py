"""Why each target script routes as it does, then the target tests and the new runner test. Exit 1 on any red."""
import shutil, subprocess, sys
from pathlib import Path
sys.path.insert(0, "scripts/ci")
import detect_ci_change_areas as d
root = Path(".")
refs = d._load_macos_job_test_references(root)
for p in ("scripts/" + "blacksmith-testbox-" + "source-mtimes.py", "scripts/ci/" + "owned_" + "build_state.py"):
    why = []
    print("WHY", p, d.ci_helper_areas(p, root, refs, base_root=root, why=why), why, flush=True)
shutil.copyfile(str(Path(__file__).parent / "test_detect_ci_change_areas_test_runners.py"),
                "scripts/ci/tests/test_detect_ci_change_areas_test_runners.py")
red = 0
for name in ("test_trusted_base_router_copy_applies_the_registry_lane_rule",
             "test_helper_a_test_only_unrouted_workflows_run_names_reaches_no_lane",
             "test_repository_helpers_route_by_where_they_run",
             "test_a_script_only_unrouted_workflows_or_linux_guards_run_reaches_no_macos_lane"):
    r = subprocess.run([sys.executable, "-c", f"import sys; sys.path.insert(0, 'tests'); import test_ci_change_areas as t; t.{name}(); print('PASS {name}')"])
    print("RESULT", name, r.returncode, flush=True); red |= r.returncode != 0
r = subprocess.run([sys.executable, "scripts/ci/tests/test_detect_ci_change_areas_test_runners.py", "-v"])
print("RESULT runner-test", r.returncode, flush=True); red |= r.returncode != 0
sys.exit(1 if red else 0)
