#!/usr/bin/env bash
# cmux-next.yml checks: "Web update pointer".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
python3 tests/test_web_ota_publication_contract.py
python3 tests/test_web_ota_pointer_openssl.py
python3 tests/test_web_ota_pointer_hybrid.py
bash tests/test_web_ota_pointer.sh
bash tests/test_web_pieces_file.sh
