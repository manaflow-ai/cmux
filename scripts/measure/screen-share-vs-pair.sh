#!/usr/bin/env bash
# screen-share-vs.py on a fleet Mac pair as one cmux-ci job, for a lane VM with no ssh path to the pair
# (since the 2026-11-22 control-plane cutover the broker's tailnet reaches only some minis, so `--via spool`
# cannot drive both Macs). The job runs on the shared Mac and drives the viewing Mac over the office LAN by ssh.
#
#   cmux-ci run --class exclusive --measurement --label measure --script scripts/measure/screen-share-vs-pair.sh \
#     --ref SHA --target-worker cmux20 --artifact artifacts/screen-share-vs-pair/report.tgz --timeout 3600 \
#     --arg=mode=run --arg=partner=cmux17 [--arg=loss=1] [--arg=profile=ultra] [--arg=source=screen] [--arg=fps-trials=3] [--arg=trials=10] \
#     [--arg=inputs=key,click,scroll] [--arg=samples=30] [--arg=host=nightly] [--arg=scene=churn] [--arg=stats-ms=100] [--arg=marker-log=1]
#
# mode=probe  prints this Mac's name and LAN address and whether `ssh -o BatchMode=yes` reaches the partner by
#             each name it tries (NAME, NAME.local, partner-ip=IP when given). Exit 0 when one does, 1 when none.
# mode=run    the probe, then the rd tools built at this commit (screen-stream-eval.sh tools-only=1), then
#             `screen-share-vs.py run --stacks cmux --local-mac THIS --via ssh` with this Mac as host and the
#             partner as viewer. loss=PCT (default 0: none) is --host-test-loss, the share of video and parity
#             datagrams the host drops after its loss meter counts them sent (no shaper, no sudo); the leg's
#             --link is `loss<PCT>` then, else `wired`. report.tgz holds run.jsonl (the --out file, which
#             cmuxterm-hq's screen_share_fast_receipt.py extract reads), run.log and probe.txt.
# profile=    standard|ultra is --encode-profile (default: none sent, the host runs standard); with
#             profile=ultra each leg's label gains `-ultra`, so a first p50 from any two reachable Macs
#             reads as not-the-wired-pair unless the pair is cmux20 -> cmux17.
# inputs=     the cmux leg's timed presses, one leg per kind (--cmux-input; default key): key,click,scroll,clipboard (clipboard: copy-paste round trips, cap clipboard.text)
#             times each through the host's injector, samples= presses per trial (default 30). run.jsonl
#             holds every leg's rows; the fps trials run with the first kind only.
# host=nightly  the shared Mac serves from the NIGHTLY's Screen Sharing helper (its
#             cmux NIGHTLY Helper.app, what the app's `cmux rd serve` runs) through --host-bin, not the
#             cmux-rd built at this commit: the copy the NIGHTLY stages at ~/Library/Application Support/
#             cmux-next/helper/com.cmuxterm.app.nightly.screen-sharing/ (the granted copy), else the one in
#             /Applications/cmux NIGHTLY.app/Contents/Library, else the newest DMG in the appcast; probe.txt
#             names the helper picked and its version.
#             Default host=commit.
# scene=      bars|text|noise|churn is --synthetic-scene for source=synthetic (default: none sent, bars);
# stats-ms=N  is --host-arg=--stats-every-ms=N, how often the host reports its target and sent rate (the
#             100 ms rows a time-to-rate read needs: at the default 1000 ms the first row lands at 1.0 s);
# marker-log=1 is --marker-log. With source=synthetic scene=churn stats-ms=100 marker-log=1 fps-trials=3 a pair
#             runs the args of the daily rate leg (leo-workspace screen_share_fast_nightly.py RATE_ARGS).
# peer-token=HEX (64 hex) runs the pair with no ssh between the Macs (fleet Macs hold no key to each other) as
#             the two halves of one `--pair KEY` job, as screen-stream-eval.sh stage-table= does: the viewing
#             Mac's step (role=viewer) serves `screen-share-vs.py peer-serve` on its LAN address, port 4181, and
#             this one drives it with --via peer, so it needs partner-ip= (the viewer's LAN address, or up to 4
#             comma-separated: the host tries each and keeps the first that answers):
#   cmux-ci run ... --label screen-eval-granted --pair KEY --target-worker HOST_MAC --pin-strict --arg=mode=run --arg=partner=VIEWER_MAC \
#     --arg=partner-ip=VIEWER_IP --arg=peer-token=$token [the run args]
#   cmux-ci run ... --label screen-eval-granted --pair KEY --target-worker VIEWER_MAC --pin-strict --arg=role=viewer --arg=peer-token=$token \
#     --artifact artifacts/screen-share-vs-pair/report.tgz
#             The viewer half ends at the host half's /done, or after hold-s= (default 3600) seconds.
#             --label screen-eval-granted on both halves: both run inside CmuxScreenEvalLauncher.app (host-ip=), and
#             the controller gives that label only to a Mac whose launcher is granted, so submit refuses a pin to an
#             ungranted one instead of the half failing later (2026-11-28: a host half on cmux21, launcher present but
#             ungranted, ended 10 min in with `SSVP tcp ...:22 errno=65 EHOSTUNREACH`). Grant one at its console with
#             cmuxterm-hq build-fleet/mini-ops/ops/screen-share-grant.sh (share_grant.py status reads it).
# host-ip=lan|tailnet  the address the viewer dials for the clock probe and the stream (--host-ip). lan (default)
#             is this Mac's en0/en1 address. tailnet is its 100.64.0.0/10 address. A launchd step's own sockets to
#             an office-LAN address get EHOSTUNREACH (`No route to host`) from macOS Local Network privacy, so both
#             LAN halves run inside CmuxScreenEvalLauncher.app (the rig here, peer-serve on the viewer), which
#             holds that grant once it is allowed at each Mac's console; the run checks it before any leg
#             (`localnet` in run.jsonl) and stops naming the Mac that lacks it. Two Macs on one LAN reach each
#             other directly inside WireGuard; the leg's --link is `wired-tailnet` then.
# queue-depth=N  (3..8) CMUX_RD_SCK_QUEUE_DEPTH=N on the host's serve: the ScreenCaptureKit surface pool depth
#             (cmux-rd-host mac/capture.rs; default none set: its own depth). The label gains `-qN`.
# max-refresh=1  CMUX_RD_MAC_MAX_REFRESH=1 on the host's serve: the captured display switches to its fastest
#             refresh at the current size for the serve process. The label gains `-maxhz`. Pair it with
#             max-fps=120 so the viewer asks for the rate. It brings vdisplay=120 with it unless vdisplay= is given,
#             so it runs on any fleet Mac (Leo, 2026-11-29: "just give it a virtual screen tho?"; "they all have
#             vvirtual screen capacbility"); vdisplay=0 keeps the real display (a 60 Hz panel stays at 60).
# vdisplay=HZ  (24..240; 0: none) the host half holds a HZ virtual display (scripts/ci/frame-pacing/vdisplay.m, the
#             private CGVirtualDisplay API) as the main display, 1920x1200, for the whole run, so the captured
#             main display composites at HZ on any fleet Mac, headless or a 60 Hz panel. Before any leg it checks
#             the helper's ready line: the virtual display is main and ticks within 15 % of HZ; otherwise the run
#             stops with exit 3 (`SSVP vdisplay FAIL`), never measuring the real display in its place. probe.txt
#             holds `SSVP vdisplay HZ ok ...`. The label gains `-vdHZ`.
# max-fps=N   the viewer's asked frame rate (--max-fps; default 60). The label gains `-fpsN` when not 60.
#             Each row records host_env; host=nightly runs the NIGHTLY's helper, which may not read either.
# vt-power-efficient=0|1  CMUX_RD_VT_POWER_EFFICIENT=0|1 on the host's serve: VideoToolbox's MaximizePowerEfficiency
#             hint off or on (cmux-encode videotoolbox.rs; unset: the shipping default). The label gains `-pw0`/`-pw1`.
# ultra-guard=on|off  CMUX_RD_VT_ULTRA_GUARD on the host's serve: ultra's frame-size guard (frame_guard.rs) on or off
#             (unset: the shipping default, on). The label gains `-guardon`/`-guardoff`.
# ultra-min-qp=N  CMUX_RD_VT_ULTRA_MIN_QP=N (1-51) on the host's serve: a fixed ultra QP floor. The label gains `-mqpN`.
# ultra-max-qp=N  CMUX_RD_VT_ULTRA_MAX_QP=N (1-51) on the host's serve: an ultra QP ceiling. The label gains `-xqpN`.
# ultra-speed=0|1  CMUX_RD_VT_ULTRA_SPEED on the host's serve: 0 builds the ultra session without speed over quality.
#             The label gains `-spd0`/`-spd1`.
# ultra-quality=Q  CMUX_RD_VT_ULTRA_QUALITY=Q (0, 1, 0.N or 1.0) on the host's serve: the ultra session's Quality hint.
#             The label gains `-qQ`.
# timing-log=1  keep the host's CMUX_RD_TIMING_LOG frame lines of every key attempt (idr_reason, target_kbps,
#             the frame's times) as host-timing.jsonl in report.tgz (screen-share-vs.py --keep-timing).
# partner=self  host and viewer both on this Mac over 127.0.0.1 (--via local): no ssh, no LAN, no second Mac; the
#             leg's --link is `loopback`. With the rate leg's args it reads the encoder and send path alone.
# mode=encode-ab  no viewer and no partner=: run cmux-tui/crates/cmux-rd-host/scripts/encode-gap-ab.sh on this Mac
#             (VideoToolbox encode back to back vs 150 ms key-press gaps, the power hint unset/0/1) and put its
#             encode-gap-ab.jsonl and log in report.tgz.
# app=nightly  (a peer-token= pair, both halves sent with `cmux-ci run --sign-in agent`) the presented leg through
#             the published NIGHTLY on both Macs: each half copies it into a side instance
#             (scripts/cmux-next/side-instance.sh, its own bundle id and data; the Mac's own apps are untouched), signs
#             the copy in with the step's agent session (cloud-mvp-nightly-readback.py prepare: the refresh token goes to
#             the copy's own token store, never argv, environment or logs), sets its Screen Sharing profile to profile=,
#             and launches it on the main display. The host half then passes --app-viewer (the viewer's copy) and
#             --app-host-app (its own), so Total ends at the frame the viewer's NIGHTLY presents in its Mac Screen
#             pane, and the host's NIGHTLY shares its display. The copies sit at /private/tmp/ssvp-side-<token hash>
#             on each Mac and go when the half ends. The Cloud backend follows the session's Stack project, as
#             cloud-move-latency.sh does (production: prod). app-build=N takes that NIGHTLY build (default: the newest
#             in the feed; the workflow reads it once for both halves). The label gains `-appnightly`.
#             Leo: "Ok well we can't be letting important rfds like that take breaks".
#   gh workflow run screen-share-ultra-presented.yml --ref feat-cmux-next -f host_worker=HOST -f viewer_worker=VIEWER
# Exit: 0 measured, 1 the run failed, 2 bad arguments, 3 the partner is unreachable or the tools did not build.
set -uo pipefail
# shellcheck source=scripts/measure/nightly-dmg-cache.sh
source "$(cd "$(dirname "$0")" && pwd)/nightly-dmg-cache.sh"
cd "$(git rev-parse --show-toplevel)"
mode="" partner="" partner_ip="" loss=0 profile= source=screen fps_trials=3 trials=10 inputs=key samples=30 host=commit role=host peer_token="" hold_s=3600 host_ip_kind=lan queue_depth="" max_refresh=0 max_fps=60 scene="" stats_ms="" marker_log=0 vt_power="" ultra_guard="" ultra_min_qp="" ultra_max_qp="" ultra_speed="" ultra_quality="" timing_log=0 vdisplay_hz="" suffix_vd="" app_mode="" app_build=""
for arg in "$@"; do
  case "$arg" in
    mode=probe|mode=run|mode=encode-ab) mode="${arg#mode=}" ;;
    partner=*) partner="${arg#partner=}" ;;
    partner-ip=*) partner_ip="${arg#partner-ip=}" ;;
    loss=*) loss="${arg#loss=}" ;;
    profile=standard|profile=ultra) profile="${arg#profile=}" ;;
    source=screen|source=synthetic) source="${arg#source=}" ;;
    fps-trials=*) fps_trials="${arg#fps-trials=}" ;;
    trials=*) trials="${arg#trials=}" ;;
    inputs=*) inputs="${arg#inputs=}" ;;
    samples=*) samples="${arg#samples=}" ;;
    host=commit|host=nightly) host="${arg#host=}" ;;
    role=host|role=viewer) role="${arg#role=}" ;;
    peer-token=*) peer_token="${arg#peer-token=}" ;;
    hold-s=*) hold_s="${arg#hold-s=}" ;;
    host-ip=lan|host-ip=tailnet) host_ip_kind="${arg#host-ip=}" ;;
    queue-depth=*) queue_depth="${arg#queue-depth=}" ;;
    max-refresh=0|max-refresh=1) max_refresh="${arg#max-refresh=}" ;;
    vdisplay=*) vdisplay_hz="${arg#vdisplay=}" ;;
    max-fps=*) max_fps="${arg#max-fps=}" ;;
    scene=bars|scene=text|scene=noise|scene=churn) scene="${arg#scene=}" ;;
    stats-ms=*) stats_ms="${arg#stats-ms=}" ;;
    marker-log=0|marker-log=1) marker_log="${arg#marker-log=}" ;;
    vt-power-efficient=0|vt-power-efficient=1) vt_power="${arg#vt-power-efficient=}" ;;
    ultra-guard=on|ultra-guard=off) ultra_guard="${arg#ultra-guard=}" ;;
    ultra-min-qp=[1-9]|ultra-min-qp=[1-4][0-9]|ultra-min-qp=5[01]) ultra_min_qp="${arg#ultra-min-qp=}" ;;
    ultra-max-qp=[1-9]|ultra-max-qp=[1-4][0-9]|ultra-max-qp=5[01]) ultra_max_qp="${arg#ultra-max-qp=}" ;;
    ultra-speed=0|ultra-speed=1) ultra_speed="${arg#ultra-speed=}" ;;
    ultra-quality=0|ultra-quality=1|ultra-quality=1.0|ultra-quality=0.[0-9]|ultra-quality=0.[0-9][0-9]) ultra_quality="${arg#ultra-quality=}" ;;
    timing-log=0|timing-log=1) timing_log="${arg#timing-log=}" ;;
    app=nightly) app_mode=nightly ;;
    app-build=*) app_build="${arg#app-build=}" ;;
    *) echo "screen-share-vs-pair.sh: unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ -z "$peer_token" || "$peer_token" =~ ^[0-9a-f]{64}$ ]] || { echo "peer-token= is 64 hex" >&2; exit 2; }
[[ "$hold_s" =~ ^[0-9]{1,5}$ ]] || { echo "hold-s= is seconds" >&2; exit 2; }
[[ -z "$queue_depth" || "$queue_depth" =~ ^[3-8]$ ]] || { echo "queue-depth= is 3 to 8" >&2; exit 2; }
[[ "$max_fps" =~ ^[0-9]{2,3}$ ]] || { echo "max-fps= is a frame rate" >&2; exit 2; }
[[ -z "$vdisplay_hz" && "$max_refresh" == 1 ]] && vdisplay_hz=120  # max-refresh needs a fast display: any fleet Mac makes one
[[ -z "$vdisplay_hz" || "$vdisplay_hz" == 0 || ( "$vdisplay_hz" =~ ^[0-9]{2,3}$ && "$vdisplay_hz" -ge 24 && "$vdisplay_hz" -le 240 ) ]] \
  || { echo "vdisplay= is a refresh rate in Hz, 24 to 240 (0: none)" >&2; exit 2; }
[[ "$vdisplay_hz" == 0 ]] && vdisplay_hz=""
[[ -z "$stats_ms" || "$stats_ms" =~ ^[0-9]{2,5}$ ]] || { echo "stats-ms= is milliseconds (10 to 99999)" >&2; exit 2; }
[[ -z "$scene" || "$source" == synthetic ]] || { echo "scene= needs source=synthetic" >&2; exit 2; }
[[ "$role" == host || -n "$peer_token" ]] || { echo "role=viewer needs peer-token=" >&2; exit 2; }
[[ -z "$app_build" || "$app_build" =~ ^[0-9]{1,20}$ ]] || { echo "app-build= is a NIGHTLY build number" >&2; exit 2; }
[[ -z "$app_mode" || -n "$peer_token" ]] || { echo "app=nightly runs on a --pair job (peer-token=)" >&2; exit 2; }
[[ -z "$app_mode" || -n "${CMUX_CI_SIGNIN_FILE:-}" ]] \
  || { echo "SSVP FAIL rig: app=nightly needs CMUX_CI_SIGNIN_FILE (send both halves with cmux-ci run --sign-in agent)"; exit 3; }
[[ "$role" == viewer ]] && mode=run partner=peer
[[ -n "$mode" ]] || { echo "screen-share-vs-pair.sh: mode=probe, mode=run or mode=encode-ab" >&2; exit 2; }
if [[ "$mode" == encode-ab ]]; then
  # The host encode A/B alone: no partner, no viewer, no rig.
  out=artifacts/screen-share-vs-pair
  work=$(mktemp -d "${TMPDIR:-/tmp}/ssvp.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  mkdir -p "$out"
  echo "SSVP encode-ab on $(hostname -s) at $(git rev-parse --short HEAD)"
  FAST_CHECKS_OUT="$work" bash cmux-tui/crates/cmux-rd-host/scripts/encode-gap-ab.sh 2>&1 | tee "$work/encode-gap-ab.log"
  ab=${PIPESTATUS[0]}
  tar -czf "$out/report.tgz" -C "$work" $(cd "$work" && ls encode-gap-ab.jsonl encode-gap-ab.log 2>/dev/null)
  exit "$ab"
fi
# A fleet worker name as cmux-ci lists it: some carry a .local suffix and capitals (2026-11-30: a clip half waited
# 90 min in the queue, then exited 2 here on one). The Mac answers `hostname -s` without the suffix, so matches use
# partner_short, and the ssh tries add .local only to a name without it.
[[ "$partner" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || { echo "screen-share-vs-pair.sh: partner= is a fleet Mac name" >&2; exit 2; }
partner_short=${partner%.local}
# partner-ip=A[,B...]: the viewer's LAN addresses, at most 4. A Mac can hold several on one LAN, and the viewer
# half serves on only one of them (en0's or en1's), so the host tries each and keeps the first that answers
# (2026-12-12: the workflow sent the first of a viewer's two addresses while peer-serve bound the other, and the
# host dialed "Connection refused" until it gave up). partner_ip is the first until one answers, then that one.
partner_ips=()
if [[ -n "$partner_ip" ]]; then
  rest="$partner_ip,"
  while [[ -n "$rest" ]]; do partner_ips+=("${rest%%,*}"); rest="${rest#*,}"; done
  [[ "${#partner_ips[@]}" -le 4 && "$partner_ip" != *, ]] || { echo "partner-ip= is 1 to 4 comma-separated IPv4 addresses" >&2; exit 2; }
  for ip in ${partner_ips[@]+"${partner_ips[@]}"}; do
    [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { echo "partner-ip= is 1 to 4 comma-separated IPv4 addresses" >&2; exit 2; }
  done
  partner_ip="${partner_ips[0]}"
fi
[[ "$loss" =~ ^[0-9]{1,2}([.][0-9]{1,3})?$ ]] || { echo "loss= is a percentage below 100" >&2; exit 2; }
[[ "$fps_trials" =~ ^[0-9]{1,2}$ && "$trials" =~ ^[0-9]{1,3}$ && "$samples" =~ ^[0-9]{1,3}$ ]] \
  || { echo "fps-trials=, trials= and samples= are counts" >&2; exit 2; }
[[ "$inputs" =~ ^(key|click|scroll|clipboard)(,(key|click|scroll|clipboard))*$ ]] || { echo "inputs= lists key, click, scroll and clipboard" >&2; exit 2; }
# The synthetic sources exist only in bench builds (cmux-rd-host lib.rs: "macOS bench builds"); the NIGHTLY's
# helper is a release build, so its `serve --source synthetic-still` prints no key, every trial sends the viewer
# `peer_key: null` and fails "answer line: invalid type: null", and the run ends with no sample at all.
[[ "$role" == viewer || "$host" != nightly || "$source" != synthetic ]] \
  || { echo "screen-share-vs-pair.sh: host=nightly needs source=screen (the NIGHTLY's helper has no synthetic source; host=commit runs synthetic)" >&2; exit 2; }

out=artifacts/screen-share-vs-pair
work=$(mktemp -d "${TMPDIR:-/tmp}/ssvp.XXXXXX")
# viewer_done: the host half's /done to the viewer half, once. On every exit after the viewer answered: an early
# exit 3 (no LAN address, the tools build, the NIGHTLY helper, the rig) left the viewer Mac serving its whole hold-s=.
viewer_url=""
viewer_done() {
  [[ -n "$viewer_url" ]] || return 0
  python3 -I -c 'import sys, urllib.request
urllib.request.urlopen(urllib.request.Request(sys.argv[1] + "/done", data=b"{}", method="POST",
    headers={"X-Eval-Token": open(sys.argv[2]).read().strip()}), timeout=10).close()' "$viewer_url" "$work/peer-token" || true
  viewer_url=""
}
# rig_quit: the launcher's rig (and its peer relay) ends with this step, on every exit.
rig_pid="" rig_root=""
rig_quit() {
  [[ -n "$rig_pid" ]] || return 0
  python3 -I "$vs" rig-call --root "$rig_root" '{"cmd": "quit"}' >/dev/null 2>&1
  for _ in $(seq 1 50); do kill -0 "$rig_pid" 2>/dev/null || break; sleep 0.2; done
  kill "$rig_pid" 2>/dev/null; wait "$rig_pid" 2>/dev/null
  rig_pid=""
}
# vd_stop: the virtual display helper this step started (by its PID); its display goes away when it exits.
vd_pid=""
vd_stop() {
  [[ -n "$vd_pid" ]] || return 0
  kill "$vd_pid" 2>/dev/null; wait "$vd_pid" 2>/dev/null
  vd_pid=""
}
# app=nightly: this half's NIGHTLY side copy (side_up makes, signs in and launches it; side_down stops and removes it).
# The one absolute root both halves of a --pair job agree on, named from this run's secret peer token (so no other
# account can guess it first): the rig's root, and with -side the NIGHTLY copies' root.
token_root=""
[[ -n "$peer_token" ]] && token_root="/tmp/ssvp-rd-$(printf '%s' "$peer_token" | shasum -a 256 | cut -c1-12)"
side_sh=scripts/cmux-next/side-instance.sh side_root="" side_name="" side_app=""
if [[ -n "$app_mode" ]]; then
  # Named from the token, as rig_root is, so the host half knows the viewer's copy path; space-free and short
  # enough for the copy's control socket. Each Mac has its own.
  side_root="/private$token_root-side"
  export CMUX_SIDE_ROOT="$side_root"
  # The copy can only use a session of its backend's Stack project (cloud-move-latency.sh).
  case "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("project",""))' "$CMUX_CI_SIGNIN_FILE" 2>/dev/null)" in
    454ecd03-1db2-4050-845e-4ce5b0cd9895) export CMUX_NEXT_CLOUD_BACKEND=staging ;;
    9790718f-14cd-4f7e-824d-eaf527a82b82) export CMUX_NEXT_CLOUD_BACKEND=prod ;;
    *) unset CMUX_NEXT_CLOUD_BACKEND ;;
  esac
fi
side_down() {
  [[ -n "$side_name" ]] || return 0
  [[ -n "$side_app" ]] && python3 scripts/measure/cloud-mvp-nightly-readback.py keychain-end --app "$side_app" \
    --config "$side_root/$side_name/config" --out "$work" >/dev/null 2>&1
  "$side_sh" stop "$side_name" >/dev/null 2>&1 || true
  "$side_sh" remove "$side_name" >/dev/null 2>&1 || true
  side_name=""
}
# side_up host|viewer: the NIGHTLY copied, signed in, its profile set and launched; sets side_app. Fails naming why.
side_up() {
  local who="$1" dmg mnt="$work/mnt-app" out="$work/side-$1"
  mkdir -p "$side_root" "$out" "$work/nightly-app" && chmod 700 "$side_root"
  if [[ -n "$app_build" ]]; then
    dmg="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$app_build.dmg"
  else
    dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
      | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
  fi
  [[ "$dmg" == https://* ]] || { echo "SSVP app FAIL rig: no NIGHTLY DMG in the feed"; return 1; }
  mkdir -p "$mnt"
  curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$work/app.dmg" "$dmg" \
    && hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/app.dmg" >/dev/null \
    && ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/nightly-app/cmux NIGHTLY.app"
  local got=$?
  measure_detach_dmg "$mnt"
  [[ "$got" == 0 ]] || { echo "SSVP app FAIL rig: could not copy the NIGHTLY out of $dmg"; return 1; }
  side_name="ssvp-$who"
  "$side_sh" make "$side_name" --from "$work/nightly-app/cmux NIGHTLY.app" --label "cmux ssvp $who" --neutral-shell \
    >>"$work/side.log" 2>&1 || { echo "SSVP app FAIL rig: side-instance make: $(tail -3 "$work/side.log" | tr '\n' ' ')"; return 1; }
  side_app="$("$side_sh" path "$side_name")"
  python3 scripts/measure/cloud-mvp-nightly-readback.py prepare --app "$side_app" --config "$side_root/$side_name/config" \
    --out "$out" 2>&1 | sed 's/^CMR /SSVP app /'
  [[ "${PIPESTATUS[0]}" == 0 && -s "$out/token-store-path" ]] || { echo "SSVP app FAIL rig: the $who copy was not signed in"; return 1; }
  side_store="$(cat "$out/token-store-path")"; rm -f "$out/token-store-path"
  # remote.screenSharingProfile is a user-only setting: the copy's own cmux-next.json carries it (as
  # screen-share-vs.py app launch writes it for an app it starts).
  python3 -I - "$side_root/$side_name/config/cmux-next.json" "$profile" <<'PY' || { echo "SSVP app FAIL rig: the profile setting"; return 1; }
import json, os, sys
path, profile = sys.argv[1], {"standard": "balanced", "ultra": "ultra"}.get(sys.argv[2])
root = json.load(open(path)) if os.path.isfile(path) and open(path).read().strip() else {}
if profile:
    root.setdefault("remote", {})["screenSharingProfile"] = profile
json.dump(root, open(path, "w"), indent=2)
PY
  side_launch || return 1
  echo "SSVP app $who NIGHTLY $(plutil -extract CFBundleVersion raw -o - "$side_app/Contents/Info.plist" 2>/dev/null) \
backend=${CMUX_NEXT_CLOUD_BACKEND:-default} profile=${profile:-none} at $side_app"
  side_hub "$who"
}
side_launch() {
  local env=(--env CMUX_NEXT_SOCKET_MODE=automation --env CMUX_NEXT_TEST_WINDOW_FRAME=0,0,1500,950)
  [[ -n "${CMUX_NEXT_CLOUD_BACKEND:-}" ]] && env+=(--env "CMUX_NEXT_CLOUD_BACKEND=$CMUX_NEXT_CLOUD_BACKEND")
  # --shown: on the real main display; the presented leg refuses a window off the primary display.
  "$side_sh" launch "$side_name" --shown "${env[@]}" -- --skip-onboarding >>"$work/side.log" 2>&1 \
    || { echo "SSVP app FAIL rig: side-instance launch: $(tail -3 "$work/side.log" | tr '\n' ' ')"; return 1; }
}
# side_hub host|viewer: one line with the copy's device hub readiness, polled up to 60 s for it to run with this
# device registered; a hub that is not up also reads the app's auth.status and whether the copy traded the staged
# session for an access token (scripts/measure/ssvp-side-hub.py). The presented leg needs the hub on both copies.
# A copy that comes up signed out with the staged refresh token still untraded (`auth_signed_in=false
# store="refresh token only"`) had its launch restore fail transiently, and a NIGHTLY before the auth runtime's
# signed-out restore retry never tries again (run 49129835298: one half each time, at random): it is relaunched,
# twice at most, so its launch restore runs again with the same untouched session.
side_store=""
side_hub() {
  local row tries=0
  while true; do
    row="$(python3 -I scripts/measure/ssvp-side-hub.py "$vs" "$side_app" --store "$side_store" --wait-s 60)"
    echo "SSVP app $1 hub $row"
    [[ "$row" == "NOT READY "* && "$row" == *"auth_signed_in=false"* && "$row" == *'store="refresh token only"'* ]] \
      && (( tries < 2 )) || return 0
    tries=$((tries + 1))
    echo "SSVP app $1 relaunch $tries of 2: signed out with the staged session untraded"
    "$side_sh" stop "$side_name" >>"$work/side.log" 2>&1 || true
    side_launch || return 0
  done
}
trap 'viewer_done; rig_quit; vd_stop; side_down; [[ -n "$rig_root" ]] && rm -rf "$rig_root"; [[ -n "$side_root" ]] && rm -rf "$side_root"; rm -rf "$work"' EXIT
mkdir -p "$out"
self=$(hostname -s)
self_ip=$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null)
pack() { tar -czf "$out/report.tgz" -C "$work" $(cd "$work" && ls run.jsonl run.log probe.txt rig.log host-timing.jsonl side.log 2>/dev/null); }

{
  echo "SSVP self $self ip=${self_ip:-?} user=$(id -un)"
  echo "SSVP keys $(ls ~/.ssh 2>/dev/null | grep -v -E '^known_hosts' | tr '\n' ' ')"
  # The main display's mode and every refresh rate it offers at that pixel size: a 60 Hz-only display
  # floors the key-to-frame time near 40 ms (capture plus present wait a refresh each), and max-refresh=1
  # can only raise to a rate listed here. `offered=60` on the host means a faster display, not a flag.
  echo "SSVP display $(perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 120 xcrun swift - 2>&1 <<'SWIFT' | tail -1
import CoreGraphics
import Foundation
let id = CGMainDisplayID()
let opts = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
guard let cur = CGDisplayCopyDisplayMode(id) else { print("none"); exit(0) }
let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
let hz = Set(modes.filter { $0.pixelWidth == cur.pixelWidth && $0.pixelHeight == cur.pixelHeight }
  .map { Int($0.refreshRate.rounded()) }).sorted()
print("\(cur.pixelWidth)x\(cur.pixelHeight)@\(Int(cur.refreshRate.rounded()))Hz offered=\(hz.map(String.init).joined(separator: ","))")
SWIFT
)"
} | tee "$work/probe.txt"
vs=cmux-tui/crates/cmux-rd-host/scripts/screen-share-vs.py
# tcp_check ADDR PORT: one TCP connect from this step, printed as `ok` or the errno and its name.
tcp_check() {
  python3 -I -c 'import errno, socket, sys
try:
    socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=5).close(); print("ok")
except OSError as e:
    print("errno=%s %s %s" % (e.errno, errno.errorcode.get(e.errno or 0, "?"), e.strerror or type(e).__name__))' "$1" "$2"
}
peer_port=4181
if [[ -n "$peer_token" ]]; then
  printf '%s\n' "$peer_token" >"$work/peer-token"; chmod 600 "$work/peer-token"
  # Each cmux-ci step has its own HOME, so the two halves share no home-relative --root: both use one
  # absolute path, named from the token so both halves agree on it, and each removes it when done.
  rig_root="$token_root"
elif [[ "$partner" == self ]]; then
  # partner=self: host and viewer share this step's HOME, which on a fleet worker sits under
  # "/Library/Application Support/...": the home-relative default root had a space, and every unquoted
  # `python3 ROOT/screen-share-vs.py clock-serve` died at its argv (2026-12-09: "clock-serve
  # did not start: None" three times). A fresh space-free root instead, removed on exit like the peer one.
  rig_root=$(mktemp -d /tmp/ssvp-rd.XXXXXX)
fi
# The rig root screen-share-vs.py uses on both Macs. Over peer-serve the two steps run in different homes (a
# worker's step home, the bench account's), so its home-relative default fails "different homes". Absolute, the
# same on both Macs, per run by the secret token (no other account can claim it first), space-free. One root only:
# the source=screen rig listens under $rig_root, and a second --root on the leg (last flag wins) sent every rig
# ping elsewhere, so the leg failed "the rig is not running" right after `SSVP rig up=1`.
root_args=()
[[ -n "$rig_root" ]] && root_args=(--root "$rig_root")
if [[ "$role" == viewer ]]; then
  [[ -n "$self_ip" ]] || { echo "SSVP no LAN address on $self" | tee -a "$work/probe.txt"; pack; exit 3; }
  # app=nightly: the viewing NIGHTLY copy is up and signed in before the host half dials, which opens its pane.
  if [[ -n "$app_mode" ]]; then
    side_up viewer >"$work/side-up.log" 2>&1; up=$?  # not in a pipe: side_down needs side_name here
    tee -a "$work/probe.txt" <"$work/side-up.log"
    [[ "$up" == 0 ]] || { pack; exit 3; }
  fi
  echo "SSVP viewer serving $self_ip:$peer_port for ${hold_s} s" | tee -a "$work/probe.txt"
  # What decides whether the host half's dial lands: this Mac's Application Firewall (read only) and a
  # connect to its own LAN address once the server listens (a refused self-connect is a bind problem).
  fw=/usr/libexec/ApplicationFirewall/socketfilterfw
  [[ -x "$fw" ]] && echo "SSVP firewall $("$fw" --getglobalstate --getblockall --getstealthmode 2>&1 | tr -s ' \n' ' ')" \
    | tee -a "$work/probe.txt"
  (sleep 3; echo "SSVP self-connect $self_ip:$peer_port $(tcp_check "$self_ip" "$peer_port")" \
    | tee -a "$work/probe.txt") &
  # Inside CmuxScreenEvalLauncher.app (screen-stream-eval.sh peer-serve=): the bench peer-serve starts sends
  # the stream's UDP to the shared Mac's LAN address, which macOS Local Network privacy refuses this step's
  # own processes (`sends refused: No route to host (os error 65)`); the app holds that grant.
  bash scripts/measure/screen-stream-eval.sh "peer-serve=$self_ip" "peer-port=$peer_port" "peer-hold=$hold_s" \
    "peer-token-file=$work/peer-token" 2>&1 | tee "$work/run.log"
  rc=${PIPESTATUS[0]}
  [[ -n "$rig_root" ]] && rm -rf "$rig_root"
  pack; exit "$rc"
fi
# vdisplay=HZ: before the rig and the host start, so the serve's main display is the virtual one from its first frame.
if [[ "$role" == host && "$mode" == run && -n "$vdisplay_hz" ]]; then
  vd="$work/vdisplay"
  mkdir -p "$vd/VDisplay.app/Contents/MacOS"
  vd_line="error: the virtual display helper did not compile"
  if xcrun clang -fobjc-arc -O2 -Wno-deprecated-declarations -framework AppKit -framework CoreVideo \
      scripts/ci/frame-pacing/vdisplay.m -o "$vd/VDisplay.app/Contents/MacOS/VDisplay" 2>"$vd/clang.err"; then
    cp scripts/ci/frame-pacing/VDisplay-Info.plist "$vd/VDisplay.app/Contents/Info.plist"
    codesign -s - --force "$vd/VDisplay.app" 2>/dev/null
    "$vd/VDisplay.app/Contents/MacOS/VDisplay" "$vdisplay_hz" "$((hold_s + 600))" main 1920x1200 >"$vd/out" 2>"$vd/err" &
    vd_pid=$!
    for _ in $(seq 1 20); do  # the helper's own ready line, within 20 s
      grep -q '^ready\|^error' "$vd/out" 2>/dev/null && break
      kill -0 "$vd_pid" 2>/dev/null || break
      sleep 1
    done
    vd_line="$(grep -m1 '^ready\|^error' "$vd/out" 2>/dev/null || echo "error: the virtual display never reported ($(head -c 300 "$vd/err" 2>/dev/null))")"
  else
    vd_line="$vd_line: $(head -c 300 "$vd/clang.err")"
  fi
  # `ready DISPLAY_ID P50_MS main=MAIN_ID ...`: the main display, ticking within 15 % of the asked rate.
  if python3 -I -c 'import re, sys
m = re.match(r"ready (\d+) ([\d.]+) main=(\d+)", sys.argv[1])
period = 1000 / float(sys.argv[2])
sys.exit(0 if m and m.group(1) == m.group(3) and abs(float(m.group(2)) - period) <= 0.15 * period else 1)' "$vd_line" "$vdisplay_hz"; then
    echo "SSVP vdisplay $vdisplay_hz ok $vd_line" | tee -a "$work/probe.txt"
    suffix_vd="-vd$vdisplay_hz"
  else
    echo "SSVP vdisplay FAIL no $vdisplay_hz Hz main display ($vd_line); not measuring the real display in its place" | tee -a "$work/probe.txt"
    vd_stop; pack; exit 3
  fi
fi
target=""
[[ -n "$peer_token" ]] && [[ -z "$partner_ip" ]] && { echo "peer-token= needs partner-ip=" >&2; exit 2; }
via_args=(--via ssh)
# partner=self: host and viewer on this Mac over 127.0.0.1 (--via local), no ssh, no LAN: what the encoder and the
# send path give with no network between them, beside a pair's run of the same args.
[[ "$partner" == self ]] && target="$self" via_args=(--via local)
if [[ -n "$peer_token" && "$source" == screen ]]; then
  # source=screen: the rig (it starts the host and posts the input) runs in the launcher app's grants, which a
  # step's own processes lack (screen-stream-eval.sh rig=); the legs reach it at --root. It starts before the
  # viewer is dialed: its peer_relay child makes that dial, below.
  mkdir -p "$rig_root" && chmod 700 "$rig_root"
  bash scripts/measure/screen-stream-eval.sh "rig=$rig_root" >"$work/rig.log" 2>&1 &
  rig_pid=$!
  up=0
  for _ in $(seq 1 600); do  # up to 2 min: the first run on a Mac installs the launcher
    python3 -I "$vs" rig-call --root "$rig_root" '{"cmd": "ping"}' 2>/dev/null | grep -q '"ok": *true' && { up=1; break; }
    kill -0 "$rig_pid" 2>/dev/null || break
    sleep 0.2
  done
  echo "SSVP rig up=$up $(grep -m1 SCREEN-STREAM-EVAL-RIG "$work/rig.log")" | tee -a "$work/probe.txt"
  if [[ "$up" != 1 ]]; then
    tail -20 "$work/rig.log" | tee -a "$work/probe.txt"
    pack; exit 3
  fi
fi
if [[ -n "$peer_token" ]]; then
  # The viewer half starts with its step: wait for its server up to CMUX_SSVP_PEER_WAIT_S (default 600 s, matching peer-serve's first-contact bound).
  # partner-ip= may name several of the viewer's addresses; every round tries each, and the first that answers
  # with the viewer's hostname is partner_ip from here on (--peer-lan-ip, viewer_ip).
  # The step's own sockets to the LAN get EHOSTUNREACH where macOS Local Network privacy denies this step's
  # python (2026-11-29: the host half "SSVP peer ... [Errno 65] No route to host" while its viewer served, and
  # the same host's launcher-held rig reached the LAN). With the rig up, every /run and /done goes through its
  # peer_relay child on 127.0.0.1, which dials the viewer with the launcher's Local Network grant. The rig holds
  # one relay at a time, so with several candidates each try points it at that candidate first.
  relay_to="" url="" got="" relay_localnet=""
  peer_relay_for() {  # $1 the viewer's peer-serve URL: point the rig's relay at it; sets url, or returns 1
    if [[ "$relay_to" == "$1" ]]; then return 0; fi
    relay=$(python3 -I "$vs" rig-call --root "$rig_root" "{\"cmd\": \"peer_relay\", \"to\": \"$1\"}" 2>&1)
    echo "SSVP relay $1 ${relay:0:300}" >>"$work/probe.txt"
    relay_port=$(printf '%s' "$relay" | python3 -I -c 'import json, sys; r = json.load(sys.stdin); print(r["port"] if r.get("ok") else "")' 2>/dev/null)
    relay_localnet=$(printf '%s' "$relay" | python3 -I -c 'import json, sys; r = json.load(sys.stdin); ln = r.get("localnet") or {}; print(ln.get("localnet", "") if isinstance(ln, dict) else "")' 2>/dev/null)
    if [[ "$relay_localnet" == "denied" ]]; then
      echo "SSVP localnet denied on $self (via $1): ${relay:0:300}" | tee -a "$work/probe.txt"
    fi
    relay_to=""
    [[ "$relay_port" =~ ^[0-9]+$ ]] || return 1
    relay_to="$1" url="http://127.0.0.1:$relay_port"
  }
  peer_try() {  # $1 URL: the last line of one POST /run hostname -s (the hostname, or the try's error)
    python3 -I - "$1" "$work/peer-token" <<'PY' 2>&1 | tail -1
import json, sys, urllib.error, urllib.request
token = open(sys.argv[2]).read().strip()
req = urllib.request.Request(sys.argv[1] + "/run", method="POST", headers={"X-Eval-Token": token},
                             data=json.dumps({"cmd": "hostname -s", "timeout": 10}).encode())
try:
    res = json.loads(urllib.request.urlopen(req, timeout=45).read())
except urllib.error.HTTPError as e:  # the relay's 502 carries the dial's own error
    sys.exit("HTTP %s %s" % (e.code, e.read().decode(errors="replace")[-300:]))
print(res["out"].strip() if res.get("rc") == 0 else "rc=%s" % res.get("rc"))
PY
  }
  # Each try's last line names its error (`URLError ... [Errno 65] No route to host` is macOS Local Network
  # privacy refusing this step the LAN; a refused or timed-out connect is a viewer not up yet, or an address
  # of the viewer's that its peer-serve does not listen on).
  for ip in ${partner_ips[@]+"${partner_ips[@]}"}; do
    echo "SSVP tcp $ip:22 $(tcp_check "$ip" 22) (this step's own socket)" | tee -a "$work/probe.txt"
    echo "SSVP route $ip $(route -n get "$ip" 2>&1 | awk '/gateway|interface/ {printf "%s ", $0}' | tr -s ' ')" \
      | tee -a "$work/probe.txt"
  done
  # Match peer-serve's 600 s first-contact timeout (CMUX_PEER_FIRST_CONTACT_S) instead of burning 30 min
  # dialing a viewer that already exited 3 while this half sat queued; enforce a wall-clock SECONDS deadline
  # so slow 45 s connect timeouts cannot stretch the wait past peer_wait_s.
  peer_wait_s="${CMUX_SSVP_PEER_WAIT_S:-600}"
  [[ "$peer_wait_s" =~ ^[1-9][0-9]*$ ]] || peer_wait_s=600
  peer_deadline=$((SECONDS + peer_wait_s))
  unreach=0 found="" last_got=()
  while true; do
    round_unreach=1 relayed=0
    for i in "${!partner_ips[@]}"; do
      ip="${partner_ips[$i]}"
      direct="http://$ip:$peer_port"
      if [[ -n "$rig_pid" ]]; then
        if ! peer_relay_for "$direct"; then last_got[$i]="no peer relay from the rig"; round_unreach=0; continue; fi
        relayed=1
      else
        url="$direct"
      fi
      got=$(peer_try "$url")
      last_got[$i]="$got"
      if [[ "$got" == "$partner_short"* ]]; then found="$ip"; break 2; fi
      # Direct urllib prints "[Errno 65] No route to host"; peer-relay 502 may carry repr(e) "OSError(65, ...)" or "No route to host".
      [[ "$got" == *"Errno 65"* || "$got" == *"OSError(65,"* || "$got" == *"No route to host"* ]] || round_unreach=0
    done
    if [[ -n "$rig_pid" && "$relayed" == 0 ]]; then
      echo "SSVP no peer relay from the rig" | tee -a "$work/probe.txt"; pack; exit 3
    fi
    # EHOSTUNREACH a minute running on every candidate is not a viewer still queued: the dial itself is refused.
    # If the rig's own localnet probe already reported macOS Local Network denial, bail after 2 rounds (~10s).
    if [[ "$round_unreach" == 1 ]]; then unreach=$((unreach + 1)); else unreach=0; fi
    unreach_limit=12
    [[ "$relay_localnet" == "denied" ]] && unreach_limit=2
    [[ "$unreach" -ge "$unreach_limit" ]] && break
    (( SECONDS >= peer_deadline )) && break
    sleep 5
  done
  for i in "${!partner_ips[@]}"; do
    last="${last_got[$i]:-(not tried)}"
    echo "SSVP peer http://${partner_ips[$i]}:$peer_port out=${last:0:300}" | tee -a "$work/probe.txt"
  done
  if [[ -n "$found" ]]; then
    partner_ip="$found"
    echo "SSVP peer answered on $partner_ip via $url" | tee -a "$work/probe.txt"
    target="$partner" viewer_url="$url" \
      via_args=(--via peer --peer-url "$url" --peer-token-file "$work/peer-token" --peer-lan-ip "$partner_ip")
  fi
fi
[[ -n "$peer_token" || "$partner" == self ]] || for t in "$partner_short" "$partner_short.local" ${partner_ips[@]+"${partner_ips[@]}"}; do
  got=$(ssh -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new "$t" 'hostname -s' 2>&1 | tail -1)
  rc=$?
  echo "SSVP ssh $t rc=$rc out=${got:0:160}" | tee -a "$work/probe.txt"
  [[ -z "$target" && "$got" == "$partner_short"* ]] && target="$t"
done
if [[ -z "$target" ]]; then
  echo "SSVP unreachable: no ssh route from $self to $partner" | tee -a "$work/probe.txt"
  pack; exit 3
fi
[[ "$mode" == probe ]] && { pack; exit 0; }

viewer_ip="$partner_ip"
[[ "$partner" == self ]] && viewer_ip=127.0.0.1
[[ -n "$peer_token" || "$partner" == self ]] || viewer_ip=$(ssh -o BatchMode=yes "$target" 'ipconfig getifaddr en0 || ipconfig getifaddr en1' 2>/dev/null | tail -1)
echo "SSVP pair host $self ${self_ip:-?} -> viewer $target ${viewer_ip:-?}" | tee -a "$work/probe.txt"
# partner=self dials 127.0.0.1 and needs no LAN address (a Mac with none exited 3 here: 2026-12-09).
[[ -n "$self_ip" || "$partner" == self ]] || { echo "SSVP no LAN address on $self" | tee -a "$work/probe.txt"; pack; exit 3; }
dial_ip="$self_ip"
[[ "$partner" == self ]] && dial_ip=127.0.0.1
if [[ "$host_ip_kind" == tailnet ]]; then
  # This Mac's tailnet address, from its interfaces (no tailscale CLI needed): the first inet in 100.64.0.0/10.
  dial_ip=$(ifconfig 2>/dev/null | awk '$1 == "inet" && $2 ~ /^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\./ {print $2; exit}')
  [[ -n "$dial_ip" ]] || { echo "SSVP host-ip=tailnet: no 100.64.0.0/10 address on $self" | tee -a "$work/probe.txt"; pack; exit 3; }
  echo "SSVP host-ip tailnet $dial_ip (the viewer dials it; LAN $self_ip)" | tee -a "$work/probe.txt"
fi

echo "SSVP building the rd tools at $(git rev-parse --short HEAD)"
scripts/measure/screen-stream-eval.sh tools-only=1 >"$work/tools.log" 2>&1 \
  && tar -xzf artifacts/screen-stream-eval/tools.tar.gz -C "$work" \
  || { tail -40 "$work/tools.log"; cp "$work/tools.log" "$work/run.log"; pack; exit 3; }

host_args=()
if [[ "$host" == nightly ]]; then
  # The granted copy first: the NIGHTLY runs its helper from a copy outside the app, at
  # ~/Library/Application Support/cmux-next/helper/<helper bundle id>/<its name>.app (SignedHelperStaging.swift
  # screenSharing, cmux_signed_bundle::helper_folder), and macOS keeps Screen Recording per executable path, so
  # that copy holds the grants. Then the installed app's own Contents/Library copy, then the newest DMG.
  # The step's HOME may not be the login user's (chat-probe.sh), so both homes are tried.
  real_home="$(/usr/bin/dscl . -read "/Users/$(/usr/bin/id -un)" NFSHomeDirectory 2>/dev/null | /usr/bin/awk '{print $2}')"
  staged_rel="Library/Application Support/cmux-next/helper/com.cmuxterm.app.nightly.screen-sharing/cmux NIGHTLY Helper.app"
  # The helper's executable, named by its Info.plist (CFBundleExecutable); fails when it is not there.
  helper_exe() {
    local exe; exe="$(plutil -extract CFBundleExecutable raw -o - "$1/Contents/Info.plist" 2>/dev/null)"
    [[ -n "$exe" && "$exe" != */* && -x "$1/Contents/MacOS/$exe" ]] && printf '%s\n' "$1/Contents/MacOS/$exe"
  }
  app="/Applications/cmux NIGHTLY.app" dmg="installed" helper="" helper_app=""
  candidates=("$HOME/$staged_rel")
  [[ -n "$real_home" && "$real_home" != "$HOME" ]] && candidates+=("$real_home/$staged_rel")
  candidates+=("$app/Contents/Library/cmux NIGHTLY Helper.app")
  for c in "${candidates[@]}"; do
    helper="$(helper_exe "$c")" && { helper_app="$c"; break; }
  done
  [[ -n "$helper_app" && "$helper_app" != "$app"/* ]] && dmg="staged"
  if [[ -z "$helper_app" ]]; then
    echo "SSVP no Screen Sharing helper at ${candidates[*]}; trying the newest DMG" | tee -a "$work/probe.txt"
    dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
      | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
    [[ "$dmg" == https://* ]] || { echo "SSVP no NIGHTLY installed and no DMG in the feed" | tee -a "$work/probe.txt"; pack; exit 3; }
    mnt="$work/mnt" app="$work/app/cmux NIGHTLY.app"; mkdir -p "$mnt" "$work/app"
    measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" "cmux-measure/1" "SSVP" \
      && hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null \
      && ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$app"
    measure_detach_dmg "$mnt"
    helper_app="$app/Contents/Library/cmux NIGHTLY Helper.app"
    helper="$(helper_exe "$helper_app")" \
      || { echo "SSVP no Screen Sharing helper in $app ($dmg)" | tee -a "$work/probe.txt"; pack; exit 3; }
  fi
  version="$(plutil -extract CFBundleVersion raw -o - "$app/Contents/Info.plist" 2>/dev/null)"
  helper_version="$(plutil -extract CFBundleVersion raw -o - "$helper_app/Contents/Info.plist" 2>/dev/null)"
  printf '#!/bin/sh\nexec %q "$@"\n' "$helper" >"$work/nightly-host"; chmod +x "$work/nightly-host"
  host_args=(--host-bin "$work/nightly-host")
  echo "SSVP host NIGHTLY ${version:-?} $dmg helper=$helper helper_version=${helper_version:-?}" | tee -a "$work/probe.txt"
fi

app_args=()
if [[ -n "$app_mode" ]]; then
  # Not in a pipe: side_up sets side_name and side_app here, for the leg and side_down.
  side_up host >"$work/side-up.log" 2>&1; up=$?
  tee -a "$work/probe.txt" <"$work/side-up.log"
  [[ "$up" == 0 ]] || { pack; exit 3; }
  # The host copy's bundled `cmux` (the presented leg starts the rig in it) dials the copy's own socket.
  eval "$("$side_sh" cli-env "$side_name")" || { echo "SSVP app FAIL rig: cli-env" | tee -a "$work/probe.txt"; pack; exit 3; }
  app_args=(--app-viewer "$side_root/ssvp-viewer/cmux ssvp viewer.app" --app-host-app "$side_app")
fi
link=wired loss_args=() profile_args=() suffix=
[[ "$host_ip_kind" == tailnet ]] && link=wired-tailnet
[[ "$partner" == self ]] && link=loopback
[[ -n "$profile" ]] && { profile_args=(--encode-profile "$profile"); suffix="-$profile"; }
env_args=() rate_args=()
[[ -n "$scene" ]] && rate_args+=(--synthetic-scene "$scene")
[[ -n "$stats_ms" ]] && rate_args+=("--host-arg=--stats-every-ms=$stats_ms")
[[ "$marker_log" == 1 ]] && rate_args+=(--marker-log)
[[ -n "$queue_depth" ]] && { env_args+=(--host-env "CMUX_RD_SCK_QUEUE_DEPTH=$queue_depth"); suffix+="-q$queue_depth"; }
[[ "$max_refresh" == 1 ]] && { env_args+=(--host-env CMUX_RD_MAC_MAX_REFRESH=1); suffix+="-maxhz"; }
suffix+="$suffix_vd"
[[ -n "$vt_power" ]] && { env_args+=(--host-env "CMUX_RD_VT_POWER_EFFICIENT=$vt_power"); suffix+="-pw$vt_power"; }
[[ -n "$ultra_guard" ]] && { env_args+=(--host-env "CMUX_RD_VT_ULTRA_GUARD=$ultra_guard"); suffix+="-guard$ultra_guard"; }
[[ -n "$ultra_min_qp" ]] && { env_args+=(--host-env "CMUX_RD_VT_ULTRA_MIN_QP=$ultra_min_qp"); suffix+="-mqp$ultra_min_qp"; }
[[ -n "$ultra_max_qp" ]] && { env_args+=(--host-env "CMUX_RD_VT_ULTRA_MAX_QP=$ultra_max_qp"); suffix+="-xqp$ultra_max_qp"; }
[[ -n "$ultra_speed" ]] && { env_args+=(--host-env "CMUX_RD_VT_ULTRA_SPEED=$ultra_speed"); suffix+="-spd$ultra_speed"; }
[[ -n "$ultra_quality" ]] && { env_args+=(--host-env "CMUX_RD_VT_ULTRA_QUALITY=$ultra_quality"); suffix+="-q$ultra_quality"; }
[[ "$timing_log" == 1 ]] && rate_args+=(--keep-timing "$work/host-timing.jsonl")
[[ "$max_fps" != 60 ]] && suffix+="-fps$max_fps"
[[ -n "$app_mode" ]] && suffix+="-app$app_mode"
if [[ "$loss" != 0 ]]; then
  link="loss${loss}" loss_args=(--host-test-loss "$loss")
fi
rc=0 first=1
: >"$work/run.jsonl"; : >"$work/run.log"
for kind in ${inputs//,/ }; do
  legfps=0; [[ "$first" == 1 ]] && legfps="$fps_trials"; first=0
  echo "SSVP leg input=$kind host=$host samples=$samples trials=$trials" | tee -a "$work/run.log"
  python3 -I "$vs" run \
    --host "$self" --viewer "$target" --host-ip "$dial_ip" --local-mac "$self" "${via_args[@]}" \
    --tools "$work/tools" ${host_args[@]+"${host_args[@]}"} --stacks cmux --source "$source" --link "$link" \
    ${loss_args[@]+"${loss_args[@]}"} ${profile_args[@]+"${profile_args[@]}"} ${env_args[@]+"${env_args[@]}"} ${rate_args[@]+"${rate_args[@]}"} --max-fps "$max_fps" --cmux-input "$kind" --samples "$samples" \
    --fps-trials "$legfps" --trials "$trials" --label "pair-job-$host-$kind$suffix" --rev "$(git rev-parse HEAD)" \
    ${root_args[@]+"${root_args[@]}"} ${app_args[@]+"${app_args[@]}"} \
    --out "$work/run-$kind.jsonl" 2>&1 | tee -a "$work/run.log"
  leg=${PIPESTATUS[0]}
  cat "$work/run-$kind.jsonl" >>"$work/run.jsonl" 2>/dev/null
  if [[ "$leg" != 0 ]]; then
    rc=$leg
    if grep -q '"localnet": "denied"' "$work/run-$kind.jsonl" 2>/dev/null; then
      echo "SSVP stopping remaining legs after $kind: macOS Local Network privacy denied" | tee -a "$work/run.log"
      break
    fi
  fi
done
viewer_done  # the viewer half ends now, not at its hold (through the relay, so before the rig quits)
rig_quit
vd_stop
[[ -n "$rig_root" ]] && rm -rf "$rig_root"
echo "SSVP done rc=$rc host=$self ($host) viewer=$partner link=$link inputs=$inputs at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
pack
[[ "$rc" == 0 ]] || exit 1
