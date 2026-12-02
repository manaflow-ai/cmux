#!/usr/bin/env python3
"""cloud-chat-proof.py frees and names the plan's machine cap, and two proof jobs never share a GUI session.

Run 46680355774's prod leg failed at "cloud new-machine (for the model stub)": the production probe account
was at its plan's cap ("this plan allows 20 machines in all, paused ones included"), and the proof then
waited ten more minutes for a machine that was never coming. The proof now kills the machines earlier proof
runs left (a proof name, another run's, older than any proof job) before it makes one, and on a cap
refusal says at once what holds the account. Run 46680357562's Claude prod leg shared one Mac user with
another slot's proof job and its app never answered: gui_session_lock.py serialises them.
"""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROOF = ROOT / "scripts/cmux-next/cloud-chat-proof.py"
LOCK = ROOT / "scripts/cmux-next/gui_session_lock.py"
WORKFLOW = ROOT / ".github/workflows/cloud-chat-proof.yml"

FAKE_CMUX = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
words = sys.argv[1:]
verb = " ".join(words[:2])
kills = Path(os.environ["FAKE_KILLS"])
if words == ["app", "identify", "--json"]:
    print(json.dumps({"result": {"pid": 1, "app_bundle_path": os.environ["FAKE_APP"]}}))
elif words == ["app", "call", "auth.status", "--json"]:
    print(json.dumps({"result": {"signed_in": True, "backend": "https://cloud-api-staging.cmux.dev",
                                   "cloud_environment": "staging"}}))
elif words == ["app", "quit", "--json"]:
    print(json.dumps({"result": {"quitting": True}}))
elif verb == "cloud list-machines":
    print(json.dumps({"loaded": True, "account": {"signed_in": True}, "machines": json.loads(os.environ["FAKE_ROWS"])}))
elif verb == "vm token":
    print(json.dumps({"ok": True}))
elif verb == "cloud new-machine":
    # As run 46680355774's CLI said it.
    sys.stderr.write(json.dumps({"code": "unavailable", "message": "newCloudMachine unavailable: new Cloud machine: "
                     "this plan allows 20 machines in all, paused ones included; delete one first"}) + "\n")
    sys.exit(1)
elif verb == "cloud kill-machine":
    with kills.open("a") as out:
        out.write(words[words.index("--target") + 1] + "\n")
    print(json.dumps({"ok": True}))
elif verb == "cloud start-chat":
    sys.stderr.write(json.dumps({"code": "cloud.start_failed", "message": "refused"}) + "\n")
    sys.exit(1)
else:
    print(json.dumps({"result": {}}))
'''


class MachineCapTests(unittest.TestCase):
    def run_proof(self, tmp: Path, rows: list, *extra: str) -> tuple[subprocess.CompletedProcess, dict, list[str]]:
        app = tmp / "cmux NEXT DEV.app"
        cli = app / "Contents/Resources/bin/cmux"
        cli.parent.mkdir(parents=True, exist_ok=True)
        cli.write_text(FAKE_CMUX)
        cli.chmod(0o755)
        for tool in ("log", "open"):
            (tmp / tool).write_text("#!/bin/sh\nexit 0\n")
            (tmp / tool).chmod(0o755)
        evidence = tmp / "evidence.json"
        env = {**os.environ, "FAKE_APP": str(app.resolve()), "FAKE_ROWS": json.dumps(rows),
               "FAKE_KILLS": str(tmp / "kills"), "CMUX_PROOF_LOG_TOOL": str(tmp / "log"),
               "CMUX_PROOF_OPEN_TOOL": str(tmp / "open")}
        done = subprocess.run(
            [sys.executable, "-I", str(PROOF), "--app", str(app), "--tag", "ccp-200", "--prompt", "p",
             "--agent", "claude", "--cloud-backend", "staging", "--expected-api-origin",
             "https://cloud-api-staging.cmux.dev", "--evidence", str(evidence), *extra],
            env=env, capture_output=True, text=True, timeout=120)
        kills = (tmp / "kills").read_text().split() if (tmp / "kills").exists() else []
        return done, json.loads(evidence.read_text()), kills

    def test_sweeps_only_earlier_proof_runs_stale_machines(self) -> None:
        old, new = int(time.time()) - 4 * 3600, int(time.time()) - 600
        rows = [
            {"machine_id": "vm_old_ccp", "title": "ccp-100", "status": "paused", "created_at": old},
            {"machine_id": "vm_old_cwm", "title": "cwm-100-prod-folder-claude", "status": "failed", "created_at": old},
            {"machine_id": "vm_old_share", "title": "share-100-1", "status": "paused", "created_at": old},
            {"machine_id": "vm_live_ccp", "title": "ccp-150", "status": "running", "created_at": new},
            {"machine_id": "vm_this_run", "title": "ccp-200", "status": "running", "created_at": old},
            {"machine_id": "vm_placement", "title": "cmux-" + "a" * 40, "status": "paused", "created_at": old},
            {"machine_id": "vm_person", "title": "my machine 7", "status": "paused", "created_at": old},
            {"machine_id": "vm_undated", "title": "ccp-101", "status": "paused"},
            {"machine_id": "vm_going", "title": "ccp-102", "status": "deleting", "created_at": old},
        ]
        with tempfile.TemporaryDirectory() as tmp:
            done, evidence, kills = self.run_proof(Path(tmp), rows)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        swept = [kill for kill in kills if kill in {"machine:vm_old_ccp", "machine:vm_old_cwm", "machine:vm_old_share"}]
        self.assertEqual(swept, ["machine:vm_old_ccp", "machine:vm_old_cwm", "machine:vm_old_share"])
        for kept in ("vm_live_ccp", "vm_placement", "vm_person", "vm_undated", "vm_going"):
            self.assertNotIn(f"machine:{kept}", kills)
        step = next(step for step in evidence["steps"] if step["step"] == "sweep earlier proof runs' machines")
        self.assertEqual(step["exit"], 0)
        self.assertEqual(step["stale"], 3)
        self.assertEqual(step["holders"]["count"], len(rows))
        self.assertEqual(step["holders"]["by_family"]["cmux-<placement>"], 1)
        self.assertEqual(step["holders"]["by_family"]["ccp-N"], 5)

    def test_cap_refusal_names_the_holders_without_the_ten_minute_wait(self) -> None:
        rows = [{"machine_id": f"vm_{n}", "title": "cmux-" + f"{n:040x}", "status": "paused",
                 "created_at": int(time.time())} for n in range(20)]
        with tempfile.TemporaryDirectory() as tmp:
            started = time.monotonic()
            done, evidence, _ = self.run_proof(Path(tmp), rows, "--model-stub")
            elapsed = time.monotonic() - started
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertLess(elapsed, 60, "a cap refusal must not wait for a machine by name")
        self.assertEqual(evidence["result"], "fail: infra: the account is at its plan's machine cap (see holders)")
        step = next(step for step in evidence["steps"] if step["step"] == "cloud new-machine (for the model stub)")
        self.assertIn("machines in all", step["stderr"])
        self.assertEqual(step["holders"], {"count": 20, "by_status": {"paused": 20}, "by_family": {"cmux-<placement>": 20}})


class GuiSessionLockTests(unittest.TestCase):
    def lock(self, tmp: Path, slot: str, *words: str) -> subprocess.CompletedProcess:
        temp = tmp / slot
        temp.mkdir(exist_ok=True)
        env = {**os.environ, "CMUX_GUI_SESSION_LOCK": str(tmp / "gui.lock"), "RUNNER_TEMP": str(temp)}
        return subprocess.run([sys.executable, "-I", str(LOCK), *words], env=env, capture_output=True,
                              text=True, timeout=60)

    def test_a_second_job_waits_for_the_first_and_then_holds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            try:
                self.assertEqual(self.lock(tmp, "a", "acquire", "--label", "job-a").returncode, 0)
                busy = self.lock(tmp, "b", "acquire", "--wait", "1")
                self.assertEqual(busy.returncode, 1)
                self.assertIn("job-a", busy.stdout)
                self.assertEqual(self.lock(tmp, "a", "release").returncode, 0)
                took = self.lock(tmp, "b", "acquire", "--wait", "10", "--label", "job-b")
                self.assertEqual(took.returncode, 0, took.stdout + took.stderr)
            finally:
                self.lock(tmp, "a", "release")
                self.lock(tmp, "b", "release")

    def test_both_proof_jobs_hold_the_session_to_their_end(self) -> None:
        text = WORKFLOW.read_text()
        for job, nxt in (("  proof-staging:\n", "  proof-prod:\n"), ("  proof-prod:\n", "  verdict:\n")):
            body = text[text.index(job):text.index(nxt)]
            hold = body.index("gui_session_lock.py acquire")
            self.assertLess(hold, body.index("agent profile"), job)
            release = body.index("gui_session_lock.py release")
            self.assertGreater(release, body.index("- name: Remove the auth profile"), job)
            self.assertIn("if: always()", body[body.rindex("- name:", 0, release):release])


if __name__ == "__main__":
    unittest.main()
