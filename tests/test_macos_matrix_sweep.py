#!/usr/bin/env python3
"""scripts/fuzz/macos-matrix/sweep.sh: with two lanes, every release runs once per run, and a later run of the
same WORK runs it again. Runs the real script with a stand-in tart, vm.sh, sw_vers and df."""
from __future__ import annotations

import json
import os
import pathlib
import shutil
import stat
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
SWEEP = ROOT / "scripts/fuzz/macos-matrix/sweep.sh"
VM = ROOT / "scripts/fuzz/macos-matrix/vm.sh"

FAKE_VM = r"""#!/usr/bin/env bash
# Stand-in vm.sh: record the release, write a results archive with a PASS.
set -euo pipefail
major=""; res=""
while [[ $# -gt 0 ]]; do
  case "$1" in --majors) major=$2; shift 2 ;; --results) res=$2; shift 2 ;; *) shift ;; esac
done
echo "$major" >> "$RUNLOG"
sleep 0.3
d=$(mktemp -d); printf '{"%s": {"verdict": "PASS", "os": "%s"}}' "$major" "$major" > "$d/matrix.json"
tar czf "$res" -C "$d" matrix.json
"""


def executable(path: pathlib.Path, text: str) -> None:
    path.write_text(text)
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class SweepRunsEachReleaseOnce(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        here = self.tmp / "runner"
        here.mkdir()
        shutil.copy(SWEEP, here / "sweep.sh")
        releases = [{"version": v, "ref": f"img:{v}", "disk_gb": 1} for v in ("14.0", "14.1", "14.3", "14.4.1")]
        (here / "versions.json").write_text(json.dumps({"releases": releases}))
        executable(here / "vm.sh", FAKE_VM)
        bin_ = self.tmp / "bin"
        bin_.mkdir()
        executable(bin_ / "tart", "#!/bin/sh\nexit 0\n")
        executable(bin_ / "sw_vers", "#!/bin/sh\necho 26.5\n")
        # df -g WORK: a header and a row whose 4th column is the free GB.
        executable(bin_ / "df", "#!/bin/sh\necho 'Filesystem 1G-blocks Used Available'\necho 'disk 1000 10 990'\n")
        self.env = {**os.environ, "PATH": f"{bin_}:{os.environ['PATH']}", "TART_BIN": str(bin_ / "tart"),
                    "RUNLOG": str(self.tmp / "runs.log")}
        self.here, self.work = here, self.tmp / "work"
        (self.tmp / "new.zip").write_text("build")

    def sweep(self) -> list[str]:
        r = subprocess.run(["bash", str(self.here / "sweep.sh"), "run", "--build", str(self.tmp / "new.zip"),
                            "--suites", "basics", "--lanes", "2", "--floor-gb", "0", "--work", str(self.work)],
                           env=self.env, capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, r.stderr[-2000:])
        return (self.tmp / "runs.log").read_text().split()

    def test_two_lanes_run_each_release_once(self) -> None:
        runs = self.sweep()
        self.assertEqual(sorted(runs), ["14.0", "14.1", "14.3", "14.4.1"], runs)

    def test_a_later_run_runs_them_again_and_a_dead_claim_frees_its_release(self) -> None:
        self.sweep()
        # A claim left by a lane that is gone (a stopped run) must not block the release.
        stale = self.work / "sweep/claims/14.3"
        stale.mkdir(parents=True, exist_ok=True)
        (stale / "pid").write_text("999999")
        runs = self.sweep()
        self.assertEqual(sorted(runs), sorted(["14.0", "14.1", "14.3", "14.4.1"] * 2), runs)
        self.assertEqual(list((self.work / "sweep/claims").iterdir()), [])


class VmSlotsCapConcurrentVms(unittest.TestCase):
    """Two sweeps in different work dirs on one host booted a third VM, which macOS refuses. vm.sh's
    take_vm_slot holds one of FUZZ_VM_SLOTS host-wide locks per VM: four runs at once hold at most two."""

    def test_four_runs_hold_at_most_two_slots(self) -> None:
        text = VM.read_text()
        start, end = text.index("VM_SLOTS="), text.index("release_vm_slot() {")
        funcs = text[start:text.index("\n", end)]
        tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        worker = tmp / "worker.sh"
        worker.write_text(f"""set -euo pipefail
{funcs}
take_vm_slot
echo "+ $(python3 -c 'import time; print(time.time())')" >> "$LOG"
python3 -c 'import time; time.sleep(0.6)'
echo "- $(python3 -c 'import time; print(time.time())')" >> "$LOG"
release_vm_slot
""")
        log = tmp / "log"
        env = {**os.environ, "FUZZ_VM_SLOT_DIR": str(tmp / "slots"), "LOG": str(log)}
        env.pop("FUZZ_VM_SLOTS", None)
        procs = [subprocess.Popen(["bash", str(worker)], env=env) for _ in range(4)]
        for p in procs:
            self.assertEqual(p.wait(timeout=60), 0)
        events = sorted((float(t), k) for k, t in (line.split() for line in log.read_text().splitlines()))
        self.assertEqual(len(events), 8, log.read_text())
        held = peak = 0
        for _, kind in sorted(events, key=lambda e: (e[0], e[1] == "+")):  # a release sorts before a take
            held += 1 if kind == "+" else -1
            peak = max(peak, held)
        self.assertEqual(peak, 2)


    def test_a_vm_sees_another_vms_slot_but_not_its_own(self) -> None:
        # The VM that unlocked the keychain relocked it when it ended, while another lane's VM was
        # booting: only the last VM out relocks (relock_keychain asks other_vm_running).
        text = VM.read_text()
        slots = text[text.index("VM_SLOTS="):text.index("\n", text.index("release_vm_slot() {"))]
        other = text[text.index("other_vm_running() {"):text.index("\n}\n", text.index("other_vm_running() {")) + 2]
        tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        script = tmp / "check.sh"
        script.write_text(f"""set -uo pipefail
{slots}
{other}
take_vm_slot
other_vm_running && echo alone=no || echo alone=yes
touch "$TMPD/holding"
while [ ! -e "$TMPD/go" ]; do python3 -c 'import time; time.sleep(0.05)'; done
other_vm_running && echo with_other=yes || echo with_other=no
release_vm_slot
""")
        env = {**os.environ, "FUZZ_VM_SLOT_DIR": str(tmp / "slots"), "TMPD": str(tmp)}
        env.pop("FUZZ_VM_SLOTS", None)
        first = subprocess.Popen(["bash", str(script)], env=env, stdout=subprocess.PIPE, text=True)
        for _ in range(200):
            if (tmp / "holding").exists():
                break
            subprocess.run(["python3", "-c", "import time; time.sleep(0.05)"])
        holder = subprocess.Popen(["bash", "-c", f"""{slots}
take_vm_slot; touch "$TMPD/second"; while [ ! -e "$TMPD/done" ]; do python3 -c 'import time; time.sleep(0.05)'; done"""],
                                  env=env)
        for _ in range(200):
            if (tmp / "second").exists():
                break
            subprocess.run(["python3", "-c", "import time; time.sleep(0.05)"])
        (tmp / "go").touch()
        out, _ = first.communicate(timeout=60)
        (tmp / "done").touch()
        holder.wait(timeout=60)
        self.assertIn("alone=yes", out)
        self.assertIn("with_other=yes", out)

class VncUrl(unittest.TestCase):
    """15.0, 2026-12-04: vm.sh read tart-run.log before Tart printed its VNC line, so fuzz.py got the port
    "None" and the run ended with no verdict. vnc_arg answers only for a whole URL; vm.sh waits for it."""

    def vnc_arg(self, log_text: str | None) -> subprocess.CompletedProcess:
        text = VM.read_text()
        start = text.index("vnc_arg() {")
        func = text[start:text.index("\n}\n", start) + 2]
        tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp)
        log = tmp / "tart-run.log"
        if log_text is not None:
            log.write_text(log_text)
        return subprocess.run(["bash", "-c", f'{func}\nvnc_arg "$1"', "x", str(log)], capture_output=True, text=True)

    def test_a_whole_url_gives_host_port_and_password(self) -> None:
        r = self.vnc_arg("VNC server is running at vnc://:large-shy-elephant-mystery@127.0.0.1:49607\n")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), "127.0.0.1:49607:large-shy-elephant-mystery")

    def test_no_url_yet_is_not_an_answer(self) -> None:
        for text in (None, "", "Starting VM...\n", "VNC server is running at vnc://:pw@127.0.0.1\n"):
            self.assertNotEqual(self.vnc_arg(text).returncode, 0, text)

    def test_vm_sh_waits_for_the_url(self) -> None:
        text = VM.read_text()
        self.assertIn('until vncarg=$(vnc_arg "$out/tart-run.log"); do', text)


if __name__ == "__main__":
    unittest.main()
