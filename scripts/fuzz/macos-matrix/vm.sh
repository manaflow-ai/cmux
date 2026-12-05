#!/usr/bin/env bash
# One cmux-next build on each supported macOS major, in disposable Tart VMs: a launch smoke,
# the seeded UI fuzz, or the replay of a saved repro. Run it ON a Tart host, never on a laptop.
# Agents start it on the fleet with os-matrix.sh (a cmux-ci step of class vm).
#
# Usage: vm.sh [--majors 14,14.0,15,26,27] [--suite smoke|basics|fuzz|repro|exec|onboarding|upgrade|exports] [--seed N] [--steps N] [--minutes N]
#              [--repro NAME | --replay STEPS.jsonl | --probe NAME | --from OLD_BUILD | --libraries FILE] [--work DIR] [--results FILE] [--keep-vm] BUILD
#   BUILD      a cmux-next .app, a .zip with one, or a .dmg (a shipped nightly). The word `nightly`
#              downloads the NIGHTLY feed's newest DMG (onboarding/nightly.py), `nightly:N` feed build N.
#   --suite    smoke: smoke.py (launch, window, terminal echo, split, Chromium and WebKit tabs,
#              Settings, quit; needs a DEV build). basics: basics.py, the person's basic checks of
#              any build, a shipped nightly included (launch, first-run sheet, Home and Chief,
#              terminal, browser, Cmd+T omnibar, split, Settings, quit and relaunch restores the
#              session; public CLI over SSH, keys and OCR'd screenshots over VNC). fuzz (default): fuzz.py, a feature tour and
#              --steps seeded random steps. repro: fuzz.py --replay repros/NAME.jsonl.
#              exec: compile probes/NAME.swift (beside this script) on the host with the host's
#              Xcode (arm64, macOS 14 target, ad hoc signed), copy only the binary into each guest
#              and run it there as the guest user, bounded to 5 min. result.json has its exit
#              code, stdout and stderr. Exit 0 is PASS, 1 is FAIL, anything else is no verdict
#              (a probe must catch its errors and exit 1 for a FAIL: a trap is no verdict).
#              onboarding: onboarding/onboarding.py (scoreboard row ON1, cmuxterm-hq#7146), on a
#              DMG: install it from Downloads, turn on Computer Use through cmux's own window and
#              the System Settings prompts it opens, all over VNC (the person's part), then a
#              scripted agent clicks, types and drags in background apps. A video and a still per
#              step. Needs a NIGHTLY (a signed helper): a DEV build has none.
#              The probe never runs on the host. It tests the OS, not the build (BUILD is still
#              copied into the guest, so a probe may use it).
#              upgrade: upgrade.py. --from OLD_BUILD (.dmg, .zip, .app or nightly:N) runs first in the
#              guest, makes state and quits; BUILD then replaces it at the same path and must restore
#              that state (an update over a person's data).
#              exports: the guest's dyld_info export list of each system library named in --libraries
#              FILE (one install name a line; scripts/ci/macho_minos.py linked APP), following re-exports,
#              to exports.txt.gz with the guest's sw_vers. scripts/ci/macho_minos.py exports --dump makes the
#              floor list from it. BUILD is not run (any file).
#   --minutes  fuzz: stop each major's walk after N minutes (the run's time bound). Without
#              --steps the walk runs until then; with --steps, whichever ends first.
#   --results  write the run (logs, screenshots, reports, matrix.json) to FILE as a .tgz and
#              exit 0: the verdict is the data (matrix.json and the line MATRIX VERDICT
#              PASS|FAIL|NO-VERDICT). Without it the exit code is the verdict (0, 1, 2 no verdict).
# Images, Tart, TART_HOME, the fleet host lock and the keychain rules are defined
# by this script's images.json and the host environment. Env: FUZZ_HOST_LOCK (none: no lock),
# FUZZ_ALLOW_PULL=1 (pull an image the Tart cache lacks; off by default, each is about 25 GB),
# FUZZ_KEYCHAIN_PASSWORD_FILE (0600 file with the login password, read on stdin: run without a
# tty, e.g. nohup ... </dev/null; unlocks a locked login keychain for each VM, relocks after;
# Virtualization.framework keeps its host key there. A fleet step gets the keychain unlocked
# by the worker instead).
# For each major: clone the pinned image, boot headless with Virtualization.framework's
# VNC server, copy the build in, run the suite (input over VNC, CLI over SSH), copy the
# findings out, stop and delete the clone. Majors run one at a time under the host lock.
# Output: <work>/fuzz/<UTC>-<pid>/<major>/{result.json|summary.json,*.png,*.ips,...}
# and <run>/matrix.json. Without --results: exit 1 when any major failed.
# Replay a finding: --replay <run>/<major>/steps.jsonl (same build, same major).
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
IMAGES="$HERE/images.json"
MAJORS=14,15,26; SEED=1; STEPS=""; KEEP_VM=0; REPLAY=""; SUITE=fuzz; REPRO=""; RESULTS=""; MINUTES=0; PROBE=""; FROM=""; LIBRARIES=""
WORK=${FUZZ_WORK:-/Volumes/ephemeral0/cmux-agent-work/mfloor}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --majors) MAJORS=$2; shift 2 ;;
    --seed) SEED=$2; shift 2 ;;
    --steps) STEPS=$2; shift 2 ;;
    --minutes) MINUTES=$2; shift 2 ;;
    --work) WORK=$2; shift 2 ;;
    --replay) REPLAY=$2; shift 2 ;;
    --suite) SUITE=$2; shift 2 ;;
    --repro) REPRO=$2; shift 2 ;;
    --probe) PROBE=$2; shift 2 ;;
    --from) FROM=$2; shift 2 ;;
    --libraries) LIBRARIES=$2; shift 2 ;;
    --results) RESULTS=$2; shift 2 ;;
    --keep-vm) KEEP_VM=1; shift ;;
    -h|--help) sed -n '2,42p' "$0"; exit 0 ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) BUILD=$1; shift ;;
  esac
done
if [[ "${BUILD:-}" == nightly || "${BUILD:-}" =~ ^nightly:[0-9]{1,20}$ ]]; then
  mkdir -p "$WORK/nightly"; pin=(); [[ "$BUILD" == nightly:* ]] && pin=(--build "${BUILD#nightly:}")
  read -r NIGHTLY_BUILD _ BUILD < <(python3 -I "$HERE/onboarding/nightly.py" "$WORK/nightly" ${pin[@]+"${pin[@]}"}) || { echo "no NIGHTLY download" >&2; exit 2; }
  echo "NIGHTLY build $NIGHTLY_BUILD: $BUILD" >&2
fi
[[ -n "${BUILD:-}" && -e "$BUILD" ]] || { echo "usage: vm.sh [--majors 14,15,26] [--suite smoke|fuzz|repro] BUILD" >&2; exit 2; }
[[ -z "$PROBE" || "$SUITE" == exec ]] || { echo "--probe needs --suite exec" >&2; exit 2; }
[[ -z "$FROM" || "$SUITE" == upgrade ]] || { echo "--from needs --suite upgrade" >&2; exit 2; }
case "$SUITE" in
  smoke|basics|fuzz) [[ -z "$REPRO" ]] || { echo "--repro needs --suite repro" >&2; exit 2; } ;;
  upgrade) [[ -z "$REPRO" && -n "$FROM" ]] || { echo "--suite upgrade needs --from OLD_BUILD" >&2; exit 2; } ;;
  exports) [[ -f "$LIBRARIES" ]] || { echo "--suite exports needs --libraries FILE" >&2; exit 2; } ;;
  onboarding) [[ -z "$REPRO" && "$BUILD" == *.dmg ]] || { echo "--suite onboarding needs a .dmg (or nightly)" >&2; exit 2; } ;;
  exec)
    # NAME is a plain name (no separator, no ..), probes/ is a real folder of this runner and
    # probes/NAME.swift a regular file in it, not a link: the source is the reviewed one.
    [[ -z "$REPRO" && "$PROBE" =~ ^[a-z0-9][a-z0-9-]{0,63}$ && -d "$HERE/probes" && ! -L "$HERE/probes" &&
       -f "$HERE/probes/$PROBE.swift" && ! -L "$HERE/probes/$PROBE.swift" ]] || {
      echo "--suite exec needs --probe NAME of a regular file $HERE/probes/NAME.swift (NAME: a-z, 0-9, -; no links)" >&2; exit 2; } ;;
  repro)
    [[ "$REPRO" =~ ^[a-z0-9][a-z0-9-]{0,63}$ && -f "$HERE/repros/$REPRO.jsonl" ]] || {
      echo "--suite repro needs --repro NAME of a file in $HERE/repros (without .jsonl)" >&2; exit 2; }
    REPLAY="$HERE/repros/$REPRO.jsonl" ;;
  *) echo "--suite must be smoke, basics, fuzz, repro, exec or onboarding" >&2; exit 2 ;;
esac
# The results file is created new at the end (O_EXCL): refuse an existing one before the run.
[[ -z "$RESULTS" || ! -e "$RESULTS" && ! -L "$RESULTS" ]] || { echo "--results $RESULTS exists" >&2; exit 2; }
export TART_HOME=${TART_HOME:-$WORK/tart-home}
TART_BIN=${TART_BIN:-$(command -v tart || ls -d "$WORK"/tools/tart-*/tart.app/Contents/MacOS/tart 2>/dev/null | tail -1 || true)}
[[ -x "$TART_BIN" ]] || { echo "no tart binary (see images.json)" >&2; exit 2; }
LOCK=${FUZZ_HOST_LOCK:-/Users/Shared/cmux-build-fleet/host.lock}
[[ "$LOCK" == none || -e "$LOCK" ]] || LOCK=none
# macOS runs at most 2 VMs at once, across every TART_HOME and work dir: a third boot fails ("The number of
# VMs exceeds the system limit"). Each VM takes one of FUZZ_VM_SLOTS lock files in a host-wide folder
# before it boots, so two sweeps or a sweep and a one-off run on one host wait instead of failing. The tart
# child inherits the locked fd, so a VM that outlives this script still holds its slot.
VM_SLOTS=${FUZZ_VM_SLOTS:-2}
VM_SLOT_DIR=${FUZZ_VM_SLOT_DIR:-/tmp/cmux-fuzz-vm-slots}
take_vm_slot() {
  mkdir -p "$VM_SLOT_DIR"
  local i
  for ((i = 0; i < VM_SLOTS; i++)); do
    exec 8>>"$VM_SLOT_DIR/slot-$i"
    perl -MFcntl=:flock -e 'open(my $f, ">&=", 8) or die; flock($f, LOCK_EX | LOCK_NB) or exit 1' &&
      { VM_SLOT_MINE="$VM_SLOT_DIR/slot-$i"; return 0; }
    exec 8>&-
  done
  VM_SLOT_MINE="$VM_SLOT_DIR/slot-$((RANDOM % VM_SLOTS))"   # every slot busy: wait for one
  exec 8>>"$VM_SLOT_MINE"
  perl -MFcntl=:flock -e 'open(my $f, ">&=", 8) or die; flock($f, LOCK_EX) or die "flock: $!"'
}
release_vm_slot() { exec 8>&-; VM_SLOT_MINE=""; }
VM_SLOT_MINE=""
CURRENT_VM=""
# A failing command under set -e skips the RETURN trap: stop and delete the clone at exit too.
trap '[[ -n "$CURRENT_VM" ]] && { "$TART_BIN" stop "$CURRENT_VM" --timeout 30 >/dev/null 2>&1; [[ "$KEEP_VM" == 1 ]] || "$TART_BIN" delete "$CURRENT_VM" >/dev/null 2>&1; }; relock_keychain; true' EXIT
RUN="$WORK/fuzz/$(date -u +%Y%m%dT%H%M%SZ)-$$"; mkdir -p "$RUN"; RUN=$(cd "$RUN" && pwd -P)  # absolute: steps cd
printf '#!/bin/sh\necho admin\n' >"$RUN/askpass.sh"; chmod 700 "$RUN/askpass.sh"
export SSH_ASKPASS="$RUN/askpass.sh" SSH_ASKPASS_REQUIRE=force DISPLAY=none
SSH_OPTS=(-o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive -o NumberOfPasswordPrompts=1)
SSHB=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 "${SSH_OPTS[@]}")
# Run inside the throwaway guest only: the apps macOS opens at first login, which would sit over the run.
GUEST_QUIT_FIRST_LOGIN_APPS='pkill -x "System Settings" || true; pkill -x Terminal || true'

image_ref() {  # FUZZ_IMAGE_<major, dots as _> (FUZZ_IMAGE_14_0=ghcr.io/cirruslabs/macos-sonoma-vanilla:14) overrides the pin
  local override; override=$(eval "echo \${FUZZ_IMAGE_${1//./_}:-}")
  [[ -n "$override" ]] && { echo "$override"; return; }
  python3 -I -c 'import json,sys
for i in json.load(open(sys.argv[1]))["images"]:
    if i["major"] == sys.argv[2]: print(i["ref"] + "@" + i["digest"]); break
else: sys.exit("major %s is not in images.json" % sys.argv[2])' "$IMAGES" "$1"; }

# host:port:password of the first whole vnc:// URL in a Tart run log; nonzero while there is none.
vnc_arg() {
  local vnc; vnc=$(grep -Eo 'vnc://[^ ]+' "$1" 2>/dev/null | head -1)
  python3 -I -c 'import sys,urllib.parse as u
p=u.urlparse(sys.argv[1])
try: port=p.port
except ValueError: port=None
if not (p.scheme=="vnc" and p.hostname and port): sys.exit(1)
print("%s:%s:%s"%(p.hostname,port,u.unquote(p.password or "")))' "$vnc"
}

cycle() {  # cycle MAJOR OUT
  local major=$1 out=$2 vm="fuzz-$1-$$" tart_pid="" ip=""
  local ref; ref=$(image_ref "$major")
  # A macOS guest needs a host of at least its major (Virtualization.framework): 27 needs a 27 host.
  local host_min; host_min=$(python3 -I -c 'import json,sys
print(next((i.get("host_os_min", "") for i in json.load(open(sys.argv[1]))["images"] if i["major"] == sys.argv[2]), ""))' "$IMAGES" "$major")
  if [[ -n "$host_min" ]] && (( $(sw_vers -productVersion | cut -d. -f1) < host_min )); then
    echo "macOS $major needs a macOS $host_min host; this host runs $(sw_vers -productVersion)" >"$out/failure"; return 1
  fi
  # Each image is about 25 GB: pull only on request (FUZZ_ALLOW_PULL=1), never as a side effect.
  if ! "$TART_BIN" list --source oci --quiet 2>/dev/null | grep -qF "${ref##*[@]}"; then
    [[ "${FUZZ_ALLOW_PULL:-0}" == 1 ]] || { echo "image $ref is not in $TART_HOME's cache; set FUZZ_ALLOW_PULL=1 to pull it" >"$out/failure"; return 1; }
    "$TART_BIN" pull "$ref" >"$out/pull.log" 2>&1
  fi
  cleanup_vm() {
    "$TART_BIN" stop "$vm" --timeout 30 >/dev/null 2>&1 || true
    [[ -n "$tart_pid" ]] && wait "$tart_pid" 2>/dev/null || true
    [[ "$KEEP_VM" == 1 ]] || "$TART_BIN" delete "$vm" >/dev/null 2>&1 || true
    CURRENT_VM=""
    relock_keychain
  }
  trap cleanup_vm RETURN
  trap 'cleanup_vm; exit 130' INT TERM
  unlock_keychain "$out" || return 1
  CURRENT_VM=$vm
  "$TART_BIN" clone "$ref" "$vm"
  "$TART_BIN" set "$vm" --display 1440x900 >/dev/null 2>&1 || true
  "$TART_BIN" run --no-graphics --vnc-experimental "$vm" >"$out/tart-run.log" 2>&1 &
  tart_pid=$!
  ip=$("$TART_BIN" ip "$vm" --wait 300)
  local deadline=$(( $(date +%s) + 300 ))
  until ssh "${SSHB[@]}" "admin@$ip" true </dev/null 2>/dev/null; do
    kill -0 "$tart_pid" 2>/dev/null || { echo "tart exited during boot" >"$out/failure"; return 1; }
    (( $(date +%s) < deadline )) || { echo "no guest SSH" >"$out/failure"; return 1; }
    sleep 2
  done
  # Tart can print its VNC line after the guest's SSH answers (15.0 on 2026-12-04: fuzz.py got "None" for the
  # port). Wait, within the boot deadline, for a whole URL with a host and a port.
  local vncarg
  until vncarg=$(vnc_arg "$out/tart-run.log"); do
    kill -0 "$tart_pid" 2>/dev/null || { echo "tart exited before its VNC server" >"$out/failure"; return 1; }
    (( $(date +%s) < deadline )) || { echo "no VNC URL in tart-run.log" >"$out/failure"; return 1; }
    sleep 1
  done
  if [[ "$SUITE" == exports ]]; then
    # dyld_info reads the shared cache; the guest has perl, not python3 (vanilla images have no CLT). From macOS 15
    # on, the guest's /usr/bin/dyld_info is only the Command Line Tools shim (it runs nothing without them), so the
    # host's toolchain dyld_info (minos 14.0) and the libLTO it loads go to the guest and run there instead.
    local dyld_info=/usr/bin/dyld_info
    if ! ssh "${SSHB[@]}" "admin@$ip" '/usr/bin/dyld_info -exports /usr/lib/libSystem.B.dylib 2>&1 | grep -q -- -exports:' </dev/null; then
      local tool; tool=$(xcrun -f dyld_info 2>/dev/null || true)
      [[ -x "$tool" && -f "$(dirname "$tool")/../lib/libLTO.dylib" ]] || { echo "the guest's dyld_info is a CLT shim and the host has no toolchain dyld_info" >"$out/failure"; return 1; }
      ssh "${SSHB[@]}" "admin@$ip" 'mkdir -p ~/dyldtool/bin ~/dyldtool/lib' </dev/null
      scp "${SSHB[@]}" -q "$tool" "admin@$ip:dyldtool/bin/dyld_info" </dev/null
      scp "${SSHB[@]}" -q "$(dirname "$tool")/../lib/libLTO.dylib" "admin@$ip:dyldtool/lib/libLTO.dylib" </dev/null
      dyld_info=/Users/admin/dyldtool/bin/dyld_info
      echo "host toolchain dyld_info: $tool" >"$out/dyld-info-from-host"
    fi
    local collect='my $t = shift @ARGV; my (@q, %seen) = map { chomp; $_ } grep { /\S/ } <STDIN>;
      while (defined(my $l = shift @q)) { next if $seen{$l}++; my $o = qx(\Q$t\E -exports \Q$l\E 2>&1);
        my $d = qx(\Q$t\E -linked_dylibs \Q$l\E 2>&1);
        $d = qx(\Q$t\E -dependents \Q$l\E 2>&1) if $d =~ /unknown option/;
        print "### $l\n$o#### dependents\n$d"; push @q, $d =~ /re-export\S*\s+(\/\S+)/mg }'
    { ssh "${SSHB[@]}" "admin@$ip" 'echo "### sw_vers"; sw_vers' </dev/null
      ssh "${SSHB[@]}" "admin@$ip" "/usr/bin/perl -e $(printf %q "$collect") $dyld_info" <"$LIBRARIES"; } | gzip -9 >"$out/exports.txt.gz"
    python3 -I - "$out" <<'PY'
import gzip, json, os, sys
out = sys.argv[1]
text = gzip.open(os.path.join(out, "exports.txt.gz"), "rt", errors="replace").read()
libs = text.count("\n### ") + text.startswith("### ")
ok = "-exports:" in text and "ProductVersion" in text
json.dump({"suite": "exports", "ok": ok, "sections": libs, "bytes": len(text), "failed_steps": [] if ok else ["exports"],
           "os": next((l.split()[-1] for l in text.splitlines() if l.startswith("ProductVersion")), "?")},
          open(os.path.join(out, "result.json"), "w"), indent=1)
print("EXPORTS %s sections=%d" % ("PASS" if ok else "FAIL", libs), file=sys.stderr)
PY
    return 0
  fi
  if [[ "$SUITE" == onboarding ]]; then
    # The person installs the DMG: the suite copies it into the guest itself, unopened.
    ssh "${SSHB[@]}" "admin@$ip" "$GUEST_QUIT_FIRST_LOGIN_APPS" </dev/null || true
    python3 -I "$HERE/onboarding/onboarding.py" --ssh "admin@$ip" --vnc "$vncarg" --dmg "$BUILD_DMG" --vmeye "$VMEYE_BIN" \
      --agent "$AGENT_BIN" --nightly-build "${NIGHTLY_BUILD:-}" --out "$out" --ssh-opt=-oPubkeyAuthentication=no \
      --ssh-opt=-oPreferredAuthentications=password,keyboard-interactive --ssh-opt=-oNumberOfPasswordPrompts=1 \
      >"$out/onboarding.log" 2>&1 || echo "onboarding exit $?" >"$out/failure"
    grep -E '^(ONBOARDING|TCC |[a-z_]+ +(ok|FAIL)) ' "$out/onboarding.log" | cut -c1-400 >&2 || true
    return 0
  fi
  scp "${SSHB[@]}" -q "$BUILD_ZIP" "admin@$ip:/Users/admin/build.zip" </dev/null
  local app; app=$(ssh "${SSHB[@]}" "admin@$ip" "set -e; $GUEST_QUIT_FIRST_LOGIN_APPS; "'rm -rf ~/fuzzapp; mkdir ~/fuzzapp;
    ditto -x -k ~/build.zip ~/fuzzapp; ls -d ~/fuzzapp/*.app | head -1' </dev/null)
  local common=(--ssh "admin@$ip" --vnc "$vncarg" --app "$app" --out "$out" --ssh-opt=-oPubkeyAuthentication=no
    --ssh-opt=-oPreferredAuthentications=password,keyboard-interactive --ssh-opt=-oNumberOfPasswordPrompts=1)
  if [[ "$SUITE" == exec ]]; then
    exec_probe "$ip" "$out" "$app"
    return 0
  fi
  if [[ "$SUITE" == smoke ]]; then
    python3 -I "$HERE/smoke.py" "${common[@]}" >"$out/smoke.log" 2>&1 || echo "smoke exit $?" >"$out/failure"
    grep -E '^(SMOKE|[a-z_]+ +(ok|FAIL)) ' "$out/smoke.log" | cut -c1-400 >&2 || true
    return 0
  fi
  if [[ "$SUITE" == upgrade ]]; then
    # The older build at ~/fuzzapp (where the new one then goes), the new one beside it.
    scp "${SSHB[@]}" -q "$FROM_ZIP" "admin@$ip:/Users/admin/from.zip" </dev/null
    local old; old=$(ssh "${SSHB[@]}" "admin@$ip" 'set -e; rm -rf ~/fuzzapp-new; mkdir ~/fuzzapp-new; mv ~/fuzzapp/*.app ~/fuzzapp-new/;
      ditto -x -k ~/from.zip ~/fuzzapp; ls -d ~/fuzzapp/*.app | head -1' </dev/null)
    local new; new=$(ssh "${SSHB[@]}" "admin@$ip" 'ls -d ~/fuzzapp-new/*.app | head -1' </dev/null)
    common=(--ssh "admin@$ip" --vnc "$vncarg" --app "$old" --new-app "$new" --out "$out" --ssh-opt=-oPubkeyAuthentication=no
      --ssh-opt=-oPreferredAuthentications=password,keyboard-interactive --ssh-opt=-oNumberOfPasswordPrompts=1)
    python3 -I "$HERE/upgrade.py" "${common[@]}" --vmeye "$VMEYE_BIN" >"$out/upgrade.log" 2>&1 || echo "upgrade exit $?" >"$out/failure"
    grep -E '^(UPGRADE|[a-z_]+ +(ok|FAIL)) ' "$out/upgrade.log" | cut -c1-400 >&2 || true
    return 0
  fi
  if [[ "$SUITE" == basics ]]; then
    python3 -I "$HERE/basics.py" "${common[@]}" --vmeye "$VMEYE_BIN" >"$out/basics.log" 2>&1 || echo "basics exit $?" >"$out/failure"
    grep -E '^(BASICS|[a-z_]+ +(ok|FAIL)) ' "$out/basics.log" | cut -c1-400 >&2 || true
    return 0
  fi
  local rargs=(); if [[ -n "$REPLAY" ]]; then rargs=(--replay "$REPLAY"); fi
  if [[ -n "${FUZZ_DYLIB:-}" ]]; then
    # Diagnostics only: a dylib loaded with DYLD_INSERT_LIBRARIES, which the hardened runtime
    # refuses, so the guest copy of the app is re-signed ad hoc without it.
    scp "${SSHB[@]}" -q "$FUZZ_DYLIB" "admin@$ip:/Users/admin/fuzz-diag.dylib" </dev/null
    ssh "${SSHB[@]}" "admin@$ip" "codesign --force --deep --sign - $(printf %q "$app") >/dev/null 2>&1" </dev/null
    rargs+=(--insert-dylib /Users/admin/fuzz-diag.dylib)
  fi
  # --minutes alone: the walk runs until the time is up; neither: 600 steps.
  local steps=$STEPS; [[ -z "$steps" && "$MINUTES" == 0 ]] && steps=600
  [[ -n "$steps" ]] && rargs+=(--steps "$steps")
  python3 -I "$HERE/fuzz.py" "${common[@]}" --seed "$SEED" --minutes "$MINUTES" ${rargs[@]+"${rargs[@]}"} ${FUZZ_ARGS:-} \
    >"$out/fuzz.log" 2>&1 || echo "fuzz exit $?" >"$out/failure"
}

# exec suite: compile the probe once on the host (compile_probe), copy the binary into each guest and run
# it there as the guest user with a time bound (perl alarm: the guest has no coreutils timeout).
EXEC_SECONDS=300
PROBE_BIN=""
PROBE_COMPILE_SECONDS=300
PROBE_SOURCE_SHA256="" PROBE_RUNNER_REF=""
bounded() {  # bounded SECONDS CMD...: run CMD in its own process group, kill the group past SECONDS (exit 124)
  /usr/bin/perl -e 'my $s = shift; my $pid = fork; if (!$pid) { setpgrp(0, 0); exec @ARGV; exit 127 }
    my $ok = eval { local $SIG{ALRM} = sub { die "t\n" }; alarm $s; waitpid($pid, 0); alarm 0; 1 };
    if (!$ok) { kill 9, -$pid; waitpid($pid, 0); exit 124 } exit($? & 127 ? 128 + ($? & 127) : $? >> 8)' "$@"
}
compile_probe() {  # compile_probe OUTDIR: sets PROBE_BIN, or returns 1 with OUTDIR/probe-compile.log
  mkdir -p "$1"
  PROBE_BIN="$1/$PROBE"
  # Traceability: the probe's source and the runner commit it came from. The worker sets the step's ref
  # (CMUX_CI_SOURCE_DIGEST); no git call here, which a branch could steer with a planted repository.
  PROBE_SOURCE_SHA256=$(shasum -a 256 "$HERE/probes/$PROBE.swift" | cut -d' ' -f1)
  PROBE_RUNNER_REF=${CMUX_CI_SOURCE_DIGEST:-unknown}
  # Compiled on the host, run only in the guests. Bounded (the whole compiler process group); from an
  # empty folder with its own module cache, so nothing of the checkout or another step's cache reaches it.
  local src; src=$(cd "$HERE/probes" && pwd -P)/$PROBE.swift
  if ! (cd "$1" && bounded "$PROBE_COMPILE_SECONDS" xcrun swiftc -O -target arm64-apple-macos14.0 \
          -module-cache-path "$1/module-cache" -o "$PROBE_BIN" "$src" >"$1/probe-compile.log" 2>&1 &&
        bounded 60 /usr/bin/codesign --force --sign - "$PROBE_BIN" >>"$1/probe-compile.log" 2>&1); then
    PROBE_BIN=""
    echo "probe $PROBE did not compile; the log's end:" >&2
    tail -c 3000 "$1/probe-compile.log" >&2
    return 1
  fi
}
exec_probe() {  # exec_probe IP OUT APP
  local ip=$1 out=$2 rc=0
  scp "${SSHB[@]}" -q "$PROBE_BIN" "admin@$ip:/Users/admin/os-probe" </dev/null || { echo "probe copy failed" >"$out/failure"; return 0; }
  # CMUX_MATRIX_APP: the build's app in the guest, for a later probe that drives or inspects it.
  # Exit 3 for a guest setup failure: a probe's exit 1 alone means FAIL.
  ssh "${SSHB[@]}" "admin@$ip" "p=\$HOME/os-probe; chmod 755 \"\$p\" || exit 3; export CMUX_MATRIX_APP=$(printf %q "$3");
    d=\$(mktemp -d) && cd \"\$d\" || exit 3; /usr/bin/perl -e 'my \$pid = fork; if (!\$pid) { exec @ARGV; exit 127 }
      my \$ok = eval { local \$SIG{ALRM} = sub { die qq(t\\n) }; alarm $EXEC_SECONDS; waitpid(\$pid, 0); alarm 0; 1 };
      if (!\$ok) { kill 9, \$pid; waitpid(\$pid, 0); exit 124 } exit(\$? & 127 ? 128 + (\$? & 127) : \$? >> 8)' \"\$p\"" \
    </dev/null >"$out/probe.stdout" 2>"$out/probe.stderr" || rc=$?
  local os build; os=$(ssh "${SSHB[@]}" "admin@$ip" 'sw_vers -productVersion' </dev/null || true)
  build=$(ssh "${SSHB[@]}" "admin@$ip" 'sw_vers -buildVersion' </dev/null || true)
  python3 -I - "$out" "$PROBE" "$rc" "$os" "$build" "$EXEC_SECONDS" "$PROBE_RUNNER_REF" "$PROBE_SOURCE_SHA256" <<'PY'
import json, os, sys
out, probe, rc, osv, build, bound, runner_ref, source_sha = sys.argv[1:9]
read = lambda n: open(os.path.join(out, n), errors="replace").read()[-20000:]
rc = int(rc)
verdict = {0: "PASS", 1: "FAIL"}.get(rc, "NO-VERDICT")
last = (read("probe.stdout").strip().splitlines() or [""])[-1][:300]
result = {"suite": "exec", "probe": probe, "os": osv, "build": build, "exit_code": rc, "ok": rc == 0, "verdict": verdict,
          "timed_out": rc == 124, "bound_s": int(bound), "runner_ref": runner_ref, "probe_source_sha256": source_sha, "stdout": read("probe.stdout"), "stderr": read("probe.stderr"),
          "failed_steps": [] if rc == 0 else ["exec exit %d" % rc]}
json.dump(result, open(os.path.join(out, "result.json"), "w"), indent=1)
print("EXEC %s probe=%s os=%s exit=%d: %s" % (verdict, probe, osv, rc, last), file=sys.stderr)
if rc != 0:  # the step log keeps why, even when the results never upload
    print(read("probe.stderr")[-3000:], file=sys.stderr)
PY
}

# Virtualization.framework keeps a host key in the login keychain: Tart fails with "Failed to get
# current host key" when the session has no keychain search list (Tailscale SSH) or the keychain is
# locked (OpenSSH without a GUI login, as a fleet worker step). Unlock it for one VM, relock after.
KEYCHAIN=$HOME/Library/Keychains/login.keychain-db
RELOCK=0
unlock_keychain() {  # unlock_keychain OUT
  [[ -n "$(security default-keychain 2>/dev/null)" ]] || {
    echo "no default keychain in this session (Tailscale SSH?); run from an OpenSSH or GUI session" >"$1/failure"; return 1; }
  security show-keychain-info "$KEYCHAIN" >/dev/null 2>&1 && return 0
  # No password file: go on locked. Tart 2.40 on a macOS 27 host boots VMs from a locked-keychain SSH
  # session (2026-12-02); where Virtualization.framework still needs the key, tart run fails with
  # "Failed to get current host key" and the major gets no verdict.
  [[ -r "${FUZZ_KEYCHAIN_PASSWORD_FILE:-}" ]] || { echo "login keychain locked, no FUZZ_KEYCHAIN_PASSWORD_FILE: trying locked" >"$1/keychain-locked"; return 0; }
  security unlock-keychain "$KEYCHAIN" <"$FUZZ_KEYCHAIN_PASSWORD_FILE" >/dev/null 2>&1 || {
    echo "login keychain unlock failed" >"$1/failure"; return 1; }
  RELOCK=1
}
# Relock only when no other VM on this host holds a slot: the VM that unlocked may end while another
# lane's VM boots, and a relock then would fail that boot (the host key is read at boot). The last VM
# out relocks, whether or not it was the one that unlocked.
other_vm_running() {
  local f
  for f in "$VM_SLOT_DIR"/slot-*; do
    [[ -e "$f" && "$f" != "$VM_SLOT_MINE" ]] || continue
    perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or exit 1; flock($f, LOCK_EX | LOCK_NB) or exit 0; exit 1' "$f" &&
      return 0
  done
  return 1
}
relock_keychain() {
  [[ "$RELOCK" == 1 || -r "${FUZZ_KEYCHAIN_PASSWORD_FILE:-}" ]] || return 0
  RELOCK=0
  other_vm_running || security lock-keychain "$KEYCHAIN" || true
}

# onboarding: both tools are compiled on the host like a probe, from this reviewed runner directory.
# vmeye (OCR and the video) runs on the host and never enters the guest; the agent is copied into the
# guest as a binary (the pinned images have no Command Line Tools, so no python3).
VMEYE_BIN="" AGENT_BIN=""
compile_vmeye() {  # compile_vmeye OUTDIR: the basics suite's OCR (host only, never in the guest)
  mkdir -p "$1"
  local dir; dir=$(cd "$HERE/onboarding" && pwd -P)
  if (cd "$1" && bounded "$PROBE_COMPILE_SECONDS" xcrun swiftc -O -module-cache-path "$1/module-cache" -o "$1/vmeye" "$dir/vmeye.swift") >"$1/compile.log" 2>&1; then
    VMEYE_BIN="$1/vmeye"
  else
    tail -c 3000 "$1/compile.log" >&2; return 1
  fi
}
compile_onboarding() {  # compile_onboarding OUTDIR
  mkdir -p "$1"
  local dir; dir=$(cd "$HERE/onboarding" && pwd -P)
  if (cd "$1" && bounded "$PROBE_COMPILE_SECONDS" xcrun swiftc -O -module-cache-path "$1/module-cache" -o "$1/vmeye" "$dir/vmeye.swift" &&
      bounded "$PROBE_COMPILE_SECONDS" xcrun swiftc -O -target arm64-apple-macos14.0 -module-cache-path "$1/module-cache" \
        -o "$1/onbagent" "$dir/agent.swift" && bounded 60 /usr/bin/codesign --force --sign - "$1/onbagent") >"$1/compile.log" 2>&1; then
    VMEYE_BIN="$1/vmeye" AGENT_BIN="$1/onbagent"
  else
    tail -c 3000 "$1/compile.log" >&2; return 1
  fi
}

# hdiutil attach fails now and then with "Resource busy" right after another image detached (seen on
# aws-m4pro-6 and ultra2, 2026-12-04): three tries, 5 s apart.
attach_dmg() {  # attach_dmg MOUNTPOINT DMG
  local n
  for n in 1 2 3; do
    hdiutil attach -nobrowse -readonly -mountpoint "$1" "$2" >/dev/null && return 0
    (( n < 3 )) && sleep 5  # sleep-ok: a bounded pause between three attach tries
  done
  return 1
}
BUILD_DMG=""
[[ "$BUILD" == *.dmg ]] && BUILD_DMG=$(cd "$(dirname "$BUILD")" && pwd)/$(basename "$BUILD")
# The onboarding suite never opens the DMG on the host: it goes into the guest as downloaded.
[[ "$SUITE" == onboarding ]] && BUILD=onboarding-skip
case "$BUILD" in
  onboarding-skip) BUILD_ZIP="" ;;
  *.zip) BUILD_ZIP=$(cd "$(dirname "$BUILD")" && pwd)/$(basename "$BUILD") ;;
  *.app|*.app/) BUILD_ZIP="$RUN/build.zip"; ditto -c -k --keepParent "$BUILD" "$BUILD_ZIP" ;;
  *.dmg) mnt=$(mktemp -d); attach_dmg "$mnt" "$BUILD"
         BUILD_ZIP="$RUN/build.zip"; ditto -c -k --keepParent "$(ls -d "$mnt"/*.app | head -1)" "$BUILD_ZIP"; hdiutil detach -quiet "$mnt" ;;
  *) echo "BUILD must be .app, .zip or .dmg" >&2; exit 2 ;;
esac
export BUILD_ZIP
FROM_ZIP=""
if [[ -n "$FROM" ]]; then  # the upgrade suite's older build, packed as BUILD is
  if [[ "$FROM" =~ ^nightly:[0-9]{1,20}$ ]]; then
    mkdir -p "$WORK/nightly"
    read -r _ _ FROM < <(python3 -I "$HERE/onboarding/nightly.py" "$WORK/nightly" --build "${FROM#nightly:}") || { echo "no NIGHTLY ${FROM#nightly:} download" >&2; exit 2; }
  fi
  [[ -e "$FROM" ]] || { echo "--from $FROM does not exist" >&2; exit 2; }
  case "$FROM" in
    *.zip) FROM_ZIP=$(cd "$(dirname "$FROM")" && pwd)/$(basename "$FROM") ;;
    *.app|*.app/) FROM_ZIP="$RUN/from.zip"; ditto -c -k --keepParent "$FROM" "$FROM_ZIP" ;;
    *.dmg) mnt=$(mktemp -d); attach_dmg "$mnt" "$FROM"
           FROM_ZIP="$RUN/from.zip"; ditto -c -k --keepParent "$(ls -d "$mnt"/*.app | head -1)" "$FROM_ZIP"; hdiutil detach -quiet "$mnt" ;;
    *) echo "--from must be .app, .zip, .dmg or nightly:N" >&2; exit 2 ;;
  esac
fi

IFS=, read -r -a majors < <(printf '%s\n' "$MAJORS")
if [[ "$SUITE" == exec ]] && ! compile_probe "$RUN/probe-bin"; then
  # No probe, no verdict: every major records the compile failure (and boots no VM).
  for major in "${majors[@]}"; do
    mkdir -p "$RUN/$major"; echo "probe $PROBE did not compile (probe-bin/probe-compile.log)" >"$RUN/$major/failure"
    printf '{"suite": "exec", "probe": "%s", "verdict": "NO-VERDICT", "ok": false, "failed_steps": ["compile"]}\n' "$PROBE" >"$RUN/$major/result.json"
  done
  majors=()
fi
if [[ "$SUITE" == basics || "$SUITE" == upgrade ]] && ! compile_vmeye "$RUN/onboarding-bin"; then
  for major in "${majors[@]}"; do
    mkdir -p "$RUN/$major"; echo "vmeye did not compile (onboarding-bin/compile.log)" >"$RUN/$major/failure"
  done
  majors=()
fi
if [[ "$SUITE" == onboarding ]] && ! compile_onboarding "$RUN/onboarding-bin"; then
  for major in "${majors[@]}"; do
    mkdir -p "$RUN/$major"; echo "the onboarding tools did not compile (onboarding-bin/compile.log)" >"$RUN/$major/failure"
  done
  majors=()
fi
for major in ${majors[@]+"${majors[@]}"}; do
  out="$RUN/$major"; mkdir -p "$out"
  echo "== macOS $major (suite $SUITE${REPRO:+ $REPRO}, seed $SEED, steps ${STEPS:-auto}, minutes $MINUTES): waiting for the host lock" >&2
  take_vm_slot
  if [[ "$LOCK" == none ]]; then cycle "$major" "$out" || true
  else
    # Hold the fleet lock only for clone..delete.
    exec 9>>"$LOCK"
    perl -MFcntl=:flock -e 'open(my $f, ">&=", 9) or die; flock($f, LOCK_EX) or die "flock: $!"'
    cycle "$major" "$out" || true
    exec 9>&-
  fi
  release_vm_slot
done

python3 -I - "$RUN" "$MAJORS" "$SUITE" "$RESULTS" <<'PY'
import json, os, sys, tarfile
run, majors, suite, results = sys.argv[1], sys.argv[2].split(","), sys.argv[3], sys.argv[4]
# Each major's verdict: PASS, FAIL, or NO-VERDICT when the run gave none (no result: a VM, keychain or
# image failure; or an exec probe that could not run: a crash, a timeout, exit 2, no compile).
rows, verdicts = {}, []
for m in majors:
    d = os.path.join(run, m)
    load = lambda name: json.load(open(os.path.join(d, name))) if os.path.exists(os.path.join(d, name)) else {}
    fail = open(os.path.join(d, "failure")).read().strip() if os.path.exists(os.path.join(d, "failure")) else ""
    if suite == "exec":
        s = load("result.json")
        verdict = s.get("verdict", "NO-VERDICT") if s else "NO-VERDICT"
        line = "%-4s %-8s exec  %-10s probe=%s exit=%s %s" % (
            m, s.get("os", "?"), verdict, s.get("probe", "-"), s.get("exit_code", "-"), fail)
    elif suite == "onboarding":
        s = load("result.json")
        verdict = "NO-VERDICT" if not s else ("PASS" if s.get("ok") and not fail else "FAIL")
        line = "%-4s %-8s onboarding %-10s nightly=%s failed=%s actions=%s/%s findings=%d tcc_grant_prompts=%s %s" % (
            m, s.get("os", "?"), verdict, s.get("nightly_build") or "-", ",".join(s.get("failed_steps", [])) or "-",
            s.get("person_actions_to_ready", "-"), s.get("reference_actions_to_ready", "-"), len(s.get("findings", [])),
            (s.get("tcc") or {}).get("cmux_grant_prompt_count", "-"), fail)
    elif suite in ("smoke", "basics", "upgrade", "exports"):
        s = load("result.json")
        verdict = "NO-VERDICT" if not s or s.get("no_verdict") else ("PASS" if s.get("ok") and not fail else "FAIL")
        line = "%-4s %-8s %-6s %-10s failed=%s crashes=%s hang_reports=%s faults=%s %s" % (
            m, s.get("os", "?"), suite, verdict, ",".join(s.get("failed_steps", [])) or "-",
            s.get("crashes", "-"), s.get("hang_reports", "-"), s.get("faults", "-"), fail)
    else:
        s = load("summary.json")
        # A run whose input or palette never worked tested nothing it claims: FAIL, never a quiet PASS.
        # A summary without the palette canary (an older fuzz.py) is one too.
        harness = list(s.get("harness_failed", [])) + ([] if not s or "palette_canary" in s else ["no palette canary"])
        bad = (fail or harness or s.get("crashes", 0) or s.get("hangs", 0) or s.get("relaunches", 0)
               or s.get("guest_lost_at") is not None)
        verdict = "NO-VERDICT" if not s else ("FAIL" if bad else "PASS")
        line = "%-4s %-8s %-5s %-10s steps=%-5s crashes=%-3s hangs=%-3s dead=%-3s faults=%-4s %s%s" % (
            m, s.get("os", "?"), suite, verdict, s.get("steps", 0), s.get("crashes", 0),
            s.get("hangs", 0), s.get("relaunches", 0), s.get("faults", 0), fail,
            (" harness=" + "; ".join(harness)) if harness else "")
    rows[m] = {**s, "suite": suite, "verdict": verdict, "failure": fail}
    verdicts.append(verdict)
    print(line)
overall = "FAIL" if "FAIL" in verdicts else ("NO-VERDICT" if "NO-VERDICT" in verdicts else "PASS")
json.dump(rows, open(os.path.join(run, "matrix.json"), "w"), indent=2)
print("artifacts:", run)
print("MATRIX VERDICT", overall)
if results:
    # A new file only, never through a link: the run has the account HOME.
    fd = os.open(results, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as out, tarfile.open(fileobj=out, mode="w:gz") as tar:
        for name in sorted(os.listdir(run)):
            if name not in ("build.zip", "from.zip", "askpass.sh"):
                # Not results: the compiler module cache, the onboarding tools' binaries and its raw frames
                # (onboarding.mp4 has them; frames.txt stays).
                def keep(info):
                    parts = info.name.split("/")
                    if "module-cache" in parts or (len(parts) > 1 and parts[-2] == "onboarding-bin" and parts[-1] in ("vmeye", "onbagent")):
                        return None
                    return None if "frames" in parts[:-1] or (parts[-1] == "frames" and info.isdir()) else info
                tar.add(os.path.join(run, name), arcname=name, filter=keep)
    print("results:", results)
    # With --results the verdict is data, NO-VERDICT included: the results upload either way.
    sys.exit(0)
sys.exit({"PASS": 0, "FAIL": 1}.get(overall, 2))
PY
