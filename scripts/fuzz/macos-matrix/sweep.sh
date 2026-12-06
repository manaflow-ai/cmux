#!/usr/bin/env bash
# Every macOS release in versions.json, on one Tart host, with rotating images: each release's image is
# pulled, its suites run, and the image is deleted before the next one, so a host needs room for its lanes'
# images only (about 25 GB each), never the whole matrix (about 900 GB). Run it ON a Tart host.
#
#   sweep.sh run --build NEW.zip [--from OLD.zip] [--versions 14.0,15.0,...] [--lanes 2]
#                [--suites basics,upgrade,fuzz,exports] [--libraries FILE] [--minutes 10] [--seed 1] [--work DIR]
#                [--floor-gb 100]
#   sweep.sh status [--work DIR]          one line per release: state, suites, verdicts, host
#
# --versions  names from versions.json (default: every release this host can run). A release whose
#             major is above the host's, or whose version is above the host's within the same major, is
#             skipped as `needs-newer-host` (Virtualization.framework runs a guest no newer than the host).
# --libraries the exports suite's install names (macho_minos.py linked APP, plus the SDK's public libraries).
# --lanes     releases at a time (Apple allows 2 macOS guests per host; default 2).
# Each lane claims the next release (an atomic mkdir in WORK/sweep/claims), pulls it into the lane's own
# TART_HOME, runs vm.sh once per suite (fuzz: --minutes, --seed, --hang-ms 2000), deletes the clone and
# the image, and writes WORK/sweep/state/<release>.json. A pull is refused when the free space would go
# under --floor-gb with the image on it. Results: WORK/sweep/results/<release>/<suite>.tgz.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
VERSIONS_JSON="$HERE/versions.json"
cmd=${1:-}; shift || true
WORK=${FUZZ_WORK:-$HOME/mfz/work}; BUILD=""; FROM=""; ONLY=""; LIBRARIES=""; LANES=2; SUITES=basics,upgrade,fuzz; MINUTES=10; SEED=1
FLOOR_GB=100
while [[ $# -gt 0 ]]; do
  case "$1" in
    --build) BUILD=$2; shift 2 ;;
    --from) FROM=$2; shift 2 ;;
    --libraries) LIBRARIES=$2; shift 2 ;;
    --versions) ONLY=$2; shift 2 ;;
    --lanes) LANES=$2; shift 2 ;;
    --suites) SUITES=$2; shift 2 ;;
    --minutes) MINUTES=$2; shift 2 ;;
    --seed) SEED=$2; shift 2 ;;
    --work) WORK=$2; shift 2 ;;
    --floor-gb) FLOOR_GB=$2; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
done
S="$WORK/sweep"; mkdir -p "$S/claims" "$S/state" "$S/results" "$S/logs"

if [[ "$cmd" == status ]]; then
  python3 -I - "$S" "$VERSIONS_JSON" <<'PY'
import json, os, sys
s, vj = sys.argv[1], sys.argv[2]
order = [v["version"] for v in json.load(open(vj))["releases"]]
rows = {}
for name in os.listdir(os.path.join(s, "state")):
    if name.endswith(".json"):
        try:
            st = json.load(open(os.path.join(s, "state", name)))
            rows[st["version"]] = st
        except (ValueError, KeyError):
            pass
for v in order + sorted(set(rows) - set(order)):
    st = rows.get(v)
    if not st:
        claim = os.path.join(s, "claims", v)
        try:
            os.kill(int(open(os.path.join(claim, "pid")).read()), 0)
            live = True
        except (OSError, ValueError):
            live = False
        print("%-10s %-16s" % (v, "running" if live else "stale-claim" if os.path.isdir(claim) else "queued"))
        continue
    suites = " ".join("%s=%s" % (k, r.get("verdict", "?")) for k, r in st.get("suites", {}).items())
    print("%-10s %-16s os=%-8s build=%-9s host=%-14s %s %s" % (v, st.get("state", "?"), st.get("os", "?"), st.get("os_build", "?"),
          st.get("host", "?"), suites, st.get("note", "")))
PY
  exit 0
fi
[[ "$cmd" == run ]] || { echo "usage: sweep.sh run|status (see --help)" >&2; exit 2; }
[[ -f "$BUILD" ]] || { echo "--build NEW (.zip, .app or .dmg) is required" >&2; exit 2; }
[[ ",$SUITES," != *,upgrade,* || -e "$FROM" ]] || { echo "the upgrade suite needs --from OLD" >&2; exit 2; }
[[ ",$SUITES," != *,exports,* || -f "$LIBRARIES" ]] || { echo "the exports suite needs --libraries FILE" >&2; exit 2; }
TART_BIN=${TART_BIN:-$(command -v tart || ls -d "$HOME"/mfz/tools/tart-*/tart.app/Contents/MacOS/tart 2>/dev/null | tail -1 || true)}
[[ -x "$TART_BIN" ]] || { echo "no tart binary (images.json names the release)" >&2; exit 2; }
export TART_BIN FUZZ_HOST_LOCK=none
HOST=$(hostname -s); HOST_OS=$(sw_vers -productVersion)

# version<TAB>ref<TAB>major<TAB>disk_gb of each release to run, in versions.json order.
plan() {
  python3 -I - "$VERSIONS_JSON" "$ONLY" "$HOST_OS" <<'PY'
import json, sys
vj, only, host = sys.argv[1], sys.argv[2], sys.argv[3]
key = lambda v: tuple(int(x) for x in v.split("-")[0].split(".")) + (0,) * (3 - len(v.split("-")[0].split(".")))
want = set(only.split(",")) if only else None
releases = json.load(open(vj))["releases"]
for name in sorted((want or set()) - {r["version"] for r in releases}):
    print("sweep: %s is not a release in versions.json (its `version` names it); skipped" % name, file=sys.stderr)
for r in releases:
    if want is not None and r["version"] not in want:
        continue
    print("\t".join([r["version"], r["ref"], r["version"].split(".")[0], str(r.get("disk_gb", 25)),
                     "ok" if key(r.get("os", r["version"])) <= key(host) else "needs-newer-host"]))
PY
}

free_gb() { df -g "$WORK" | awk 'NR == 2 { print $4 }'; }

state() {  # state VERSION JSON-FRAGMENT-PY: merge keys into the release's state file
  python3 -I - "$S/state/$1.json" "$1" "$HOST" "$2" <<'PY'
import json, os, sys, time
path, version, host, patch = sys.argv[1:5]
st = json.load(open(path)) if os.path.exists(path) else {"version": version, "host": host, "suites": {}}
upd = json.loads(patch)
st["suites"].update(upd.pop("suites", {}))
st.update(upd, updated=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
tmp = path + ".tmp"
json.dump(st, open(tmp, "w"), indent=1)
os.replace(tmp, path)
PY
}

run_release() {  # run_release LANE VERSION REF DISK_GB
  local lane=$1 v=$2 ref=$3 disk=$4
  export TART_HOME="$WORK/lanes/$lane/tart-home"; mkdir -p "$TART_HOME"
  local key=${v//[.-]/_} log="$S/logs/$v.log"
  # One pull at a time on this host, the room check inside the same lock: two lanes that both read df before
  # either pull would both pass the check and go under the floor together.
  until mkdir "$S/pull.lock" 2>/dev/null; do
    local holder; holder=$(cat "$S/pull.lock/pid" 2>/dev/null || true)
    [[ -n "$holder" ]] && ! kill -0 "$holder" 2>/dev/null && rm -rf "$S/pull.lock"   # its lane died
    sleep 5
  done
  cp "$S/lanepids/$lane" "$S/pull.lock/pid" 2>/dev/null || true
  local free; free=$(free_gb)
  if (( free - disk - 8 < FLOOR_GB )); then
    rm -rf "$S/pull.lock"
    state "$v" "{\"state\": \"noroom\", \"note\": \"$free GB free, image $disk GB, floor $FLOOR_GB GB\"}"; return 1
  fi
  state "$v" '{"state": "pulling"}'
  local t0=$SECONDS
  if ! "$TART_BIN" pull "$ref" --concurrency 8 >"$log" 2>&1; then
    rm -rf "$S/pull.lock"
    state "$v" '{"state": "pull-failed"}'; "$TART_BIN" delete "$ref" >/dev/null 2>&1 || true; return 1
  fi
  rm -rf "$S/pull.lock"
  state "$v" "{\"state\": \"running\", \"pull_s\": $((SECONDS - t0))}"
  local suite
  IFS=, read -r -a suites < <(printf '%s\n' "$SUITES")
  for suite in "${suites[@]}"; do
    local res="$S/results/$v/$suite.tgz" args=()
    mkdir -p "$S/results/$v"; rm -f "$res"
    case "$suite" in
      fuzz) args=(--suite fuzz --seed "$SEED" --minutes "$MINUTES") ;;
      upgrade) args=(--suite upgrade --from "$FROM") ;;
      exports) args=(--suite exports --libraries "$LIBRARIES") ;;
      *) args=(--suite "$suite") ;;
    esac
    t0=$SECONDS
    env "FUZZ_IMAGE_$key=$ref" FUZZ_ARGS="--hang-ms 2000" FUZZ_WORK="$WORK/lanes/$lane" \
      "$HERE/vm.sh" --work "$WORK/lanes/$lane" --majors "$v" "${args[@]}" --results "$res" "$BUILD" >>"$log" 2>&1 || true
    python3 -I - "$res" "$v" "$suite" "$((SECONDS - t0))" >"$S/state/.$v.$suite.json" <<'PY' || true
import io, json, sys, tarfile
res, v, suite, secs = sys.argv[1:5]
out = {"verdict": "NO-VERDICT", "seconds": int(secs)}
try:
    with tarfile.open(res) as t:
        m = json.load(t.extractfile("matrix.json"))[v]
        names = t.getnames()
    out.update(verdict=m.get("verdict"), failed=m.get("failed_steps") or [], crashes=m.get("crashes", 0),
               hangs=m.get("hangs", m.get("hang_reports", 0)), deaths=m.get("relaunches", 0), faults=m.get("faults", 0),
               steps=({k: bool((st or {}).get("ok")) for k, st in m["steps"].items()} if isinstance(m.get("steps"), dict)
                      else m.get("steps")), os=m.get("os"), os_build=m.get("os_build"), failure=m.get("failure", ""),
               reports=[n for n in names if n.endswith((".ips", ".hang"))])
except Exception as e:  # no results file: vm.sh stopped before its summary
    out["failure"] = "no results: %s" % e
print(json.dumps({"suites": {suite: out}, **({"os": out["os"]} if out.get("os") else {}),
                  **({"os_build": out["os_build"]} if out.get("os_build") else {})}))
PY
    state "$v" "$(cat "$S/state/.$v.$suite.json")"
  done
  "$TART_BIN" delete "$ref" >/dev/null 2>&1 || true
  # Leftover clones of this lane (a vm.sh stopped by a signal deletes its own; this covers a kill -9).
  "$TART_BIN" list --source local --quiet 2>/dev/null | grep -E '^fuzz-' | while read -r vm; do "$TART_BIN" delete "$vm" >/dev/null 2>&1 || true; done
  state "$v" '{"state": "done"}'
}

lane() {
  local lane=$1 v ref major disk ok
  while IFS=$'\t' read -r v ref major disk ok; do
    if [[ "$ok" != ok ]]; then
      [[ -e "$S/state/$v.json" ]] || state "$v" "{\"state\": \"$ok\", \"note\": \"host $HOST_OS\"}"
      continue
    fi
    mkdir "$S/claims/$v" 2>/dev/null || continue   # another lane has it
    cp "$S/lanepids/$lane" "$S/claims/$v/pid" 2>/dev/null || true
    run_release "$lane" "$v" "$ref" "$disk" || true
    # The claim stays until this run ends: removed here, the other lane reached the same release in its own
    # pass of the plan and ran it a second time (aws-m4pro-9, 26.2, 2026-12-04).
  done < <(plan)
}

echo "sweep on $HOST (macOS $HOST_OS): $LANES lanes, suites $SUITES, fuzz $MINUTES min seed $SEED; status: $0 status --work $WORK"
pids=()
# Each lane's pid (bash 3.2 has no BASHPID): a claim and the pull lock name the lane that holds them.
mkdir -p "$S/lanepids"
# A claim whose lane is gone (an earlier run ended or was stopped) frees its release for this run; a live
# lane's claim (another run on the same WORK) stays.
for c in "$S"/claims/*; do
  [[ -d "$c" ]] || continue
  p=$(cat "$c/pid" 2>/dev/null || true)
  [[ -n "$p" ]] && kill -0 "$p" 2>/dev/null || rm -rf "$c"
done
for n in $(seq 1 "$LANES"); do
  lane "$n" >"$S/logs/lane-$n.log" 2>&1 & pids+=($!); echo "$!" >"$S/lanepids/$n"
done
wait "${pids[@]}"
# This run's claims end with it, so a later run of the same WORK runs those releases again.
for c in "$S"/claims/*; do
  [[ -d "$c" ]] || continue
  p=$(cat "$c/pid" 2>/dev/null || true)
  for q in "${pids[@]}"; do [[ "$p" == "$q" ]] && rm -rf "$c"; done
done
"$0" status --work "$WORK"
