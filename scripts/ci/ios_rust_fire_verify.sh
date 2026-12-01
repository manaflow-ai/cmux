#!/usr/bin/env bash
# Temporary (dropped before land): clippy for cmux-mobile-link and the phone-api contract, regenerated.
set -u
out="${FAST_CHECKS_OUT:-/tmp/ios-rust-fire-out}"; mkdir -p "$out"
cd cmux-next-ios/rust || exit 1
rc=0
cargo clippy -p cmux-mobile-link --all-targets -- -D warnings > "$out/clippy.log" 2>&1 || rc=1
grep -E "^(error|warning)" "$out/clippy.log" | sort | uniq -c | head -20
CMUX_UPDATE_PHONE_API=1 cargo test -p cmux-mobile-host --test phone_api_contract > "$out/contract-update.log" 2>&1; echo "update exit=$?"
cp crates/cmux-mobile-api/phone-api.json "$out/phone-api.json"
git diff --stat -- crates/cmux-mobile-api/phone-api.json
cargo test -p cmux-mobile-host --test phone_api_contract > "$out/contract.log" 2>&1 || rc=1
tail -3 "$out/contract.log"
exit $rc
