#!/usr/bin/env bash
# Scratch: removes each re-pin marker swift_parity says has landed, until it passes; prints them.
set -uo pipefail
cd "$(dirname "$0")/../.."
n=0
while [ $n -lt 400 ]; do
  out=$(cargo test -q -p cmux-action-catalog --test swift_parity 2>&1)
  if printf '%s\n' "$out" | grep -q "test result: ok"; then echo "GREEN after $n removals"; exit 0; fi
  msg=$(printf '%s\n' "$out" | grep -o "the re-pin landed, so take [^ ]* out of [^ ]*" | head -1)
  if [ -z "$msg" ]; then echo "OTHER FAILURE after $n removals:"; printf '%s\n' "$out" | grep -A4 panicked | cut -c1-800; exit 1; fi
  field=$(printf '%s\n' "$msg" | awk '{print $6}'); f=$(printf '%s\n' "$msg" | awk '{print $NF}')
  p="crates/cmux-action-catalog/${f#*crates/cmux-action-catalog/}"
  echo "STALE ${p##*/} $field"
  grep -vxF -- "$field" "$p" > "$p.new"; mv "$p.new" "$p"
  if ! grep -qv '^#' "$p"; then mv "$p" "/tmp/removed.${p##*/}"; echo "  file emptied"; fi
  n=$((n+1))
done
echo "GAVE UP after $n"; exit 1
