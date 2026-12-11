#!/usr/bin/env python3
"""Ten agents' duplicate reads on one machine, before and after acpmux collate (collate.rs).

    python3 scripts/measure/collate-agents.py --acpmux PATH [--agents 10] [--rounds 4] [--tree DIR]

Each synthetic agent has its own worktree of one shared clone (what a lane has) and runs, per round,
the reads agents were seen repeating on 2026-11-30: `git fetch origin`, `git ls-remote origin`, a
search over the whole checkout (`find TREE -type f -name ...`, and `rg` when it is installed) and a
history scan (`git log --all --oneline -- PATH`). The rounds start together, as polling agents do.

Three passes, same load: "before" with nothing on PATH (each agent runs its own); "after" with
`acpmux collate install`'s shims first on PATH and ACPMUX_COLLATE=1 (the default: in-flight only);
"after_ttl30", the same with a 30 s cache window configured. The remote moves before every round,
and fetches in all three passes must still update the worktrees to its newest commit.

Fetches and lists that reached the remote are counted by the remote itself (its `uploadpack` is a
counting wrapper), not by acpmux's ledger; scans executed are counted by a wrapper around the real
search program. CPU and block I/O are the children's rusage; peak concurrent scans is sampled.
Prints one JSON object (and writes it to $FAST_CHECKS_OUT/collate-agents.json when set).
"""

import argparse
import json
import os
import resource
import shutil
import subprocess
import sys
import tempfile
import threading
import time


def clean_env(env=None):
    """The environment without the CI job's own git settings (GIT_DIR, GIT_INDEX_FILE, ...), which
    would point every git call here at the job's checkout."""
    env = dict(os.environ if env is None else env)
    for k in list(env):
        if k.startswith("GIT_") and k not in ("GIT_TERMINAL_PROMPT",):
            del env[k]
    env.setdefault("GIT_CONFIG_NOSYSTEM", "1")
    # A pool worker has no git identity: the seed repos commit as the bench.
    env.update(GIT_AUTHOR_NAME="collate-bench", GIT_AUTHOR_EMAIL="bench@localhost",
               GIT_COMMITTER_NAME="collate-bench", GIT_COMMITTER_EMAIL="bench@localhost")
    return env


def sh(*args, cwd=None, env=None, check=True):
    p = subprocess.run(args, cwd=cwd, env=clean_env(env), capture_output=True, text=True)
    if check and p.returncode != 0:
        sys.exit("collate-agents: %s (in %s) exited %d: %s" % (" ".join(args), cwd, p.returncode,
                                                               (p.stderr or p.stdout)[-800:]))
    return p


def make_remote(root, commits):
    """A bare remote with history, served through a counting upload-pack."""
    seed = os.path.join(root, "seed")
    os.makedirs(seed)
    sh("git", "init", "-q", "-b", "main", cwd=seed)
    env = dict(clean_env(), GIT_AUTHOR_NAME="b", GIT_AUTHOR_EMAIL="b@b", GIT_COMMITTER_NAME="b",
               GIT_COMMITTER_EMAIL="b@b")
    for i in range(commits):
        d = os.path.join(seed, "src", "m%02d" % (i % 40))
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "f%d.txt" % i), "w") as f:
            f.write(("line %d needle\n" % i) * 200)
        if i % 25 == 0 or i == commits - 1:
            sh("git", "add", "-A", cwd=seed)
            sh("git", "commit", "-q", "-m", "c%d" % i, cwd=seed, env=env)
    for b in range(20):
        sh("git", "branch", "b%d" % b, cwd=seed)
    remote = os.path.join(root, "remote.git")
    sh("git", "clone", "-q", "--bare", seed, remote)
    counter = os.path.join(root, "upload-pack.count")
    open(counter, "w").close()
    wrapper = os.path.join(root, "counting-upload-pack")
    with open(wrapper, "w") as f:
        f.write('#!/bin/sh\necho x >> %s\nexec git-upload-pack "$@"\n' % counter)
    os.chmod(wrapper, 0o755)
    return seed, remote, counter, wrapper


def move_remote(seed, remote):
    """One new commit on the remote, so a fetch has something to bring."""
    env = dict(clean_env(), GIT_AUTHOR_NAME="b", GIT_AUTHOR_EMAIL="b@b", GIT_COMMITTER_NAME="b",
               GIT_COMMITTER_EMAIL="b@b")
    with open(os.path.join(seed, "moving.txt"), "a") as f:
        f.write("%f\n" % time.time())
    sh("git", "add", "-A", cwd=seed)
    sh("git", "commit", "-q", "-m", "move", cwd=seed, env=env)
    sh("git", "push", "-q", remote, "main", cwd=seed)


def counting_bin(root, program):
    """A folder with `program` wrapped to count each execution (placed after the shims)."""
    real = shutil.which(program)
    if not real:
        return None, None
    d = os.path.join(root, "count-" + program)
    os.makedirs(d, exist_ok=True)
    counter = os.path.join(root, program + ".count")
    open(counter, "w").close()
    with open(os.path.join(d, program), "w") as f:
        # Counted once per call: a host's own shim for the program that finds this one on PATH
        # again does not count twice.
        f.write('#!/bin/sh\n[ -n "$COLLATE_BENCH_COUNTED" ] || echo "$*" >> %s\n'
                'COLLATE_BENCH_COUNTED=1 exec %s "$@"\n' % (counter, real))
    os.chmod(os.path.join(d, program), 0o755)
    return d, counter


def lines(path):
    with open(path) as f:
        return sum(1 for _ in f)


def agent_round(wt, tree, env, have_rg, errors):
    steps = [
        ["git", "fetch", "-q", "origin"],
        ["git", "ls-remote", "origin"],
        ["git", "log", "--all", "--oneline", "--", "src/m07"],
        ["find", tree, "-type", "f", "-name", "f1*.txt"],
    ]
    if have_rg:
        steps.append(["rg", "-l", "needle", tree])
    for argv in steps:
        p = subprocess.run(argv, cwd=wt, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                           text=True)
        if p.returncode not in (0, 1):
            errors.append("%s: %s %s" % (" ".join(argv[:3]), p.returncode, p.stderr[-200:]))


def sample_scans(stop, peak, names):
    while not stop.is_set():
        out = subprocess.run(["ps", "-axo", "comm="], capture_output=True, text=True).stdout
        n = sum(1 for l in out.splitlines() if os.path.basename(l.strip()) in names)
        peak[0] = max(peak[0], n)
        time.sleep(0.1)


def run_pass(name, root, acpmux, agents, rounds, tree, collate, ttl_s=None):
    work = os.path.join(root, name)
    os.makedirs(work)
    seed, remote, up_counter, wrapper = make_remote(work, 600)
    main = os.path.join(work, "clone")
    sh("git", "clone", "-q", remote, main)
    sh("git", "config", "remote.origin.uploadpack", wrapper, cwd=main)
    wts = []
    for a in range(agents):
        wt = os.path.join(work, "wt%d" % a)
        sh("git", "worktree", "add", "-q", "-b", "agent%d" % a, wt, "origin/main", cwd=main)
        wts.append(wt)
    count_dirs = {}
    for prog in ("find", "rg"):
        d, c = counting_bin(work, prog)
        if d:
            count_dirs[prog] = (d, c)
    have_rg = "rg" in count_dirs
    base_path = ":".join([d for d, _ in count_dirs.values()] + [os.environ.get("PATH", "/usr/bin:/bin")])
    env = dict(clean_env(), PATH=base_path, GIT_TERMINAL_PROMPT="0")
    env.pop("CMUX_COLLATED", None)
    state = os.path.join(work, "collate-state")
    if collate:
        home = os.path.join(work, "acpmux-home")
        os.makedirs(home)
        shim_env = dict(env, ACPMUX_HOME=home)
        shims = sh(acpmux, "collate", "install", env=shim_env).stdout.strip()
        env = dict(shim_env, PATH=shims + ":" + base_path, ACPMUX_COLLATE="1",
                   ACPMUX_COLLATE_DIR=state, ACPMUX_COLLATE_SCAN_SLOTS="2")
        if ttl_s is not None:
            # Exercise installations that still set the old fetch cache window.
            env["ACPMUX_COLLATE_FETCH_TTL_S"] = str(ttl_s)
            env["ACPMUX_COLLATE_LS_REMOTE_TTL_S"] = str(ttl_s)
    else:
        env["ACPMUX_COLLATE"] = "0"
    # The clone's own fetch and the worktrees above went through the remote: start counting now.
    open(up_counter, "w").close()
    for _, c in count_dirs.values():
        open(c, "w").close()
    stop = threading.Event()
    peak = [0]
    sampler = threading.Thread(target=sample_scans, args=(stop, peak, {"find", "rg"}), daemon=True)
    sampler.start()
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    errors = []
    t0 = time.time()
    for r in range(rounds):
        move_remote(seed, remote)
        threads = [threading.Thread(target=agent_round, args=(wt, tree or main, env, have_rg, errors))
                   for wt in wts]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
    wall = time.time() - t0
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    stop.set()
    sampler.join()
    # Every worktree ends on the remote's newest main.
    want = sh("git", "rev-parse", "main", cwd=remote).stdout.strip()
    stale = [wt for wt in wts if sh("git", "rev-parse", "origin/main", cwd=wt).stdout.strip() != want]
    requested_scans = agents * rounds * (2 if have_rg else 1)
    out = {
        "pass": name,
        "agents": agents,
        "rounds": rounds,
        "remote_reads_requested": agents * rounds * 2,
        "remote_reads_executed": lines(up_counter),
        "scans_requested": requested_scans,
        "scans_executed": sum(lines(c) for _, c in count_dirs.values()),
        "peak_concurrent_scans": peak[0],
        "wall_s": round(wall, 2),
        "cpu_user_s": round(after.ru_utime - before.ru_utime, 2),
        "cpu_sys_s": round(after.ru_stime - before.ru_stime, 2),
        "block_in": after.ru_inblock - before.ru_inblock,
        "block_out": after.ru_oublock - before.ru_oublock,
        "stale_worktrees": len(stale),
        "errors": errors[:5],
        "error_count": len(errors),
    }
    if collate:
        out["ledger"] = json.loads(sh(acpmux, "collate", "stats", "--json", env=env).stdout or "{}")
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--acpmux", required=True)
    ap.add_argument("--agents", type=int, default=10)
    ap.add_argument("--rounds", type=int, default=4)
    ap.add_argument("--tree", help="a big tree to search (default: the shared clone)")
    a = ap.parse_args()
    root = tempfile.mkdtemp(prefix="collate-bench-")
    try:
        res = {
            "host": os.uname().nodename,
            "cores": os.cpu_count(),
            "before": run_pass("before", root, a.acpmux, a.agents, a.rounds, a.tree, False),
            # The default: in-flight sharing only; every caller sees a fetch that began after it asked.
            "after": run_pass("after", root, a.acpmux, a.agents, a.rounds, a.tree, True),
            # A 30 s cache window for ls-remote. Fetches must still see the current tip.
            "after_ttl30": run_pass("after_ttl30", root, a.acpmux, a.agents, a.rounds, a.tree, True, 30),
        }
    finally:
        if os.environ.get("COLLATE_BENCH_KEEP"):
            print("kept " + root, file=sys.stderr)
        else:
            shutil.rmtree(root, ignore_errors=True)
    text = json.dumps(res, indent=1)
    print(text)
    out = os.environ.get("FAST_CHECKS_OUT")
    if out:
        os.makedirs(out, exist_ok=True)
        with open(os.path.join(out, "collate-agents.json"), "w") as f:
            f.write(text)
    # The remote moves before every round. Each pass must finish on the newest tip, even with
    # a 30-second window configured.
    ok = all(res[mode]["stale_worktrees"] == 0 and res[mode]["error_count"] == 0
             for mode in ("before", "after", "after_ttl30"))
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
