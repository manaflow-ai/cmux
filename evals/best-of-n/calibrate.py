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
        try:
            subprocess.run(["claude", "-p", "--model", a.model, "--effort", a.effort, "--dangerously-skip-permissions",
                            run.prompt_for(a.task)], cwd=repo, capture_output=True, timeout=1500)
        except subprocess.TimeoutExpired:
            pass
        p, t, f = run.hidden_tests(a.task, repo / a.task)
        return p == t and t > 0, p, t, f[:2]
with cf.ThreadPoolExecutor(a.k) as ex:
    res = list(ex.map(one, range(a.k)))
for r in res: print(r)
print(f"{a.set}/{a.task}: solve {sum(r[0] for r in res)}/{a.k}")
