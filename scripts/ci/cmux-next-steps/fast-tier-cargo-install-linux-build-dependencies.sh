#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: "Install Linux build dependencies".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
# Skip apt when the runner image already has these (tests/test_ci_apt_skips_baked_packages.py).
if dpkg -s clang libclang-dev pkg-config >/dev/null 2>&1; then
  echo "clang libclang-dev pkg-config: already installed"
else
  sudo apt-get update
  sudo apt-get install -y clang libclang-dev pkg-config
fi
