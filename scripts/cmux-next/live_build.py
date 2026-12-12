"""Fetch a tagged app archive for a live harness."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def fetch_build(job, destination):
    destination = Path(destination)
    ci = Path(__file__).resolve().parents[1] / "ci"
    with tempfile.TemporaryDirectory(prefix=".fleet-build-", dir=destination.parent) as work:
        work = Path(work)
        archive = work / "app.zip"
        client = None
        if not os.environ.get("CMUX_CI_STEP_KEY"):
            client = shutil.which("cmux-ci") or shutil.which(str(Path.home() / ".local/bin/cmux-ci"))
        env = os.environ.copy()
        if client:
            command = [client]
        else:
            # Fleet steps use a fresh HOME. Use the configured controller's
            # manifest-verified client, independent of the worker's PATH.
            controller = subprocess.check_output(
                [sys.executable, "-I", str(ci / "fleet_config.py")], text=True, timeout=10
            ).strip()
            client_dir = work / "client"
            subprocess.run(
                [sys.executable, "-I", str(ci / "fleet_client_fetch.py"), "fetch", str(client_dir), controller],
                check=True,
                timeout=120,
            )
            command = [sys.executable, str(client_dir / "ci-client.py")]
            env["CMUX_CI_CONTROLLER"] = controller
        subprocess.run([*command, "artifact", job, str(archive)], env=env, check=True, timeout=600)
        archive.replace(destination)
