#!/usr/bin/env bash
# Usage: venv-with-packages.sh DIR PACKAGE==VERSION...
# A venv over the system site-packages at DIR holding PACKAGES. A runner whose python3 cannot seed pip into a venv
# (no python3-venv / a broken ensurepip: a Linux host and cmux-runner-pool-w1a-0280 on 2026-11-29, base linux setup and
# the checks preflight) gets the venv without pip and installs with the system pip seen through the system
# site-packages, else uv, so one runner's missing ensurepip never turns a job red.
#
# The venv is made from python3's real file, its links resolved: a venv records the directory of the interpreter that
# made it (pyvenv.cfg home) and finds the standard library from there. A python3 that is a link into another tree
# (~/.local/bin/python3 -> ../python-3.14.0/bin/python3 on a fleet Mac, 2026-12-06) gave a venv whose python died
# with "No module named 'encodings'" and whose ensurepip failed, so the land-gates setup went red
# (tests/test_ci_venv_real_python.py).
set -euo pipefail
dir="$1"; shift
python=$(command -v python3)
python=$("$python" -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$python")
if ! "$python" -m venv --system-site-packages "$dir"; then
  echo "::warning title=venv::${RUNNER_NAME:-this runner}: $python -m venv could not seed pip (ensurepip); a venv without pip"
  rm -rf -- "$dir"
  "$python" -m venv --without-pip --system-site-packages "$dir"
fi
if "$dir/bin/python" -m pip --version >/dev/null 2>&1; then
  "$dir/bin/python" -m pip install --disable-pip-version-check --no-input --quiet "$@"
elif command -v uv >/dev/null; then
  uv pip install --quiet --python "$dir/bin/python" "$@"
else
  echo "::error title=venv::${RUNNER_NAME:-this runner}: no pip in python3 and no uv; cannot install $*"
  exit 1
fi
