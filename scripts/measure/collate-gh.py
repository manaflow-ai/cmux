#!/usr/bin/env python3
"""Ten agents' duplicate `gh` reads on one machine, before and after acpmux collate (slice 2, collate/gh.rs).

    python3 scripts/measure/collate-gh.py --acpmux PATH [--agents 10] [--rounds 6]

Each synthetic agent polls, per round, what agents were seen repeating: `gh api repos/o/r/pulls/1`
(a plain GET) and `gh pr view 1 --json state` (a group read). Rounds start together, as polling
agents do. The resource changes every third round.

`gh` here is a stand-in GitHub: a script that counts each request it is sent and answers
`If-None-Match` with a 304 while the resource has not changed, as GitHub does (a 304 costs no rate
limit). So the bench counts requests and rate-limit spend, not GitHub's latency; a run against real
GitHub needs a token and is not done here.

Two passes, same load: "before" (no shims) and "after" (`acpmux collate install`'s shims first on
PATH, ACPMUX_COLLATE=1). Prints one JSON object (and writes $FAST_CHECKS_OUT/collate-gh.json when set).
"""

import argparse
import json
import os
import subprocess
import sys
import tempfile
import threading

FAKE_GH = r"""#!/bin/sh
# A stand-in GitHub: one line per request in $ROOT/requests, a 304 for a matching If-None-Match.
root=__ROOT__
sleep 0.2
v=$(cat "$root/version")
inm=; inc=
for a in "$@"; do case $a in "If-None-Match: "*) inm=${a#If-None-Match: };; -i) inc=1;; esac; done
if [ -n "$inc" ] && [ "$inm" = "\"v$v\"" ]; then
  echo 304 >> "$root/requests"
  printf 'HTTP/2.0 304 Not Modified\r\nEtag: "v%s"\r\n\r\n' "$v"; echo 'gh: HTTP 304' >&2; exit 1
fi
echo 200 >> "$root/requests"
[ -n "$inc" ] && printf 'HTTP/2.0 200 OK\r\nEtag: "v%s"\r\n\r\n' "$v"
printf '{"version":%s}\n' "$v"
"""


def run_pass(name, root, acpmux, agents, rounds, collate):
    d = os.path.join(root, name)
    bin_dir = os.path.join(d, "bin")
    os.makedirs(bin_dir)
    with open(os.path.join(d, "version"), "w") as f:
        f.write("1")
    open(os.path.join(d, "requests"), "w").close()
    gh = os.path.join(bin_dir, "gh")
    with open(gh, "w") as f:
        f.write(FAKE_GH.replace("__ROOT__", "'%s'" % d))
    os.chmod(gh, 0o755)
    env = dict(os.environ, PATH=bin_dir + ":/usr/bin:/bin", ACPMUX_COLLATE_DIR=os.path.join(d, "state"))
    env.pop("CMUX_COLLATED", None)
    if collate:
        env["ACPMUX_HOME"] = os.path.join(d, "acpmux-home")
        env["ACPMUX_COLLATE"] = "1"
        shims = subprocess.run([acpmux, "collate", "install"], env=env, capture_output=True,
                               text=True, check=True).stdout.strip()
        env["PATH"] = shims + ":" + env["PATH"]
    else:
        env["ACPMUX_COLLATE"] = "0"
    wrong = []
    calls = 0
    for r in range(rounds):
        if r and r % 3 == 0:
            with open(os.path.join(d, "version"), "w") as f:
                f.write(str(r // 3 + 1))
        want = r // 3 + 1
        threads = []

        def agent():
            for args in (["api", "repos/o/r/pulls/1"], ["pr", "view", "1", "--json", "state"]):
                p = subprocess.run(["gh"] + args, cwd=d, env=env, capture_output=True, text=True,
                                   stdin=subprocess.DEVNULL)
                if p.returncode != 0 or json.loads(p.stdout or "{}").get("version") != want:
                    wrong.append((args, p.returncode, p.stdout[-200:], p.stderr[-200:]))

        for _ in range(agents):
            t = threading.Thread(target=agent)
            t.start()
            threads.append(t)
        for t in threads:
            t.join()
        calls += agents * 2
    with open(os.path.join(d, "requests")) as f:
        reqs = [l.strip() for l in f if l.strip()]
    return {"calls": calls, "requests": len(reqs), "rate_limit_spent": reqs.count("200"),
            "not_modified": reqs.count("304"), "wrong_answers": len(wrong), "wrong": wrong[:3]}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--acpmux", required=True, type=os.path.abspath)
    ap.add_argument("--agents", type=int, default=10)
    ap.add_argument("--rounds", type=int, default=6)
    a = ap.parse_args()
    with tempfile.TemporaryDirectory() as root:
        out = {"agents": a.agents, "rounds": a.rounds,
               "before": run_pass("before", root, a.acpmux, a.agents, a.rounds, False),
               "after": run_pass("after", root, a.acpmux, a.agents, a.rounds, True)}
    text = json.dumps(out, indent=2)
    print(text)
    if os.environ.get("FAST_CHECKS_OUT"):
        with open(os.path.join(os.environ["FAST_CHECKS_OUT"], "collate-gh.json"), "w") as f:
            f.write(text)
    return 1 if out["after"]["wrong_answers"] or out["before"]["wrong_answers"] else 0


if __name__ == "__main__":
    sys.exit(main())
