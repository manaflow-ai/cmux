#!/usr/bin/env bash
# Extension rows closed in code, read back on a published cmux NEXT NIGHTLY, on a fleet Mac with a console
# session (measurement only): the NIGHTLY DMG from the feed is copied into a side instance (its own bundle
# id, data, daemon and customize folder; the Mac's own apps are untouched) and launched, then
# scripts/measure/ext-rows-nightly.py runs one function per row through the copy's own CLI and daemon ops,
# no clicks: web panes, background activation, link openers, the New Tab page, `ext new` for every kind,
# composer slash commands and mentions, status items, background event workers, chat-widget drawing,
# context-menu rows, agent (MCP) tools, plugin CLI subcommands, a forked first-party app, extension
# settings, installs from a folder and the https-only git references, toolbar items and overlays.
#   cmux-ci run --class exclusive --label measure --display \
#     --script scripts/measure/ext-rows-nightly.sh --ref <sha> [--arg=dmg=URL] [--arg=rows=a,b] \
#     --artifact .build/ext-rows-nightly/report.tgz --timeout 1200
#   dmg=URL    the nightly DMG (default: the newest in the NEXT feed)
#   cu_host=nightly  agent_prompts uses the installed host NIGHTLY after read-only status/doctor checks
#   rows=a,b   some rows only (default: every row in ext-rows-nightly.py ROWS)
#   mode=cli   no launch (default off): the copied bundle's own cmux-tui daemon runs headless on a socket, data,
#              home and customize folder under a temp folder, and the rows run through its CLI; rows that need
#              the Mac app are skipped and drawn-scene checks are left out (the receipt says mode cli). It needs
#              no console session, so it runs on the light queue:
#   cmux-ci run --class light --script scripts/measure/ext-rows-nightly.sh --ref <sha> --arg mode=cli \
#     [--arg rows=a,b]
# Prints the receipt (EXT_ROWS_NIGHTLY {json}) and keeps it, with the scaffolds' pictures and the run log, in
# report.tgz. The copy is removed at the end.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
if [[ -f "$root/scripts/measure/nightly-dmg-cache.sh" ]]; then
  # shellcheck source=scripts/measure/nightly-dmg-cache.sh
  . "$root/scripts/measure/nightly-dmg-cache.sh"
fi
out="$root/.build/ext-rows-nightly"
rm -rf "$out" && mkdir -p "$out"
dmg="" rows="" mode="app" cu_host=""
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    rows=*) rows="${arg#rows=}" ;;
    mode=cli) mode="cli" ;;
    cu_host=nightly) cu_host=nightly ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ "$mode" != cli || -z "$cu_host" ]] || { echo "cu_host=nightly requires app mode" >&2; exit 2; }
[[ -z "$rows" || "$rows" =~ ^[a-z_,]+$ ]] || { echo "rows=a,b takes row names" >&2; exit 2; }
if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "no nightly DMG in the feed" >&2; exit 3; }
echo "ERW host $(hostname -s) macOS $(sw_vers -productVersion) dmg $dmg"

work="$(mktemp -d "${TMPDIR:-/tmp}/ext-rows-nightly.XXXXXX")"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="extrows"
mnt=""
daemon_pid="" ddir=""
# shellcheck disable=SC2317  # run by the EXIT trap
cleanup() {
  # mode=cli: only the daemon this script started, and its children (matched by its own temp folder).
  [[ -n "$daemon_pid" ]] && kill "$daemon_pid" 2>/dev/null
  if [[ -n "$ddir" ]]; then
    for p in $(pgrep -f "$ddir" || true); do kill "$p" 2>/dev/null || true; done
    rm -rf "$ddir"
  fi
  "$side" remove "$name" --force >/dev/null 2>&1 || true
  [[ -n "$mnt" ]] && hdiutil detach "$mnt" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if declare -F measure_download_nightly_dmg >/dev/null 2>&1; then
  measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" cmux-ext-rows-nightly/1 "ERW" || { echo "ERW download failed"; exit 3; }
else
  curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$work/nightly.dmg" "$dmg" || { echo "ERW download failed"; exit 3; }
fi
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
hdiutil detach "$mnt" >/dev/null; mnt=""
if [[ "$mode" == cli ]]; then
  bundle="$work/app/cmux NIGHTLY.app"
  bin="$bundle/Contents/Resources/bin"
  [[ -x "$bin/cmux-tui" && -x "$bin/cmux" ]] || { echo "ERW the bundle has no cmux-tui or cmux in $bin"; exit 3; }
  # Short: the daemon socket must fit sun_path. Its own home, state and customize folder: the Mac's are never read.
  ddir="$(mktemp -d /tmp/erw.XXXXXX)"
  mkdir -p "$ddir/home" "$ddir/state" "$ddir/customize"
  sock="$ddir/d.sock"
  export HOME="$ddir/home" CMUX_CUSTOMIZE_DIR="$ddir/customize" CMUX_TUI_STATE_DIR="$ddir/state"
  export GIT_AUTHOR_NAME="cmux ext rows" GIT_AUTHOR_EMAIL="ext-rows@cmux.invalid"
  export GIT_COMMITTER_NAME="cmux ext rows" GIT_COMMITTER_EMAIL="ext-rows@cmux.invalid"
  "$bin/cmux-tui" --headless --socket "$sock" >"$out/daemon.log" 2>&1 &
  daemon_pid=$!
  for _ in $(seq 1 300); do [[ -S "$sock" ]] && break; kill -0 "$daemon_pid" 2>/dev/null || break; sleep 0.1; done
  [[ -S "$sock" ]] || { echo "ERW the headless daemon served no socket"; tail -20 "$out/daemon.log"; exit 3; }
  echo "ERW mode cli daemon pid $daemon_pid socket $sock"
  python3 scripts/measure/ext-rows-nightly.py --cli "$bin/cmux" --daemon-socket "$sock" --bundle "$bundle" \
    --customize "$ddir/customize" --out "$out" ${rows:+--rows "$rows"} 2>&1 | tee "$out/run.log"
  status=${PIPESTATUS[0]}
  cp "$out/daemon.log" "$out/work/" 2>/dev/null || true
  tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
  echo "ERW exit=$status"
  exit "$status"
fi
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux ext rows" --customize >&2 || exit 3
app="$("$side" path "$name")"
config="$CMUX_SIDE_ROOT/$name/config/cmux-next.json"
if [[ ",${rows:-mcp_tools}," == *,mcp_tools,* ]]; then
  echo '{"agents":{"cmuxMcp":"on"}}' > "$config" || exit 3
fi
if [[ ",${rows:-chat_widget}," == *,chat_widget,* ]]; then
  # Read only: the user-only experiment must already be enabled. The live row
  # records a failed prerequisite in its artifact if it is unavailable.
  python3 - "$config" <<'PY' || exit 3
import importlib.util
import json
import sys
from pathlib import Path

spec = importlib.util.spec_from_file_location("ext_rows_chat_widget", "scripts/measure/ext-rows-chat-widget.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
receipt = module.prepare_test_copy_config(Path(sys.argv[1]))
print("ERW chat widget config " + json.dumps(receipt), flush=True)
# Effective settings are checked after launch; preserve the failed-row artifact.
PY
fi
eval "$("$side" cli-env "$name")"  # the copy's CLI at the copy, not the runner's acpmux
"$side" launch "$name" -- --skip-onboarding >&2 || exit 3
python3 scripts/measure/ext-rows-nightly.py --app "$app" --pid-file "$CMUX_SIDE_ROOT/$name/pid" \
  --control-socket "$("$side" socket "$name")" --mcp-config "$config" \
  --customize "$CMUX_SIDE_ROOT/$name/customize" --out "$out" ${cu_host:+--cu-host "$cu_host"} ${rows:+--rows "$rows"} 2>&1 | tee "$out/run.log"
status=${PIPESTATUS[0]}
"$side" stop "$name" --force >&2 || true
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
echo "ERW exit=$status"
exit "$status"
