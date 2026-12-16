#!/usr/bin/env python3
"""scripts/ci/ios-sim-pool.sh off the tailnet: with no controller answer, upload and submit go to the controller's
public route by OIDC (scripts/ci/ios_sim_public.py, faked here) and collect reads its result without the fleet
client; with neither route, upload fails and submit submits nothing. Leo, 2026-11-28: "They need to be on, and they
need to be serving all of these things." """
from __future__ import annotations

import io
import os
import subprocess
import tarfile
import tempfile
import textwrap
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/ios-sim-pool.sh"

FAKE_PUBLIC = textwrap.dedent("""\
    import os, shutil, sys
    log = os.path.join(os.environ["FAKE"], "public.calls")
    with open(log, "a") as f:
        f.write(" ".join(sys.argv[1:]) + "\\n")
    if not os.environ.get("FAKE_PUBLIC"):
        sys.exit(1)
    if sys.argv[1] == "probe":
        print("true")
    elif sys.argv[1] == "put":
        print("sha256:" + sys.argv[3])
    elif sys.argv[1] == "run":
        print("step 0123456789abcdef01234567 submitted by OIDC")
        shutil.copy(os.environ["FAKE_RESULT"], sys.argv[sys.argv.index("--out") + 1])
        sys.exit(int(os.environ.get("FAKE_RC", "0")))
""")


def result_tgz(path: Path, cases: int) -> None:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        for name, body in (("summary.txt", "summary\n"),
                           ("junit.xml", "".join(f'<testcase name="t{i}"/>\n' for i in range(cases)))):
            data = body.encode()
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    path.write_bytes(buf.getvalue())


class PublicRoute(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        (self.dir / "ios_sim_public.py").write_text(FAKE_PUBLIC)
        (self.dir / "pool/products").mkdir(parents=True)
        (self.dir / "pool/products/ios-sim-build.tar.gz").write_bytes(b"x" * 1000)
        result_tgz(self.dir / "result.tgz", 3)

    def run_pool(self, command, **env):
        full = {**os.environ, "FAKE": str(self.dir), "SIM_PUBLIC": str(self.dir / "ios_sim_public.py"),
                "CMUX_IOS_SIM_POOL_DIR": str(self.dir / "pool"), "RUNNER_TEMP": str(self.dir),
                "GITHUB_RUN_ID": "46194270445", "HEAD_SHA": "a" * 40, "CONTROLLER": "",
                "FAKE_RESULT": str(self.dir / "result.tgz"), "CMUX_IOS_SIM_POOL_WAIT": "30", **env}
        full.pop("ACTIONS_ID_TOKEN_REQUEST_URL", None)
        return subprocess.run(["bash", str(SCRIPT), command], env=full, capture_output=True, text=True,
                              cwd=ROOT, timeout=60)

    def calls(self):
        return (self.dir / "public.calls").read_text().splitlines()

    def test_upload_submit_collect_by_oidc(self):
        up = self.run_pool("upload", FAKE_PUBLIC="1")
        self.assertEqual(up.returncode, 0, up.stderr)
        self.assertEqual((self.dir / "pool/route").read_text().strip(), "public")
        parts = (self.dir / "pool/products.parts").read_text().strip()
        self.assertRegex(parts, r"^sha256:[0-9a-f]{64}$")
        self.assertTrue(any(c.startswith("put ") for c in self.calls()))
        sub = self.run_pool("submit", FAKE_PUBLIC="1", FAKE_RC="1")
        self.assertEqual(sub.returncode, 0, sub.stderr)
        got = self.run_pool("collect", FAKE_PUBLIC="1")
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertTrue(got.stdout.startswith("fail "), got.stdout + got.stderr)
        self.assertIn("ran 3 tests and some failed (submitted by OIDC)", got.stdout)
        run = [c for c in self.calls() if c.startswith("run ")][0]
        self.assertIn(f"--products {parts}", run)
        self.assertIn("--skip CmuxMobileInstantPerfTests", run)

    def test_neither_route_fails_upload_and_submits_nothing(self):
        up = self.run_pool("upload")
        self.assertNotEqual(up.returncode, 0)
        self.assertIn("neither the controller nor its public route", up.stderr)
        sub = self.run_pool("submit", PRODUCTS="sha256:" + "1" * 64)
        self.assertNotEqual(sub.returncode, 0)
        self.assertFalse((self.dir / "pool/submitted").exists())
        self.assertTrue(self.run_pool("collect").stdout.startswith("none 0 no pool run was submitted"))


FAKE_CLIENT = textwrap.dedent("""\
    import os, sys
    with open(os.path.join(os.environ["FAKE"], "client.calls"), "a") as f:
        f.write(" ".join(sys.argv[1:]) + "\\n")
    print("step 0123456789abcdef01234567 submitted")
""")


class TailnetRoute(PublicRoute):
    """upload picks the tailnet route in its own process (it writes pool/route and fetches the client), so
    submit, a later process, finds the route chosen and must still find the client: cmux run 49138612241's
    submit died on `client: unbound variable` and the Mac ran the simulator tests itself."""

    def test_submit_after_upload_chose_the_tailnet_runs_the_fetched_client(self):
        (self.dir / "pool/route").write_text("tailnet\n")
        (self.dir / "pool/fleet-client").mkdir()
        (self.dir / "pool/fleet-client/ci-client.py").write_text(FAKE_CLIENT)
        sub = self.run_pool("submit", CONTROLLER="http://127.0.0.1:9", PRODUCTS="sha256:" + "1" * 64)
        self.assertEqual(sub.returncode, 0, sub.stderr)
        self.assertNotIn("unbound variable", sub.stderr)
        exit_file = self.dir / "pool/exit"
        for _ in range(300):
            if exit_file.exists() and exit_file.read_text().strip():
                break
            time.sleep(0.1)
        self.assertEqual(exit_file.read_text().strip(), "0", (self.dir / "pool/step.log").read_text())
        calls = (self.dir / "client.calls").read_text()
        self.assertIn("run --class simulator", calls)
        self.assertIn("--arg skip=CmuxMobileInstantPerfTests", calls)

    test_upload_submit_collect_by_oidc = None
    test_neither_route_fails_upload_and_submits_nothing = None


if __name__ == "__main__":
    unittest.main()
