#!/usr/bin/env bash
# How many bundled-`cmux` children a published cmux NEXT NIGHTLY starts while it idles signed in, and which
# `cmux cloud api` calls they are. Leo's NIGHTLY spawned `cmux cloud api` about 13 times a second at idle, each with
# its own temp file, which drove fseventsd to 92% CPU (lane cloud-api-spawn-churn); this names the caller and is the
# before/after number for the fix.
#   cmux-ci run --class light --display --sign-in agent --script scripts/measure/cloud-api-idle-spawns.sh --ref <sha> \
#     [--arg=build=VERSION | --arg=dmg=URL] [--arg=window=10] [--arg=windows=3] [--arg=settle=60] [--arg=nowrap=1] \
#     [--arg=seed=handoffs:N] --artifact .build/cloud-api-idle-spawns/report.tgz --timeout 1800
# The NIGHTLY DMG becomes a side copy (scripts/cmux-next/side-instance.sh: its own bundle id, data and daemon), signed in
# with the step's agent session (cloud-mvp-nightly-readback.py prepare: the copy's own token store and keychain).
# By default the copy runs with CMUX_NEXT_TUI_BIN set to a wrapper that logs each child (time, argv, and for
# `cloud api` the request's `call` name, never its credential) and then execs the bundled `cmux` with the same argv
# and stdin. nowrap=1 runs the copy untouched and counts `cloud api` children with a ps sampler instead, to check the
# wrapper changed nothing (a short child between two samples is missed, so it reads low).
# seed=handoffs:N writes N hand-offs into the copy's saved follow list before launch (ids the server does not know:
# each poll's 404 drops one, so this shows whether a stale saved list spins, not a live hand-off's long-poll).
# Prints CAS lines, then CLOUD_API_IDLE_SPAWNS {json}. Exit 0 when it measured, 3 when the rig could not.
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/cloud-api-idle-spawns"
rm -rf "$out" && mkdir -p "$out"
dmg="" build="" window=10 windows=3 settle=60 nowrap=0 seed=""
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build="${arg#build=}" ;;
    window=*) window="${arg#window=}" ;;
    windows=*) windows="${arg#windows=}" ;;
    settle=*) settle="${arg#settle=}" ;;
    nowrap=1) nowrap=1 ;;
    seed=handoffs:*) seed="${arg#seed=handoffs:}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
for n in "$window" "$windows" "$settle" ${seed:+"$seed"}; do
  [[ "$n" =~ ^[0-9]+$ ]] || { echo "window, windows, settle and seed take whole numbers" >&2; exit 2; }
done
if [[ -n "$build" ]]; then
  [[ "$build" =~ ^[0-9]+$ ]] || { echo "build=VERSION takes a NIGHTLY build number" >&2; exit 2; }
  dmg="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$build.dmg"
fi
if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "no nightly DMG in the feed" >&2; exit 3; }
echo "CAS host macOS $(sw_vers -productVersion) dmg $dmg window=${window}s windows=$windows settle=${settle}s nowrap=$nowrap seed=${seed:-0}"
[[ -n "${CMUX_CI_SIGNIN_FILE:-}" ]] || echo "CAS SKIP sign-in: no CMUX_CI_SIGNIN_FILE (send the step with --sign-in agent); running signed out"

work="$(mktemp -d "${TMPDIR:-/tmp}/cloud-api-idle.XXXXXX")"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
work="$(cd "$work" && pwd -P)"
side="$root/scripts/cmux-next/side-instance.sh"
name="cloudidle"
sampler_pid=""
cleanup() {
  [[ -n "$sampler_pid" ]] && kill -TERM "$sampler_pid" 2>/dev/null && wait "$sampler_pid" 2>/dev/null
  "$side" stop "$name" >/dev/null 2>&1 || true
  [[ -n "${app:-}" ]] && { python3 "$root/scripts/measure/cloud-mvp-nightly-readback.py" keychain-end --app "$app" \
    --config "${config:-$work}" --out "$out" || echo "CAS keychain: the copy's keychain was not put back" >&2; }
  "$side" remove "$name" >/dev/null 2>&1 || true
  [[ -n "${mnt:-}" ]] && measure_detach_dmg "$mnt"
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "CAS" || { echo "CAS FAIL rig: download failed"; exit 3; }
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
measure_detach_dmg "$mnt"; mnt=""
plist="$work/app/cmux NIGHTLY.app/Contents/Info.plist"
[[ -f "$plist" ]] || { echo "CAS FAIL rig: no Info.plist in the DMG's app"; exit 3; }
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist" 2>/dev/null || true)"
echo "CAS nightly build $version"
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux cloud idle" --neutral-shell >&2 || exit 3
app="$("$side" path "$name")"
config="$CMUX_SIDE_ROOT/$name/config"
real="$app/Contents/Resources/bin/cmux"
[[ -x "$real" ]] || { echo "CAS FAIL rig: no bundled cmux at $real"; exit 3; }
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")"

# Settings and sign-in before the first launch, in the copy's own config, token store and keychain only (the read-back's).
python3 scripts/measure/cloud-mvp-nightly-readback.py prepare --app "$app" --config "$config" --out "$out" \
  | sed 's/^CMR/CAS/' || exit 3

eval "$("$side" cli-env "$name")"
if [[ -n "$seed" && "$seed" -gt 0 ]]; then
  # The follower drops records whose user is not the signed-in one, so learn that user first: a plain launch signs
  # in and saves the hand-off state (its `user`), or else the token store's access token names it (JWT `sub`).
  "$side" launch "$name" -- --skip-onboarding >&2 || { echo "CAS FAIL rig: seed launch failed"; exit 3; }
  sleep 45
  "$side" stop "$name" >&2 || true
  saved="$(defaults read "$bundle_id" cmux.next.handoffs.following 2>/dev/null | tr -d '<> \n' || true)"
  user="$(python3 -I - "$out" "$saved" <<'PY2'
import base64, json, pathlib, sys
out, saved = pathlib.Path(sys.argv[1]), sys.argv[2]
user = ""
try:
    user = json.loads(bytes.fromhex(saved).decode()).get("user") or ""
except Exception:
    pass
if not user:
    try:
        store = pathlib.Path((out / "token-store-path").read_text().strip())
        token = json.loads(store.read_text() or "{}").get("accessToken") or ""
        part = token.split(".")[1]
        user = json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))).get("sub", "")
    except Exception:
        pass
print(user)
PY2
)"
  hex="$(python3 -I - "$seed" "$user" <<'PY2'
import json, secrets, sys, time
n, user = int(sys.argv[1]), sys.argv[2]
now = time.time()
records = [{"id": "ho_" + secrets.token_hex(10), "task": "seed", "key": f"seed-{i}", "user": user, "started": now - 3600}
           for i in range(n)]
state = {"records": records, "ended": [], "cancelled": [], "incognito": [], "incognitoOwners": {}}
if user:
    state["user"] = user
print(json.dumps(state).encode().hex())
PY2
)"
  defaults write "$bundle_id" cmux.next.handoffs.following -data "$hex" \
    && echo "CAS seed: $seed hand-offs in $bundle_id cmux.next.handoffs.following (user $([[ -n "$user" ]] && echo known || echo unknown), saved state before: $([[ -n "$saved" ]] && echo yes || echo no))" \
    || echo "CAS seed: the defaults write failed"
fi

log="$work/spawns.log"; : >"$log"
launch_env=()
if [[ "$nowrap" != 1 ]]; then
  wrapper="$work/cmux"
  cat >"$wrapper" <<WRAP
#!/bin/bash
# Logs one line per child (ms, argv, and the \`cloud api\` call name), then runs the bundled cmux with the same argv
# and stdin. Never logs stdin itself: the request carries the person's credential.
real=$(printf '%q' "$real")
log=$(printf '%q' "$log")
ms() { /usr/bin/python3 -I -c 'import time; print(int(time.time()*1000))'; }
argv=""; for a in "\$@"; do argv+="\${a:0:80} "; done
api=0; prev=""
for a in "\$@"; do [[ "\$prev" == cloud && "\$a" == api ]] && api=1; prev="\$a"; done
if [[ \$api == 1 ]]; then
  tmp="\$(mktemp "\${TMPDIR:-/tmp}/cas-stdin.XXXXXX")" && chmod 600 "\$tmp" && cat >"\$tmp"
  call="\$(head -n 1 "\$tmp" | /usr/bin/python3 -I -c 'import json, sys
try: print(json.loads(sys.stdin.readline()).get("call", "?"))
except Exception: print("?")')"
  printf '%s\tapi\t%s\t%s\n' "\$(ms)" "\$call" "\$argv" >>"\$log"
  exec 3<"\$tmp"; rm -f "\$tmp"
  exec "\$real" "\$@" <&3
fi
printf '%s\tother\t-\t%s\n' "\$(ms)" "\$argv" >>"\$log"
exec "\$real" "\$@"
WRAP
  chmod 755 "$wrapper"
  launch_env=(--env "CMUX_NEXT_TUI_BIN=$wrapper")
  echo "CAS wrapper: CMUX_NEXT_TUI_BIN=$wrapper (execs $real)"
fi

"$side" launch "$name" ${launch_env[@]+"${launch_env[@]}"} -- --skip-onboarding >&2 || { echo "CAS FAIL rig: launch failed"; exit 3; }
echo "CAS launched; settling ${settle}s"

if [[ "$nowrap" == 1 ]]; then
  # A 10 ms ps sampler: each `cloud api` child of this copy, by pid, the first time it is seen.
  (
    while :; do
      now="$(python3 -I -c 'import time; print(int(time.time()*1000))')"
      ps -axwwo pid=,command= | grep -F "$app/Contents/Resources/bin/cmux" | grep -E ' cloud api( |$)' | while read -r pid rest; do
        printf '%s\t%s\n' "$pid" "$now"
      done
      sleep 0.01
    done ) >"$work/ps.raw" 2>/dev/null &
  sampler_pid=$!
fi

sleep "$settle"
start_ms="$(python3 -I -c 'import time; print(int(time.time()*1000))')"
sleep $((window * windows))
end_ms="$(python3 -I -c 'import time; print(int(time.time()*1000))')"
[[ -n "$sampler_pid" ]] && { kill -TERM "$sampler_pid" 2>/dev/null; wait "$sampler_pid" 2>/dev/null; sampler_pid=""; }
alive=0; pgrep -f "$app/Contents/MacOS/" >/dev/null && alive=1
if [[ "$nowrap" == 1 ]]; then
  # One line per pid, its first sighting, in the api log's shape.
  sort -u -k1,1 "$work/ps.raw" 2>/dev/null | awk -F'\t' '{print $2 "\tapi\t(ps)\t-"}' | sort -n >"$log"
fi
cp "$log" "$out/spawns.log"

python3 -I - "$log" "$start_ms" "$end_ms" "$window" "$windows" "$version" "$nowrap" "${seed:-0}" "$alive" <<'PY'
import collections, json, sys
path, start, end, window, windows, version, nowrap, seed, alive = sys.argv[1:]
start, end, window, windows = int(start), int(end), int(window), int(windows)
rows = []
for line in open(path):
    parts = line.rstrip("\n").split("\t")
    if len(parts) >= 3 and parts[0].isdigit():
        rows.append((int(parts[0]), parts[1], parts[2], parts[3] if len(parts) > 3 else ""))
inside = [r for r in rows if start <= r[0] < end]
per = []
for i in range(windows):
    lo, hi = start + i * window * 1000, start + (i + 1) * window * 1000
    api = sum(1 for r in inside if lo <= r[0] < hi and r[1] == "api")
    other = sum(1 for r in inside if lo <= r[0] < hi and r[1] == "other")
    per.append({"window": i + 1, "api": api, "other": other, "api_per_s": round(api / window, 2)})
    print(f"CAS window {i + 1} spawns_per_s={api / window:.2f} api={api} other={other}")
calls = collections.Counter(r[2] for r in inside if r[1] == "api")
for call, n in calls.most_common():
    print(f"CAS call {call} {n}")
others = collections.Counter(" ".join(r[3].split()[:3]) for r in inside if r[1] == "other")
for argv, n in others.most_common(15):
    print(f"CAS other {argv!r} {n}")
before = collections.Counter(r[2] for r in rows if r[0] < start and r[1] == "api")
print(f"CAS settle api calls by name: {dict(before.most_common(10))}")
total = sum(p["api"] for p in per)
print("CLOUD_API_IDLE_SPAWNS " + json.dumps({
    "nightly": version, "nowrap": nowrap == "1", "seed_handoffs": int(seed), "app_alive": alive == "1",
    "window_s": window, "windows": per, "api_total": total, "api_per_s": round(total / (window * windows), 2),
    "calls": dict(calls), "other": dict(others.most_common(15)), "settle_calls": dict(before)}))
PY
"$side" logs "$name" 2>/dev/null | while read -r f; do [[ -f "$f" ]] && tail -c 200000 "$f" >"$out/$(basename "$f")"; done
"$side" stop "$name" >&2 || true
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . 2>/dev/null || true
exit 0
