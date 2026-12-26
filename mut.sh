set -o pipefail
T=$(mktemp -d /tmp/acpt.XXXXXX); export TMPDIR=$T; cd cmux-tui
mkdir -p "${CARGO_TARGET_DIR:-target}"; chmod go-w "${CARGO_TARGET_DIR:-target}"; ls -ld "${CARGO_TARGET_DIR:-target}"; echo "MUT none, whole suite"; cargo test -p acpmux --test stand_in_tests -- remote_guard; base=$?
cargo test -p acpmux --test permission_matrix 2>&1 | tail -4; 
for m in owner deny; do
  (cd .. && python3 mut.py $m); echo "MUT $m"; cargo test -p acpmux --test stand_in_tests -- only_the_owners_own_start_is_ever_wider a_deny_all_chat_from_another_connection; echo "MUT $m exit $?"
  (cd .. && tar xmf orig.tar)
done
echo "MUT base=$base"; exit $base
