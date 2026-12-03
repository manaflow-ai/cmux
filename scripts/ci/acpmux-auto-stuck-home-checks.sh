#!/usr/bin/env bash
# The acpmux Auto checks for a chat stuck "coming back" and a closed chat's copy retries:
# each named test must run and pass, and clippy must be clean. A run that counts 0 passed fails.
set -euo pipefail
cd "$(dirname "$0")/../../cmux-tui"
out=$(mktemp)
RUSTFLAGS="${RUSTFLAGS:-} --cfg acpmux_tests_rest" cargo test -p acpmux --lib -- \
  auto_session::import::folder_tests \
  auto_session::runtime::chats::tests 2>&1 | tee "$out"
for name in \
  a_plain_folder_handback_never_resurrects_or_overwrites \
  a_plain_folder_handback_retried_is_done_once \
  a_label_that_is_no_file_name_is_refused \
  a_failed_copy_is_sent_again_unless_the_chat_is_closed_or_too_large; do
  grep -qE "${name} \.\.\. ok" "$out" || { echo "FAIL: ${name} did not run and pass"; exit 1; }
done
if grep -qE 'test result: ok\. 0 passed' "$out"; then echo "FAIL: a run counted 0 tests"; exit 1; fi
# Clippy as the repo's required gate runs it: every package the change touches, failing on a
# compile error or a lint on a line the change adds or edits (lints the base already has stay
# warnings: hub/hooks.rs is dead code on the base).
cd ..
base="${CLIPPY_BASE:-$(git merge-base HEAD origin/feat-cmux-next 2>/dev/null || echo 8bbd541a6fd3510876a36113d32f1b4135ad210e)}"
git cat-file -e "$base^{commit}" 2>/dev/null || git fetch -q --depth=20 origin "$base"
python3 .github/scripts/cmux-tui-clippy-changed.py --repo . --base "$base" --lints-on-changed-lines
echo "acpmux-auto-stuck-home-checks: all passed"
