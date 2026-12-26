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
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script_path="$script_dir/$(basename "${BASH_SOURCE[0]}")"
stamp_script="$script_dir/write-cmux-tui-build-stamp.sh"
out="$bin_dir/daemon-capabilities.json"
write_cache="${CMUX_DAEMON_CAPABILITIES_WRITE_CACHE:-}"

sha256_stdin() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  else
    sha256sum | awk '{print $1}'
  fi
}

sha256_file() {
  if [[ -f "$1" ]]; then
    sha256_stdin < "$1"
  else
    printf 'missing\n'
  fi
}

write_caps_input_key() {
  {
    printf 'v=1\n'
    printf 'bin_dir=%s\n' "$bin_dir"
    printf 'script=%s\n' "$(sha256_file "$script_path")"
    printf 'stamp_script=%s\n' "$(sha256_file "$stamp_script")"
    printf 'cmux_tui=%s\n' "$(sha256_file "$bin_dir/cmux-tui")"
    printf 'acpmux=%s\n' "$(sha256_file "$bin_dir/acpmux")"
  } | sha256_stdin
}

write_caps_output_sig() {
  {
    printf 'caps=%s\n' "$(sha256_file "$out")"
    printf 'stamp=%s\n' "$(sha256_file "$bin_dir/cmux-tui.version.json")"
  } | sha256_stdin
}

input_key=""
if [[ -n "$write_cache" && -x "$bin_dir/cmux-tui" && -x "$bin_dir/acpmux" ]]; then
  input_key="$(write_caps_input_key)"
  if [[ -f "$write_cache" && -f "$out" && ! -L "$out" ]]; then
    cached_pair="$(cat "$write_cache" 2>/dev/null || true)"
    if [[ "$cached_pair" == "$input_key $(write_caps_output_sig)" ]]; then
      echo "daemon-capabilities.json: unchanged ($out)"
      exit 0
    fi
  fi
  rm -f "$write_cache"
elif [[ -n "$write_cache" ]]; then
  rm -f "$write_cache"
fi

# The bundled build stamp first: the capability list below may give up early.
"$stamp_script" "$bin_dir"
work="$(mktemp -d "${TMPDIR:-/tmp}/daemon-capabilities.XXXXXX")"
trap 'rm -rf "$work"' EXIT

give_up() {
  [[ -z "$write_cache" ]] || rm -f "$write_cache"
  if (( require )); then
    echo "error: daemon-capabilities.json: $1" >&2
    exit 1
  fi
  echo "warning: daemon-capabilities.json: $1; the bundle records no daemon capabilities"
  rm -f "$out"
  exit 0
}

# cmux-tui's mode is private: `cmux capabilities` is the app's classic verb.
for name in cmux-tui acpmux; do
  mode=capabilities
  [[ "$name" == cmux-tui ]] && mode=__daemon-capabilities
  [[ -x "$bin_dir/$name" ]] || give_up "$bin_dir/$name is not an executable"
  # stdin closed: an older binary that does not know the command must not wait on it.
  "$bin_dir/$name" "$mode" --json </dev/null >"$work/$name.json" 2>"$work/$name.err" \
    || give_up "\`$name $mode --json\` failed: $(head -c 300 "$work/$name.err")"
done

if ! counts="$(python3 -I - "$work/cmux-tui.json" "$work/acpmux.json" "$work/out.json" 2>"$work/py.err" <<'PY'
import json
import sys


def listed(path, name):
    try:
        with open(path, encoding="utf-8") as handle:
            value = json.load(handle)
    except ValueError as error:
        sys.exit(f"`{name}` printed no capabilities JSON ({error})")
    capabilities = value.get("capabilities") if isinstance(value, dict) else None
    if (not isinstance(capabilities, list) or not capabilities
            or not all(isinstance(item, str) and item for item in capabilities)):
        sys.exit(f"`{name}` printed no capability list")
    return capabilities


cmux_tui = listed(sys.argv[1], "cmux-tui")
acpmux = listed(sys.argv[2], "acpmux")
document = {"cmuxTui": cmux_tui, "acpmux": acpmux}
with open(sys.argv[3], "w", encoding="utf-8") as handle:
    json.dump(document, handle, indent=2)
    handle.write("\n")
print(len(cmux_tui), len(acpmux))
PY
)"
then
  give_up "$(tail -n 1 "$work/py.err")"
fi

if [[ ! -f "$out" || -L "$out" ]] || ! cmp -s "$work/out.json" "$out"; then
  rm -f "$out"
  cp "$work/out.json" "$out"
  chmod 644 "$out"
fi
if [[ -n "$write_cache" && -n "$input_key" ]]; then
  mkdir -p "$(dirname "$write_cache")"
  tmp_cache="$(mktemp "$(dirname "$write_cache")/.write-daemon-capabilities.key.XXXXXX")"
  printf '%s %s\n' "$input_key" "$(write_caps_output_sig)" > "$tmp_cache"
  mv -f "$tmp_cache" "$write_cache"
fi
echo "daemon-capabilities.json: cmux-tui ${counts% *}, acpmux ${counts#* } capabilities"
