#!/usr/bin/env bash
# check-chromium-currency.py: a pin at most one Chrome stable milestone behind
# passes, two or more fails, and a manifest it cannot read is exit 2, never a pass.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
check="$here/../check-chromium-currency.py"
work="$(mktemp -d "${TMPDIR:-/tmp}/chromium-currency.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

printf '{"version":"cef-156.0.14-cmux.1","chromium":"156.0.8078.80","backports":["CVE-2026-106378"]}' > "$work/m156.json"
printf '{"version":"cef-154.0.28-cmux.37","chromium":"154.0.8037.98"}' > "$work/m154.json"

python3 "$check" --manifest "$work/m156.json" --stable 157.0.8103.26 >/dev/null || fail "one behind must pass"
python3 "$check" --manifest "$work/m156.json" --stable 156.0.8078.80 >/dev/null || fail "same milestone must pass"
set +e
python3 "$check" --manifest "$work/m154.json" --stable 157.0.8103.26 >/dev/null 2>&1; code=$?
python3 "$check" --manifest "$work/missing.json" --stable 157.0.8103.26 >/dev/null 2>&1; missing=$?
python3 "$check" --manifest "$work/m154.json" --stable 156.0.8078.80 >/dev/null 2>&1; two=$?
set -e
[ "$code" = 1 ] || fail "three behind must fail (got $code)"
[ "$two" = 1 ] || fail "two behind must fail (got $two)"
[ "$missing" = 2 ] || fail "unreadable manifest must be exit 2 (got $missing)"

# Same-milestone security patch lag (e.g. CVE-2026-134401 in 158.0.8127.88 over .36)
# is reported by default and fails with --fail-on-patch-lag; x86_64 version drift
# is caught both with explicit x86_64.chromium and via cef-<major> fallback.
printf '{"version":"cef-158.0.0-cmux.62","chromium":"158.0.8127.36","x86_64":{"version":"cef-156.0.0-cmux.48","chromium":"156.0.8078.80"}}' > "$work/m158-patch-lag.json"
printf '{"version":"cef-158.0.0-cmux.62","chromium":"158.0.8127.89","x86_64":{"version":"cef-156.0.0-cmux.48"}}' > "$work/m158-x86-ver-only.json"
printf '{"version":"cef-158.0.0-cmux.62","chromium":"158.0.8127.89","x86_64":{"version":"cef-158.0.0-cmux.48","chromium":""}}' > "$work/m158-x86-empty.json"
printf '{"version":"cef-158.0.0-cmux.62","chromium":"158.0.8127.36"}' > "$work/m158-arm-only.json"
printf '{"version":"cef-158.0.0-cmux.62","chromium":"158.0.8127.89","x86_64":{"version":"cef-158.0.0-cmux.48","chromium":"158.0.8127.36"}}' > "$work/m158-x86-patch-lag.json"

out="$(python3 "$check" --manifest "$work/m158-patch-lag.json" --stable 158.0.8127.89 2>&1)" || true
echo "$out" | grep -q "patch behind" || fail "same-milestone patch lag must be reported (got: $out)"
echo "$out" | grep -q "differs from arm64 pin" || fail "x86_64 version drift line must be printed (got: $out)"

python3 "$check" --manifest "$work/m158-arm-only.json" --stable 158.0.8127.89 >/dev/null || fail "same-milestone patch lag without --fail-on-patch-lag must still pass"
python3 "$check" --manifest "$work/m158-arm-only.json" --stable 158.0.8127.36 --fail-on-patch-lag >/dev/null || fail "exact patch match must pass with --fail-on-patch-lag"
python3 "$check" --manifest "$work/m158-arm-only.json" --stable 158.0.8127.10 --fail-on-patch-lag >/dev/null || fail "pinned patch ahead of stable must pass"

set +e
python3 "$check" --manifest "$work/m158-arm-only.json" --stable 158.0.8127.89 --fail-on-patch-lag >/dev/null 2>&1; patch_fail=$?
python3 "$check" --manifest "$work/m156.json" --stable 157.0.8103.26 --fail-on-patch-lag >/dev/null 2>&1; monotonic_fail=$?
python3 "$check" --manifest "$work/m158-patch-lag.json" --stable 158.0.8127.89 >/dev/null 2>&1; x86_fail=$?
python3 "$check" --manifest "$work/m158-x86-ver-only.json" --stable 158.0.8127.89 >/dev/null 2>&1; x86_ver_fail=$?
python3 "$check" --manifest "$work/m158-x86-patch-lag.json" --stable 158.0.8127.89 --fail-on-patch-lag >/dev/null 2>&1; x86_patch_fail=$?
python3 "$check" --manifest "$work/m158-x86-empty.json" --stable 158.0.8127.89 >/dev/null 2>&1; x86_empty=$?
set -e
[ "$patch_fail" = 1 ] || fail "--fail-on-patch-lag must fail on same-milestone patch lag (got $patch_fail)"
[ "$monotonic_fail" = 1 ] || fail "--fail-on-patch-lag must also fail when 1 milestone behind (got $monotonic_fail)"
[ "$x86_fail" = 1 ] || fail "x86_64 two milestones behind must fail (got $x86_fail)"
[ "$x86_ver_fail" = 1 ] || fail "x86_64 without chromium field two milestones behind must fail (got $x86_ver_fail)"
[ "$x86_patch_fail" = 1 ] || fail "x86_64 same-milestone patch lag with --fail-on-patch-lag must fail (got $x86_patch_fail)"
[ "$x86_empty" = 2 ] || fail "empty x86_64.chromium must be exit 2 (got $x86_empty)"
echo "chromium-currency: ok"
