#!/usr/bin/env bash
# cmux-next.yml release-compile-fast-admission: "Record the Release compile admission".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
if [[ "$VERDICT" == pass && "$RESULT" == success ]]; then
  echo "The fleet fast check compiled this commit in Release mode."
  exit 0
fi
echo "::error title=Release compile::the fleet fast check did not compile $REF (verdict ${VERDICT:-none}, job $RESULT); see its log."
exit 1
