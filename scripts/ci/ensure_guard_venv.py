"""Install the fast-guard dependencies once per cache path."""

import fcntl
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def packages_import(venv: Path) -> bool:
    python = venv / "bin" / "python3"
    return os.access(python, os.X_OK) and subprocess.run(
        [python, "-c", "import yaml, bashlex"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    ).returncode == 0


def ensure_venv(venv: Path, packages: list[str]) -> None:
    venv.parent.mkdir(parents=True, exist_ok=True)
    # Keep the lock file so every process opens the same inode. The lock
    # covers the readiness check, installation, and replacement together.
    with venv.with_name(f"{venv.name}.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if packages_import(venv):
            return

        # An interrupted installer can leave a private directory, but the
        # shared cache only receives a venv whose dependencies import.
        with tempfile.TemporaryDirectory(prefix=f"{venv.name}.build.", dir=venv.parent) as staging:
            build = Path(staging) / "venv"
            subprocess.run(["python3", "-m", "venv", build], check=True)
            subprocess.run(
                [build / "bin" / "python3", "-m", "pip", "install",
                 "--quiet", "--disable-pip-version-check", "--no-input", *packages],
                check=True,
            )
            if not packages_import(build):
                raise SystemExit("The guard venv could not import PyYAML and bashlex after installation")

            if venv.is_dir() and not venv.is_symlink():
                shutil.rmtree(venv)
            else:
                venv.unlink(missing_ok=True)
            build.rename(venv)


if __name__ == "__main__":
    ensure_venv(Path(sys.argv[1]), sys.argv[2:])
