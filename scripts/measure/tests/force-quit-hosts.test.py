#!/usr/bin/env python3
"""force-quit-hosts.sh and force_quit_hosts.py: the quit-gamut rewrite still finds its check call, the wrapper adds
the forcequit path and its round hooks, and a recording's VIDEO line becomes the round's video."""
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts" / "measure"))
sys.argv = [sys.argv[0]]
import force_quit_hosts as f  # noqa: E402
import quit_gamut_check as q  # noqa: E402

failures = []


def expect(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    if not ok:
        failures.append(what)


def main():
    # The shell wrapper rewrites quit-gamut.sh: its check call and output folder must still be there to rewrite.
    gamut = (ROOT / "scripts/measure/quit-gamut.sh").read_text()
    expect('python3 scripts/ci/quit_gamut_check.py --dmg "$out/$side.dmg"' in gamut, "quit-gamut.sh's A/B check call")
    expect('out="$PWD/.build/quit-gamut"' in gamut, "quit-gamut.sh's output folder")
    done = subprocess.run(["bash", str(ROOT / "scripts/measure/force-quit-hosts.sh")], capture_output=True, text=True)
    expect(done.returncode == 2 and "head= is required" in done.stderr, "no head= is refused")
    # Fleet job a02b2398: a cold base build outgrew quit-gamut's default budget, and a fleet step's env is closed, so the
    # budget is an arg the wrapper passes on.
    done = subprocess.run(["bash", str(ROOT / "scripts/measure/force-quit-hosts.sh"), "build_timeout=4800"],
                          capture_output=True, text=True)
    expect(done.returncode == 2 and "head= is required" in done.stderr, "build_timeout= is passed on, not refused")

    expect("forcequit" in q.PATHS and "forcequit-dock" in q.PATHS, "forcequit and forcequit-dock are quit paths")
    wrapper = (ROOT / "scripts/measure/force-quit-hosts.sh").read_text()
    expect('paths="forcequit,forcequit-dock"' in wrapper, "the wrapper runs both force quits by default")

    # forcequit-dock: SIGTERM reaches each process attributed to the app, and nothing else.
    mine = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
    other = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
    try:
        real = f.responsible_for
        f.responsible_for = lambda p: 4242 if p == mine.pid else 1  # the attribution as macOS reports it now
        try:
            sent = f.sigterm_attributed({mine.pid: 4242, other.pid: 4242, 4242: 4242}, 4242)
        finally:
            f.responsible_for = real
        mine.wait(timeout=10)
        expect(sent == [mine.pid] and mine.returncode == -15 and other.poll() is None,
               "forcequit-dock sends SIGTERM only to processes still attributed to the app")
    finally:
        for p in (mine, other):
            if p.poll() is None:
                p.kill()
                p.wait()
    expect(q.quit_app is f.quit_app and q.Gamut.round is f.round_ and q.Gamut.record_start is f.record_start,
           "the round, quit and recording hooks are in place")
    expect(f.launch.__module__ == f.__name__ and q.l5.launch is f.launch, "launches go through the self-responsible launch")
    # Fleet step 377aa3af (2026-12-16): in every forcequit round, base and head, the agent hosts died 40 ms after
    # the app, by SIGTERM from the tagged DEV build's own `cmux-tui __dev-reaper` (dev_reaper.rs), which a shipped
    # app never starts. The proof measures what a shipped app's force quit does, so its launch turns the reaper off.
    seen = {}
    real_popen, real_info, real_resp = f.subprocess.Popen, f.smoke.bundle_info, f.smoke.self_responsible

    class FakeProcess:
        pid = 1

    def fake_popen(argv, **kwargs):
        seen.update(kwargs["env"])
        return FakeProcess()
    try:
        f.subprocess.Popen = fake_popen
        f.smoke.bundle_info = lambda app: ("com.example", "cmux")
        f.smoke.self_responsible = lambda argv: argv
        with tempfile.TemporaryDirectory() as home:
            _, marks_read, _ = f.launch(Path(home) / "x.app", {"HOME": home}, Path(home) / "out.log")
            os.close(marks_read)
    finally:
        f.subprocess.Popen, f.smoke.bundle_info, f.smoke.self_responsible = real_popen, real_info, real_resp
    expect(seen.get("CMUX_DEV_KEEP_HELPERS") == "1", "the app launches without the DEV build's reaper")

    with tempfile.TemporaryDirectory() as tmp:
        fake = subprocess.Popen([sys.executable, "-c", "import sys; print('READY epoch_ms=1'); print('VIDEO /x/r.mp4')"],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        fake.wait()
        expect(f.Recorder(fake, Path(tmp)).finish() == "/x/r.mp4", "a recorder's VIDEO line is its video")
        fake = subprocess.Popen([sys.executable, "-c", "print('CANNOT no grant')"], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE)
        fake.wait()
        rec = f.Recorder(fake, Path(tmp))
        expect(rec.finish() is None and "CANNOT no grant" in rec.note, "a recorder that could not record says why")
    # A round that never reached the quit reports no processes of an earlier round's quit.
    gone = subprocess.Popen([sys.executable, "-c", "pass"])
    gone.wait()  # an earlier round's process that has ended since
    f._before_quit.update({gone.pid: f"1 {gone.pid} python3"})
    class Stub:
        out = Path(tempfile.mkdtemp())
        root = tempfile.mkdtemp()
    (Path(Stub.root) / "acpmux").mkdir()
    (Path(Stub.root) / "acpmux" / "daemon.log").write_text("host 7 ended: reopen\n")
    real_round = f._round
    f._round = lambda self, path, state, u, s=None: {"round": 9, "path": path, "state": state, "not_run": "no"}
    try:
        row = f.round_(Stub(), "forcequit-dock", "tool", None)
    finally:
        f._round = real_round
    expect(row.get("ended_after_quit") == [],
           "a round that did not quit reports no earlier round's processes")
    kept = Stub.out / "logs-forcequit-dock-tool-9" / "acpmux" / "daemon.log"
    expect(row.get("logs") == 1 and kept.read_text() == "host 7 ended: reopen\n",
           "the round home's daemon log is kept in the report")
    # A ps that fails after the quit is the round's note; the run's other rounds still run.
    real_rows = f.process_rows
    f._before_quit.update({gone.pid: f"1 {gone.pid} python3"})
    f.process_rows = lambda pids: (_ for _ in ()).throw(subprocess.TimeoutExpired("ps", 10))
    f._round = lambda self, path, state, u, s=None: {"round": 10, "path": path, "state": state}
    try:
        row = f.round_(Stub(), "forcequit-dock", "tool", None)
    except subprocess.TimeoutExpired:
        row = {"ended_after_quit": "raised"}
    finally:
        f._round, f.process_rows = real_round, real_rows
    expect(str(row.get("ended_after_quit")).startswith("unread:"), "a failed ps is the round's note, not the run's end")

    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
