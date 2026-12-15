#!/usr/bin/env bash
# What a Swift SCIP index costs and covers, on a fleet Mac (scripts/code-index/swift_scip.py).
#   cmux-ci run --script scripts/measure/swift-scip-index.sh --ref SHA --class light [--arg PACKAGE_DIR]
# Builds one package (default Packages/macOS/CmuxPhonePush) twice, once with the index store off and once with it
# on, converts the store to SCIP, reads it back, and prints one SWIFT-SCIP-INDEX line. The files go to
# $FAST_CHECKS_OUT (cmux-ci run --artifact DIR).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
pkg="${1:-Packages/macOS/CmuxPhonePush}"
out="${FAST_CHECKS_OUT:-${TMPDIR:-/tmp}/swift-scip-index}"
mkdir -p "$out"
work="$(mktemp -d "${TMPDIR:-/tmp}/swift-scip-index.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# Resolve once, so neither timed build pays for the fetch.
swift package --package-path "$pkg" --scratch-path "$work/resolve" resolve >"$out/resolve.log" 2>&1
cp -R "$work/resolve" "$work/plain"; cp -R "$work/resolve" "$work/indexed"
t=$SECONDS
swift build --package-path "$pkg" --scratch-path "$work/plain" --disable-index-store >"$out/build-plain.log" 2>&1
plain=$((SECONDS - t)); t=$SECONDS
swift build --package-path "$pkg" --scratch-path "$work/indexed" --enable-index-store >"$out/build-indexed.log" 2>&1
indexed=$((SECONDS - t))
store="$(find "$work/indexed" -type d -path '*/index/store' | head -n 1)"
[[ -n "$store" ]] || { echo "swift-scip-index: no index store under $work/indexed"; exit 1; }
t=$SECONDS
python3 -I scripts/code-index/swift_scip.py "$store" "$PWD" "$out/swift.scip.gz" --meta "$out/meta.json"
convert=$((SECONDS - t))
python3 -I scripts/code-index/swift_scip.py check "$out/swift.scip.gz" | tee "$out/check.txt"
pkg_files="$(git ls-files "$pkg" | grep -c '\.swift$' || true)"
echo "SWIFT-SCIP-INDEX package=$pkg build_plain_s=$plain build_indexed_s=$indexed convert_s=$convert store_kib=$(du -sk "$store" | cut -f1) scip_gz_bytes=$(wc -c < "$out/swift.scip.gz" | tr -d ' ') package_swift_files=$pkg_files $(python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); print(" ".join(f"{k}={m[k]}" for k in ("swift_documents","symbols_defined","occurrences")))' "$out/meta.json")"
