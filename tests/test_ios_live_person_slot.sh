#!/usr/bin/env bash
# scripts/ios-live/host.sh person slots and supervision, against a fake `xcrun simctl` and `launchctl` on
# PATH (runs on Linux, no Xcode): who may drive a person slot (NAME and NAME/*, nobody else), that
# drivers queue on the slot's lock, and that `supervise` relaunches a dead app (with its launch env and
# its live Swift patch), boots a shut down or wedged device, leaves free slots and busy slots alone, and
# records every restart in state.json for `status`.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOST_SH="$ROOT_DIR/scripts/ios-live/host.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home" IOS_LIVE_ROOT="$WORK/home/ios-live" FAKE_SIM="$WORK/sim.json" FAKE_LOG="$WORK/calls.log"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_NOSYSTEM=1
unset IOS_LIVE_SLOT IOS_LIVE_PERSON IOS_LIVE_LOCKED IOS_LIVE_MIN_FREE_GIB
# The warm keeper (warm_tick) would build a free slot for real; its off switch is checked at the end.
export IOS_LIVE_WARM_SLOTS=0
mkdir -p "$HOME" "$WORK/bin"
: >"$FAKE_LOG"
# Three slots whatever the runner: slot_cap counts this machine's cores and RAM (a 4-core Linux runner holds one,
# and the built-slot take below then found no slot 2); host.own.conf's count wins over it.
mkdir -p "$IOS_LIVE_ROOT"; echo "slots=3" >"$IOS_LIVE_ROOT/host.own.conf"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok: $*"; }

# xcrun simctl: devices per set in $FAKE_SIM. FAKE_BOOT_FAILS=N makes the next N boots never finish.
cat >"$WORK/bin/xcrun" <<'FAKE'
#!/usr/bin/env python3
import json, os, sys, uuid
a = sys.argv[1:]
assert a[0] == "simctl", a
a = a[1:]
path = os.environ["FAKE_SIM"]
try: db = json.load(open(path))
except Exception: db = {"sets": {}, "boot_fails": 0}
open(os.environ["FAKE_LOG"], "a").write(" ".join(a) + "\n")
dset = "default"
if a and a[0] == "--set": dset, a = a[1], a[2:]
devs = db["sets"].setdefault(dset, {})
def save(): json.dump(db, open(path, "w"))
def dev(u):
    if u not in devs: sys.stderr.write("Invalid device: %s\n" % u); sys.exit(148)
    return devs[u]
sub = a[0]
if sub == "list":
    if "runtimes" in a: print(json.dumps({"runtimes": [{"platform": "iOS", "isAvailable": True, "identifier": "rt.iOS-27-2", "version": "27.2", "supportedDeviceTypes": [{"name": "iPhone 17 Pro", "identifier": "dt.iPhone-17-Pro"}]}]}))
    elif "devicetypes" in a: print(json.dumps({"devicetypes": [{"name": "iPhone 17 Pro", "identifier": "dt.iPhone-17-Pro"}]}))
    elif "-j" in a: print(json.dumps({"devices": {"rt.iOS-27-2": [{"name": d["name"], "udid": u, "state": d["state"], "isAvailable": True} for u, d in devs.items()]}}))
    else:
        for u, d in devs.items(): print("    %s (%s) (%s)" % (d["name"], u, d["state"]))
elif sub == "create":
    u = str(uuid.uuid4()).upper(); devs[u] = {"name": a[1], "state": "Shutdown", "apps": {}}; save(); print(u)
elif sub == "boot":
    d = dev(a[1])
    if db.get("boot_fails", 0) > 0: db["boot_fails"] -= 1; d["state"] = "Booting"
    else: d["state"] = "Booted"
    save()
elif sub == "bootstatus":
    sys.exit(0 if dev(a[1])["state"] == "Booted" else 1)
elif sub == "shutdown":
    d = dev(a[1]); d["state"] = "Shutdown"; d["apps"] = {}; save()
elif sub == "io":  # io UDID recordVideo ... OUT: FAKE_IO_WRITES writes OUT; FAKE_IO_FILLS_DISK leaves FAKE_DF_FILE at 0
    dev(a[1])
    if os.environ.get("FAKE_IO_WRITES"): open(a[-1], "wb").write(b"mp4")
    if os.environ.get("FAKE_IO_FILLS_DISK"): open(os.environ["FAKE_DF_FILE"], "w").write("0")
elif sub in ("ui", "install", "erase"):
    dev(a[1])
elif sub == "spawn":
    d = dev(a[1])
    if a[2] == "launchctl":
        print("PID\tStatus\tLabel")
        for b in d["apps"]: print("4242\t0\tUIKitApplication:%s[a1b2][rb-legacy]" % b)
elif sub == "launch":
    d = dev(a[1])
    if d["state"] != "Booted": sys.stderr.write("device is not booted\n"); sys.exit(149)
    env = sorted(k + "=" + v for k, v in os.environ.items() if k.startswith("SIMCTL_CHILD_"))
    d["apps"][a[2]] = env; save(); print("%s: 4242" % a[2])
elif sub == "terminate":
    dev(a[1])["apps"].pop(a[2], None); save()
else:
    sys.exit("fake simctl: unknown " + sub)
FAKE
cat >"$WORK/bin/launchctl" <<'FAKE'
#!/usr/bin/env bash
echo "launchctl $*" >>"$FAKE_LOG"
case "$1" in
  print) [[ -f "$HOME/.fake-loaded" ]] ;;
  bootstrap) touch "$HOME/.fake-loaded" ;;
  bootout) rm -f "$HOME/.fake-loaded" ;;
esac
FAKE
# df -g PATH, as macOS prints it: FAKE_DF_FREE GiB available on the Data volume (default 400, over any floor), or the
# number in FAKE_DF_FILE when that file exists.
cat >"$WORK/bin/df" <<'FAKE'
#!/usr/bin/env bash
[[ "${1:-}" == -g ]] || { echo "fake df: only -g" >&2; exit 1; }
free="${FAKE_DF_FREE:-400}"
[[ -z "${FAKE_DF_FILE:-}" || ! -f "$FAKE_DF_FILE" ]] || free="$(cat "$FAKE_DF_FILE")"
echo "Filesystem   1G-blocks Used Available Capacity iused ifree %iused  Mounted on"
echo "/dev/disk3s5       500 $((500 - free)) $free $(( (500 - free) / 5 ))% 1 1 0%   /System/Volumes/Data"
FAKE
chmod +x "$WORK/bin/xcrun" "$WORK/bin/launchctl" "$WORK/bin/df"
export PATH="$WORK/bin:$PATH"

sim() { python3 -I -c 'import json, sys
db = json.load(open(sys.argv[1]))
for s in db["sets"].values():
    for u, d in s.items():
        if d["name"] == sys.argv[2]: exec(sys.argv[3])' "$FAKE_SIM" "$@"; }
sim_set() {  # sim_set NAME PYTHON: change a fake device
  python3 -I -c 'import json, sys
db = json.load(open(sys.argv[1]))
for s in db["sets"].values():
    for u, d in s.items():
        if d["name"] == sys.argv[2]: exec(sys.argv[3])
json.dump(db, open(sys.argv[1], "w"))' "$FAKE_SIM" "$@"; }
restarts() { python3 -I -c 'import json, sys; print(len(json.load(open(sys.argv[1])).get("restarts") or []))' "$1/state.json"; }
last_restart() { python3 -I -c 'import json, sys; r = json.load(open(sys.argv[1]))["restarts"][-1]; print(r[sys.argv[2]])' "$1/state.json" "$2"; }

aziz="$IOS_LIVE_ROOT/people/aziz"

# --- create --------------------------------------------------------------------------------------
out="$(IOS_LIVE_PERSON=aziz bash "$HOST_SH" person-create aziz/mac 2>&1)" || fail "person-create: $out"
[[ -f "$aziz/person.json" ]] || fail "no person.json"
[[ "$(sim cmux-ios-live-aziz 'print(d["state"])')" == Booted ]] || fail "the person's device is not booted"
grep -q 'supervisor: loaded' <<<"$out" || fail "person-create did not load the supervisor: $out"
plist="$HOME/Library/LaunchAgents/com.cmux.ios-live.supervise.plist"
grep -q '<integer>15</integer>' "$plist" || fail "StartInterval is not 15 s"
grep -q "$IOS_LIVE_ROOT/bin/supervise-host.sh" "$plist" || fail "the agent does not run its own copy"
cmp -s "$HOST_SH" "$IOS_LIVE_ROOT/bin/supervise-host.sh" || fail "supervise-host.sh is not this host.sh"
out="$(IOS_LIVE_PERSON=aziz bash "$HOST_SH" supervise-install)"
[[ "$out" == *"already running"* ]] || fail "supervise-install is not idempotent: $out"
pass "person-create: device cmux-ios-live-aziz booted, supervisor installed once"

out="$(IOS_LIVE_PERSON=nobody bash "$HOST_SH" status 2>&1)" && fail "status of a missing person succeeded"
[[ "$out" == *"ios-live person create nobody"* ]] || fail "missing person message: $out"
[[ ! -d "$IOS_LIVE_ROOT/people/nobody" ]] || fail "a missing person's call made its folder"
pass "a missing person slot is refused without making one"

# --- video and a full disk ---------------------------------------------------------------------------------------
# cmux12s-mac-mini, 2026-12-04 16:58Z: a recording on a full Data volume left a 0 B video and no word why.
out="$(FAKE_IO_WRITES=1 IOS_LIVE_PERSON=aziz bash "$HOST_SH" video 1 clip.mp4 2>&1)" || fail "video: $out"
[[ "$out" == "$HOME/clip.mp4" && -s "$HOME/clip.mp4" ]] || fail "video did not write its file: $out"
rm "$HOME/clip.mp4"; : >"$FAKE_LOG"
rc=0; out="$(FAKE_DF_FREE=1 IOS_LIVE_PERSON=aziz bash "$HOST_SH" video 1 clip.mp4 2>&1)" || rc=$?
[[ "$rc" == 1 && "$out" == *": Data 1 GiB free, under the 2 GiB a recording needs; no video"* ]] || fail "video under the floor: rc $rc ($out)"
! grep -q recordVideo "$FAKE_LOG" || fail "video under the floor started a recording"
echo 5 >"$WORK/df.free"
rc=0; out="$(FAKE_DF_FILE="$WORK/df.free" FAKE_IO_FILLS_DISK=1 IOS_LIVE_PERSON=aziz bash "$HOST_SH" video 1 clip.mp4 2>&1)" || rc=$?
[[ "$rc" == 1 && "$out" == *"no video was written: the disk is full ("*": Data 0 GiB free)"* ]] || fail "an empty video on a full disk: rc $rc ($out)"
rc=0; out="$(IOS_LIVE_PERSON=aziz bash "$HOST_SH" video 1 clip.mp4 2>&1)" || rc=$?
[[ "$rc" == 1 && "$out" == *"no video was written" && "$out" != *"disk is full"* ]] || fail "an empty video with room: rc $rc ($out)"
pass "video refuses under 2 GiB free and says when an empty recording met a full disk"

# A built app, as `up` leaves it (plain build: install + launch), with a launch env.
cat >"$aziz/state.json" <<'JSON'
{"base": "0000000000000000000000000000000000000000", "bundle_id": "dev.cmux.test", "app": "/nowhere/App.app", "build_kind": "plain"}
JSON
printf 'CMUX_MOBILE_STACK_ENVIRONMENT=production\n' >"$aziz/launch.env"

# --- admission -------------------------------------------------------------------------------------
for who in aziz aziz/agent-3 aziz/mac; do
  IOS_LIVE_PERSON=aziz bash "$HOST_SH" relaunch "$who" >/dev/null 2>&1 || fail "$who was refused"
done
pass "aziz, aziz/agent-3 and aziz/mac may drive aziz's slot"
for who in bob azizx azizx/agent "" "bob/aziz"; do
  out="$(IOS_LIVE_PERSON=aziz bash "$HOST_SH" relaunch "$who" 2>&1)" && fail "'$who' was admitted"
  [[ "$out" == *"only aziz or aziz/* may drive it"* || -z "$who" ]] || fail "refusal for '$who': $out"
done
out="$(IOS_LIVE_PERSON=aziz bash "$HOST_SH" lease release aziz 2>&1)"
[[ "$out" == *"never released or reset"* ]] || fail "release of a person slot: $out"
[[ -f "$aziz/state.json" ]] || fail "release reset the person slot"
pass "bob, azizx, bob/aziz refused; release never resets it"

# --- the drive lock serializes drivers ----------------------------------------------------------------
python3 -I -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT); fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").close(); time.sleep(2)' "$aziz/lease/drive.lock" "$WORK/locked" &
holder=$!
while [[ ! -f "$WORK/locked" ]]; do sleep 0.05; done
t0=$(date +%s%N)
IOS_LIVE_PERSON=aziz bash "$HOST_SH" relaunch aziz/agent-3 >/dev/null 2>&1 || fail "queued relaunch failed"
waited=$(( ($(date +%s%N) - t0) / 1000000 ))
(( waited >= 1200 )) || fail "a second driver did not wait for the lock (${waited} ms)"
out="$(IOS_LIVE_PERSON=aziz bash "$HOST_SH" lease show)"
[[ "$out" == *'"drive_lock": "free"'* && "$out" == *'"aziz/*"'* ]] || fail "lease show: $out"
wait "$holder"
pass "a second driver queued on the slot's lock (${waited} ms)"

# --- supervise: a dead app ----------------------------------------------------------------------------
sim_set cmux-ios-live-aziz 'd["apps"] = {}'
bash "$HOST_SH" supervise >"$WORK/sup.log" 2>&1 || fail "supervise: $(cat "$WORK/sup.log")"
[[ "$(sim cmux-ios-live-aziz 'print(" ".join(d["apps"].get("dev.cmux.test", ["dead"])))')" == "SIMCTL_CHILD_CMUX_MOBILE_STACK_ENVIRONMENT=production" ]] \
  || fail "the app was not relaunched with its launch env: $(cat "$WORK/sup.log")"
[[ "$(restarts "$aziz")" == 1 && "$(last_restart "$aziz" cause)" == "app not running" && "$(last_restart "$aziz" result)" == ok ]] \
  || fail "restart record: $(cat "$aziz/state.json")"
grep -q 'erase' "$FAKE_LOG" && fail "supervise erased a device"
pass "supervise relaunched the dead app with its launch env and recorded it"

bash "$HOST_SH" supervise >/dev/null 2>&1
[[ "$(restarts "$aziz")" == 1 ]] || fail "supervise restarted a healthy slot"
pass "a healthy slot is left alone"

# --- supervise: a shut down device ------------------------------------------------------------------
sim_set cmux-ios-live-aziz 'd["state"] = "Shutdown"; d["apps"] = {}'
bash "$HOST_SH" supervise >/dev/null 2>&1
[[ "$(sim cmux-ios-live-aziz 'print(d["state"], "dev.cmux.test" in d["apps"])')" == "Booted True" ]] || fail "device not booted with its app"
[[ "$(last_restart "$aziz" cause)" == "device Shutdown; app not running" && "$(last_restart "$aziz" how)" == "boot; relaunch" ]] \
  || fail "restart record: $(cat "$aziz/state.json")"
pass "supervise booted the shut down device and relaunched the app"

# --- supervise: a wedged device (boot never finishes): shutdown, boot -----------------------------------
sim_set cmux-ios-live-aziz 'd["state"] = "Shutdown"; d["apps"] = {}'
python3 -I -c 'import json, sys; db = json.load(open(sys.argv[1])); db["boot_fails"] = 1; json.dump(db, open(sys.argv[1], "w"))' "$FAKE_SIM"
bash "$HOST_SH" supervise >/dev/null 2>&1
[[ "$(last_restart "$aziz" how)" == "shutdown, boot; relaunch" && "$(last_restart "$aziz" result)" == ok ]] \
  || fail "wedge recovery: $(cat "$aziz/state.json")"
pass "a device whose boot never finished was shut down and booted"

# --- supervise skips a slot whose lock is held (a swap is running) --------------------------------------
sim_set cmux-ios-live-aziz 'd["apps"] = {}'
python3 -I -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT); fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").close(); time.sleep(3)' "$aziz/lease/drive.lock" "$WORK/locked2" &
holder=$!
while [[ ! -f "$WORK/locked2" ]]; do sleep 0.05; done
bash "$HOST_SH" supervise >/dev/null 2>&1
[[ "$(restarts "$aziz")" == 3 ]] || fail "supervise touched a slot mid-swap"
wait "$holder"
bash "$HOST_SH" supervise >/dev/null 2>&1
[[ "$(restarts "$aziz")" == 4 ]] || fail "supervise did not come back to it"
pass "supervise waits out a running swap"

# --- shared slots: held ones are supervised, free ones are not ----------------------------------------
for n in 1 2; do
  IOS_LIVE_SLOT=$n bash "$HOST_SH" udid >/dev/null
  printf '{"bundle_id": "dev.cmux.test", "app": "/nowhere/App.app", "build_kind": "plain"}\n' >"$IOS_LIVE_ROOT/slots/$n/state.json"
  sim_set "cmux-ios-live-$n" 'd["apps"] = {}'
done
IOS_LIVE_SLOT=1 bash "$HOST_SH" slot-take agent-x 20 >/dev/null
bash "$HOST_SH" supervise >/dev/null 2>&1
[[ "$(restarts "$IOS_LIVE_ROOT/slots/1")" == 1 ]] || fail "a held slot was not supervised"
[[ "$(restarts "$IOS_LIVE_ROOT/slots/2")" == 0 ]] || fail "a free slot was supervised"
pass "a held slot is supervised, a free one is not"

# --- live Swift patches come back after a relaunch ------------------------------------------------------
src="$aziz/src"
mkdir -p "$src/scripts/live-code" "$src/cmux-next-ios"
cat >"$src/scripts/live-code/ios-sim.sh" <<'FAKE'
#!/usr/bin/env bash
echo "ios-sim.sh $*" >>"$FAKE_LOG"
case "$1" in
  run) env SIMCTL_CHILD_CMUX_LIVE_CODE_DIR="$2/live" xcrun simctl --set "$IOS_SIM_SET" launch "$3" dev.cmux.test >/dev/null ;;
esac
FAKE
echo 'let a = 1' >"$src/cmux-next-ios/A.swift"
# has_live_code also wants the app's redraw hook in its sources (a checkout before live code has none).
mkdir -p "$src/cmux-next-ios/App"; echo 'LiveCodeRedraw.install()' >"$src/cmux-next-ios/App/Live.swift"
git -C "$src" init -q && git -C "$src" add -A && git -C "$src" commit -qm base
base="$(git -C "$src" rev-parse HEAD)"
echo 'let a = 2' >"$src/cmux-next-ios/A.swift"
mkdir -p "$aziz/live-patches"; git -C "$src" diff >"$aziz/live-patches/100.patch"
echo 'let a = 3' >"$src/cmux-next-ios/A.swift"; git -C "$src" diff >"$aziz/live-patches/200.patch"
git -C "$src" checkout -q -- .
printf '{"base": "%s", "bundle_id": "dev.cmux.test", "app": "/nowhere/App.app", "build_kind": "live-code"}\n' "$base" >"$aziz/state.json"
sim_set cmux-ios-live-aziz 'd["apps"] = {}'
: >"$FAKE_LOG"
bash "$HOST_SH" supervise >"$WORK/sup.log" 2>&1
grep -q "ios-sim.sh run $aziz/live" "$FAKE_LOG" || fail "not relaunched through ios-sim.sh run: $(cat "$FAKE_LOG")"
grep -q "ios-sim.sh patch $aziz/live $src/cmux-next-ios/A.swift" "$FAKE_LOG" || fail "live patch not re-applied: $(cat "$FAKE_LOG") $(cat "$aziz/logs/supervise-launch.log")"
[[ "$(cat "$src/cmux-next-ios/A.swift")" == "let a = 3" ]] || fail "re-applied the older patch, not the newest"
[[ "$(last_restart "$aziz" how)" == "relaunch; live patch 200.patch re-applied" ]] || fail "record: $(cat "$aziz/state.json")"
pass "the newest live Swift patch was re-applied after the relaunch"

# --- status shows the restarts and the device's memory -------------------------------------------------
out="$(IOS_LIVE_PERSON=aziz bash "$HOST_SH" status)"
[[ "$out" == *"restarts: 1 recorded, the last 1:"* && "$out" == *"app not running -> relaunch; live patch 200.patch"* ]] || fail "status restarts: $out"
[[ "$out" == *"device: cmux-ios-live-aziz Booted, RSS "*" MB"* && "$out" == *"drivers: aziz, aziz/* (no lease)"* ]] || fail "status device line: $out"
out="$(bash "$HOST_SH" people)"
[[ "$out" == aziz$'\t'*Booted* ]] || fail "people: $out"
pass "status lists the restarts and the device's RSS; people lists aziz"

# --- lease take prefers a slot that is already built; `built` takes only such a slot ---------------------
printf '{"base": "%s", "bundle_id": "dev.cmux.test"}\n' "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" >"$IOS_LIVE_ROOT/slots/2/state.json"
n="$(bash "$HOST_SH" slot-take agent-y 20 | tail -n 1)"
[[ "$n" == 2 ]] || fail "take did not prefer the built slot 2 (slot 1 held, 3 never built): got $n"
rc=0; bash "$HOST_SH" slot-take agent-z 20 built >/dev/null 2>&1 || rc=$?
[[ "$rc" == 3 ]] || fail "take built with no free built slot: rc $rc, not 3"
n="$(bash "$HOST_SH" slot-take agent-z 20 | tail -n 1)"
[[ "$n" == 3 ]] || fail "take with no built slot left did not fall to the free slot 3: got $n"
pass "lease take prefers a built slot; built-only answers 3 when there is none"

# --- the warm keeper stays off with IOS_LIVE_SUPERVISE=0 --------------------------------------------------
IOS_LIVE_WARM_SLOTS=1 IOS_LIVE_SUPERVISE=0 bash "$HOST_SH" supervise >/dev/null 2>&1
[[ ! -e "$IOS_LIVE_ROOT/logs/warm.stamp" ]] || fail "the warm keeper ran with IOS_LIVE_SUPERVISE=0"
pass "the warm keeper is off with IOS_LIVE_SUPERVISE=0"

# --- the Data floor (IOS_LIVE_MIN_FREE_GIB, default 40) ----------------------------------------------------
# aws-m4pro-7, 2026-12-04: three slots and a pair filled its Data volume and its fleet worker refused steps. Under the
# floor a host takes no new slot (exit 3, as "every slot is held", so the client goes on), a holder still renews, no
# test run starts and the warm keeper starts no build. Slots 1 and 2 are held (agent-x, agent-y); slot 3 is freed.
IOS_LIVE_SLOT=3 bash "$HOST_SH" lease release agent-z >/dev/null
rc=0; out="$(FAKE_DF_FREE=39 bash "$HOST_SH" slot-take agent-w 20 2>&1)" || rc=$?
[[ "$rc" == 3 ]] || fail "a new take under the floor: rc $rc, not 3 ($out)"
[[ "$out" == *": Data 39 GiB free, under the 40 GiB floor; no new slot here"* ]] || fail "the floor refusal: $out"
[[ "$(IOS_LIVE_SLOT=3 bash "$HOST_SH" lease show)" == "{}" ]] || fail "a take under the floor held the free slot 3"
# A free slot that is built (the warm keeper's): a built-only take would get it over the floor, not under it.
printf '{"base": "%s"}\n' "cccccccccccccccccccccccccccccccccccccccc" >"$IOS_LIVE_ROOT/slots/3/state.json"
rc=0; FAKE_DF_FREE=39 bash "$HOST_SH" slot-take agent-w 20 built >/dev/null 2>&1 || rc=$?
[[ "$rc" == 3 && "$(IOS_LIVE_SLOT=3 bash "$HOST_SH" lease show)" == "{}" ]] || fail "a built-only take under the floor: rc $rc, not 3, or it held the built slot 3"
rm "$IOS_LIVE_ROOT/slots/3/state.json"
# A floor with a leading zero is base 10 (040 is 40, not octal 32); a bad one is refused, never read as no floor.
rc=0; out="$(FAKE_DF_FREE=39 IOS_LIVE_MIN_FREE_GIB=040 bash "$HOST_SH" slot-take agent-w 20 2>&1)" || rc=$?
[[ "$rc" == 3 && "$out" == *"under the 40 GiB floor"* ]] || fail "floor 040 under 39 GiB free: rc $rc ($out)"
rc=0; out="$(FAKE_DF_FREE=39 IOS_LIVE_MIN_FREE_GIB=4x bash "$HOST_SH" slot-take agent-w 20 2>&1)" || rc=$?
[[ "$rc" == 1 && "$out" == *"bad IOS_LIVE_MIN_FREE_GIB 4x"* ]] || fail "a bad floor: rc $rc ($out)"
# Under the floor, a take that fails for its own reason (MIN not a number) keeps its own exit, not the floor's 3.
rc=0; out="$(FAKE_DF_FREE=39 bash "$HOST_SH" slot-take agent-w soon 2>&1)" || rc=$?
[[ "$rc" != 0 && "$rc" != 3 && "$out" != *"GiB floor"* ]] || fail "a failed take under the floor read as the floor: rc $rc ($out)"
n="$(FAKE_DF_FREE=39 bash "$HOST_SH" slot-take agent-y 20 2>&1 | tail -n 1)"
[[ "$n" == 2 ]] || fail "agent-y's renewal of slot 2 under the floor: got $n"
tail -n 1 "$IOS_LIVE_ROOT/leases.jsonl" | grep -q '"event": "renew".*"owner": "agent-y"' || fail "not logged as a renewal: $(tail -n 1 "$IOS_LIVE_ROOT/leases.jsonl")"
# At exactly the floor a take goes on, but slot 3 was never built, and a cold slot needs IOS_LIVE_COLD_SLOT_GIB (35) over
# the floor (the disk cap), and 35 more for each cold slot still building: agent-x took slot 1 cold within 90 min and it is
# not up and has run no test yet. Refused at 40 and at 75 GiB free with that reason, taken at 110.
rc=0; out="$(FAKE_DF_FREE=40 bash "$HOST_SH" slot-take agent-w 20 2>&1)" || rc=$?
[[ "$rc" == 3 && "$out" == *"Data 40 GiB free, under the 110 GiB a cold slot needs (the 40 GiB floor, 35 GiB to build it and 35 GiB for each of 1 slots still building); no new cold slot here"* ]] \
  || fail "a cold take at exactly the floor: rc $rc ($out)"
rc=0; FAKE_DF_FREE=75 bash "$HOST_SH" slot-take agent-w 20 >/dev/null 2>&1 || rc=$?
[[ "$rc" == 3 ]] || fail "a cold take with room for one cold slot, while another is still building: rc $rc, not 3"
n="$(FAKE_DF_FREE=110 bash "$HOST_SH" slot-take agent-w 20 2>&1 | tail -n 1)"
[[ "$n" == 3 ]] || fail "a cold take with room for two cold slots over the floor was refused: got $n"
IOS_LIVE_SLOT=3 bash "$HOST_SH" lease release agent-w >/dev/null
pass "under the floor a new take exits 3 and says why; a holder renews; at the floor only room for a cold slot takes one"

rc=0; out="$(FAKE_DF_FREE=12 IOS_LIVE_SLOT=2 bash "$HOST_SH" test-start agent-y 0123456789abcdef0123456789abcdef01234567 test 2>&1)" || rc=$?
[[ "$rc" == 3 && "$out" == *"Data 12 GiB free, under the 40 GiB floor; no test run here"* ]] || fail "test-start under the floor: rc $rc ($out)"
[[ ! -d "$IOS_LIVE_ROOT/slots/2/tests" ]] || fail "test-start under the floor made a run: $(ls "$IOS_LIVE_ROOT/slots/2/tests")"
pass "under the floor test-start exits 3 and starts no run"

# The warm keeper: slot 3 is free and was never built, and a fleet mirror names a tip, so a keeper with 3 warm slots
# would build it. Under the floor it starts nothing, says so, and waits IOS_LIVE_WARM_EVERY before it looks again.
git init -q -b feat-cmux-next "$WORK/tip" && echo tip >"$WORK/tip/f" && git -C "$WORK/tip" add f && git -C "$WORK/tip" commit -qm tip
mkdir -p "$WORK/fleet-git" && git clone -q --bare "$WORK/tip" "$WORK/fleet-git/cmux.git"
warm=(env CMUX_CI_STEP_GLAEDA_MIRROR_DIR="$WORK/fleet-git" IOS_LIVE_WARM_SLOTS=3)
rm -f "$IOS_LIVE_ROOT/logs/warm.stamp"
FAKE_DF_FREE=39 "${warm[@]}" bash "$HOST_SH" supervise >"$WORK/warm.log" 2>&1 || fail "supervise under the floor: $(cat "$WORK/warm.log")"
grep -q 'warm: Data 39 GiB free, under the 40 GiB floor; no warm build' "$WORK/warm.log" || fail "the keeper did not say why: $(cat "$WORK/warm.log")"
# The disk cap holds the free slot 3 under the floor (so an old client's take skips it); the keeper never leased it.
[[ "$(IOS_LIVE_SLOT=3 bash "$HOST_SH" lease show)" == *'"owner": "ios-live-disk-cap"'* ]] || fail "the disk cap did not hold the free slot 3 under the floor: $(IOS_LIVE_SLOT=3 bash "$HOST_SH" lease show)"
! grep -q '"owner": "ios-live-warm"' "$IOS_LIVE_ROOT/leases.jsonl" || fail "the keeper leased a slot under the floor"
[[ ! -s "$IOS_LIVE_ROOT/logs/warm.log" ]] || fail "the keeper started a warm build under the floor: $(cat "$IOS_LIVE_ROOT/logs/warm.log")"
[[ -f "$IOS_LIVE_ROOT/logs/warm.stamp" ]] || fail "the keeper will say it again on every tick (no warm.stamp)"
FAKE_DF_FREE=39 "${warm[@]}" bash "$HOST_SH" supervise >"$WORK/warm.log" 2>&1
! grep -q 'no warm build' "$WORK/warm.log" || fail "the keeper said it again within IOS_LIVE_WARM_EVERY"
# A 30 GiB floor in host.conf (the last take's) does not lower the supervisor's: it keeps 40 at least, so at 39 GiB free
# it still starts nothing.
rm -f "$IOS_LIVE_ROOT/logs/warm.stamp"
printf 'slots=3\nmin_free_gib=30\n' >"$IOS_LIVE_ROOT/host.conf"
FAKE_DF_FREE=39 "${warm[@]}" bash "$HOST_SH" supervise >"$WORK/warm.log" 2>&1 || fail "supervise with a 30 GiB host.conf floor: $(cat "$WORK/warm.log")"
grep -q 'warm: Data 39 GiB free, under the 40 GiB floor; no warm build' "$WORK/warm.log" || fail "host.conf lowered the supervisor's floor: $(cat "$WORK/warm.log")"
# The keeper asks for 3 warm slots (IOS_LIVE_WARM_SLOTS=3, as an old client's host.conf asks 6): the supervisor keeps 2 at
# most, so slot 3 is never its to build. With slot 2 freed and room for one cold slot over the floor, the
# cap lets go (110 GiB free: one more for agent-x's slot 1, still building), the keeper says the clamp, leases slot 2 and starts its build (which ends at once here: no Xcode tools in
# the fake checkout) and gives the lease back.
IOS_LIVE_SLOT=2 bash "$HOST_SH" lease release agent-y >/dev/null
grep -qx 'warm_slots=3 warm_every=1800' "$IOS_LIVE_ROOT/logs/warm.clamp" || fail "the clamp was not recorded on the first tick"
rm -f "$IOS_LIVE_ROOT/logs/warm.stamp" "$IOS_LIVE_ROOT/logs/warm.clamp"  # said again here, to read it
FAKE_DF_FREE=110 "${warm[@]}" bash "$HOST_SH" supervise >"$WORK/warm.log" 2>&1 || fail "supervise over the floor: $(cat "$WORK/warm.log")"
! grep -q 'no warm build' "$WORK/warm.log" || fail "the keeper held back with room for a cold slot: $(cat "$WORK/warm.log")"
grep -q 'warm: host.conf asks warm_slots=3 warm_every=1800; the supervisor keeps 2 slots warm, one start per 1800 s at most' "$WORK/warm.log" \
  || fail "the keeper did not say it clamped 3 warm slots to 2: $(cat "$WORK/warm.log")"
for _ in $(seq 1 300); do grep -q 'warm slot 2: up exit' "$IOS_LIVE_ROOT/logs/warm.log" 2>/dev/null && break; sleep 0.1; done
grep -q "warm slot 2 at $(git -C "$WORK/tip" rev-parse --short=12 HEAD): start" "$IOS_LIVE_ROOT/logs/warm.log" \
  || fail "over the floor the keeper did not build slot 2: $(cat "$IOS_LIVE_ROOT/logs/warm.log" 2>/dev/null)"
for _ in $(seq 1 100); do [[ "$(IOS_LIVE_SLOT=2 bash "$HOST_SH" lease show)" == "{}" ]] && break; sleep 0.1; done
[[ "$(IOS_LIVE_SLOT=2 bash "$HOST_SH" lease show)" == "{}" ]] || fail "the warm build kept slot 2's lease"
! grep -q 'warm slot 3' "$IOS_LIVE_ROOT/logs/warm.log" || fail "the keeper built slot 3, past the cap of 2 warm slots"
# Said once per change of what host.conf asks, not on every tick (the clamp is read before the interval's stamp).
FAKE_DF_FREE=110 "${warm[@]}" bash "$HOST_SH" supervise >"$WORK/warm.log" 2>&1
! grep -q 'host.conf asks' "$WORK/warm.log" || fail "the clamp was said again: $(cat "$WORK/warm.log")"
pass "under the floor the warm keeper starts no build and says so once; host.conf cannot lower the floor; with room it builds"

echo "PASS: ios-live person slots and supervision"
