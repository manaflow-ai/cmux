#!/bin/bash
# scripts/ci/app_ffi_repin_stall.sh: dispatches app-ffi-repin.yml only for an open re-pin PR whose head is past the
# stall bound with no release or re-pin run in flight or within the cooldown; every read failure dispatches nothing.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/scripts/ci/app_ffi_repin_stall.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
# A fake gh: answers from env (PR, AGE, BUSY_RELEASE, BUSY_REPIN), logs a dispatch to $tmp/dispatched.
cat >"$tmp/bin/gh" <<'SH'
#!/bin/bash
case "$*" in
  "api repos/o/r/pulls?"*) [[ "${PR-}" == FAIL ]] && exit 1; printf '%s' "${PR-}" ;;
  "api repos/o/r/commits/"*) printf '%s' "${AGE-}" ;;
  "api repos/o/r/actions/workflows/app-ffi-release.yml/"*) printf '%s' "${BUSY_RELEASE-0}" ;;
  "api repos/o/r/actions/workflows/app-ffi-repin.yml/"*) printf '%s' "${BUSY_REPIN-0}" ;;
  "workflow run app-ffi-repin.yml --repo o/r --ref feat-cmux-next") echo dispatched >>"$TMPD/dispatched" ;;
  *) echo "unexpected gh $*" >&2; exit 9 ;;
esac
SH
chmod +x "$tmp/bin/gh"
fail=0
check() {  # NAME WANT(dispatch|none) ENV...
  local name="$1" want="$2"; shift 2
  rm -f "$tmp/dispatched"
  env PATH="$tmp/bin:$PATH" TMPD="$tmp" "$@" bash "$script" o/r >"$tmp/out" 2>&1 || { echo "FAIL $name: exit $?"; fail=1; return; }
  local got=none; [[ -s "$tmp/dispatched" ]] && got=dispatch
  if [[ "$got" == "$want" ]]; then echo "ok $name"; else echo "FAIL $name: want $want got $got: $(cat "$tmp/out")"; fail=1; fi
}
check "no open re-pin PR" none PR=
check "PR read fails" none PR=FAIL
check "young head" none "PR=73342 dfe47a456afa76cc324519a0bae976d4cfaf181b" AGE=12
check "head date unreadable" none "PR=73342 dfe47a456afa76cc324519a0bae976d4cfaf181b" AGE=
check "release in flight" none "PR=73342 dfe47a456afa76cc324519a0bae976d4cfaf181b" AGE=120 BUSY_RELEASE=1
check "re-pin within cooldown" none "PR=73342 dfe47a456afa76cc324519a0bae976d4cfaf181b" AGE=120 BUSY_REPIN=1
check "runs unreadable" none "PR=73342 dfe47a456afa76cc324519a0bae976d4cfaf181b" AGE=120 BUSY_REPIN=
check "stalled head (2026-12-03 #73342)" dispatch "PR=73342 dfe47a456afa76cc324519a0bae976d4cfaf181b" AGE=120
exit "$fail"
