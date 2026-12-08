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
# Clippy on acpmux alone (the repo's changed-packages gate also builds dependents that need
# Zig, which this runner lacks). A compile error fails; so does any lint in a file this change
# touches. Lints elsewhere are the base's (hub/hooks.rs is dead code on the base).
lint=$(mktemp)
cargo clippy -p acpmux --lib --tests --message-format=short 2>&1 | tee "$lint" || true
if grep -qE '^error: could not compile' "$lint"; then
  grep -E '^[^ ]+\.rs:[0-9]+:[0-9]+: error' "$lint" | grep -v 'hub/hooks.rs\|hub/mod.rs' && {
    echo "FAIL: clippy found a compile error outside the base's known lints"; exit 1; } || true
fi
for f in import/folder.rs import/folder_tests.rs runtime/chats.rs runtime/chats_tests.rs runtime/run.rs; do
  if grep -E "auto_session/${f}:[0-9]+:[0-9]+: (warning|error)" "$lint"; then
    echo "FAIL: clippy flags a line in ${f}"; exit 1
  fi
done
echo "acpmux-auto-stuck-home-checks: all passed"
