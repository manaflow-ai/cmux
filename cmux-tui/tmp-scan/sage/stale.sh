#!/usr/bin/env bash
# Scratch: removes each re-pin marker swift_parity says has landed, until it passes; prints the diff.
set -uo pipefail
cd "$(dirname "$0")/../.."
n=0
seen=""
status=1
while true; do
  out=$(cargo test -q -p cmux-action-catalog --test swift_parity 2>&1)
  if printf '%s\n' "$out" | grep -q "test result: ok"; then echo "GREEN after $n removals"; status=0; break; fi
  msg=$(printf '%s\n' "$out" | grep -o "the re-pin landed, so take [^ ]* out of [^ ]*" | head -1)
  if [ -z "$msg" ]; then echo "OTHER FAILURE after $n removals:"; printf '%s\n' "$out" | grep -B2 -A6 panicked | cut -c1-1500; break; fi
  field=$(printf '%s\n' "$msg" | awk '{print $6}'); f=$(printf '%s\n' "$msg" | awk '{print $NF}')
  p="crates/cmux-action-catalog/${f#*crates/cmux-action-catalog/}"
  key="$p:$field"
  case "$seen" in *"|$key|"*) echo "REPEAT $key"; break;; esac
  seen="$seen|$key|"
  echo "STALE ${p##*/} $field"
  grep -vxF -- "$field" "$p" > "$p.new"; mv "$p.new" "$p"
  if ! grep -qv '^#' "$p"; then mv "$p" "/tmp/removed.$$.${p##*/}"; echo "  file emptied"; fi
  n=$((n+1))
done
echo "=====DIFF BEGIN====="
git -C .. diff --no-color -- cmux-tui/crates/cmux-action-catalog/tests/awaiting-repin
echo "=====DIFF END====="
exit $status
