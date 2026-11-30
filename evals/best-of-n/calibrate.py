#!/usr/bin/env python3
"""calibrate.py SET TASK [-k K] [--model haiku] [--effort low]: K haiku attempts at TASK as run.py prompts them, each
scored by run.py's hidden tests; prints the solve rate. For tasks_crux, aim at 0.25-0.55 per task."""
import argparse, concurrent.futures as cf, importlib.util, shutil, subprocess, sys, tempfile
from pathlib import Path
EVAL = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("bonrun", EVAL / "run.py"); run = importlib.util.module_from_spec(spec)
sys.argv_saved = sys.argv; spec.loader.exec_module(run)
ap = argparse.ArgumentParser(); ap.add_argument("set"); ap.add_argument("task"); ap.add_argument("-k", type=int, default=4)
ap.add_argument("--model", default="haiku"); ap.add_argument("--effort", default="low"); a = ap.parse_args()
run.TASKS = (EVAL / a.set).resolve()
def one(i):
    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp) / "repo"; (repo / a.task).mkdir(parents=True)
        shutil.copy(run.TASKS / a.task / "starter.py", repo / a.task / f"{a.task}.py")
        shutil.copy(run.TASKS / a.task / "prompt.md", repo / a.task / run.brief_name())
        subprocess.run(["git", "init", "-q"], cwd=repo); subprocess.run(["git", "add", "."], cwd=repo)
        subprocess.run(["git", "-c", "user.email=a@b", "-c", "user.name=a", "commit", "-qm", "s"], cwd=repo)
        target = repo / a.task / f"{a.task}.py"; before = target.read_bytes()
        try:
            rc = subprocess.run(["claude", "-p", "--model", a.model, "--effort", a.effort, "--dangerously-skip-permissions",
                                 run.prompt_for(a.task)], cwd=repo, capture_output=True, timeout=1500).returncode
        except subprocess.TimeoutExpired:
            rc = "timeout"
        edited = target.is_file() and target.read_bytes() != before
        p, t, f = run.hidden_tests(a.task, repo / a.task)
        # A no-op attempt (timeout, error exit, file untouched) measures the harness, not the task: kept out of the rate.
        return p == t and t > 0, p, t, f[:2], rc, edited
with cf.ThreadPoolExecutor(a.k) as ex:
    res = list(ex.map(one, range(a.k)))
for r in res: print(r)
real = [r for r in res if r[5] and r[4] == 0]
print(f"{a.set}/{a.task}: solve {sum(r[0] for r in real)}/{len(real)} (of {a.k} attempts; {a.k - len(real)} no-op: timeout, error exit or unedited)")
