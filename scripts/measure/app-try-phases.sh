#!/usr/bin/env bash
# Where a `cmux app try` of the newest live publication spends its time, phase by phase, on a published
# cmux NEXT NIGHTLY (a side copy, never the Mac's own app), with nothing cached.
#
# Leo: "we need to really improve cmux app try... it just loads and it just works". Before cmux#68161
# (d365af9282e, files fetched in parallel, the Team-signed set's zstd copies) his NIGHTLY's try was ~23 s, 17.25 s
# of it fetch. This reads what a try costs now.
#
#   cmux-ci run --class light --label measure --display --script scripts/measure/app-try-phases.sh --ref <sha> \
#     [--arg=runs=3] [--arg=modes=channel,sha] [--arg=dmg=URL] [--arg=keep=1]
#   runs=N       tries per mode (default 3)
#   modes=LIST   channel: `cmux app try channel` (the signed nightly-live pointer; a Team-signed CLI takes the
#                tree's Team-signed set and its .zst copies); sha: `cmux app try <the pointer's commit>` (the
#                commit's mac-live.json binaries, plain files). Default both.
#   dmg=URL      the NIGHTLY DMG (default: the newest in the NEXT feed)
# Each try gets a fresh side copy of the NIGHTLY (launched parked) and a fresh try store (CMUX_APP_TRY_STATE),
# so every fetch is cold. The copy's own bin/cmux runs the try (the NIGHTLY's CLI, as on Leo's Mac).
# Prints one `APP_TRY_PHASES {json}` line per try (phases in ms, from `cmux --json app try status`) and an
# `APP_TRY_SUMMARY {json}` line (median ms per phase and mode).
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
runs=3 modes="channel,sha" dmg="" keep=""
for arg in "$@"; do
  case "$arg" in
    runs=[1-9]) runs="${arg#runs=}" ;;
    modes=*) modes="${arg#modes=}" ;;
    dmg=https://*) dmg="${arg#dmg=}" ;;
    keep=1) keep=1 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "app-try-phases: no nightly DMG in the feed" >&2; exit 3; }

work="$(mktemp -d "${TMPDIR:-/tmp}/app-try-phases.XXXXXX")"
mkdir -p "$work/side" "$work/results"
CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
current="" mnt=""
cleanup() {
  if [[ -n "$current" ]]; then "$side" stop "$current" >/dev/null 2>&1; "$side" remove "$current" >/dev/null 2>&1; fi
  [[ -n "$mnt" ]] && measure_detach_dmg "$mnt"
  [[ -n "$keep" ]] || rm -rf "$work"
}
trap cleanup EXIT

echo "app-try-phases: host $(hostname -s) macOS $(sw_vers -productVersion) harness $(git rev-parse HEAD) dmg $dmg"
t0=$SECONDS
measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "ATP" || { echo "app-try-phases: download failed" >&2; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app" || exit 3
measure_detach_dmg "$mnt"; mnt=""
rm -f "$work/nightly.dmg"
golden="$work/app/cmux NIGHTLY.app"
plist="$golden/Contents/Info.plist"
nightly_commit="$(plutil -extract CMUXCommit raw -o - "$plist" 2>/dev/null)"
echo "app-try-phases: nightly build $(plutil -extract CFBundleVersion raw -o - "$plist" 2>/dev/null) commit $nightly_commit (downloaded in $((SECONDS - t0)) s)"
echo "app-try-phases: nightly bin/cmux signature: $(codesign -dv "$golden/Contents/Resources/bin/cmux" 2>&1 | grep -E '^TeamIdentifier=' || echo 'no TeamIdentifier')"
pointer="$(curl -fsSL --retry 3 --retry-all-errors https://files.cmux.com/cmux-tui/channels/mac-live.json 2>/dev/null || true)"
target="$(printf '%s' "$pointer" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
import base64
p = d.get("payload", d)
if isinstance(p, str):
    try:
        p = json.loads(base64.b64decode(p))
    except Exception:
        p = {}
print(p.get("commit", ""))' 2>/dev/null)"
echo "app-try-phases: nightly-live pointer commit ${target:-unknown}"
if git fetch -q --no-recurse-submodules origin "+refs/heads/feat-cmux-next:refs/remotes/origin/feat-cmux-next" 2>/dev/null; then
  [[ "$(git rev-parse --is-shallow-repository)" == true ]] && git fetch -q --no-recurse-submodules --unshallow origin 2>/dev/null
  for c in "$nightly_commit" "$target"; do
    [[ -n "$c" ]] || continue
    if git merge-base --is-ancestor d365af9282eae86ce9aabf9dbc50921b8af57267 "$c" 2>/dev/null; then
      echo "app-try-phases: $c contains d365af9282e (cmux#68161)"
    else
      echo "app-try-phases: $c does NOT contain d365af9282e (cmux#68161), or is unknown here"
    fi
  done
fi

n=0
IFS=',' read -r -a mode_list < <(printf '%s\n' "$modes")
for _ in $(seq 1 "$runs"); do
  for mode in "${mode_list[@]}"; do
    n=$((n + 1))
    name="apptry$n"
    state="$work/state-$n"
    mkdir -p "$state"
    current="$name"
    "$side" make "$name" --from "$golden" --label "cmux app-try $n" >"$work/make-$n.log" 2>&1 || {
      tail -n 20 "$work/make-$n.log" >&2; echo "APP_TRY_PHASES {\"run\":$n,\"mode\":\"$mode\",\"error\":\"side make failed\"}"; continue; }
    "$side" launch "$name" -- --skip-onboarding >"$work/launch-$n.log" 2>&1 || tail -n 20 "$work/launch-$n.log" >&2
    app="$("$side" path "$name")"
    cli="$app/Contents/Resources/bin/cmux"
    (
      eval "$("$side" cli-env "$name")"
      export CMUX_APP_TRY_STATE="$state"
      # The copy's control socket exists before its try (find_app reads system.identify), 60 s at most.
      sock="$("$side" socket "$name")"
      for _ in $(seq 1 60); do [[ -S "$sock" ]] && break; sleep 1; done
      [[ -S "$sock" ]] || echo "app-try-phases: run $n: no control socket at $sock after 60 s" >&2
      case "$mode" in
        channel) words=(app try channel --app "$app") ;;
        sha) words=(app try "$target" --app "$app") ;;
        *) echo "unknown mode $mode" >&2; exit 2 ;;
      esac
      s=$(python3 -c 'import time; print(time.time())')
      "$cli" "${words[@]}" >"$work/try-$n.out" 2>&1
      rc=$?
      e=$(python3 -c 'import time; print(time.time())')
      "$cli" --json app try status >"$work/status-$n.json" 2>"$work/status-$n.err" \
        || "$cli" app try status --json >"$work/status-$n.json" 2>>"$work/status-$n.err"
      python3 - "$n" "$mode" "$rc" "$s" "$e" "$work/status-$n.json" "$work/try-$n.out" "$state" <<'PY'
import json, os, sys
n, mode, rc, s, e, status_path, out_path, state = sys.argv[1:]
row = {"run": int(n), "mode": mode, "rc": int(rc), "wall_ms": round((float(e) - float(s)) * 1000)}
try:
    st = json.load(open(status_path))
    st = st.get("result", st) if isinstance(st, dict) else st
except Exception as error:
    st = {}
    row["status_error"] = str(error)
if not st.get("phases"):
    # Fall back to the receipt itself: history.jsonl's last line in the fresh store.
    try:
        last = open(os.path.join(state, "history.jsonl")).read().strip().splitlines()[-1]
        st = json.loads(last)
    except Exception:
        pass
phases = st.get("phases") or {}
row["phases_ms"] = {k: round(float(v) * 1000) for k, v in phases.items()}
row["phases_total_ms"] = sum(row["phases_ms"].values())
for key in ("path", "scope", "commit", "app_commit", "ok", "error", "left_out"):
    if key in st:
        row[key] = st[key]
for step in st.get("steps") or []:
    if isinstance(step, dict) and step.get("zst") is not None:
        row.setdefault("zst", []).append(step.get("zst"))
row["try_output_tail"] = open(out_path, errors="replace").read()[-600:]
print("APP_TRY_PHASES " + json.dumps(row, sort_keys=True))
PY
    ) | tee -a "$work/results/rows.txt"
    "$side" stop "$name" >/dev/null 2>&1
    "$side" remove "$name" >/dev/null 2>&1
    current=""
  done
done
python3 - "$work/results/rows.txt" <<'PY'
import json, statistics, sys
rows = [json.loads(l.split(" ", 1)[1]) for l in open(sys.argv[1]) if l.startswith("APP_TRY_PHASES ")]
out = {}
for mode in sorted({r["mode"] for r in rows}):
    good = [r for r in rows if r["mode"] == mode and r.get("rc") == 0 and r.get("phases_ms")]
    names = sorted({k for r in good for k in r["phases_ms"]})
    out[mode] = {
        "runs": len(good),
        "median_ms": {k: statistics.median(r["phases_ms"].get(k, 0) for r in good) for k in names},
        "median_wall_ms": statistics.median(r["wall_ms"] for r in good) if good else None,
    }
print("APP_TRY_SUMMARY " + json.dumps(out, sort_keys=True))
PY
