"""CI venvs are made from python3's real path (2026-12-06).

A venv made through a symlink to a relocatable CPython records the symlink's folder as its home and finds no
standard library: every mini's step PATH has ~/.local/bin/python3 -> ~/.local/python-3.14.0/bin/python3, and the
cmux35 land gates died in "setup (linux)" with "No module named 'encodings'"."""
import os
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
MAKERS = [ROOT / "scripts/ci/venv-with-packages.sh", ROOT / "scripts/ci/cmux-next-steps/checks-prepare-python.sh"]
REAL = re.compile(r"""^py="\$\(python3 -c '(.+)'\)"$""", re.M)


def test_every_ci_venv_is_made_from_the_real_python():
    for script in MAKERS:
        text = script.read_text()
        assert REAL.search(text), f"{script.name}: no real-path python3"
        commands = [l for l in text.splitlines() if not l.lstrip().startswith(("#", "echo"))]
        assert not [l for l in commands if re.search(r"(^|[\s;!])python3 -m venv", l)], \
            f"{script.name}: a venv from the PATH's python3"


def test_the_real_path_line_sees_through_a_symlinked_python3():
    code = REAL.search(MAKERS[0].read_text()).group(1)
    real = os.path.realpath(sys.executable)
    with tempfile.TemporaryDirectory() as td:
        os.symlink(real, os.path.join(td, "python3"))
        out = subprocess.run(["bash", "-c", f"python3 -c '{code}'"], capture_output=True, text=True, check=True,
                             env={**os.environ, "PATH": td + os.pathsep + os.environ.get("PATH", "")}).stdout.strip()
    assert out == real


def test_a_venv_made_by_the_helper_imports_its_standard_library():
    real = os.path.realpath(sys.executable)
    with tempfile.TemporaryDirectory() as td:
        os.mkdir(os.path.join(td, "bin"))
        os.symlink(real, os.path.join(td, "bin", "python3"))
        venv = os.path.join(td, "venv")
        # No package: the helper's own checks run, and its install line gets nothing to install.
        script = MAKERS[0].read_text().split('\nif "$dir/bin/python" -m pip --version')[0]
        subprocess.run(["bash", "-c", script, "venv-with-packages.sh", venv], check=True, capture_output=True,
                       env={**os.environ, "PATH": os.path.join(td, "bin") + os.pathsep + os.environ.get("PATH", "")})
        subprocess.run([os.path.join(venv, "bin", "python"), "-I", "-c", "import encodings"], check=True)
