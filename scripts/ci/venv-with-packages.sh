#!/usr/bin/env bash
# Usage: venv-with-packages.sh DIR PACKAGE==VERSION...
# A venv over the system site-packages at DIR holding PACKAGES. A runner whose python3 cannot seed pip into a venv
# (no python3-venv / a broken ensurepip: ovh-3-6 and cmux-runner-pool-w1a-0280 on 2026-11-29, base linux setup and
# the checks preflight) gets the venv without pip and installs with the system pip seen through the system
# site-packages, else uv, so one runner's missing ensurepip never turns a job red.
# The venv is made from python3's real path: a venv made through a symlink to a relocatable CPython (the minis'
# ~/.local/bin/python3 -> ~/.local/python-3.14.0/bin/python3) records the symlink's folder as its home, finds no
# standard library and dies with "No module named 'encodings'" (cmux35 land gates, 2026-12-06).
set -euo pipefail
dir="$1"; shift
py="$(python3 -c 'import os, sys; print(os.path.realpath(sys.executable))')"
if ! "$py" -m venv --system-site-packages "$dir"; then
  echo "::warning title=venv::${RUNNER_NAME:-this runner}: python3 -m venv could not seed pip (ensurepip); a venv without pip"
  rm -rf -- "$dir"
  "$py" -m venv --without-pip --system-site-packages "$dir"
fi
if ! "$dir/bin/python" -I -c 'import encodings' >/dev/null 2>&1; then
  echo "::error title=venv::${RUNNER_NAME:-this runner}: a venv made from $py cannot import its standard library"
  exit 1
fi
if "$dir/bin/python" -m pip --version >/dev/null 2>&1; then
  "$dir/bin/python" -m pip install --disable-pip-version-check --no-input --quiet "$@"
elif command -v uv >/dev/null; then
  uv pip install --quiet --python "$dir/bin/python" "$@"
else
  echo "::error title=venv::${RUNNER_NAME:-this runner}: no pip in python3 and no uv; cannot install $*"
  exit 1
fi
