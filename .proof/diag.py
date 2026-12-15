"""Replays test_a_cancel_of_the_watchdog_reaches_the_test_process; on a 20 s miss, dumps /proc for both processes."""
import os, signal, subprocess, sys, tempfile, time
from pathlib import Path
sys.path.insert(0, "tests")
import test_ci_test_deadline as t

def dump(pid, label):
    try:
        st = Path(f"/proc/{pid}/status").read_text()
        keep = [l for l in st.splitlines() if l.split(":")[0] in ("State", "SigQ", "SigPnd", "ShdPnd", "SigBlk", "SigIgn", "SigCgt", "Threads")]
        print(f"  {label} pid {pid}: " + " | ".join(keep))
        for task in os.listdir(f"/proc/{pid}/task"):
            b = f"/proc/{pid}/task/{task}"
            print(f"    thread {task} {Path(b+'/comm').read_text().strip()} wchan={Path(b+'/wchan').read_text().strip()} "
                  f"{[l for l in Path(b+'/status').read_text().splitlines() if l.startswith(('State','SigPnd','SigBlk'))]}")
    except OSError as e:
        print(f"  {label} pid {pid}: {e}")

d = Path(tempfile.mkdtemp(prefix="diag."))
fake = d / "fake_libtest.py"; fake.write_text(t.FAKE)
marker = d / "got-signal"
p = subprocess.Popen([sys.executable, "-I", str(t.SCRIPT), "--deadline-seconds", "120", "--", sys.executable, "-I", str(fake), "trap-term", str(marker)],
                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
line = p.stdout.readline()
while line and line.strip() != "ready":
    line = p.stdout.readline()
sent = time.monotonic()
p.send_signal(signal.SIGTERM)
try:
    p.wait(timeout=20)
    print(f"ok {time.monotonic()-sent:.2f}s rc={p.returncode} marker={marker.exists()}")
    sys.exit(0 if p.returncode == 143 else 1)
except subprocess.TimeoutExpired:
    print(f"MISS marker={marker.exists()}")
    dump(p.pid, "watchdog")
    for e in os.listdir("/proc"):
        if e.isdigit():
            try:
                if Path(f"/proc/{e}/stat").read_text().rsplit(")",1)[1].split()[1] == str(p.pid):
                    dump(int(e), "child"); print("    cmdline", Path(f"/proc/{e}/cmdline").read_bytes().replace(b"\0", b" ")[:200])
            except OSError: pass
    p.kill(); sys.exit(1)
