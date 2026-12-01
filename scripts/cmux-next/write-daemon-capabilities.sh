#!/usr/bin/env bash
# Writes <bin>/daemon-capabilities.json (the app's Contents/Resources/bin): the
# protocol capabilities of the daemons the app bundles, as the bundled binary
# itself prints them, so the file is never kept by hand:
#
#   {"cmuxTui": [...], "acpmux": [...]}
#
#   cmuxTui  `<bin>/cmux-tui __daemon-capabilities --json`: what every cmux-tui daemon of
#            this build always advertises in `identify` (cmux-tui-core
#            server/capabilities.rs, static_capabilities)
#   acpmux   `<bin>/acpmux capabilities --json`: what acpmux serves, also in its
#            initialize `_meta.acpmux.capabilities` and `_acpmux/status`
#            (acpmux src/capabilities.rs)
#
# The web pages update apart from the app (plans/cmux-next/web-ota.md); the app
# reads this file to tell whether an update's daemon requirements are met.
#
# Every path that places bin/cmux runs it: bundle-cmux-tui.sh (the Xcode "Bundle
# cmux-tui" phase of dev reloads, tagged, fleet and Release compiles),
# scripts/install-cmux-tui-client.sh (nightly and release replace that client
# with a universal one) and write-cmux-tui-version.sh (release, nightly and
# build-sign-upload.sh).
#
# It also writes <bin>/cmux-tui.version.json (write-cmux-tui-build-stamp.sh).
#
# A binary that cannot print its list (a cmux-tui from before the command, a
# non-executable cached slice, a test fake) leaves no file and a warning, so the
# bundle claims no capability. --require makes that an error; bundle-cmux-tui.sh
# passes it for a same-tree build, which must print it.
#
# Usage: write-daemon-capabilities.sh [--require] <bin dir>
set -euo pipefail

require=0
if [[ "${1:-}" == --require ]]; then
  require=1
  shift
fi
bin_dir="${1:?usage: write-daemon-capabilities.sh [--require] <bin dir>}"
out="$bin_dir/daemon-capabilities.json"
# The bundled build stamp first: the capability list below may give up early.
"$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/write-cmux-tui-build-stamp.sh" "$bin_dir"
work="$(mktemp -d "${TMPDIR:-/tmp}/daemon-capabilities.XXXXXX")"
trap 'rm -rf "$work"' EXIT

give_up() {
  if (( require )); then
    echo "error: daemon-capabilities.json: $1" >&2
    exit 1
  fi
  echo "warning: daemon-capabilities.json: $1; the bundle records no daemon capabilities"
  rm -f "$out"
  exit 0
}

# cmux-tui's mode is private: `cmux capabilities` is the app's classic verb.
[[ -x "$bin_dir/cmux-tui" ]] || give_up "$bin_dir/cmux-tui is not an executable"
# stdin closed: an older binary that does not know the command must not wait on it.
"$bin_dir/cmux-tui" __daemon-capabilities --json </dev/null >"$work/cmux-tui.json" 2>"$work/cmux-tui.err" \
  || give_up "\`cmux-tui __daemon-capabilities --json\` failed: $(head -c 300 "$work/cmux-tui.err")"

# Legacy acpmux is retired in favor of the bundled agent-server; keep the JSON key for schema compatibility.
if [[ -x "$bin_dir/acpmux" ]]; then
  "$bin_dir/acpmux" capabilities --json </dev/null >"$work/acpmux.json" 2>"$work/acpmux.err" \
    || give_up "\`acpmux capabilities --json\` failed: $(head -c 300 "$work/acpmux.err")"
else
  printf '{"capabilities":[]}\n' >"$work/acpmux.json"
fi

if ! python3 -I - "$work/cmux-tui.json" "$work/acpmux.json" "$work/out.json" 2>"$work/py.err" <<'PY'
import json
import sys


def listed(path, name, allow_empty=False):
    try:
        with open(path, encoding="utf-8") as handle:
            value = json.load(handle)
    except ValueError as error:
        sys.exit(f"`{name}` printed no capabilities JSON ({error})")
    capabilities = value.get("capabilities") if isinstance(value, dict) else None
    if (not isinstance(capabilities, list)
            or (not allow_empty and not capabilities)
            or not all(isinstance(item, str) and item for item in capabilities)):
        sys.exit(f"`{name}` printed no capability list")
    return capabilities


document = {
    "cmuxTui": listed(sys.argv[1], "cmux-tui"),
    "acpmux": listed(sys.argv[2], "acpmux", allow_empty=True),
}
with open(sys.argv[3], "w", encoding="utf-8") as handle:
    json.dump(document, handle, indent=2)
    handle.write("\n")
PY
then
  give_up "$(tail -n 1 "$work/py.err")"
fi

if ! cmp -s "$work/out.json" "$out"; then
  cp "$work/out.json" "$out"
  chmod 644 "$out"
fi
counts="$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d["cmuxTui"]), len(d["acpmux"]))' "$out")"
echo "daemon-capabilities.json: cmux-tui ${counts% *}, acpmux ${counts#* } capabilities"
