T=$(mktemp -d /tmp/acpt.XXXXXX); export TMPDIR=$T CARGO_TARGET_DIR=$T/target; cd cmux-tui && cargo test -p acpmux --test stand_in_tests -- remote_guard
