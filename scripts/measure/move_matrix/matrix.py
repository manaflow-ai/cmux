#!/usr/bin/env python3
"""matrix.py --shapes a,b --runs N --expected FILE --out FILE

The session move matrix's driver: for each folder shape, a chat on "mac" is moved to "cloud" with
`acpmux session move`, the agent there is asked a prompt and the folder edited, the chat is moved
back, and the agent is asked again. Per run, one JSON line in --out and one line on stdout:

  MOVE-MATRIX <shape> run=<n> <outcome> to=<s>s frozen=<ms>ms back=<s>s frozen=<ms>ms differs=<what>

<outcome> is `moved_both`, or `to_cloud_failed:<error code>` / `back_failed:<error code>`.
`differs` names what the round trip changed: the folder (`new-folder`: the chat came back into a
different folder than it left), files missing after it, and whether the agent answered each side.
Exit 1 when a cell's outcome or `differs` is not what --expected pins for its shape (default:
`moved_both`, differs `new-folder`): a fix changes the pin, a regression cannot pass unseen.
"""
import argparse, json, os, re, subprocess, sys, time

T = os.environ["MM_TOOLS"]


def sb(which, cmd, timeout=900):
    t = time.time()
    try:
        r = subprocess.run([T + "/sb", which, "bash", "-c", cmd], capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout, r.stderr, time.time() - t
    except subprocess.TimeoutExpired:
        return 124, "", "timed out after %d s" % timeout, time.time() - t


def sh(s):
    return "'" + s.replace("'", "'\\''") + "'"


def snap(which, d):
    _, out, err, _ = sb(which, "python3 /srv/tools/snap.py %s" % sh(d), 600)
    try:
        return json.loads(out)
    except ValueError:
        return {"error": (err or out)[-300:]}


def move(name, extra):
    rc, out, err, secs = sb("mac", "acpmux --json session move %s %s" % (sh(name), extra), 1500)
    rec = {"rc": rc, "secs": round(secs, 2), "moved": False}
    m = re.search(r"frozen (\d+) ms", err)
    if m:
        rec["frozen_ms"] = int(m.group(1))
    try:
        mv = (json.loads(out[out.index("{"):out.rindex("}") + 1]).get("moves") or [{}])[0]
        rec.update(moved=bool(mv.get("moved")), cwd=mv.get("cwd"), error=mv.get("error"), code=mv.get("errorCode"))
    except ValueError:
        rec["error"] = (err.strip().splitlines() or [out[-300:]])[-1][:400]
    return rec


def asked(which, name):
    rc, out, _, _ = sb(which, "acpmux send %s -q %s" % (sh(name), sh("where are you?")), 240)
    return rc == 0 and "echo cwd=" in out


def cell(shape, run, tag):
    name = ("%s-%s-r%d" % (tag, shape, run)).replace("_", "-")
    rec = {"shape": shape, "run": run}
    rc, out, err, _ = sb("mac", "/srv/tools/fixture.sh %s %s" % (shape, name), 1800)
    cwd0 = out.strip().splitlines()[-1] if rc == 0 and out.strip() else None
    if not cwd0:
        return dict(rec, outcome="fixture_failed", error=err[-400:])
    rc, _, err, _ = sb("mac", "acpmux new -m mmecho -n %s --cwd %s --policy approve-all -q hello" % (sh(name), sh(cwd0)), 300)
    if rc != 0:
        return dict(rec, outcome="start_failed", error=err[-400:])
    before = snap("mac", cwd0)
    dry = move(name, "--machine cloud --carry-changes --dry-run")
    rec["dry_run_says"] = "moves" if not dry.get("error") else "refuses:%s" % (dry.get("code") or "")
    to = rec["to_cloud"] = move(name, "--machine cloud --carry-changes")
    if not to["moved"]:
        rec["answers_after_refusal"] = asked("mac", name)
        return dict(rec, outcome="to_cloud_failed:%s" % (to.get("code") or ""))
    differs = []
    if not asked("cloud", name):
        differs.append("no-answer-on-cloud")
    sb("cloud", "cd %s && echo cloud-new > cloud-new.txt" % sh(to["cwd"]), 60)
    back = rec["back"] = move(name, "--from cloud --machine local --carry-changes")
    if not back["moved"]:
        rec["answers_after_refusal"] = asked("cloud", name)
        return dict(rec, outcome="back_failed:%s" % (back.get("code") or ""))
    after = snap("mac", back["cwd"])
    if os.path.realpath(back["cwd"]) != os.path.realpath(cwd0):
        differs.append("new-folder")
    b, a = before.get("files") or {}, after.get("files") or {}
    missing = sorted(k for k in set(b) - set(a))
    if missing:
        differs.append("missing:" + ",".join(missing[:8]))
    if not any(k == "cloud-new.txt" or k.endswith("/cloud-new.txt") for k in a):
        differs.append("cloud-edit-lost")
    if before.get("branch") != after.get("branch"):
        differs.append("branch:%s->%s" % (before.get("branch"), after.get("branch")))
    if not asked("mac", name):
        differs.append("no-answer-at-home")
    return dict(rec, outcome="moved_both", differs=differs)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--shapes", required=True)
    ap.add_argument("--runs", type=int, default=1)
    ap.add_argument("--expected", required=True)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    expected = json.load(open(a.expected))
    tag, red = "m%d" % (time.time() % 100000), []
    for shape in a.shapes.split(","):
        want = expected.get(shape, {})
        want = (want.get("outcome", "moved_both"), want.get("differs", ["new-folder"]))
        for run in range(1, a.runs + 1):
            rec = cell(shape, run, tag)
            with open(a.out, "a") as f:
                f.write(json.dumps(rec) + "\n")
            to, back = rec.get("to_cloud") or {}, rec.get("back") or {}
            got = (rec["outcome"], rec.get("differs", []) if rec["outcome"] == "moved_both" else want[1])
            ok = got == want and (rec["outcome"] == "moved_both" or rec.get("answers_after_refusal", False))
            print("MOVE-MATRIX %s run=%d %s to=%ss frozen=%sms back=%ss frozen=%sms differs=%s%s" % (
                shape, run, rec["outcome"], to.get("secs", "-"), to.get("frozen_ms", "-"), back.get("secs", "-"),
                back.get("frozen_ms", "-"), ";".join(rec.get("differs", [])) or "-",
                "" if ok else "  RED: pinned %s differs=%s%s" % (want[0], ";".join(want[1]) or "-",
                    "" if rec.get("answers_after_refusal", True) else "; the chat stopped answering after the refusal")),
                flush=True)
            if not ok:
                red.append(shape)
                err = rec.get("error") or to.get("error") or back.get("error")
                if err:
                    print("MOVE-MATRIX-WHY %s %s" % (shape, err), flush=True)
    if red:
        print("MOVE-MATRIX-FAIL red cells: %s" % ",".join(sorted(set(red))))
        sys.exit(1)
    print("MOVE-MATRIX-OK")


main()
