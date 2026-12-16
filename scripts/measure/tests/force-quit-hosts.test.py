#!/usr/bin/env python3
"""force-quit-hosts.sh and force_quit_hosts.py: the quit-gamut rewrite still finds its check call, the wrapper adds
the forcequit path and its round hooks, and a recording's VIDEO line becomes the round's video."""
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
    sent = f.sigterm_attributed({mine.pid: 4242, other.pid: 1, 4242: 4242}, 4242)
    mine.wait(timeout=10)
    expect(sent == [mine.pid] and mine.returncode == -15 and other.poll() is None,
           "forcequit-dock sends SIGTERM to the app's attributed processes only")
finally:
    for p in (mine, other):
        if p.poll() is None:
            p.kill()
            p.wait()
expect(q.quit_app is f.quit_app and q.Gamut.round is f.round_ and q.Gamut.record_start is f.record_start,
       "the round, quit and recording hooks are in place")
expect(f.launch.__module__ == f.__name__ and q.l5.launch is f.launch, "launches go through the self-responsible launch")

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

sys.exit(1 if failures else 0)
