# SPDX-License-Identifier: MIT
"""Run the mixed receipt's real HTTP fixture and oracle without a desktop."""
from __future__ import annotations

import os
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

if __package__:
    from . import platform_env as penv, tasks as tasksmod
else:
    # Changed-test CI runs the file directly from the repository root.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from cueval import platform_env as penv, tasks as tasksmod


def check_mixed_receipt(out: str, expect) -> None:
    """Exercise the real HTTP fixture and final-state checks without a desktop or a model."""
    from urllib.parse import urlencode
    from urllib.request import urlopen

    task = tasksmod.load_tasks(["mixed-browser-native-receipt"])[0]
    env = tasksmod.TaskEnv(task, out, trial=0, seed=42, fake=True)
    env.reset(start_processes=False)
    code = env.vars["random_code"]
    token = env.vars["token"]
    url = env.vars["web_url"]
    receipt = os.path.join(env.work, "receipt.txt")
    tr = tasksmod.Transcript()
    env.procs.append(penv.start_fixture("web", env.states["web"], env.work,
                                       port=int(env.vars["web_port"]), code=code))
    try:
        tasksmod._wait_port(int(env.vars["web_port"]))
        with urlopen(url, timeout=5) as response:
            expect("Confirmation code:" not in response.read().decode(),
                   "mixed receipt: confirmation absent before order")
        fields = {"full_name": token, "quantity": "3", "color": "blue", "gift": "yes"}
        body = urlencode(fields).encode()
        with urlopen(url + "submit", data=body, timeout=5) as response:
            expect(f"<strong>{code}</strong>" in response.read().decode(),
                   "mixed receipt: order displays this trial's confirmation")
        expect(not env.check(tr)["success"], "mixed receipt: submission alone fails")
        with open(receipt, "a") as f:
            f.write("Receipt: wrong\n")
        expect(not env.check(tr)["success"], "mixed receipt: wrong receipt fails")
        with open(receipt, "w") as f:
            f.write(f"Order name: {token}\nReceipt: {code}\n")
        expect(env.check(tr)["success"], "mixed receipt: matching submission and saved receipt pass")
        with open(receipt, "w") as f:
            f.write(f"Order name: altered\nReceipt: {code}\n")
        expect(not env.check(tr)["success"], "mixed receipt: altered original line fails")
        with open(receipt, "w") as f:
            f.write(f"Order name: {token}\nReceipt: {code}\n")
        with urlopen(url + "submit", data=body, timeout=5) as response:
            response.read()
        result = env.check(tr)
        expect(not result["success"] and not result["checks"][0]["ok"],
               "mixed receipt: duplicate order fails even with the correct receipt")
    finally:
        env.teardown()


class ReceiptFixtureTests(unittest.TestCase):
    def test_mixed_receipt_oracle(self):
        with TemporaryDirectory() as out:
            check_mixed_receipt(out, self.assertTrue)


if __name__ == "__main__":
    unittest.main()
