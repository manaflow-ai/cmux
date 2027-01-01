#!/usr/bin/env python3
"""cmux Mac Screen against macOS Screen Sharing on the same two Macs: the before/after numbers for
every screen-share change (design: the screen-share-under-100ms page, piece 0).

The one command, run from any machine that reaches both Macs with `reach NAME CMD` (or ssh):

  screen-share-vs.py run --host SHARED_MAC --viewer VIEWING_MAC --host-ip SHARED_MAC_LAN_IP \
      --tools ./tools --label after --cua-vnc PATH/cua-vnc \
      --vnc-user USER --vnc-password-file PATH_ON_VIEWING_MAC --out after.jsonl
  screen-share-vs.py compare before.jsonl after.jsonl

`--tools DIR` is a `tools/` folder built at your branch's head, with nothing compiled on the Macs:

  cmux-ci run --class exclusive --measurement --label measure \
      --script scripts/measure/screen-stream-eval.sh --ref "$(git rev-parse HEAD)" \
      --arg=tools-only=1 --artifact artifacts/screen-stream-eval/tools.tar.gz
  tar -xzf tools.tar.gz        # tools/cmux-rd, tools/cmux-rd-marker, tools/screen-eval-ocr, tools/rev

It installs tools/cmux-rd on both Macs (the host's `serve` and the viewer's `bench`),
tools/cmux-rd-marker on the shared Mac and tools/screen-eval-ocr on the viewing Mac. For the
before numbers run the same command with tools built at your branch's merge base and `--label
before`. `--bin FILE` (a macOS arm64 `cmux-rd` with the default features, e.g. from `cmux-ci
build`) and `--marker-src mac-marker/main.swift` (built with swiftc on the shared Mac) still work
in place of --tools; without screen-eval-ocr the text error is null. Use the shared Mac's LAN
address for --host-ip: the RFB leg needs port 5900, which a tailnet may block.

It prints the budget table, one row per stage, p50 / p95 in ms, cmux and Apple side by side,
then received Mbps and motion quality, and writes it as a {"budget": ...} JSON line to --out:

  row         from, to                                     cmux today (until the stage ledger)
  Input       viewer key down -> host inject               up + inject
  Screen      inject -> ScreenCaptureKit display time      draw
  Capture     display time -> encode start                 sck + gate
  Encode      encode start -> bitstream                    encode
  Send        bitstream -> last datagram on the wire       send
  Network     wire -> last shard received                  down (it also holds reassembly)
  Reassembly  last shard -> frame released                 null: the bench stamps a frame complete
                                                           and releases it in one step
  Decode      released -> decoded                          decode
  Present     decoded -> on screen                         null, or with --presented-* the
                                                           presented total minus the decoded total
  Total       viewer key down -> on screen                 to the decoded frame (sent -> decoded);
                                                           with --presented-* to the presented frame

Each stage's p50 and p95 are over per-sample sums (a sample counts only when every part is
known), so the stages do not add up to Total exactly. The mapping uses the host's
CMUX_RD_TIMING_LOG, whose `release_us` is the frame's t_capture_us under another name: it is
stamped at encode start, not at capture or release, so it is the encode start for gate and encode
and the key that joins a log frame to the bench's `capture_us`. When a sample carries the per-frame
stage ledger (schema cmux.rd-stage-ledger/1: host display_us, encode_start_us,
bitstream_ready_us, first/last_datagram_sent_us; viewer first/last_shard_us, released_us,
decoded_us, presented_us converted to the host clock; input_sent_us, inject_us), every row reads
the ledger instead and a missing field stays null, never zero.

Total ends at the presented frame only with a visible viewer pane on the viewing Mac (the Mac
Screen pane of cmux NEXT showing the shared Mac's marker): pass its --presented-pid,
--presented-window, --presented-origin, --presented-cell and --presented-at (capture pixels;
`screen-eval-marker-locate` finds them) and the viewer runs `cmux-rd observe` against it (src/mac/
observe.rs: CGEventPostToPid to the ScreenCaptureKit display timestamp of the frame whose marker
changed). The bench viewer has no window on macOS, so without them Total ends at decode.

The stage ledger, every leg in one table (design piece 0, D8): `--legs wired,wifi-away` runs every
stack once per leg and prints one table, a cmux and an Apple column per leg, Total as glass to
glass. A leg named after a scripts/measure/screen-stream-eval/mac-holds.sh profile (stall,
wifi-away, wifi-short, wifi-long, wifi-loss; or LINK=PROFILE) is shaped with dummynet on the shared
Mac's egress to --viewer-ip only, started before the leg and cleared after it (also when the leg
fails; the shaper's own watchdog clears it after --shape-max-s if this script dies). mac-holds.sh
needs root: --shape-sudo is `sudo -n` on the shared Mac by default, or `local:fleet-sudo {host}`
from a Mac whose keychain holds the fleet password. `table FILE...` prints the same table again
from the --out files. On the fleet pair, to the presented frame on both stacks:

  screen-share-vs.py run --host cmux20 --viewer cmux17 --host-ip SHARED_IP --viewer-ip VIEWER_IP \
      --tools ./tools --cua-vnc PATH/cua-vnc --vnc-user USER --vnc-password-file PATH \
      --presented-pid P --presented-window W --presented-origin X,Y --presented-at X,Y \
      --apple-presented-pid P --apple-presented-window W --apple-presented-origin X,Y \
      --apple-presented-at X,Y --legs wired,wifi-away --shape-sudo 'local:fleet-sudo {host}' \
      --out ledger.jsonl

Apple to the presented frame: with --apple-presented-* naming a Screen Sharing.app window on the
viewing Mac that shows the shared Mac's marker, the same `cmux-rd observe` times it (key posted to
that window's process -> the display time of the frame whose marker changed), and Apple's Total
ends at the presented frame like cmux's. Observe reads the screen, not the stream, so it times
both viewers the same way. Apple's other stages stay null: it exposes no stage times.
`--apple-viewer` does the finding itself, as --app-viewer does for cmux: on the viewing Mac it opens
Screen Sharing.app to --host-ip (`open vnc://USER:PASS@HOST`, the password read there from
--vnc-password-file and never printed or logged; it does sit in `open`'s argv for the moment
`open` runs, where a local `ps` on that Mac could read it, which is acceptable on the fleet's
bench Macs only, never on a shared or personal one), finds its window (CGWindowList through a small
`swift` script: owner Screen Sharing, title naming the host), locates the marker in it
(`screencapture -D 1` + screen-eval-marker-locate from --tools), observes it, and quits the
Screen Sharing process if this run started it (also when no window or marker turns up: the
processes it started are told apart by a process list before and after `open`). A failure costs Apple's presented Total only: the
Total falls back to the RFB update with `presented_null` saying why.

`--app-viewer APP` finds that pane itself, with no pointer move and no Computer Use: on the
viewing Mac it launches the cmux NEXT app bundle APP (`open -n`, foreground unless
--app-viewer-background, its control socket in automation mode, --encode-profile written to a
CMUX_NEXT_CONFIG_FILE because remote.screenSharingProfile is user-only), and over that socket
(the `cmux` CLI's) opens a full-control Mac Screen pane to the host (`debug.device_hub connect`;
a Release app, NIGHTLY: the `macScreen.open` action with scope full and autoconnect), waits for
its first frame (`debug.mac_screen state`, a Release app `mac_screen.state`: window_pid, window_id,
transport), finds the
marker in it (`screencapture -D 1` + screen-eval-marker-locate from --tools), runs observe, reads
the app's own stage ledger from its log (`stage ledger:`), and ends the session and the app it
launched. The app's session goes through the hub to the host's sharing cmux NEXT app, not to the
bench's `cmux-rd serve`: --app-host-app APP (host) approves it and names the device, else pass
--app-host-device ID. The budget's `presented_source` says which pane Total ended at
(`app-viewer` or `presented-flags`), the Total cell's `via` the same, `app_ledger` the app's
stages, and `app_timings` the pane's own decode, glass and decode_present ms (`mac_screen.state`,
every build's read, the last 120 frames; decode_present is the viewer's Decode+Present, released
to on glass). A Release app (NIGHTLY) is driven through every build's methods only: launch says
`release: true`, the host's approval is the permission it already holds (no `decide`), and its
window fields need a NIGHTLY whose `mac_screen.state` has window_id (else the pane check says so).

The Apple leg is a headless RFB client (the cua-vnc client, imported from --cua-vnc) on port 5900
asking only for the marker's strip. It never opens Screen Sharing.app or any window on either Mac.
The marker window is not key when the rig starts it, so before timing keys the leg clicks the
marker's gray pad once and waits for that click's update; `--apple-input click` times pad clicks
instead (they need no focus). It waits for each update in select() and reads a message only once
its first byte is in, so a timeout never leaves half a message in the stream; a message that
stops part way ends the trial (`stalled`) with what was measured so far.
Its Total is key press -> the framebuffer update showing the change (raw pixels, no decode, no
present); Apple exposes no stage times, so its other rows are null. Received Mbps and motion
quality are null for Apple too: raw RFB pixels are lossless and Apple's codec bytes reach only
Screen Sharing.app, which this harness does not open.

Motion: the fps trials run the marker with --tick --motion. cmux's received Mbps is the viewer's
video and FEC datagram bytes (average, peak second). Each trial's last decoded frame
(`bench --snapshot`) gets two quality numbers against the source, which the marker draws as a
function of its counter (read from the same frame): the frame score, the share of sampled pixels
in the moving bars that match what the source drew (1.0 = matches), and the text error, Vision OCR's
character error rate of the scrolling text panel against the lines the source drew (needs
screen-eval-ocr). Both are null when the shared Mac's marker predates `motion-geometry`.

The other tables stay as they were:

  first_frame_ms   connect start -> first decoded frame that shows the marker (p50/p95 of trials)
  key_to_frame_ms  key press sent on the viewer -> decoded frame showing its effect (p50/p95)
  fps              distinct marker values decoded per second while the marker counts every
                   display refresh over a full-screen animation (`--tick --motion`)
  rtt_ms           the link's UDP round trip (min/p50), from the clock probe

and, for cmux, where each key press's time went (host CMUX_RD_TIMING_LOG joined with the
bench's per-sample times; the two clocks are tied by an NTP-style UDP probe, min-RTT sample):

  up         viewer send -> host read the input datagram (network up + host read wait)
  inject     host read -> input injected (CGEvent)
  draw       injected -> the display showed the change (marker app + WindowServer + refresh)
  sck        display showed it -> ScreenCaptureKit handed the frame over
  gate       handed over -> encode started (`release_us`, see above)
  encode     encode
  send       encode end -> last datagram handed to the link
  down       last datagram sent -> frame complete on the viewer (network down + transfer)
  decode     frame complete -> decoded (VideoToolbox)

The cmux leg is the product's session path: `cmux-rd serve` (what `cmux rd serve` runs in
the app) and `cmux-rd bench --link 1` (the secure link, UDP direct), with the device hub's
signaling played by this script as screen-share-netem.py does.

Subcommands (each Mac gets this file and bin/ under ROOT, default ~/cmux-rd-test):
  run         the orchestrator
  compare     two result files (--out of two runs) side by side: before, after, the change
  rig         on the shared Mac, inside an app that holds Screen Recording and Accessibility
              (a terminal in cmux NEXT: `cmux workspace create -- /usr/bin/python3 ... rig`);
              serves ROOT/state/rig.sock (0700 dir) with a fixed command set
  rig-call    on the shared Mac, over SSH: one rig command, stdio bridged
  clock-serve / clock-probe   the UDP clock probe
  rfb-bench   on the viewing Mac: the macOS Screen Sharing leg
  frame-score on the viewing Mac: one decoded frame's quality against the source

`--source synthetic` needs no rig, marker app or grant, so any two Macs reached over ssh do:
the shared Mac runs `cmux-rd serve --source synthetic-still` (key trials: viewer input bumps
the generated marker) or `--source synthetic-tick` (fps trials: moving bars, the marker counts
every frame) straight from the orchestrator; only the cmux leg runs. It prints the budget table
too (marked synthetic, which `compare` shows): Apple is null with the reason, Present ends at
decode, and motion quality is null (the generated picture has no motion-geometry).

  screen-share-vs.py run --source synthetic --stacks cmux --via ssh --host A --viewer B \
      --host-ip 10.0.0.5 --bin target/release/cmux-rd --trials 5 --samples 30

The macOS Screen Sharing leg logs in with the shared Mac's account (security type 30): it reads
the user from VNC_USERNAME and the password from VNC_PASSWORD_FILE (a 0600 file on the viewing
Mac) and never from argv. Without them it is skipped and the table says so.
"""
import argparse
import bisect
import contextlib
import errno
import ipaddress
import json
import os
import queue
import re
import select
import shlex
import signal
import socket
import statistics
import struct
import subprocess
import sys
import threading
import time
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

MAC_HOLDS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "..",
                         "scripts", "measure", "screen-stream-eval", "mac-holds.sh")
# The in-repo headless RFB client (Apple account login, raw/zlib/ZRLE): the Apple leg's client when no
# --cua-vnc is given, so a cmux-ci step (which has no cua-vnc checkout) still measures Apple's total.
RFB_VIEWER = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "..",
                                           "scripts", "measure", "screen-stream-eval", "rfb-viewer.py"))
MAC_HOLDS_PROFILES = ("stall", "wifi-away", "wifi-short", "wifi-long", "wifi-loss")
# A root-owned copy of mac-holds.sh that a Mac's sudoers.d may let its login user run with `sudo -n` (a Mac whose
# sudo asks for a password: the copy this script puts in ROOT/bin is the user's own file, so no rule may name it).
# shape_run takes it when the shared Mac has it, else ROOT/bin's copy, as before.
MAC_HOLDS_INSTALLED = "/usr/local/libexec/cmux/mac-holds.sh"
MONO = time.CLOCK_MONOTONIC  # the clock cmux-rd's now_ns() reads (clock.rs)
KEYSYM_A = 0x61
CELLS = 20
GUARD = (True, False, True, False)


def _readable(fds, timeout=None):
    """The FDS (fds or objects with fileno()) ready to read within TIMEOUT seconds (None: no limit), as
    select.select's first list. Through poll(): select.select() refuses an fd at or above FD_SETSIZE (1024)."""
    import select
    poller = select.poll()
    for f in fds:
        poller.register(f, select.POLLIN)
    got = {fd for fd, _ in poller.poll(None if timeout is None else min(max(0.0, timeout) * 1000, 2**31 - 1))}
    return [f for f in fds if (f if isinstance(f, int) else f.fileno()) in got]


def marker_click_at(line):
    """mac-marker's `marker-origin X,Y click-at X,Y` line -> [x, y] of its gray pad, where a click or
    scroll counts and touches no read cell (None: the line names none)."""
    words = line.split()
    if len(words) >= 4 and words[0] == "marker-origin" and words[2] == "click-at":
        x, y = words[3].split(",")
        return [int(x), int(y)]
    return None


def child_exit(code):
    """A Popen returncode in words: `exit N`, or the signal for a negative one (an -O Swift trap
    such as a nil force-unwrap dies by SIGTRAP and prints nothing)."""
    if code is None:
        return "still running"
    if code < 0:
        try:
            return f"killed by {signal.Signals(-code).name}"
        except ValueError:
            return f"killed by signal {-code}"
    return f"exit {code}"


def marker_refresh(line):
    """mac-marker's `refresh-hz N [mode-hz M]` line -> {"refresh_hz": N, "mode_hz": M}: the screen's
    top rate and its current mode's. The composite waits one refresh, so a 30 Hz mode doubles the
    Screen stage; a row without them cannot tell a slow host display from a slow pipeline."""
    words, out = line.split(), {}
    for name, key in (("refresh-hz", "refresh_hz"), ("mode-hz", "mode_hz")):
        if name in words and words.index(name) + 1 < len(words):
            try:
                out[key] = float(words[words.index(name) + 1])
            except ValueError:
                pass
    return out


COMMIT_JOIN_US = 100_000  # a press's commit is the first one within 100 ms of its inject (rd.sh's)


def marker_commits(log):
    """The commit times (µs, CLOCK_MONOTONIC: the protocol clock) the marker app logged with
    --verbose (`commit COUNTER T_US`), in order; [] without the log or the lines."""
    out = []
    try:
        with open(log, errors="replace") as lf:
            for line in lf:
                parts = line.split()
                if len(parts) == 3 and parts[0] == "commit" and parts[2].isdigit():
                    out.append(int(parts[2]))
    except OSError:
        return []
    return sorted(out)


def wait_marker(proc, log, seconds=10.0, step=0.05):
    """The rig's `marker` reply from the marker app PROC writing LOG: its origin, click point and
    geometry once it prints `marker-origin` and `stream width`, or why not. It stops as soon as the
    marker exits (no waiting out SECONDS on a dead child) and says how it ended, so an empty log
    reads as a crash, a refusal or a hang, never as nothing."""
    deadline = time.time() + seconds
    text = ""
    while True:
        with open(log, errors="replace") as lf:
            text = lf.read()
        if "marker-origin" in text and "stream width" in text:
            break
        if proc.poll() is not None:
            with open(log, errors="replace") as lf:
                text = lf.read()  # the last lines it wrote before it ended
            break
        if time.time() >= deadline:
            break
        time.sleep(step)  # bounded by SECONDS
    reply = {"ok": True}
    for line in text.splitlines():
        if line.startswith("marker-origin "):
            x, y = line.split()[1].split(",")
            reply["origin"] = [int(x), int(y)]
            at = marker_click_at(line)
            if at:
                reply["at"] = at
        if "stream width" in line:
            reply["geometry"] = line
        if line.startswith("refresh-hz "):
            reply.update(marker_refresh(line))
    if "origin" not in reply:
        how = child_exit(proc.poll())
        if how == "still running":
            how = f"still running after {seconds:g} s"
        reply = {"ok": False, "error": f"marker printed no origin ({how}; log {len(text)} bytes)",
                 "exit": proc.poll(), "log": text[-400:]}
    return reply


def bench_input(kind, samples, at):
    """`cmux-rd bench`'s input flags. A click or scroll aims at AT (the marker's pad): the bench's
    own --at default, 960,600, misses the marker, which then counts nothing (every trial lost)."""
    flags = f"--input {kind} --samples {samples}"
    # clipboard: copy-paste round trips (the bench offers cap clipboard.text itself); no aim.
    if kind in ("click", "scroll") and at:
        flags += f" --at {at[0]},{at[1]}"
    return flags


def motion_link(series):
    """Received Mbps for each second of a `--input none` run (video and FEC datagram bytes into
    the viewer) and the host's smoothed datagram loss (its `stats` control, computed from the
    viewer's feedback), one value a second."""
    mbps = [b["bytes"] * 8 / max(b.get("duration_ms") or 1000, 1) / 1e3 for b in series]
    loss = [(b.get("host_stats") or {}).get("loss_pct") for b in series]
    loss = [x for x in loss if x is not None]
    kbps = [(b.get("host_stats") or {}).get("kbps") for b in series]
    kbps = [x for x in kbps if x is not None]
    return {
        "mbit_per_s_peak": round(max(mbps), 2) if mbps else None,
        "mbit_per_s_series": [round(x, 2) for x in mbps],
        "loss_pct_mean": round(statistics.mean(loss), 3) if loss else None,
        "loss_pct_max": round(max(loss), 3) if loss else None,
        "target_kbps_last": kbps[-1] if kbps else None,
        "target_kbps_series": kbps,
    }


def fine_rate(rows):
    """The viewer bench's `series_100ms` rows ([ms, bytes, kbps]) as [ms, Mbit/s, kbps]: the
    received rate over each 100 ms bucket beside the host's newest target."""
    out, prev = [], 0
    for ms, nbytes, kbps in rows:
        span = max(ms - prev, 1)
        out.append([ms, round(nbytes * 8 / span / 1e3, 2), kbps])
        prev = ms
    return out


def host_frames(lines, cap_fps):
    """Where a tick run's frames went, from the host's CMUX_RD_TIMING_LOG frame lines (µs on
    the host clock): how many the host encoded a second against the cap, the gaps between
    them, how long each waited at the frame gate (damage to release) and in the encoder
    (release to encoded), and the encoder's output a second (encoded bytes, before packets and
    FEC), to set beside the controller's target (`target_kbps_series`)."""
    frames = sorted((x for x in lines if x.get("release_us") is not None),
                    key=lambda x: x["release_us"])
    if len(frames) < 2:
        return {"frames": len(frames)}
    t0 = frames[0]["release_us"]
    span_s = (frames[-1]["release_us"] - t0) / 1e6
    slot_ms = 1000.0 / max(cap_fps, 1)
    gaps = [(b["release_us"] - a["release_us"]) / 1e3 for a, b in zip(frames, frames[1:])]
    gate = [(x["release_us"] - x["damage_us"]) / 1e3 for x in frames if x.get("damage_us")]
    encode = [(x["encoded_us"] - x["release_us"]) / 1e3 for x in frames if x.get("encoded_us")]
    seconds = int(span_s) + 1
    kbps = [0.0] * seconds
    count = [0] * seconds
    for x in frames:
        s = min(int((x["release_us"] - t0) / 1e6), seconds - 1)
        kbps[s] += x.get("encoded_bytes", 0) * 8 / 1000
        count[s] += 1
    whole = int(span_s)  # the last bucket is a part second
    return {
        "frames": len(frames),
        "host_fps": round((len(frames) - 1) / max(span_s, 1e-6), 2),
        "cap_fps": cap_fps,
        "gap_ms": summary(gaps),
        "gaps_over_1_5_slots": sum(g > 1.5 * slot_ms for g in gaps),
        "missed_slots": sum(max(0, round(g / slot_ms) - 1) for g in gaps),
        "gate_wait_ms": summary(gate),
        "encode_ms": summary(encode),
        "idr": sum(bool(x.get("idr")) for x in frames),
        "encoded_kbps_series": [round(k) for k in kbps[:whole]],
        "frames_series": count[:whole],
    }


def mono_ns():
    return time.clock_gettime_ns(MONO)


def pct(xs, p):
    if not xs:
        return None
    s = sorted(xs)
    return s[min(len(s) - 1, int(round(p / 100.0 * (len(s) - 1))))]


def summary(xs):
    xs = [x for x in xs if x is not None]
    if not xs:
        return None
    return {"n": len(xs), "p50": round(pct(xs, 50), 2), "p95": round(pct(xs, 95), 2),
            "min": round(min(xs), 2), "max": round(max(xs), 2)}


# --- the budget table (design: screen-share-under-100ms, "Budget per stage") ---------------

BUDGET_SCHEMA = "cmux.screen-share-budget/1"
LEDGER_SCHEMA = "cmux.rd-stage-ledger/1"
# (row, budget p50 ms, from -> to, the breakdown keys summed for it today or None)
BUDGET_ROWS = (
    ("Input", 3, "viewer key down -> host inject", ("up", "inject")),
    ("Screen", 22, "inject -> ScreenCaptureKit display time", ("draw",)),
    # Screen's parts (budget None: inside Screen's), from the marker app's `commit N T_US` line
    # (--verbose): its own draw, and the window server's wait for the vsync it composites at.
    (" Draw", None, "inject -> marker app committed its draw", ("commit",)),
    (" Composite", None, "draw committed -> display time (the vsync it was composited for)",
     ("composite",)),
    # Below zero when the encoder starts before the host's own glass shows the frame: Screen ends
    # at the vsync ScreenCaptureKit composited the frame for, usually still ahead when it arrives.
    ("Capture", 1, "display time -> encode start", ("sck", "gate")),
    # Capture's parts, rows of their own (budget None: inside Capture's). Capture is
    # Gate wait + Readback - Frame lead.
    (" Frame lead", None, "frame handed over -> display time (Capture is this much less)", ("lead",)),
    (" Gate wait", None, "frame ready -> capture start (encode start without it)", ("gate_wait",)),
    (" Readback", None, "capture start -> encode start", ("readback",)),
    ("Encode", 8, "encode start -> bitstream", ("encode",)),
    ("Send", 6, "bitstream -> last datagram on the wire", ("send",)),
    ("Network", 1, "wire -> last shard received", ("down",)),
    ("Reassembly", 1, "last shard -> frame released", None),
    ("Decode", 5, "released -> decoded", ("decode",)),
    ("Present", 10, "decoded -> on screen", None),
    ("Total", 57, "viewer key down -> on screen", ("total",)),
)
# Each row from the stage ledger: (end field, start field), all on the host clock in µs.
LEDGER_ROWS = {
    "Input": ("inject_us", "input_sent_us"),
    "Screen": ("display_us", "inject_us"),
    "Capture": ("encode_start_us", "display_us"),
    "Encode": ("bitstream_ready_us", "encode_start_us"),
    "Send": ("last_datagram_sent_us", "bitstream_ready_us"),
    "Network": ("last_shard_us", "last_datagram_sent_us"),
    "Reassembly": ("released_us", "last_shard_us"),
    "Decode": ("decoded_us", "released_us"),
    "Present": ("presented_us", "decoded_us"),
    "Total": ("presented_us", "input_sent_us"),
}
WHY_LEDGER = "needs the per-frame stage ledger (cmux.rd-stage-ledger/1), not in this build"
WHY_CMUX = {
    " Draw": "no marker commit line within 100 ms of the inject (the marker app ran without "
             "--verbose, an older marker binary, or --source synthetic, which has no marker app)",
    " Composite": "no marker commit line and display time (shown_us) for the same press",
    " Readback": "the host timing log has no capture_start_us (a Linux host with ss-capture's field "
                 "has it; a Mac host captures before the gate, so Capture holds no readback)",
    " Gate wait": "the host timing log has no frame-ready time (arrived_us or damage_us)",
    " Frame lead": "the host timing log has no display time and arrival (shown_us, arrived_us): "
                   "a capture backend without ScreenCaptureKit's display time",
    "Reassembly": "not split today: the bench stamps a frame complete and releases it in one step, "
                  "so Network holds it; " + WHY_LEDGER,
    "Present": "the bench viewer has no window on macOS (it ends at decode); pass --app-viewer (the "
               "cmux NEXT app's Mac Screen pane) or --presented-* for a visible viewer pane, or " + WHY_LEDGER,
}
WHY_SYNTHETIC_PRESENT = ("--source synthetic: the bench viewer has no window on macOS (it ends at "
                         "decode) and a viewer pane needs the marker app; " + WHY_LEDGER)
WHY_APPLE = {
    "stage": "Apple exposes no stage times; only its total is measured",
    "Present": "the Apple leg is a headless RFB client: no window is opened (never Screen Sharing.app)",
    "mbps": "the headless RFB client asks for raw pixels of the marker strip; Apple's codec bytes "
            "reach only Screen Sharing.app",
    "quality": "raw RFB pixels are lossless; Apple's codec quality shows only in Screen Sharing.app",
}


def stat(xs):
    """p50/p95/n over the known values, or None."""
    xs = [x for x in xs if x is not None]
    if not xs:
        return None
    return {"p50": round(pct(xs, 50), 2), "p95": round(pct(xs, 95), 2), "n": len(xs)}


def sample_sums(rows, keys):
    """Per sample, the sum of KEYS; a sample with any of them unknown is left out."""
    out = []
    for row in rows:
        vals = [row.get(k) for k in keys]
        if all(v is not None for v in vals):
            out.append(sum(vals))
    return out


# A drift between two trials' clock anchors above this is no clock (macOS slews at most 500 ppm):
# the trial then keeps its own offset, flat.
MAX_DRIFT_PPM = 1000


def clock_anchor(rec):
    """A key trial's clock anchor, (viewer ns, host-minus-viewer offset ns), or None: the bench's
    in-session estimate (`stage_ledger.offset_us`, host = viewer + offset) at its session's start
    (`first_frame_times.start_ns`). The estimate is the least-RTT ping of the bench's window, which
    over one ~4 s trial is the burst at the session's start."""
    sl = rec.get("stage_ledger")
    off_us = sl.get("offset_us") if isinstance(sl, dict) and sl.get("schema") == LEDGER_SCHEMA else None
    start = (rec.get("first_frame_times") or {}).get("start_ns")
    if not isinstance(off_us, (int, float)) or isinstance(off_us, bool) or not isinstance(start, int):
        return None
    return (start, int(round(off_us * 1000)))


def trial_clock(rec, run_clock, prev=None, nxt=None):
    """The host-minus-viewer clock a key trial's cross-host spans read (breakdown up,
    first_packet, down; the first frame's signal and down): the line from this trial's anchor
    (clock_anchor) to the next trial's (NXT), else from the previous one's (PREV, extrapolated),
    else this trial's offset flat, else the run's (RUN_CLOCK, probed once before the legs). The two
    Macs' clocks drift apart up to ~0.3 ms a second, so the run's offset alone biased every
    cross-host span by the drift: per-press down read -4.3 ms by trial 10 of r12c2 and +6.3 ms on
    r12e (the ledger's Network row: 0.76), and a trial's own offset flat still left a ~1 ms slope
    inside the trial (2026-11-28). Returns {"offset_ns" at "anchor_ns", "drift_ppm", "source",
    "minus_run_ms"}; offset_at reads it at a viewer time."""
    run_ns = run_clock["offset_ns"]
    own = clock_anchor(rec)
    if own is None:
        return {"offset_ns": run_ns, "anchor_ns": None, "drift_ppm": 0.0, "source": "run",
                "minus_run_ms": 0.0}
    source, ppm = "stage_ledger", 0.0
    for other, how in ((nxt, "interpolated"), (prev, "extrapolated")):
        if other is None or other[0] == own[0]:
            continue
        slope = (other[1] - own[1]) / (other[0] - own[0]) * 1e6
        if abs(slope) <= MAX_DRIFT_PPM:
            source, ppm = how, round(slope, 3)
            break
    return {"offset_ns": own[1], "anchor_ns": own[0], "drift_ppm": ppm, "source": source,
            "minus_run_ms": round((own[1] - run_ns) / 1e6, 3)}


def offset_at(clock, viewer_ns):
    """CLOCK's (trial_clock) host-minus-viewer offset (ns) at VIEWER_NS."""
    if clock.get("anchor_ns") is None or viewer_ns is None:
        return clock["offset_ns"]
    return clock["offset_ns"] + clock["drift_ppm"] * 1e-6 * (viewer_ns - clock["anchor_ns"])


def ledger_stages(ledger):
    """One frame's stage ledger as {row: ms}; a stage with a missing field is absent, not zero."""
    if not isinstance(ledger, dict) or ledger.get("schema") != LEDGER_SCHEMA:
        return {}
    out = {}
    for row, (end, start) in LEDGER_ROWS.items():
        if ledger.get(end) is not None and ledger.get(start) is not None:
            out[row] = (ledger[end] - ledger[start]) / 1000.0
    return out


def summary_stages(summary):
    """A bench's run stage ledger summary (`stage_ledger`, schema cmux.rd-stage-ledger/1) as
    {row: {"p50", "p95", "n"}} for the stages it measured; {} for anything else."""
    if not isinstance(summary, dict) or summary.get("schema") != LEDGER_SCHEMA:
        return {}
    out = {}
    for st in summary.get("stages") or []:
        if not isinstance(st, dict) or not isinstance(st.get("n"), int) or st["n"] <= 0:
            continue
        if st.get("p50_ms") is None or st.get("p95_ms") is None:
            continue
        out[st.get("stage")] = {"p50": round(st["p50_ms"], 2), "p95": round(st["p95_ms"], 2),
                                "n": st["n"]}
    return out


def from_summaries(row, summaries):
    """ROW from the trials' run summaries: the trial with the most frames for it (percentiles of
    separate trials do not pool), or None. Never Total: the summary's runs display time ->
    presented, not key press -> frame."""
    if row == "Total":
        return None
    cells = [s[row] for s in (summary_stages(x) for x in summaries or []) if row in s]
    if not cells:
        return None
    best = max(cells, key=lambda c: c["n"])
    return dict(best, source="ledger", of="run summary: the trial with the most frames",
                trials=len(cells))


def null(why):
    return {"null": why}


PRESENTED_KINDS = {
    "app-viewer": "the cmux NEXT app's Mac Screen pane (--app-viewer), opened through its control socket",
    "presented-flags": "a viewer pane named by --presented-pid/--presented-window",
    "apple-viewer": "a Screen Sharing.app window that --apple-viewer opened and found",
}


# The Mac Screen pane's own frame timings (`mac_screen.state`, MacScreenStateControl), each
# {count, p50, p95, max} over its last APP_TIMING_WINDOW frames.
APP_TIMING_FIELDS = ("decode_ms", "glass_ms", "decode_present_ms", "present_ms", "frame_interval_ms")
APP_TIMING_WINDOW = 120
# The pane-timings read every build registers (Release too: `cmux app mac-screens`,
# MacScreenStateControl.releaseMethods); debug.mac_screen is DEV only.
APP_STATE_METHOD = "mac_screen.state"
# The typed readiness fields of a device hub row (mac_screen.state `hub`, debug.device_hub state)
# a failure keeps: no device list, no account, no RPC error body beyond a bounded string.
HUB_BRIEF_FIELDS = ("signed_in", "configured", "running", "startup_error", "restoring", "connecting",
                    "status", "connection", "connection_detail", "registered", "last_error")


def hub_brief(st):
    """The readiness fields of hub row ST, strings cut to 200 chars (a failure's evidence)."""
    st = st if isinstance(st, dict) else {}
    out = {k: (v[:200] if isinstance(v, str) else v) for k, v in st.items() if k in HUB_BRIEF_FIELDS}
    err = st.get("error")
    if err:
        out["rpc_error"] = (err.get("code") if isinstance(err, dict) else None) or str(err)[:200]
    return out


# Where a Mac Screen pane's connect stopped (mac_screen.state, debug.mac_screen tab rows).
PANE_BRIEF_FIELDS = ("state", "phase", "connected", "has_frame", "hub_phase", "hub_reason", "error",
                     "connect_stage", "waits_to_show", "scope", "session_scope", "hub_approval", "path",
                     "transport", "window_id")


def pane_brief(row):
    """The connect fields of pane row ROW, strings cut to 200 chars (the no-frame failure's evidence)."""
    row = row if isinstance(row, dict) else {}
    return {k: (v[:200] if isinstance(v, str) else v) for k, v in row.items() if k in PANE_BRIEF_FIELDS}


def nsrect(text):
    """(x, y, width, height) of an NSStringFromRect string ("{{410, 93}, {1100, 720}}"), or None."""
    nums = re.findall(r"-?\d+(?:\.\d+)?", text) if isinstance(text, str) else []
    return tuple(float(n) for n in nums) if len(nums) == 4 else None


def ends(text, limit):
    """TEXT cut to about LIMIT chars keeping both ends: an error's head says what failed and its
    tail the detail, so a cut that kept only the tail dropped what the failure was."""
    text = str(text)
    if len(text) <= limit:
        return text
    head = max(limit // 2, 1)
    return f"{text[:head]} ...[{len(text) - limit} chars cut]... {text[-(limit - head):]}"


LISTED_IDS_SHOWN = 12  # ids a share_blocker message names of the viewer's list (an account can list thousands)


def viewer_list_state(row):
    """Whether hub row ROW's device list is the hub's latest answer, from the fields the app reports
    (devices_listed, devices_list_error, push_count; absent in older builds): '' when none is there."""
    row = row if isinstance(row, dict) else {}
    parts = [f"{k}={json.dumps(row[k])[:200]}" for k in ("devices_listed", "devices_list_error", "push_count",
                                                          "status", "connection", "last_error")
             if k in row]
    return " ".join(parts)


def share_blocker(host_row, viewer_row, device):
    """Why the app viewer cannot view hub device DEVICE yet, or None once it can. The host app's
    hub row HOST_ROW must not say sharing is off (a row without `sharing` is not read), and the
    viewer's hub row VIEWER_ROW must list DEVICE online and shared: a viewer that opens before
    its own list has the host does not know it as the person's own Mac, so macScreen.open asks
    for less than full control or stops at the Connect card, and no frame comes."""
    host_row = host_row if isinstance(host_row, dict) else {}
    if host_row.get("sharing") is False:
        why = {k: host_row.get(k) for k in ("sharing", "sharing_state", "served_by_cmux_remote", "last_error")
               if k in host_row}
        return f"the host app does not share its screen {json.dumps(why, sort_keys=True)}"
    devices = (viewer_row if isinstance(viewer_row, dict) else {}).get("devices") or []
    row = next((d for d in devices if isinstance(d, dict) and d.get("id") == device), None)
    if row is None:
        rows = [d for d in devices if isinstance(d, dict)]
        online = sorted(str(d.get("id")) for d in rows if d.get("online"))
        shown = online[:LISTED_IDS_SHOWN]
        more = f" and {len(online) - len(shown)} more" if len(online) > len(shown) else ""
        return (f"the viewer's hub does not list the host device {device} (it lists {len(rows)} devices, "
                f"{len(online)} online: {shown}{more})")
    if not row.get("online"):
        return f"the viewer's hub lists the host device {device} offline"
    if not row.get("shared"):
        return f"the viewer's hub lists the host device {device} as not shared"
    return None


def hub_not_ready(st, release):
    """Why the app viewer's hub row ST never ran with this device registered, naming the step
    that stopped. A Release viewer (NIGHTLY, a side copy) is signed in through its own token
    store: its hub row says whether the account, the hub's start (device identity) or the
    registration is missing. Only a DEV viewer takes --app-viewer-env CMUX_AUTH_CREDENTIALS_FILE."""
    b = hub_brief(st)
    fields = " ".join(f"{k}={json.dumps(v)}" for k, v in b.items())
    if b.get("rpc_error"):
        why = "its hub state call failed"
    elif not release:
        why = ("it is not signed in to the hub "
               "(pass --app-viewer-env CMUX_AUTH_CREDENTIALS_FILE=...)")
    elif b.get("startup_error"):
        why = "its device hub did not start (device identity or hub startup failed)"
    elif not b.get("running") and b.get("configured") is False:
        why = "it has no hub address (deviceHub.url, or the cloud backend's)"
    elif not b.get("running") and b.get("restoring"):
        why = "its account sign-in is still restoring"
    elif not b.get("running"):
        why = ("its device hub never started (the hub starts once a signed-in account reaches it "
               "and the device identity loads)")
    else:
        why = "its device hub runs but this device never registered"
    return f"the app viewer is not ready on the hub: {why} [{fields}]"


def presented_source(kind, **fields):
    """Which pane the presented leg read (budget `presented_source`): KIND (PRESENTED_KINDS) and
    the pid, CGWindow id and marker coordinates it used."""
    if kind not in PRESENTED_KINDS:
        raise ValueError(f"unknown presented source {kind!r}")
    return {"kind": kind, "what": PRESENTED_KINDS[kind], **fields}


def cmux_cells(rows, ledgers, presented, synthetic=False, summaries=None, presented_via=None):
    """The cmux column: {row: cell}. ROWS are the key-to-frame breakdown rows, LEDGERS per-sample
    ledger stage dicts (ledger_stages), PRESENTED cmux-rd observe's latencies in ms or None,
    SUMMARIES the trials' run stage ledgers (the bench's `stage_ledger`), read for a row no
    per-sample ledger fills. PRESENTED_VIA (a presented_source kind) labels the Total it ends."""
    cells = {}
    decoded_total = stat(sample_sums(rows, ("total",)))
    pres = stat(presented or [])
    for row, _, _, keys in BUDGET_ROWS:
        from_ledger = stat([s.get(row) for s in ledgers])
        from_summary = None if from_ledger else from_summaries(row, summaries)
        if from_ledger:
            cells[row] = dict(from_ledger, source="ledger")
        elif from_summary:
            cells[row] = from_summary
        elif row == "Total" and pres:
            cells[row] = dict(pres, source="cmux-rd observe", to="presented",
                              **({"via": presented_via} if presented_via else {}))
        elif row == "Total" and decoded_total:
            cells[row] = dict(decoded_total, source="total", to="decoded")
        elif row == "Present" and pres and decoded_total:
            cells[row] = {"p50": round(pres["p50"] - decoded_total["p50"], 2),
                          "p95": round(pres["p95"] - decoded_total["p95"], 2),
                          "n": min(pres["n"], decoded_total["n"]),
                          "source": "presented total minus decoded total (separate samples)",
                          "derived": True}
        elif keys:
            s = stat(sample_sums(rows, keys))
            cells[row] = dict(s, source=" + ".join(keys)) if s else null(
                "no samples: the host timing log had no frame for any key press")
        else:
            why = (WHY_SYNTHETIC_PRESENT if synthetic and row == "Present"
                   else WHY_CMUX.get(row, WHY_LEDGER))
            cells[row] = null(why)
    for row in (" Draw", " Composite", " Frame lead", " Gate wait", " Readback"):
        if "null" in cells[row] and cells[row]["null"].startswith("no samples"):
            cells[row] = null(WHY_CMUX[row])
    return cells


def apple_cells(g2g, why_skipped=None, presented=None, presented_source=None):
    """The Apple column. PRESENTED (cmux-rd observe on a visible Screen Sharing.app window, ms)
    makes Total end at the presented frame; otherwise it is the headless RFB client's total."""
    cells = {}
    pres = stat(presented or [])
    for row, _, _, _ in BUDGET_ROWS:
        if why_skipped:
            cells[row] = null(why_skipped)
        elif row == "Total" and pres:
            cells[row] = dict(pres, source="cmux-rd observe on Screen Sharing.app", to="presented")
            if isinstance(presented_source, dict) and presented_source.get("kind"):
                cells[row]["via"] = presented_source["kind"]
        elif row == "Total":
            s = stat(g2g or [])
            cells[row] = dict(s, source="RFB key -> update", to="RFB update") if s else null(
                "no key press reached a framebuffer update")
            if isinstance(presented_source, dict) and presented_source.get("null"):
                # Why it ends at the RFB update, not the presented frame.
                cells[row]["presented_null"] = presented_source["null"]
        else:
            cells[row] = null(WHY_APPLE.get(row, WHY_APPLE["stage"]))
    return cells


def motion_mbps(motion_rows):
    """Received Mbps under motion for cmux: run average and peak second, or None."""
    m = [r for r in motion_rows if r.get("mbit_per_s") is not None]
    if not m:
        return None
    peak = [r["mbit_per_s_peak"] for r in m if r.get("mbit_per_s_peak") is not None]
    return {"avg": round(statistics.mean(r["mbit_per_s"] for r in m), 2),
            "peak": round(max(peak), 2) if peak else None, "n": len(m)}


def quality_summary(scores, why_none):
    """The motion quality numbers from frame-score results, each null with a reason when absent."""
    frame = [s["frame_score"] for s in scores if s.get("frame_score") is not None]
    text = [s["text_cer"] for s in scores if s.get("text_cer") is not None]
    text_why = next((s.get("text_null") for s in scores if s.get("text_null")), None)
    frame_why = next((s.get("frame_null") for s in scores if s.get("frame_null")), None)
    return {
        "frame_score": ({"p50": round(pct(frame, 50), 4), "min": round(min(frame), 4), "n": len(frame)}
                        if frame else null(frame_why or why_none)),
        "text_cer": ({"p50": round(pct(text, 50), 4), "max": round(max(text), 4), "n": len(text)}
                     if text else null(text_why or frame_why or why_none)),
    }


def build_budget(cmux=None, apple=None, label=None, rev=None, link=None, rtt=None, source=None,
                 cmux_input="key", host=None, viewer=None, host_args=None, viewer_args=None,
                 encode_profile=None):
    """The budget record. CMUX: {"rows", "ledgers", "presented", "motion_rows", "scores",
    "quality_null"} or {"skipped": why}; APPLE: {"g2g", "presented"} or {"skipped": why}."""
    cmux = cmux or {"skipped": "not run (--stacks)"}
    p_source = cmux.get("presented_source")
    if cmux.get("skipped"):
        p_source = null(cmux["skipped"])
    elif not p_source:
        p_source = null("no --app-viewer or --presented-* flags")
    elif cmux.get("presented") is None and "null" not in p_source:
        p_source = dict(p_source, null=p_source.get("error") or "cmux-rd observe gave no complete run")
    app_ledger = cmux.get("app_ledger")
    if app_ledger and app_ledger.get("ledger"):
        app_ledger = {"stages": summary_stages(app_ledger["ledger"]), "lines": app_ledger.get("lines"),
                      "of": "the app viewer's own stage ledger (log `stage ledger:`), the session so far"}
    elif not app_ledger:
        app_ledger = null(cmux.get("skipped") or "no --app-viewer run")
    app_timings = cmux.get("app_timings")
    if not app_timings:
        app_timings = null(cmux.get("skipped") or "no --app-viewer run")
    elif "null" not in app_timings:
        app_timings = dict(app_timings, of="the app pane's own timings (mac_screen.state), last "
                           f"{APP_TIMING_WINDOW} frames: decode_present = released to on glass")
    apple = apple or {"skipped": "not run (--stacks)"}
    if cmux.get("skipped"):
        c_cells = {row: null(cmux["skipped"]) for row, _, _, _ in BUDGET_ROWS}
        c_mbps = null(cmux["skipped"])
        c_quality = {"frame_score": null(cmux["skipped"]), "text_cer": null(cmux["skipped"])}
    else:
        c_cells = cmux_cells(cmux.get("rows") or [], cmux.get("ledgers") or [], cmux.get("presented"),
                             synthetic=source == "synthetic", summaries=cmux.get("summaries"),
                             presented_via=p_source.get("kind") if "null" not in p_source else None)
        c_mbps = motion_mbps(cmux.get("motion_rows") or []) or null("no motion trial finished")
        c_quality = quality_summary(cmux.get("scores") or [],
                                    cmux.get("quality_null") or "no motion trial finished")
    why_apple = apple.get("skipped")
    a_cells = apple_cells(apple.get("g2g"), why_apple, apple.get("presented"),
                          apple.get("presented_source"))
    rows = []
    for row, budget, span, _ in BUDGET_ROWS:
        rows.append({"row": row, "budget_ms": budget, "span": span, "cmux": c_cells[row],
                     "apple": a_cells[row]})
    return {
        "schema": BUDGET_SCHEMA, "label": label, "rev": rev, "link": link, "rtt": rtt,
        "source": source or "screen", "rows": rows,
        # What the cmux leg timed (key, click or scroll) and on which two Macs: a pair of one
        # Mac's names is loopback, whatever the link label says.
        "input": cmux_input, "host": host, "viewer": viewer,
        # The profile the cmux leg asked for (--encode-profile; null: none sent, so the host ran standard).
        "encode_profile": encode_profile,
        "host_args": list(host_args or []), "viewer_args": list(viewer_args or []),
        "presented_source": p_source, "app_ledger": app_ledger, "app_timings": app_timings,
        "mbps": {"cmux": c_mbps, "apple": null(why_apple or WHY_APPLE["mbps"])},
        "quality": {"cmux": c_quality,
                    "apple": {"frame_score": null(why_apple or WHY_APPLE["quality"]),
                              "text_cer": null(why_apple or WHY_APPLE["quality"])}},
    }


def budget_text(row):
    return "" if row.get("budget_ms") is None else row["budget_ms"]


def cell_text(cell, keys=("p50", "p95")):
    if not cell or "null" in cell:
        return "null"
    vals = []
    for k in keys:
        v = cell.get(k)
        vals.append("-" if v is None else f"{v:g}")
    text = " / ".join(vals)
    if cell.get("to") and cell["to"] != "presented":
        text += f" (to {cell['to']})"
    if cell.get("derived"):
        text += " (est)"
    return text


def args_text(b):
    """The run's extra cmux-rd flags (`run --host-arg`, `--viewer-arg`), for a table header."""
    return (f"host args: {' '.join(b.get('host_args') or []) or '(none)'}; "
            f"viewer args: {' '.join(b.get('viewer_args') or []) or '(none)'}")


def format_budget(b):
    """The table as text lines; every null cell is footnoted with its reason."""
    notes = {}

    def show(cell, keys=("p50", "p95")):
        text = cell_text(cell, keys)
        if text == "null":
            why = cell["null"] if cell else "no value"
            n = notes.setdefault(why, len(notes) + 1)
            text = f"null [{n}]"
        return text

    title = "budget table (ms, p50 / p95)"
    if b.get("label") or b.get("rev"):
        title += f": {b.get('label') or ''} {('@ ' + b['rev'][:12]) if b.get('rev') else ''}".rstrip()
    if b.get("source") == "synthetic":
        title += " (--source synthetic)"
    lines = [title]
    if b.get("host_args") or b.get("viewer_args"):
        lines.append("  " + args_text(b))
    lines.append(f"  {'row':<11} {'budget':>6}  {'cmux':<26} {'Apple Screen Sharing':<26} from, to")
    for r in b["rows"]:
        lines.append(f"  {r['row']:<11} {budget_text(r):>6}  {show(r['cmux']):<26} "
                     f"{show(r['apple']):<26} {r['span']}")
    lines.append(f"  {'Mbps':<11} {'':>6}  {show(b['mbps']['cmux'], ('avg', 'peak')):<26} "
                 f"{show(b['mbps']['apple'], ('avg', 'peak')):<26} received under motion, avg / peak 1 s")
    q = b["quality"]
    lines.append(f"  {'frame score':<11} {'':>6}  {show(q['cmux']['frame_score'], ('p50', 'min')):<26} "
                 f"{show(q['apple']['frame_score'], ('p50', 'min')):<26} "
                 "motion frame vs source, 1 = match, p50 / min")
    lines.append(f"  {'text error':<11} {'':>6}  {show(q['cmux']['text_cer'], ('p50', 'max')):<26} "
                 f"{show(q['apple']['text_cer'], ('p50', 'max')):<26} "
                 "OCR error of scrolling text, p50 / max")
    sources = [f"{r['row']}={r['cmux']['source']}" for r in b["rows"]
               if r["cmux"] and "null" not in r["cmux"] and r["cmux"].get("source")]
    if sources:
        lines.append("  cmux sources: " + ", ".join(sources))
    ps = b.get("presented_source") or {}
    if ps.get("kind"):
        where = ", ".join(f"{k} {ps[k]}" for k in ("pid", "window", "transport", "path") if ps.get(k))
        lines.append(f"  presented via {ps['kind']}: {ps['what']}" + (f" ({where})" if where else "")
                     + (f"; no Total from it: {ps['null']}" if ps.get("null") else ""))
    al = b.get("app_ledger") or {}
    if al.get("stages"):
        lines.append("  app viewer ledger: " + ", ".join(
            f"{row} {c['p50']:g}/{c['p95']:g} (n {c['n']})" for row, c in al["stages"].items()))
    at = b.get("app_timings") or {}
    if at.get("decode_present_ms"):
        lines.append("  app viewer timings p50/p95: " + ", ".join(
            f"{k[:-3]} {c.get('p50', 0):g}/{c.get('p95', 0):g} (n {c.get('count')})"
            for k, c in at.items() if k in APP_TIMING_FIELDS))
    for why, n in notes.items():
        lines.append(f"  [{n}] null: {why}")
    return lines


def load_budget(path):
    """The last budget record in a result file (a --out JSON lines file, or one JSON object)."""
    with open(path, encoding="utf8") as f:
        text = f.read()
    found = None
    try:
        whole = json.loads(text)
        if isinstance(whole, dict):
            found = whole.get("budget", whole if whole.get("schema") == BUDGET_SCHEMA else None)
    except ValueError:
        for line in text.splitlines():
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                rec = json.loads(line)
            except ValueError:
                continue
            if isinstance(rec, dict) and isinstance(rec.get("budget"), dict):
                found = rec["budget"]
    if not found or found.get("schema") != BUDGET_SCHEMA:
        raise SystemExit(f"{path}: no {BUDGET_SCHEMA} record (a `run --out` file from this script)")
    return found


def delta(before, after, key):
    if not before or not after or "null" in before or "null" in after:
        return None
    if before.get(key) is None or after.get(key) is None:
        return None
    return round(after[key] - before[key], 2)


def format_compare(before, after):
    """cmux before and after side by side, with the p50 change; Apple from the after run."""
    def name(b, default):
        bits = [b.get("label") or default]
        if b.get("rev"):
            bits.append(b["rev"][:12])
        return " @ ".join(bits) + (" (synthetic)" if b.get("source") == "synthetic" else "")

    lines = [f"budget table, {name(before, 'before')} -> {name(after, 'after')} (ms, p50 / p95)",
             f"  {'row':<11} {'budget':>6}  {'cmux before':<22} {'cmux after':<22} {'p50 change':>10}  "
             f"{'Apple (after run)':<20}"]
    if any(x.get("host_args") or x.get("viewer_args") for x in (before, after)):
        lines[1:1] = [f"  before {args_text(before)}", f"  after  {args_text(after)}"]
    rows_before = {r["row"]: r for r in before["rows"]}
    for r in after["rows"]:
        b = rows_before.get(r["row"], {})
        d = delta(b.get("cmux"), r["cmux"], "p50")
        lines.append(f"  {r['row']:<11} {budget_text(r):>6}  {cell_text(b.get('cmux')):<22} "
                     f"{cell_text(r['cmux']):<22} {('-' if d is None else f'{d:+g}'):>10}  "
                     f"{cell_text(r['apple']):<20}")
    extra = (("Mbps", lambda x: x["mbps"]["cmux"], ("avg", "peak"), "avg"),
             ("frame score", lambda x: x["quality"]["cmux"]["frame_score"], ("p50", "min"), "p50"),
             ("text error", lambda x: x["quality"]["cmux"]["text_cer"], ("p50", "max"), "p50"))
    for label, get, keys, key in extra:
        cb, ca = get(before), get(after)
        d = delta(cb, ca, key)
        lines.append(f"  {label:<11} {'':>6}  {cell_text(cb, keys):<22} {cell_text(ca, keys):<22} "
                     f"{('-' if d is None else f'{d:+g}'):>10}")
    return lines


def cmd_compare(args):
    before, after = load_budget(args.before), load_budget(args.after)
    if args.json:
        print(json.dumps({"before": before, "after": after}))
        return
    print("\n".join(format_compare(before, after)))


def load_budgets(paths):
    """Every budget record in the result files, in order (one per leg of a `run --legs`)."""
    found = []
    for path in paths:
        with open(path, encoding="utf8") as f:
            for line in f:
                line = line.strip()
                if not line.startswith("{"):
                    continue
                try:
                    rec = json.loads(line)
                except ValueError:
                    continue
                b = rec.get("budget") if isinstance(rec, dict) else None
                if isinstance(b, dict) and b.get("schema") == BUDGET_SCHEMA:
                    found.append(b)
    if not found:
        raise SystemExit(f"{', '.join(paths)}: no {BUDGET_SCHEMA} record (a `run --out` file)")
    return found


def format_legs(budgets):
    """The stage ledger: one row per stage, cmux and Apple side by side for every leg (link),
    p50 / p95 in ms. Total is glass to glass when it ends at the presented frame; a cell that
    ends earlier says where. Every null cell is footnoted with its reason."""
    notes = {}

    def show(cell, keys=("p50", "p95")):
        text = cell_text(cell, keys)
        if text == "null":
            why = cell["null"] if cell else "no value"
            text = f"null [{notes.setdefault(why, len(notes) + 1)}]"
        return text

    revs = sorted({b["rev"][:12] for b in budgets if b.get("rev")})
    title = "stage ledger (ms, p50 / p95)"
    if revs:
        title += ": @ " + ", ".join(revs)
    lines = [title]
    for i, b in enumerate(budgets):
        rtt = b.get("rtt")
        lines.append(f"  leg {i + 1}: {b.get('link') or '?'}"
                     + (f", udp rtt min {rtt:g} ms" if isinstance(rtt, (int, float)) else "")
                     + (" (--source synthetic)" if b.get("source") == "synthetic" else ""))
    heads = []
    for b in budgets:
        leg = b.get("link") or "?"
        heads += [f"cmux {leg}", f"Apple {leg}"]
    width = max([22] + [len(h) + 2 for h in heads])
    lines.append(f"  {'stage':<15} {'budget':>6}  " + "".join(f"{h:<{width}}" for h in heads))
    by_name = [{r["row"]: r for r in b["rows"]} for b in budgets]
    names = []
    for b in budgets:
        names += [r["row"] for r in b["rows"] if r["row"] not in names]
    for name in names:
        first = next(rows[name] for rows in by_name if name in rows)
        cells = []
        for rows in by_name:
            row = rows.get(name)
            cells += ([show(row.get("cmux")), show(row.get("apple"))] if row
                      else ["-", "-"])  # a record from before this row existed
        label = "Glass to glass" if name == "Total" else name
        lines.append(f"  {label:<15} {budget_text(first):>6}  " + "".join(f"{c:<{width}}" for c in cells))
    cells = []
    for b in budgets:
        cells += [show(b["mbps"]["cmux"], ("avg", "peak")), show(b["mbps"]["apple"], ("avg", "peak"))]
    lines.append(f"  {'Mbps avg/peak':<15} {'':>6}  " + "".join(f"{c:<{width}}" for c in cells))
    for why, n in notes.items():
        lines.append(f"  [{n}] null: {why}")
    return lines


def cmd_table(args):
    print("\n".join(format_legs(load_budgets(args.files))))


# --- motion quality: one decoded frame against the source the marker drew -------------------


def motion_line(n):
    """Line N of the marker's scrolling panel (mac-marker/main.swift motionLine)."""
    return f"row {n % 100000:05d} the quick brown fox {(n * 7) % 1000:03d}"


def motion_truth(counter, lines):
    return "\n".join(motion_line(counter + i) for i in range(lines))


def read_ppm(path):
    """(width, height, rgb bytes) of a binary 8-bit PPM, as `bench --snapshot` writes it."""
    with open(path, "rb") as f:
        data = f.read()
    fields, i = [], 0
    while len(fields) < 4:
        while i < len(data) and data[i:i + 1].isspace():
            i += 1
        j = i
        while j < len(data) and not data[j:j + 1].isspace():
            j += 1
        if j == i:
            raise ValueError(f"{path}: not a PPM")
        fields.append(data[i:j].decode("ascii"))
        i = j
    if fields[0] != "P6" or fields[3] != "255":
        raise ValueError(f"{path}: not an 8-bit binary PPM")
    w, h = int(fields[1]), int(fields[2])
    rgb = data[i + 1:i + 1 + w * h * 3]
    if len(rgb) != w * h * 3:
        raise ValueError(f"{path}: short pixel data")
    return w, h, rgb


def write_ppm_crop(path, rgb, width, rect):
    x, y, w, h = rect
    out = bytearray(f"P6\n{w} {h}\n255\n".encode())
    for row in range(y, y + h):
        o = (row * width + x) * 3
        out += rgb[o:o + w * 3]
    with open(path, "wb") as f:
        f.write(out)


def bar_rows_pt(geo):
    """The y (points) of the rows the frame score samples: the middle of the bars above and below
    the text panel."""
    top = geo["bars_top_pt"]
    px, py, pw, ph = geo["panel_pt"]
    height = geo["display_pt"][1]
    return [top + (py - top) / 2, py + ph + (height - py - ph) / 2]


def frame_score(rgb, width, height, geo, counter, edge_pt=1.5, luma_cut=70):
    """Share of sampled pixels in the moving bars whose class (bar or background) matches what the
    source drew for COUNTER; pixels within EDGE_PT of a bar edge are skipped (scaling)."""
    scale = width / geo["display_pt"][0]
    bar, period = geo["bar_pt"], geo["bar_pt"] * 2
    start = -bar + (counter * geo["step_pt"]) % period
    px, py, pw, ph = geo["panel_pt"]
    match = total = 0
    for y_pt in bar_rows_pt(geo):
        y = int(y_pt * scale)
        if not 0 <= y < height:
            continue
        for x in range(width):
            x_pt = (x + 0.5) / scale
            if px <= x_pt < px + pw and py <= y_pt < py + ph:
                continue
            rel = (x_pt - start) % period
            if min(rel, abs(rel - bar), period - rel) < edge_pt:
                continue
            o = (y * width + x) * 3
            r, g, b = rgb[o], rgb[o + 1], rgb[o + 2]
            is_bar = (r * 299 + g * 587 + b * 114) // 1000 >= luma_cut
            match += is_bar == (rel < bar)
            total += 1
    return round(match / total, 4) if total else None


def panel_rect_px(geo, width, height):
    scale = width / geo["display_pt"][0]
    x, y, w, h = (int(round(v * scale)) for v in geo["panel_pt"])
    x, y = max(0, x), max(0, y)
    return x, y, min(w, width - x), min(h, height - y)


def score_frame(path, geo, origin, cell, ocr=None):
    """The frame-score result for one snapshot: counter, frame_score, text_cer (or *_null)."""
    width, height, rgb = read_ppm(path)
    counter = read_marker_rgb(rgb, width, origin, cell)
    out = {"frame": [width, height], "counter": counter}
    if counter is None:
        out["frame_null"] = "no readable marker in the decoded frame"
        return out
    if not geo.get("tick_driven"):
        out["frame_null"] = "the marker ran without --tick, so the scene is not tied to its counter"
        return out
    out["frame_score"] = frame_score(rgb, width, height, geo, counter)
    # A lagging scene shows here: the score against the frame before, for diagnosis.
    out["frame_score_prev"] = frame_score(rgb, width, height, geo, counter - 1)
    if not ocr:
        out["text_null"] = "no screen-eval-ocr on the viewing Mac (pass --tools)"
        return out
    crop = path + ".panel.ppm"
    truth = path + ".truth.txt"
    write_ppm_crop(crop, rgb, width, panel_rect_px(geo, width, height))
    try:
        for key, n in (("text_cer", counter), ("text_cer_prev", counter - 1)):
            with open(truth, "w", encoding="utf8") as f:
                f.write(motion_truth(n, geo["lines"]) + "\n")
            p = subprocess.run([ocr, crop, crop, truth], capture_output=True, text=True, timeout=60)
            if p.returncode != 0:
                out["text_null"] = f"screen-eval-ocr failed: {p.stderr.strip()[-200:]}"
                break
            try:
                out[key] = json.loads(p.stdout).get("viewer_cer_vs_truth")
            except ValueError:
                out["text_null"] = "screen-eval-ocr printed no JSON"
                break
    finally:
        for f in (crop, truth):
            if os.path.exists(f):
                os.unlink(f)
    return out


def cmd_frame_score(args):
    try:
        out = score_frame(args.ppm, json.loads(args.geometry), tuple(args.origin), args.cell,
                          args.ocr if args.ocr and os.path.exists(args.ocr) else None)
    except (OSError, ValueError) as e:
        out = {"frame_null": f"no decoded frame: {e}"}
    finally:
        if args.delete and os.path.exists(args.ppm):
            os.unlink(args.ppm)
    print(json.dumps(out))


def motion_geometry(marker_log):
    """The marker's `motion-geometry {JSON}` line, or None (a marker that predates it)."""
    for line in marker_log.splitlines():
        if line.startswith("motion-geometry "):
            try:
                return json.loads(line[len("motion-geometry "):])
            except ValueError:
                return None
    return None


# --- marker reading (RGB framebuffer) ---------------------------------------------------


def read_marker_rgb(rgb, width, origin, cell):
    """The marker counter from an RGB framebuffer (3 bytes a pixel), or None."""
    ox, oy = origin
    y = oy + cell // 2
    bits = []
    for i in range(CELLS):
        x = ox + i * cell + cell // 2
        o = (y * width + x) * 3
        if o + 2 >= len(rgb):
            return None
        r, g, b = rgb[o], rgb[o + 1], rgb[o + 2]
        luma = (r * 299 + g * 587 + b * 114) // 1000
        if 64 < luma < 192:
            return None  # mid-gray: not a marker cell
        bits.append(luma >= 128)
    if tuple(bits[16:]) != GUARD:
        return None
    return sum(1 << i for i, on in enumerate(bits[:16]) if on)


# --- the clock probe --------------------------------------------------------------------


# The longest one clock probe runs on the viewer; its control call gets this plus a margin.
CLOCK_PROBE_SECONDS = 20.0


CLIP_PREFIX = "cmux-vs-clip-"


def clip_echo_step(read, write, last):
    """One poll of `clip-echo`: when the clipboard holds a new text starting with CLIP_PREFIX (the
    viewer's `cmux-rd bench --input clipboard` probe, put there by the host), copy "ack:" + text.
    The echo does not start with the prefix, so it is never answered again. Returns the text seen."""
    text = read()
    if text is not None and text != last and text.startswith(CLIP_PREFIX):
        write("ack:" + text)
    return text


def cmd_clip_echo(args):
    """The shared Mac's other app for the clipboard leg: polls the pasteboard (pbpaste) and answers
    each probe, so one sample proves both directions: the viewer's text reached this clipboard,
    and a text set here reached the viewer. Runs inside the rig, in the GUI session's pasteboard."""
    def read():
        try:
            return subprocess.run(["pbpaste"], capture_output=True, timeout=2).stdout.decode("utf-8", "replace")
        except (OSError, subprocess.TimeoutExpired):
            return None

    def write(text):
        subprocess.run(["pbcopy"], input=text.encode(), timeout=2, check=False)

    end, last = time.time() + args.seconds, None
    print("clip-echo ready", flush=True)
    while time.time() < end:
        last = clip_echo_step(read, write, last)
        time.sleep(args.every_ms / 1000)


def cmd_clock_serve(args):
    if getattr(args, "tcp", False):
        return clock_serve_tcp(args)
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((args.bind, args.port))
    print(json.dumps({"listening": s.getsockname()[1]}), flush=True)
    end = time.time() + args.seconds
    refused = False
    while time.time() < end:
        r, _, _ = (_readable([s, sys.stdin], 0.5), [], [])
        if sys.stdin in r and not os.read(sys.stdin.fileno(), 4096):
            return  # the orchestrator went away
        if s not in r:
            continue
        data, peer = s.recvfrom(64)
        try:
            s.sendto(data[:8] + struct.pack("!Q", mono_ns()), peer)
        except OSError as e:
            # A refused reply (macOS Local Network privacy: Errno 65 for a process started over ssh) was silent:
            # the probe saw only "no clock replies". Say it once on stdout; clock_once reads it into its error.
            if not refused:
                print(json.dumps({"reply_error": f"{type(e).__name__}: {e}", "to": peer[0]}), flush=True)
            refused = True


CLOCK_REPLY_REFUSED = (
    "macOS Local Network privacy refused the host's UDP clock reply: a /usr/bin/python3 started over ssh has no "
    "Local Network grant. The clock retries over TCP (an accepted socket's reply gets through).")


LOCALNET_FIX = (
    "macOS Local Network privacy refuses this process sends to the LAN (Errno 65, EHOSTUNREACH): a launchd "
    "job's own processes get no prompt and so no grant. The pair job runs both LAN halves inside "
    "CmuxScreenEvalLauncher.app; allow that app once at this Mac's console (the prompt it raises on its first "
    "LAN send, or System Settings > Privacy & Security > Local Network).")


def default_gateway():
    """This Mac's default gateway (a LAN address every Mac on the office LAN has), or None."""
    try:
        out = subprocess.run(["route", "-n", "get", "default"], capture_output=True, text=True,
                             timeout=5).stdout
    except (OSError, subprocess.TimeoutExpired):
        return None
    m = re.search(r"gateway:\s*(\S+)", out)
    return m.group(1) if m else None


def localnet_probe(to=None, sock_factory=None):
    """Whether this process may send UDP to the LAN address TO (default: the gateway). macOS Local
    Network privacy answers a refused send at once with EHOSTUNREACH, so three datagrams to the
    discard port tell `denied` from `ok` without the other side answering. The cmux media path is
    UDP; the TCP the peer and clock calls ride is accepted on the other Mac, so it never showed this."""
    to = to or default_gateway()
    if not to:
        return {"localnet": "unknown", "error": "no LAN address to send to"}
    s = (sock_factory or socket.socket)(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        for _ in range(3):
            s.sendto(b"cmux-localnet-probe", (to, 9))
            time.sleep(0.02)
    except OSError as e:
        if e.errno == errno.EHOSTUNREACH:
            return {"localnet": "denied", "to": to, "error": f"[Errno {e.errno}] {e.strerror}", "fix": LOCALNET_FIX}
        return {"localnet": "unknown", "to": to, "error": f"{type(e).__name__}: {e}"}
    finally:
        s.close()
    return {"localnet": "ok", "to": to}


def cmd_localnet_probe(args):
    print(json.dumps(localnet_probe(args.to)), flush=True)


def clock_serve_tcp(args):
    """clock-serve --tcp: the same 8-byte question and 16-byte answer over one TCP connection at a
    time. A fleet pair job runs it on the viewer, so the host dials in over the path its peer-serve
    calls already use: macOS Local Network privacy refuses a UDP send from a cmux-ci step to a LAN
    peer (Errno 65), and UDP over the tailnet got no answer, while an accepted TCP socket replies."""
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((args.bind, args.port))
    s.listen(4)
    print(json.dumps({"listening": s.getsockname()[1], "tcp": True}), flush=True)
    end = time.time() + args.seconds
    conns = []
    while time.time() < end:
        r, _, _ = (_readable([s, sys.stdin] + conns, 0.5), [], [])
        if sys.stdin in r and not os.read(sys.stdin.fileno(), 4096):
            return  # the orchestrator went away
        for c in r:
            if c is s:
                conn, _ = s.accept()
                conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                conns.append(conn)
            elif c in conns:
                data = recv_exact(c, 8)
                if data is None:
                    conns.remove(c)
                    c.close()
                    continue
                c.sendall(data + struct.pack("!Q", mono_ns()))


def recv_exact(sock, n):
    """N bytes from a stream socket, or None when the peer closed first."""
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            return None
        buf += chunk
    return buf


def cmd_clock_probe(args):
    host, port = args.addr.rsplit(":", 1)
    if getattr(args, "tcp", False):
        return clock_probe_tcp(args, host, int(port))
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(0.5)
    best = None
    rtts = []
    misses = 0
    # A deadline, not only a count: on a lossy link each miss costs the 0.5 s socket timeout, so
    # 200 probes could outlast the control call's own timeout and end the run with no offset.
    deadline = time.time() + args.max_seconds
    for i in range(args.count):
        if time.time() >= deadline:
            break
        t0 = mono_ns()
        s.sendto(struct.pack("!Q", i), (host, int(port)))
        try:
            data, _ = s.recvfrom(64)
        except socket.timeout:
            misses += 1
            if misses >= 10 and not rtts:
                break  # nothing is answering
            continue
        t1 = mono_ns()
        if struct.unpack("!Q", data[:8])[0] != i:
            continue
        th = struct.unpack("!Q", data[8:16])[0]
        rtt = t1 - t0
        rtts.append(rtt / 1e6)
        # host clock minus viewer clock, at the midpoint of the exchange
        offset = th - (t0 + rtt // 2)
        if best is None or rtt < best[0]:
            best = (rtt, offset)
        time.sleep(args.gap_ms / 1000.0)
    if best is None:
        print(json.dumps({"error": "no clock replies"}))
        sys.exit(2)
    print(json.dumps({"offset_ns": best[1], "rtt_min_ms": best[0] / 1e6,
                      "rtt_ms": summary(rtts), "replies": len(rtts)}))


def clock_probe_tcp(args, host, port):
    """clock-probe --tcp: ask clock-serve --tcp over one connection; the same JSON as the UDP probe
    (offset_ns is the server's clock minus this Mac's)."""
    deadline = time.time() + args.max_seconds
    try:
        s = socket.create_connection((host, port), timeout=5)
    except OSError as e:
        print(json.dumps({"error": f"clock connect: {e}"}))
        sys.exit(2)
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    s.settimeout(2)
    best = None
    rtts = []
    try:
        for i in range(args.count):
            if time.time() >= deadline:
                break
            t0 = mono_ns()
            s.sendall(struct.pack("!Q", i))
            data = recv_exact(s, 16)
            t1 = mono_ns()
            if data is None or struct.unpack("!Q", data[:8])[0] != i:
                break
            th = struct.unpack("!Q", data[8:16])[0]
            rtt = t1 - t0
            rtts.append(rtt / 1e6)
            offset = th - (t0 + rtt // 2)
            if best is None or rtt < best[0]:
                best = (rtt, offset)
            time.sleep(args.gap_ms / 1000.0)
    except OSError:
        pass
    finally:
        s.close()
    if best is None:
        print(json.dumps({"error": "no clock replies"}))
        sys.exit(2)
    print(json.dumps({"offset_ns": best[1], "rtt_min_ms": best[0] / 1e6,
                      "rtt_ms": summary(rtts), "replies": len(rtts)}))


# --- the rig: the shared Mac's side, inside an app with the grants ------------------------

SERVE_FLAGS = {"--profile": ("high", "baseline"), "--codec": ("videotoolbox", "openh264")}
MARKER_FLAGS = ("--motion", "--tick", "--verbose", "--metal")
# `run --host-arg` / `--viewer-arg`: the only extra flags a run passes to `cmux-rd serve` and to
# `cmux-rd bench`, checked here and again by the rig (the rig command runs on a fleet Mac). Each
# maps to the pattern of its value, or None for a switch, which is sent as `--flag 1` (cmux-rd's
# options all take a value; `--flag=0` turns a switch off).
NUMBER = r"[0-9]{1,9}"
HOST_ARGS = {"--resolution-ladder": None, "--max-qp": NUMBER, "--max-kbps": NUMBER,
             "--stats-every-ms": NUMBER}
VIEWER_ARGS = {"--caps": r"[a-z0-9._-]+(,[a-z0-9._-]+)*"}
# `run --host-env NAME=VALUE`: the only environment a run sets on `cmux-rd serve` beyond its own
# timing and loss variables, checked here and again by the rig. Both are cmux-rd-host's
# measurement switches (mac/capture.rs): the ScreenCaptureKit surface-pool depth, and the raise of
# the captured display to its fastest refresh for the serve process.
# The third is cmux-encode's (videotoolbox.rs power_efficiency): VideoToolbox's
# MaximizePowerEfficiency hint, 1 on, 0 off (unset: the shipping default).
HOST_ENV = {"CMUX_RD_SCK_QUEUE_DEPTH": r"[3-8]", "CMUX_RD_MAC_MAX_REFRESH": r"[01]",
            "CMUX_RD_VT_POWER_EFFICIENT": r"[01]",
            # cmux-encode videotoolbox.rs: ultra's frame-size guard on or off, and a fixed ultra QP floor.
            "CMUX_RD_VT_ULTRA_GUARD": r"on|off", "CMUX_RD_VT_ULTRA_MIN_QP": r"[1-9]|[1-4][0-9]|5[01]",
            # ... an ultra QP ceiling, ultra without speed over quality, and ultra's Quality hint.
            "CMUX_RD_VT_ULTRA_MAX_QP": r"[1-9]|[1-4][0-9]|5[01]", "CMUX_RD_VT_ULTRA_SPEED": r"[01]",
            "CMUX_RD_VT_ULTRA_QUALITY": r"[01]|1\.0|0\.[0-9]{1,2}",
            # ... and ultra's spend ceiling on or off.
            "CMUX_RD_VT_ULTRA_SPEND": r"on|off"}


def checked_env(items):
    """{NAME: VALUE} for ITEMS (`NAME=VALUE`), each NAME in HOST_ENV with a VALUE matching its
    pattern, none twice; anything else raises ValueError."""
    env = {}
    for item in items or []:
        name, sep, value = str(item).partition("=")
        if name not in HOST_ENV:
            raise ValueError(f"--host-env {item!r}: {name} is not allowed "
                             f"(allowed: {', '.join(sorted(HOST_ENV))})")
        if not sep or not re.fullmatch(HOST_ENV[name], value):
            raise ValueError(f"--host-env {item!r}: {name} needs a value matching {HOST_ENV[name]}")
        if name in env:
            raise ValueError(f"--host-env {item!r}: {name} given twice")
        env[name] = value
    return env


def test_loss_pct(value):
    """`run --host-test-loss PCT` as the string the host's CMUX_RD_TEST_LOSS_PCT gets: a number
    above 0 and at most 100 (cmux-rd-host's test_loss.rs drops that share of video and parity
    datagrams after the loss meter counts them sent, so the host measures it as loss). The
    dummynet `plr` of a mac-holds.sh hold can leave a run with 0 % measured loss while its
    delay applies; this needs no shaper and no sudo. Anything else raises ValueError."""
    pct = float(value)
    if not 0 < pct <= 100:
        raise ValueError(f"--host-test-loss {value!r}: not above 0 and at most 100")
    return f"{pct:g}"


def checked_args(items, allowed, what):
    """The argv for ITEMS (`--flag`, `--flag=VALUE` or `--flag VALUE`), each flag in ALLOWED
    with a value matching its pattern; anything else raises ValueError naming WHAT."""
    argv, seen = [], set()
    for item in items or []:
        if not isinstance(item, str):
            raise ValueError(f"--{what}-arg {item!r}: not a string")
        flag, sep, value = item.strip().replace(" ", "=", 1).partition("=")
        if flag not in allowed:
            raise ValueError(f"--{what}-arg {item!r}: {flag} is not allowed "
                             f"(allowed: {', '.join(sorted(allowed))})")
        if flag in seen:
            raise ValueError(f"--{what}-arg {item!r}: {flag} given twice")
        seen.add(flag)
        pattern = allowed[flag]
        if pattern is None:
            if sep and value not in ("0", "1"):
                raise ValueError(f"--{what}-arg {item!r}: {flag} is a switch (no value, or =0/=1)")
            argv += [flag, value if sep else "1"]
        elif not sep or not re.fullmatch(pattern, value):
            raise ValueError(f"--{what}-arg {item!r}: {flag} needs a value matching {pattern}")
        else:
            argv += [flag, value]
    return argv


def rig_paths(root):
    root = os.path.expanduser(root)
    return root, os.path.join(root, "bin"), os.path.join(root, "state")


def peer_relay_target(to):
    """The viewer half's peer-serve URL a relay may forward to: http://IPv4:port on a private address."""
    m = re.fullmatch(r"http://(\d{1,3}(?:\.\d{1,3}){3}):(\d{1,5})/?", to or "")
    if not m or not 0 < int(m.group(2)) < 65536:
        raise ValueError(f"peer_relay: to= is http://IPv4:port, not {to!r}")
    ip = ipaddress.ip_address(m.group(1))
    if not (ip.is_private or ip.is_loopback):
        raise ValueError(f"peer_relay: {ip} is not a LAN address")
    return f"http://{ip}:{int(m.group(2))}"


def start_peer_relay(procs, state, to):
    """Start `peer-relay` as the rig's child, so its LAN socket carries the launcher app's Local Network
    grant (the step's own python gets EHOSTUNREACH under macOS Local Network privacy: 2026-11-29, a pair host
    half "SSVP peer ... [Errno 65] No route to host" while the viewer half served). Reply with its port."""
    target = peer_relay_target(to)
    port_file = os.path.join(state, "relay.port")
    with contextlib.suppress(FileNotFoundError):
        os.unlink(port_file)
    log = open(os.path.join(state, "relay.log"), "w")
    procs["peer_relay"] = p = subprocess.Popen(
        [sys.executable, "-I", os.path.abspath(__file__), "peer-relay", "--to", target, "--port-file", port_file],
        stdin=subprocess.DEVNULL, stdout=log, stderr=log)
    log.close()
    deadline = time.time() + 10
    while time.time() < deadline:
        with contextlib.suppress(OSError, ValueError):
            return {"ok": True, "port": int(open(port_file).read()), "to": target,
                    "localnet": localnet_probe(target.split("//")[1].split(":")[0])}
        if p.poll() is not None:
            break
        time.sleep(0.05)
    return {"ok": False, "error": "peer-relay did not start: " + open(os.path.join(state, "relay.log")).read()[-400:]}


def cmd_peer_relay(args):
    """Forward POST /run and /done on 127.0.0.1 to the viewer half's peer-serve (--to), from this process: the
    rig starts it inside CmuxScreenEvalLauncher.app so the LAN dial has that app's Local Network grant. An
    upstream connect error answers 502 with its text (PeerRemote retries it; the pair script counts Errno 65)."""
    import http.server
    import urllib.error
    import urllib.request
    target = peer_relay_target(args.to)

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def reply(self, code, data, ctype="application/json"):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_POST(self):
            if self.path not in ("/run", "/done"):
                self.reply(404, b"{}")
                return
            body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            timeout = 40.0
            with contextlib.suppress(ValueError, TypeError, AttributeError):
                timeout = float(json.loads(body or b"{}").get("timeout") or 120) + 30
            headers = {k: self.headers[k] for k in ("X-Eval-Token", "Content-Type") if self.headers.get(k)}
            req = urllib.request.Request(target + self.path, data=body, method="POST", headers=headers)
            try:
                with urllib.request.urlopen(req, timeout=timeout) as resp:
                    self.reply(resp.status, resp.read(), resp.headers.get("Content-Type") or "application/json")
            except urllib.error.HTTPError as e:
                self.reply(e.code, e.read() or b"{}")
            except OSError as e:
                self.reply(502, json.dumps({"relay": f"{target}: {e} ({e!r})"}).encode())

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    tmp = args.port_file + ".tmp"
    with open(tmp, "w") as f:
        f.write(str(server.server_address[1]))
    os.replace(tmp, args.port_file)
    print(f"peer-relay: 127.0.0.1:{server.server_address[1]} -> {target}", flush=True)
    server.serve_forever()


def cmd_rig(args):
    root, bindir, state = rig_paths(args.root)
    os.makedirs(state, exist_ok=True)
    os.chmod(root, 0o700)
    os.chmod(state, 0o700)
    path = os.path.join(state, "rig.sock")
    if os.path.exists(path):
        os.unlink(path)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(path)
    os.chmod(path, 0o600)
    srv.listen(4)
    procs = {}
    timing = os.path.join(state, "timing.jsonl")

    def stop(name):
        p = procs.pop(name, None)
        if p and p.poll() is None:
            p.terminate()
            try:
                p.wait(timeout=3)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()

    def quit_rig(*_):
        for name in list(procs):
            stop(name)
        try:
            os.unlink(path)
        except OSError:
            pass
        sys.exit(0)

    signal.signal(signal.SIGTERM, quit_rig)
    signal.signal(signal.SIGHUP, quit_rig)
    print("rig ready: " + path, flush=True)
    while True:
        conn, _ = srv.accept()
        f = conn.makefile("rwb", buffering=0)
        try:
            req = json.loads(f.readline() or b"{}")
        except ValueError:
            f.close()
            conn.close()
            continue
        cmd = req.get("cmd")
        reply = {"ok": True}
        try:
            if cmd == "ping":
                reply["pid"] = os.getpid()
            elif cmd == "localnet":
                reply["localnet"] = localnet_probe(req.get("to") if isinstance(req.get("to"), str) else None)
            elif cmd == "peer_relay":
                stop("peer_relay")
                reply = start_peer_relay(procs, state, req.get("to"))
            elif cmd == "marker":
                stop("marker")
                flags = [x for x in req.get("flags", []) if x in MARKER_FLAGS]
                log = os.path.join(state, "marker.log")
                out = open(log, "w")
                procs["marker"] = subprocess.Popen([os.path.join(bindir, "cmux-rd-marker"), *flags],
                                                   stdout=out, stderr=out)
                out.close()  # the child holds its own copy
                reply = wait_marker(procs["marker"], log)
            elif cmd == "serve":
                stop("serve")
                argv = [os.path.join(bindir, "cmux-rd"), "serve"]
                for k, v in (req.get("flags") or {}).items():
                    if k in SERVE_FLAGS and v in SERVE_FLAGS[k]:
                        argv += [k, v]
                argv += checked_args(req.get("args"), HOST_ARGS, "host")  # refused, not dropped
                bind = req.get("link_bind")
                if bind:
                    socket.inet_aton(bind)  # an IPv4 literal, or this request fails
                    argv += ["--link-bind", f"{bind}:0"]
                env = dict(os.environ)
                env.update(checked_env(req.get("env")))  # refused, not dropped
                if req.get("test_loss_pct") is not None:
                    env["CMUX_RD_TEST_LOSS_PCT"] = test_loss_pct(req["test_loss_pct"])
                if req.get("timing"):
                    open(timing, "w").close()
                    env["CMUX_RD_TIMING_LOG"] = timing
                err = open(os.path.join(state, "serve.err"), "w")
                p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=err, env=env)
                procs["serve"] = p
                bridge(conn, p)
                stop("serve")
                f.close()
                conn.close()
                continue
            elif cmd == "clip_echo":
                stop("clip_echo")
                log = open(os.path.join(state, "clip-echo.log"), "w")
                procs["clip_echo"] = subprocess.Popen(
                    [sys.executable, os.path.abspath(__file__), "clip-echo",
                     "--seconds", str(min(max(int(req.get("seconds") or 600), 1), 3600))],
                    stdout=log, stderr=log)
                log.close()
                reply["pid"] = procs["clip_echo"].pid
            elif cmd == "commits":
                # The marker app's `commit N T_US` lines (--verbose) since its last start.
                reply["commits"] = marker_commits(os.path.join(state, "marker.log"))
            elif cmd == "timing":
                lines = []
                if os.path.exists(timing):
                    with open(timing) as tf:
                        lines = [json.loads(x) for x in tf if x.strip()]
                    open(timing, "w").close()
                reply["lines"] = lines
            elif cmd == "stop":
                # A leg's stop ends what that leg started (marker, serve, observe), not the peer_relay: the
                # pair script starts the relay once for every leg, so stopping it here refused every leg after
                # the first (2026-11-30, A3 pair: key ran, then click, scroll and clipboard got
                # "peer at http://127.0.0.1:65017 unreachable ... Connection refused"). quit still ends it.
                for name in list(procs):
                    if name != "peer_relay":
                        stop(name)
            elif cmd == "quit":
                f.write((json.dumps(reply) + "\n").encode())
                f.close()
                conn.close()
                quit_rig()
            else:
                reply = {"ok": False, "error": "unknown command"}
        except Exception as e:  # noqa: BLE001 - one bad request never ends the rig
            reply = {"ok": False, "error": repr(e)}
        try:
            f.write((json.dumps(reply) + "\n").encode())
        except OSError:
            pass
        f.close()
        conn.close()


def bridge(conn, p):
    """Socket <-> process stdio until either side ends."""
    out = p.stdout.fileno()
    sock = conn.fileno()
    while p.poll() is None:
        r, _, _ = (_readable([sock, out], 0.5), [], [])
        if sock in r:
            data = os.read(sock, 65536)
            if not data:
                try:
                    p.stdin.write(b'{"stop":true}\n')
                    p.stdin.flush()
                except OSError:
                    pass
                break
            p.stdin.write(data)
            p.stdin.flush()
        if out in r:
            data = os.read(out, 65536)
            if not data:
                break
            conn.sendall(data)


def cmd_rig_call(args):
    _, _, state = rig_paths(args.root)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(os.path.join(state, "rig.sock"))
    s.sendall((args.request + "\n").encode())
    if json.loads(args.request).get("cmd") != "serve":
        data = b""
        while not data.endswith(b"\n"):
            chunk = s.recv(1 << 20)
            if not chunk:
                break
            data += chunk
        sys.stdout.write(data.decode())
        return
    inp = sys.stdin.fileno()
    while True:
        r, _, _ = (_readable([inp, s]), [], [])
        if inp in r:
            data = os.read(inp, 65536)
            if not data:
                s.shutdown(socket.SHUT_WR)
                inp = -1
            else:
                s.sendall(data)
        if s in r:
            data = s.recv(65536)
            if not data:
                return
            os.write(1, data)
        if inp == -1:
            # stdin closed: drain the rest of the host's output, then end
            while True:
                data = s.recv(65536)
                if not data:
                    return
                os.write(1, data)


# --- the cmux NEXT app as the viewer (viewing Mac; `run --app-viewer`) ---------------------

APP_CHANNELS = (("com.cmuxterm.app.nightly", "nightly"), ("com.cmuxterm.app.rc", "rc"),
                ("com.cmuxterm.app.staging", "staging"))
APP_DEBUG_BUNDLE = "com.cmuxterm.app.debug"
APP_ENV = re.compile(r"CMUX_[A-Z0-9_]+=[^\n]*")
LEDGER_LINE = "stage ledger: "
APP_PROFILE = {"standard": "balanced", "ultra": "ultra"}  # --encode-profile -> the app's setting
RIG_APPS = {"cmux-next": "/Applications/cmux NEXT.app"}  # --rig-launch -> the app the rig starts in
APP_LOG_SUBSYSTEM = "com.cmuxterm.app.next"  # RemoteRdStreamTransport's Logger
APP_LOG_CATEGORY = "remote-view-rd"
# The app's Mac Screen path, both ends: the viewer pane and its hub session (mac-screen*), the
# host's hub serve (mac-screen-hub-host, "screen host failed: ...") and capture helper, the hub
# itself and the staged signed helper. A presented leg with no picture keeps these lines from
# both Macs, since the pane's own row says only stream_failed when the host sends no reason.
APP_DIAG_CATEGORIES = ("mac-screen", "mac-screen-session", "mac-screen-stream", "mac-screen-rd",
                       "mac-screen-hub-host", "mac-screen-rd-host", "mac-screen-helper",
                       "mac-display-capture", "device-hub", "share-host-device", "signed-helper",
                       APP_LOG_CATEGORY)
APP_DIAG_MAX_LINES = 150
APP_DIAG_LINE_CHARS = 400


def app_slug(raw):
    """ControlSocketPath.sanitize: lowercase, [^a-z0-9]+ -> '-', trimmed; None when empty."""
    slug = re.sub(r"[^a-z0-9]+", "-", raw.lower()).strip("-")
    return slug or None


def app_socket_paths(bundle_id, home):
    """The control socket of the app with BUNDLE_ID (ControlSocketPath.swift), most likely first:
    the state-folder path and its /tmp name (the app keeps a symlink there). Release: one path."""
    bundle = (bundle_id or "").strip()
    old = None
    for channel_id, channel in APP_CHANNELS:
        if bundle == channel_id:
            old = f"/tmp/cmux-{channel}.sock"
        elif bundle.startswith(channel_id + ".") and app_slug(bundle[len(channel_id) + 1:]):
            old = f"/tmp/cmux-{channel}-{app_slug(bundle[len(channel_id) + 1:])}.sock"
    if old is None and bundle.startswith(APP_DEBUG_BUNDLE + ".") and app_slug(bundle[len(APP_DEBUG_BUNDLE) + 1:]):
        old = f"/tmp/cmux-debug-{app_slug(bundle[len(APP_DEBUG_BUNDLE) + 1:])}.sock"
    if old is None and bundle == APP_DEBUG_BUNDLE:
        old = "/tmp/cmux-debug.sock"
    # NEXT's own state folder (since 11-24), then the /tmp link, then classic's folder, where an app
    # from before the move put it (ControlSocketPath.stateDirectoryBefore). A stale socket left in
    # the classic folder must not come first: the app-viewer leg waited 120 s on one (12-11).
    fits = lambda path: len(path.encode()) <= 103  # sun_path
    name = "cmux.sock" if old is None else old[len("/tmp/"):]
    next_, before = (os.path.join(home, ".local/state", d, name) for d in ("cmux-next", "cmux"))
    return [path for path in (next_, old, before) if path and (path == old or fits(path))]


def app_bundle_id(app):
    import plistlib
    with open(os.path.join(app, "Contents", "Info.plist"), "rb") as f:
        return plistlib.load(f).get("CFBundleIdentifier")


def app_named_socket(app):
    """The control socket APP's own LSEnvironment names (CMUX_NEXT_SOCKET_PATH, which LaunchIdentity reads):
    a side copy (scripts/cmux-next/side-instance.sh) listens there, not at its bundle id's path. [] when none."""
    import plistlib
    try:
        with open(os.path.join(app, "Contents", "Info.plist"), "rb") as f:
            path = (plistlib.load(f).get("LSEnvironment") or {}).get("CMUX_NEXT_SOCKET_PATH")
    except (OSError, ValueError, plistlib.InvalidFileException):
        return []
    return [path] if isinstance(path, str) and path else []


def app_call(paths, method, params=None, timeout=60):
    """One request on the app's control socket (the socket the `cmux` CLI uses): its result, or
    {"error"}. Needs an automation-mode socket (CMUX_NEXT_SOCKET_MODE=automation)."""
    last = "no socket"
    for path in paths:
        if not os.path.exists(path):
            continue
        try:
            conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            conn.settimeout(timeout)
            conn.connect(path)
            conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
            buf = b""
            while not buf.endswith(b"\n"):
                chunk = conn.recv(1 << 22)
                if not chunk:
                    break
                buf += chunk
            conn.close()
            reply = json.loads(buf)
            return reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
        except (OSError, ValueError) as e:
            last = f"{path}: {e}"
    return {"error": last}


def parse_locate(text):
    """screen-eval-marker-locate's `origin X,Y cell C at X,Y` as (origin, cell, at), or None."""
    m = re.search(r"origin (\d+,\d+) cell (\d+) at (\d+,\d+)", text or "")
    return (m.group(1), int(m.group(2)), m.group(3)) if m else None


def app_ledger_from_log(ndjson):
    """The newest `stage ledger:` line (RemoteRdStreamTransport, every 5 s: the session so far)
    in `log show --style ndjson` output, as the ledger dict, and how many there were."""
    found, last = 0, None
    for line in (ndjson or "").splitlines():
        try:
            msg = json.loads(line).get("eventMessage") or ""
        except (ValueError, AttributeError):
            continue
        if not msg.startswith(LEDGER_LINE):
            continue
        try:
            ledger = json.loads(msg[len(LEDGER_LINE):])
        except ValueError:
            continue
        found += 1
        last = ledger
    return last, found


def app_diag_predicate(categories=APP_DIAG_CATEGORIES):
    """The `log show` predicate for the app's Mac Screen categories (APP_DIAG_CATEGORIES)."""
    cats = ", ".join(f'"{c}"' for c in categories)
    return f'subsystem == "{APP_LOG_SUBSYSTEM}" AND category IN {{{cats}}}'


def app_diag_lines(text, max_lines=APP_DIAG_MAX_LINES, line_chars=APP_DIAG_LINE_CHARS):
    """The newest MAX_LINES log lines of `log show --style compact` TEXT, each cut to LINE_CHARS,
    and how many there were (its header line and blank lines are not counted)."""
    lines = [ln[:line_chars] for ln in (text or "").splitlines()
             if ln.strip() and not ln.startswith(("Timestamp", "Filtering the log data"))]
    return lines[-max_lines:], len(lines)


# The on-screen windows of the viewing Mac as JSON (CGWindowListCopyWindowInfo; titles need the
# Screen Recording grant observe already holds). Run with `swift FILE`: always on a Mac.
SS_WINDOWS_SWIFT = r"""
import CoreGraphics
import Foundation
let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
let list = (CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]]) ?? []
var out: [[String: Any]] = []
for w in list {
    let b = (w[kCGWindowBounds as String] as? [String: Any]) ?? [:]
    out.append(["owner": w[kCGWindowOwnerName as String] as? String ?? "",
                "pid": w[kCGWindowOwnerPID as String] as? Int ?? 0,
                "window": w[kCGWindowNumber as String] as? Int ?? 0,
                "title": w[kCGWindowName as String] as? String ?? "",
                "layer": w[kCGWindowLayer as String] as? Int ?? 0,
                "w": b["Width"] as? Double ?? 0, "h": b["Height"] as? Double ?? 0])
}
let data = try! JSONSerialization.data(withJSONObject: out)
print(String(data: data, encoding: .utf8)!)
"""
SCREEN_SHARING_OWNER = "Screen Sharing"


def vnc_url(user, password, host):
    """vnc://USER:PASS@HOST for Screen Sharing.app, each part percent-quoted."""
    from urllib.parse import quote
    return f"vnc://{quote(user, safe='')}:{quote(password, safe='')}@{host}"


def redact_vnc(text):
    """TEXT with any vnc:// URL's password replaced: never log or print it."""
    return re.sub(r"(vnc://[^:/@\s]*:)[^@\s]*@", r"\1***@", text or "")


def screen_sharing_window(windows, host, exclude=(), launched=()):
    """The Screen Sharing.app window showing HOST in WINDOWS (SS_WINDOWS_SWIFT's list, front to
    back): its {pid, window, title}, the frontmost normal-layer window owned by Screen Sharing
    whose title names HOST, skipping ids in EXCLUDE (there before). None when none names HOST:
    an unnamed window could be another host's, so it is never picked."""
    ours = [w for w in windows or [] if isinstance(w, dict) and w.get("owner") == SCREEN_SHARING_OWNER
            and w.get("layer") == 0 and w.get("window") and w["window"] not in exclude
            and (w.get("w") or 0) >= 200 and (w.get("h") or 0) >= 200]
    named = [w for w in ours if host and host in (w.get("title") or "")]
    if named:
        return {**{k: named[0][k] for k in ("pid", "window", "title")}, "matched": "title"}
    fresh = [w for w in ours if w.get("pid") in set(launched or ())]
    if len(fresh) == 1 and not any(w.get("title") for w in ours):
        return {**{k: fresh[0][k] for k in ("pid", "window", "title")}, "matched": "launched pid"}
    return None


def screen_sharing_pids():
    """The pids of every Screen Sharing.app process on this Mac (`pgrep -x`)."""
    p = subprocess.run(["pgrep", "-x", SCREEN_SHARING_OWNER], capture_output=True, text=True, timeout=30)
    if p.returncode not in (0, 1):  # 1: none runs
        raise RuntimeError(f"pgrep: exit {p.returncode}: {p.stderr.strip()[-200:]}")
    return {int(x) for x in p.stdout.split() if x.strip().isdigit()}


def list_windows(state):
    """SS_WINDOWS_SWIFT's list on this Mac."""
    src = os.path.join(state, "ss-windows.swift")
    with open(src, "w") as f:
        f.write(SS_WINDOWS_SWIFT)
    p = subprocess.run(["swift", src], capture_output=True, text=True, timeout=120)
    if p.returncode != 0:
        raise RuntimeError(f"window list: exit {p.returncode}: {p.stderr.strip()[-300:]}")
    return json.loads(p.stdout.strip().splitlines()[-1])


def locate_marker(state, locate, wait, what="the app's pane"):
    """The marker on the main display (`screencapture -D 1` + screen-eval-marker-locate), retried
    up to WAIT seconds: {origin, cell, at} or {error}."""
    png = os.path.join(os.path.expanduser(state), "app-viewer-locate.png")
    why = "no capture"
    deadline = time.time() + wait
    try:
        while True:
            cap = subprocess.run(["screencapture", "-x", "-D", "1", png], capture_output=True, text=True)
            if cap.returncode == 0:
                loc = subprocess.run([locate, png], capture_output=True, text=True)
                found = parse_locate(loc.stdout)
                if found:
                    return {"origin": found[0], "cell": found[1], "at": found[2]}
                why = (loc.stderr or loc.stdout).strip()[-300:]
            else:
                why = f"screencapture: {cap.stderr.strip()[-300:]}"
            if time.time() >= deadline:
                return {"error": f"no marker visible through {what} ({why})"}
            time.sleep(0.5)  # bounded wait (WAIT) for the marker to show
    finally:
        with contextlib.suppress(OSError):
            os.unlink(png)


def cmd_apple(args):
    """On the viewing Mac: open Screen Sharing.app to the host and find its window and the marker
    in it (`open`), or close what `open` launched (`close`). Prints one JSON line; the password
    (read here from --password-file) is never printed."""
    state = os.path.expanduser(args.state)
    os.makedirs(state, mode=0o700, exist_ok=True)
    out, opened, ran = {}, False, set()
    try:
        if args.action == "close":
            if args.launched and args.pid:
                # Only the Screen Sharing process this run started; one that ran before keeps its
                # windows (closing one window needs AppleScript, which the bench never uses).
                os.kill(int(args.pid), signal.SIGTERM)
                out["killed"] = int(args.pid)
            else:
                out["left"] = "Screen Sharing ran before this run: its window stays open"
        else:
            with open(os.path.expanduser(args.password_file)) as f:
                password = f.read().strip()
            before = list_windows(state)
            old = {w["window"] for w in before if w.get("owner") == SCREEN_SHARING_OWNER}
            ran = screen_sharing_pids()
            opened = True
            # Foreground: observe refuses an obscured window, so no `open -g`.
            p = subprocess.run(["open", vnc_url(args.user, password, args.host)],
                               capture_output=True, text=True, timeout=60)
            del password
            if p.returncode != 0:
                raise RuntimeError(f"open vnc://: exit {p.returncode}: {redact_vnc(p.stderr.strip())[-300:]}")
            deadline, win, windows = time.time() + args.wait, None, []
            while True:
                windows = list_windows(state)
                win = screen_sharing_window(windows, args.host, exclude=old,
                                            launched=screen_sharing_pids() - ran)
                if win or time.time() >= deadline:
                    break
                time.sleep(1)  # bounded wait (--wait) for the window to connect
            if not win:
                unnamed = [w.get("title") or "" for w in windows
                           if w.get("owner") == SCREEN_SHARING_OWNER and w.get("layer") == 0
                           and w.get("window") not in old]
                if unnamed:
                    raise RuntimeError(f"no Screen Sharing window names {args.host} in {args.wait:g} s "
                                       f"(new ones: {unnamed[:3]})")
                raise RuntimeError(f"no Screen Sharing window to {args.host} in {args.wait:g} s "
                                   "(an approval or login prompt on the viewer?)")
            out.update(win, launched=win["pid"] not in ran)
            loc = locate_marker(state, args.locate, args.locate_wait, "the Screen Sharing window")
            out.update(loc)
    except Exception as e:  # noqa: BLE001 - one JSON line either way
        out["error"] = redact_vnc(repr(e))[-400:]
        if opened:
            # Quit what this run started (by process list, not the window it never found); the
            # caller then has nothing left to close.
            try:
                started = sorted(screen_sharing_pids() - ran)
                for pid in started:
                    os.kill(pid, signal.SIGTERM)
                out["killed"] = started
            except Exception as e2:  # noqa: BLE001
                out["close_error"] = repr(e2)[-200:]
            out.pop("pid", None)
            out.pop("launched", None)
    print(json.dumps(out), flush=True)


APP_PROFILE_SETTING = "remote.screenSharingProfile"
APP_PROFILE_DEFAULT = "balanced"  # RemoteSettings.screenSharingProfileDefault: the value when unset


def app_profile_check(paths, wanted, written):
    """Whether the app offers profile WANTED: its own settings.get of remote.screenSharingProfile
    (the loaded value the viewer puts in its offer as a=cmux-rd-encode-profile), so a reused app
    (a pair job's side copy, its profile in the copy's own cmux-next.json) proves it too. Unset
    reads as the default. WRITTEN (the launch wrote the config file) stands only when the read fails."""
    got = app_call(paths, "settings.get", {"path": APP_PROFILE_SETTING}, timeout=10)
    if "error" in got:
        return {"encode_profile_setting": {"null": f"settings.get: {str(got['error'])[:200]}"},
                "encode_profile_applied": bool(written)}
    value = got.get("value") if got.get("exists") else None
    effective = value if isinstance(value, str) and value else APP_PROFILE_DEFAULT
    return {"encode_profile_setting": effective, "encode_profile_applied": effective == wanted}


def cmd_app(args):
    """On the viewing Mac: launch the app (`open -n`), call its control socket, locate the marker
    on the main display, or read its stage ledger or Mac Screen log lines. Prints one JSON line."""
    app = os.path.expanduser(args.app)
    paths = app_named_socket(app) + app_socket_paths(app_bundle_id(app), os.path.expanduser("~"))
    out = {}
    if args.action == "rpc":
        out = app_call(paths, args.method, json.loads(args.params or "{}"))
    elif args.action == "launch":
        alive = "error" not in app_call(paths, "system.ping", timeout=10)
        out = {"socket": paths[0], "reused": alive}
        if alive:
            # An app that already runs keeps its own settings: nothing is written here, and
            # app_profile_check below reads the profile it offers (a pair job writes it into
            # the side copy's own config before it launches the copy).
            out["encode_profile_applied"] = False
        else:
            state = os.path.expanduser(args.state)
            os.makedirs(state, mode=0o700, exist_ok=True)
            env = dict(e.split("=", 1) for e in args.env or [])
            env.setdefault("CMUX_NEXT_SOCKET_MODE", "automation")
            if args.frame:
                env.setdefault("CMUX_NEXT_TEST_WINDOW_FRAME", args.frame)
            if args.background:
                env.setdefault("CMUX_NEXT_NO_ACTIVATE", "1")
            if args.encode_profile and "CMUX_NEXT_CONFIG_FILE" not in env:
                # remote.screenSharingProfile is a user-only setting: no agent `settings.set`
                # reaches it, a config file does.
                config = os.path.join(state, "app-viewer-cmux.json")
                with open(config, "w") as f:
                    json.dump({"remote": {"screenSharingProfile": args.encode_profile}}, f)
                env["CMUX_NEXT_CONFIG_FILE"] = config
            out["encode_profile_applied"] = bool(args.encode_profile) and \
                env.get("CMUX_NEXT_CONFIG_FILE") == os.path.join(state, "app-viewer-cmux.json")
            log = os.path.join(state, "app-viewer.log")
            argv = ["open", "-n"] + (["-g"] if args.background else []) + ["--stdout", log, "--stderr", log]
            for k, v in sorted(env.items()):
                argv += ["--env", f"{k}={v}"]
            subprocess.run(argv + [app], check=True, timeout=60)
            deadline = time.time() + args.wait
            while time.time() < deadline:
                if "error" not in app_call(paths, "system.ping", timeout=10):
                    break
                time.sleep(0.5)  # bounded wait (--wait) for the launched app's socket
            else:
                out["error"] = f"the app's socket did not answer in {args.wait:g} s ({paths[0]})"
            out["env"] = sorted(env)
        if not out.get("error"):
            # debug.device_hub and debug.mac_screen exist only in DEV builds: a Release app (NIGHTLY)
            # answers method_not_found, and --app-viewer drives it through every build's methods
            # (macScreen.open, mac_screen.state) instead.
            probe = app_call(paths, "debug.mac_screen", {"action": "state"}, timeout=10)
            out["release"] = "method_not_found" in str(probe.get("error") or "")
            if out["release"] and "error" in app_call(paths, APP_STATE_METHOD, {}, timeout=10):
                out["error"] = (f"{app} is a Release build without {APP_STATE_METHOD} (before cmux#43923): "
                                "--app-viewer cannot open or read its Mac Screen pane")
        if not out.get("error") and args.encode_profile:
            out.update(app_profile_check(paths, args.encode_profile, out.get("encode_profile_applied")))
    elif args.action == "locate":
        out = locate_marker(args.state, args.locate, args.wait)
    elif args.action == "ledger":
        start = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(args.since))
        pred = (f'subsystem == "{APP_LOG_SUBSYSTEM}" AND category == "{APP_LOG_CATEGORY}" '
                f'AND processIdentifier == {int(args.pid)}')
        p = subprocess.run(["log", "show", "--style", "ndjson", "--info", "--start", start,
                            "--predicate", pred], capture_output=True, text=True, timeout=120)
        ledger, n = app_ledger_from_log(p.stdout)
        out = {"ledger": ledger, "lines": n}
        if p.returncode != 0:
            out["error"] = f"log show: exit {p.returncode}: {p.stderr.strip()[-300:]}"
    elif args.action == "logs":
        # Every process: the host's helper and a side copy log under the app's subsystem too.
        start = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(args.since))
        p = subprocess.run(["log", "show", "--style", "compact", "--info", "--start", start,
                            "--predicate", app_diag_predicate()], capture_output=True, text=True,
                           timeout=120)
        lines, n = app_diag_lines(p.stdout)
        out = {"lines": lines, "count": n}
        if p.returncode != 0:
            out["error"] = f"log show: exit {p.returncode}: {p.stderr.strip()[-300:]}"
    print(json.dumps(out))


# --- the macOS Screen Sharing leg (viewing Mac) ------------------------------------------


def load_cua_vnc(path):
    import importlib.machinery
    import importlib.util
    loader = importlib.machinery.SourceFileLoader("cua_vnc", path)
    spec = importlib.util.spec_from_loader("cua_vnc", loader)
    mod = importlib.util.module_from_spec(spec)
    sys.modules["cua_vnc"] = mod  # dataclasses look the module up by name
    loader.exec_module(mod)
    return mod


def load_rfb_viewer(path):
    import importlib.machinery
    import importlib.util
    loader = importlib.machinery.SourceFileLoader("rfb_viewer", path)
    spec = importlib.util.spec_from_loader("rfb_viewer", loader)
    mod = importlib.util.module_from_spec(spec)
    sys.modules["rfb_viewer"] = mod
    loader.exec_module(mod)
    return mod


class _RfbViewerTransport:
    def __init__(self, sock):
        self.sock = sock

    def set_timeout(self, s):
        self.sock.settimeout(s)


class RfbViewerClient:
    """rfb-viewer.py's Client behind the face rfb-bench uses from cua-vnc's RfbClient: .t.sock and
    .t.set_timeout, connect, send, read_message (0 for a framebuffer update), desktop.rgb/width/height
    (RGB, 3 bytes a pixel), pointer(x, y, mask), key(sym, down), security_type, close."""

    def __init__(self, mod, host, port, user, password, timeout=10.0):
        self.c = mod.Client(host, port, (user, password), ["raw"], timeout)
        self.c.decode_all = True  # rfb-bench asks only for the marker strip: draw all it gets
        self.t = _RfbViewerTransport(self.c.sock)

    def connect(self):
        self.c.handshake()
        self.c.login = None

    @property
    def security_type(self):
        return self.c.security_type

    @property
    def desktop(self):
        c = self.c
        return argparse.Namespace(rgb=c.fb, width=c.width, height=c.height)

    def pending(self):
        """Bytes already read off the socket: select() would not see them."""
        return self.c.has_data()

    def send(self, data):
        self.c.send(data)

    def read_message(self):
        return 0 if self.c.read_message(None) is not None else 1

    def pointer(self, x, y, mask):
        self.c.send(struct.pack("!BBHH", 5, mask, x, y))

    def key(self, sym, down):
        self.c.send(struct.pack("!BBxxI", 4, 1 if down else 0, sym))

    def close(self):
        self.c.close()


RFB_WAIT_S = 1.0  # no update this long after an input: the input is lost
RFB_MESSAGE_S = 10.0  # one message, once its first byte is here


class RfbStalled(Exception):
    """A message stopped arriving part way: the stream is no longer in step, so the trial ends."""


def rfb_next(client, wait_s):
    """The next server message's type, or None when none starts within WAIT_S. Waiting happens
    in select() before the first byte, never inside a read: a socket timeout in the middle of a
    message would leave the rest of it in the stream and every later read out of step."""
    sock = client.t.sock
    pending = getattr(client, "pending", None)
    if not (pending and pending()):
        r, _, _ = (_readable([sock], max(wait_s, 0)), [], [])
        if not r:
            return None
    client.t.set_timeout(RFB_MESSAGE_S)
    try:
        return client.read_message()
    except (socket.timeout, TimeoutError, OSError, EOFError) as e:
        raise RfbStalled(repr(e)) from e


def rfb_click(client, x, y):
    client.pointer(x, y, 1)
    client.pointer(x, y, 0)


def cmd_rfb_bench(args):
    cua = os.path.expanduser(args.cua_vnc) if args.cua_vnc else ""
    if cua and os.path.isfile(cua):
        vnc, viewer = load_cua_vnc(cua), None
    else:
        rv = os.path.expanduser(args.rfb_viewer or RFB_VIEWER)
        if not os.path.isfile(rv):
            print(json.dumps({"error": f"no RFB client: no cua-vnc at {cua or '(none given)'} and no rfb-viewer.py at {rv}"}))
            sys.exit(3)
        vnc, viewer = None, load_rfb_viewer(rv)
    user = os.environ.get("VNC_USERNAME")
    pw_file = os.environ.get("VNC_PASSWORD_FILE")
    if not user or not pw_file:
        print(json.dumps({"error": "no credentials: set VNC_USERNAME and VNC_PASSWORD_FILE"}))
        sys.exit(3)
    with open(os.path.expanduser(pw_file), encoding="utf8") as f:
        password = f.read().rstrip("\r\n")
    ox, oy = args.origin
    cell = args.cell
    strip = (ox, oy, cell * CELLS, cell)
    # The marker's gray pad (mac-marker's click-at): clicks there count and never touch a read cell.
    pad = (ox + cell * (CELLS + 2), oy + cell // 2)
    t_start = mono_ns()
    if viewer is not None:
        client = RfbViewerClient(viewer, args.host, args.port, user, password, 10.0)
    else:
        client = vnc.RfbClient(vnc.TcpTransport(args.host, args.port, 10.0), password, user,
                               "apple", ["raw"])
    password = None
    client.connect()
    t_auth = mono_ns()
    client.t.set_timeout(10.0)

    def request(incremental):
        client.send(struct.pack("!BBHHHH", 3, 1 if incremental else 0, *strip))

    def value():
        d = client.desktop
        return read_marker_rgb(d.rgb, d.width, (ox, oy), cell)

    def send_input(kind):
        if kind == "click":
            rfb_click(client, *pad)
        else:
            client.key(KEYSYM_A, True)
            client.key(KEYSYM_A, False)

    def await_change(before, wait_s):
        """The next marker value other than BEFORE, or None when no update brings one in WAIT_S."""
        deadline = mono_ns() + wait_s * 1e9
        while True:
            msg = rfb_next(client, (deadline - mono_ns()) / 1e9)
            if msg is None:
                return None
            if msg == 0:
                v = value()
                request(True)
                if v is not None and v != before:
                    return v

    report = {"stack": "apple", "input": args.input if args.mode == "key" else None}
    g2g, lost = [], 0
    try:
        request(False)
        marker = None
        while marker is None:
            msg = rfb_next(client, 30 - (mono_ns() - t_start) / 1e9)
            if msg is None:
                print(json.dumps({"error": "no marker within 30 s"}))
                sys.exit(2)
            if msg == 0:
                marker = value()
                request(marker is not None)
        report.update({"first_frame_ms": (mono_ns() - t_start) / 1e6,
                       "auth_ms": (t_auth - t_start) / 1e6, "security_type": client.security_type,
                       "screen": [client.desktop.width, client.desktop.height]})
        if args.mode == "key":
            if args.input == "key":
                # The marker window is not key after the rig starts it, so RFB keys would go to
                # another window: one click on its pad makes it key. Time keys only after that
                # click's update arrives.
                rfb_click(client, *pad)
                v = await_change(marker, 3.0)
                if v is None:
                    report.update({"error": "the focus click on the marker's pad did not show",
                                   "key_to_frame_ms": [], "lost": args.samples})
                    print(json.dumps(report))
                    return
                marker = v
                report["focus_click"] = True
            for _ in range(args.samples):
                expected = (marker + 1) & 0xFFFF
                t0 = mono_ns()
                send_input(args.input)
                v = await_change(marker, RFB_WAIT_S)
                if v is None:
                    lost += 1
                else:
                    t1 = mono_ns()
                    marker = v
                    if v == expected:
                        g2g.append((t1 - t0) / 1e6)
                    else:
                        lost += 1  # the counter moved by something else: not this input's frame
                time.sleep(0.04 + (os.urandom(1)[0] / 255.0) * 0.12)
            report.update({"key_to_frame_ms": g2g, "lost": lost})
        else:
            changes, t_begin = 0, mono_ns()
            end = t_begin + args.duration_s * 1e9
            while mono_ns() < end:
                msg = rfb_next(client, min(RFB_WAIT_S, (end - mono_ns()) / 1e9))
                if msg is None:
                    request(True)
                    continue
                if msg == 0:
                    v = value()
                    request(True)
                    if v is not None and v != marker:
                        changes += 1
                        marker = v
            secs = (mono_ns() - t_begin) / 1e9
            report.update({"marker_changes": changes, "marker_fps": changes / secs, "seconds": secs})
    except RfbStalled as e:
        # The stream is out of step: keep what was measured, read nothing more.
        report["stalled"] = ends(str(e), 200)
        if args.mode == "key":
            report.update({"key_to_frame_ms": g2g, "lost": lost + 1})
    client.close()
    print(json.dumps(report))


# --- the orchestrator ---------------------------------------------------------------------


# How long `reach` itself may hold a call before it starts. On a driver host that meters its fan-out (the
# fleet's fan-out guard, on the Mac the nightly's rate leg is driven from), a reach started while another
# reach of this process is still live (the clock-serve, a serve or bench popen) is a second client of one
# group: it parks until the host reports room, up to host-budget's cpu_window_max_s (600 s). Every bound
# below is the Mac's own work, so a reach call's bound adds this wait. On 2026-11-29 the wired pair's rate
# leg lost every sub-leg (rate, ultra, loss1, input_scroll) to "clock-probe ... timed out after 80.0
# seconds": the probe parked behind its own clock-serve, while the probe itself stops by 20 s.
REACH_ADMIT_S = 600
# An Orchestrator --root every remote shell takes as one word, unquoted (Orchestrator.setup checks it).
SAFE_ROOT = re.compile(r"[A-Za-z0-9_./+-]+")


class Remote:
    def __init__(self, name, via):
        self.name, self.via = name, via
        # Only a plain `reach` runs the driver host's fan-out admission; ssh, local and a lane VM's relay
        # (SpoolRemote, PeerRemote: no metered host in their path) start at once.
        self.admit_s = REACH_ADMIT_S if via == "reach" else 0

    def argv(self, cmd):
        if self.via == "ssh":
            return ["ssh", "-o", "BatchMode=yes", self.name, cmd]
        if self.via == "local":
            # The orchestrator runs on the Mac itself: a lane VM's reach relay carries no stdin,
            # and the session's signaling goes over the host's and viewer's stdin.
            return ["/bin/bash", "-c", cmd]
        return ["reach", self.name, cmd]

    def run(self, cmd, timeout=120, stdin=None):
        # With no input, stdin is /dev/null: an inherited stdin lets `reach`/`ssh` read (and
        # swallow) the orchestrator's own stdin, or wait on it, and the call stalls to its timeout.
        kw = {"input": stdin} if stdin is not None else {"stdin": subprocess.DEVNULL}
        p = subprocess.run(self.argv(cmd), capture_output=True, text=True, timeout=timeout + self.admit_s, **kw)
        if p.returncode != 0:
            # The probes (clock-probe, localnet-probe) print their JSON error on stdout, not stderr.
            out = p.stdout.strip().splitlines()[-1:] if p.stdout else []
            raise RuntimeError(f"{self.name}: {cmd[:80]}: exit {p.returncode}: {p.stderr.strip()[-400:]}"
                               + (f" stdout: {out[0][-300:]}" if out else ""))
        return p.stdout

    def popen(self, cmd):
        p = subprocess.Popen(self.argv(cmd), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, text=True, bufsize=1)
        # A reader thread owns stdout. select() on a buffered pipe misses lines that one
        # read already pulled into the buffer (a signaling line then never gets relayed).
        p.lines = queue.Queue()
        p.admit_s = self.admit_s  # readline's extra wait for the first line only: reach starts it once admitted

        def pump():
            for line in p.stdout:
                p.lines.put(line)
            p.lines.put(None)

        threading.Thread(target=pump, daemon=True).start()
        return p

    def put(self, local, remote_path, mode="0755"):
        with open(local, "rb") as f:
            data = f.read()
        q = shlex.quote(remote_path)
        # The relay has dropped stdin (12-11): `cat` wrote 0 bytes and exited 0, and the run
        # later failed far from the cause. The copy only lands at its full size; short ones retry.
        cmd = (f"mkdir -p {shlex.quote(os.path.dirname(remote_path))} && cat > {q}.tmp && "
               f"n=$(wc -c < {q}.tmp) && {{ [ $n -eq {len(data)} ] || "
               f"{{ echo \"short copy: $((n)) of {len(data)} bytes\" >&2; rm -f {q}.tmp; exit 75; }}; }} && "
               f"chmod {mode} {q}.tmp && mv {q}.tmp {q}")
        for attempt in range(3):
            p = subprocess.run(self.argv(cmd), input=data, capture_output=True,
                               timeout=300 + self.admit_s)
            if p.returncode == 0:
                return
            if p.returncode != 75 or attempt == 2:
                raise RuntimeError(f"{self.name}: put {remote_path}: {p.stderr.decode()[-300:]}")
            time.sleep(2 * (attempt + 1))


# The remote half of SpoolRemote.popen: runs CMD in its own process group with stdin fed from
# DIR/in as it grows (until DIR/in.closed), stdout and stderr to DIR/out and DIR/err, and its exit
# status to DIR/rc. DIR/kill ends the group.
SPOOL_RUNNER = r'''
import os, signal, subprocess, sys, time
d, cmd = sys.argv[1], sys.argv[2]
out, err = open(d + "/out", "wb"), open(d + "/err", "wb")
p = subprocess.Popen(cmd, shell=True, stdin=subprocess.PIPE, stdout=out, stderr=err,
                     start_new_session=True)
open(d + "/pid", "w").write(str(p.pid))
f, fed = open(d + "/in", "rb"), True
while p.poll() is None:
    if os.path.exists(d + "/kill"):
        os.killpg(p.pid, signal.SIGTERM)
        try:
            p.wait(3)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)
        break
    chunk = f.read()
    if chunk and fed:
        try:
            p.stdin.write(chunk)
            p.stdin.flush()
        except BrokenPipeError:
            fed = False
    elif fed and os.path.exists(d + "/in.closed"):
        if not f.read():
            p.stdin.close()
            fed = False
    time.sleep(0.02)
open(d + "/rc.tmp", "w").write(str(p.wait()))
os.rename(d + "/rc.tmp", d + "/rc")
'''


class SpoolRemote(Remote):
    """A Remote for `reach` routes with no stdin (a lane VM's broker relay): a file's bytes
    travel as base64 in the command, and a long-running process reads its stdin from a file on
    the Mac that each write appends to, while a thread here polls its stdout file. Only the
    control lines pay the relay's round trip (about 3 s); every timed sample runs on the Macs."""

    CHUNK = 15_000  # the broker relay takes commands of at most 16384 bytes

    def __init__(self, name):
        super().__init__(name, "reach")
        self.admit_s = 0  # a lane VM's broker relay: no fan-out admission on its path
        self.runner = None
        self.lock = threading.Lock()

    def argv(self, cmd):
        return ["reach", "--timeout", "480", self.name, cmd]

    def run(self, cmd, timeout=120, stdin=None):
        if stdin is not None:
            raise RuntimeError("spool: run with stdin is not supported")
        # The relay itself fails now and then (its lease read times out, the call is dropped):
        # retried, since the command never ran ("nothing was run") or is idempotent here.
        for attempt in range(4):
            try:
                return super().run(cmd, timeout=timeout)
            except (RuntimeError, subprocess.TimeoutExpired) as e:
                transient = isinstance(e, subprocess.TimeoutExpired) or "nothing was run" in str(e)
                if not transient or attempt == 3:
                    raise
                time.sleep(2 * (attempt + 1))

    def put(self, local, remote_path, mode="0755"):
        import base64
        import gzip
        with open(local, "rb") as f:
            data = base64.b64encode(gzip.compress(f.read())).decode()
        tmp = shlex.quote(remote_path + ".b64")
        self.run(f"mkdir -p {shlex.quote(os.path.dirname(remote_path))} && : > {tmp}")
        for i in range(0, len(data), self.CHUNK):
            self.run(f"printf %s {data[i:i + self.CHUNK]} >> {tmp}", timeout=300)
        q = shlex.quote(remote_path)
        self.run(f"base64 -d < {tmp} | gunzip > {q}.tmp && rm {tmp} && chmod {mode} {q}.tmp "
                 f"&& mv {q}.tmp {q}", timeout=300)

    def popen(self, cmd):
        with self.lock:
            if not self.runner:
                path = f"/tmp/ssvs-spool-{os.getpid()}-runner.py"
                import tempfile
                with tempfile.NamedTemporaryFile("w", suffix=".py", delete=False) as f:
                    f.write(SPOOL_RUNNER)
                try:
                    self.put(f.name, path, "0644")
                finally:
                    os.unlink(f.name)
                self.runner = path
        d = f"/tmp/ssvs-spool-{os.urandom(6).hex()}"
        # A new session: the relay ends the command's whole process group when the call returns.
        start = ("import subprocess, sys; subprocess.Popen(['/usr/bin/python3'] + sys.argv[1:], "
                 "start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, "
                 "stderr=subprocess.DEVNULL)")
        self.run(f"mkdir -m 700 {d} && : > {d}/in && /usr/bin/python3 -c {shlex.quote(start)} "
                 f"{self.runner} {d} {shlex.quote(cmd)}")
        return SpoolProc(self, d)


class SpoolProc:
    """The Popen-like handle SpoolRemote.popen returns: .lines, .stdin, .stderr, poll, wait,
    terminate, kill."""

    lag_s = 30  # readline's extra wait: a stdout poll is one relay round trip (about 3 s, more under load)

    def __init__(self, remote, d):
        self.remote, self.d = remote, d
        self.lines = queue.Queue()
        self.returncode = None
        self.done = threading.Event()
        self.stdin = self._Stdin(self)
        self.stderr = self._Stderr(self)
        threading.Thread(target=self._pump, daemon=True).start()

    class _Stdin:
        def __init__(self, proc):
            self.proc, self.buf = proc, ""

        def write(self, s):
            self.buf += s.decode() if isinstance(s, bytes) else s

        def flush(self):
            import base64
            if not self.buf:
                return
            data, self.buf = base64.b64encode(self.buf.encode()).decode(), ""
            self.proc.remote.run(f"printf %s {data} | base64 -d >> {self.proc.d}/in")

        def close(self):
            self.flush()
            self.proc.remote.run(f": > {self.proc.d}/in.closed")

    class _Stderr:
        def __init__(self, proc):
            self.proc = proc

        def read(self):
            try:
                return self.proc.remote.run(f"cat {self.proc.d}/err")
            except Exception as e:  # noqa: BLE001
                return repr(e)

    def _pump(self):
        off, part = 0, b""
        mark = "@@SPOOL-RC "
        while True:
            try:
                out = self.remote.run(f"tail -c +{off + 1} {self.d}/out 2>/dev/null; "
                                      f"printf '\\n{mark}%s' \"$(cat {self.d}/rc 2>/dev/null)\"")
            except Exception:  # noqa: BLE001 - a lost poll is retried
                time.sleep(1)
                continue
            body, _, rc = out.rpartition("\n" + mark)
            chunk = body.encode()
            off += len(chunk)
            part += chunk
            *whole, part = part.split(b"\n")
            for line in whole:
                self.lines.put(line.decode(errors="replace") + "\n")
            if rc.strip():
                if part:
                    self.lines.put(part.decode(errors="replace"))
                self.returncode = int(rc.strip())
                self.lines.put(None)
                self.done.set()
                return
            time.sleep(0.3)

    def poll(self):
        return self.returncode

    def wait(self, timeout=None):
        if not self.done.wait(timeout):
            raise subprocess.TimeoutExpired(self.d, timeout)
        return self.returncode

    def terminate(self):
        try:
            self.remote.run(f": > {self.d}/kill")
        except Exception:  # noqa: BLE001
            pass

    kill = terminate


class PeerRemote(SpoolRemote):
    """A Remote for the other Mac of a fleet pair job (scripts/measure/screen-share-vs-pair.sh):
    each command is one HTTP POST to `screen-share-vs.py peer-serve` on that Mac's LAN address,
    carrying the run's token (X-Eval-Token). popen and put are SpoolRemote's, over these calls,
    so only the control lines cross the LAN; every timed sample runs on the Macs."""

    CHUNK = 100_000  # one argument of `bash -c`, under Linux's 128 KiB and macOS's ARG_MAX

    def __init__(self, name, url, token):
        super().__init__(name)
        self.url, self.token = url.rstrip("/"), token

    def run(self, cmd, timeout=120, stdin=None):
        import urllib.error
        import urllib.request
        body = json.dumps({"cmd": cmd, "timeout": timeout, "stdin": stdin}).encode()
        req = urllib.request.Request(self.url + "/run", data=body, method="POST",
                                     headers={"X-Eval-Token": self.token, "Content-Type": "application/json"})
        for attempt in range(4):
            try:
                with urllib.request.urlopen(req, timeout=timeout + 30) as resp:
                    res = json.loads(resp.read())
                break
            except urllib.error.HTTPError as e:
                if e.code != 502:
                    raise RuntimeError(f"{self.name}: peer refused {cmd[:80]}: HTTP {e.code}") from None
                # peer-relay could not reach the viewer half: the connection, like OSError below
                err = e.read().decode(errors="replace")[-300:]
                if attempt == 3:
                    raise RuntimeError(f"{self.name}: peer via {self.url} unreachable: {err}") from None
                time.sleep(2 * (attempt + 1))
            except OSError as e:  # the connection, not the command: it never ran
                if attempt == 3:
                    raise RuntimeError(f"{self.name}: peer at {self.url} unreachable: {e!r}") from None
                time.sleep(2 * (attempt + 1))
        if res.get("timeout"):
            raise subprocess.TimeoutExpired(cmd, timeout)
        if res.get("rc") != 0:
            raise RuntimeError(f"{self.name}: {cmd[:80]}: exit {res.get('rc')}: {res.get('err', '').strip()[-400:]}")
        return res.get("out", "")

    def done(self):
        import urllib.request
        req = urllib.request.Request(self.url + "/done", data=b"{}", method="POST",
                                     headers={"X-Eval-Token": self.token})
        with contextlib.suppress(OSError):
            urllib.request.urlopen(req, timeout=10).close()


def peer_client_ok(addr, pinned):
    """Whether peer-serve takes a request from ADDR: a private or loopback address (the office
    LAN), and once a client has been served, that same client only."""
    try:
        ip = ipaddress.ip_address(addr)
    except ValueError:
        return False
    if not (ip.is_private or ip.is_loopback):
        return False
    return pinned is None or pinned == addr


def read_peer_token(path):
    token = open(path).read().strip()
    if not re.fullmatch(r"[0-9a-f]{64}", token):
        raise SystemExit("peer: the run token is 64 hex characters")
    return token


def cmd_peer_serve(args):
    """The other Mac's half of a pair job: run what the orchestrating Mac posts, as this step's
    user, in this process's tree (so a launcher app's grants reach the rig), until /done or --hold-s.
    With no accepted request in --first-contact-s it exits 3: the other half never dialed in (2026-11-27,
    six pair jobs on cmux22 and cmux20-bench served "listening ... for 3600 s" with no host contact
    until the controller's 45 min silent limit killed them, each holding an exclusive Mac)."""
    import hmac
    import http.server
    token = read_peer_token(args.token_file)
    state = {"pinned": None, "last": time.time(), "contacted": False}
    stop = threading.Event()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def reply(self, code, body=None):
            data = json.dumps(body or {}).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_POST(self):
            client = self.client_address[0]
            if not peer_client_ok(client, state["pinned"]) or \
                    not hmac.compare_digest(self.headers.get("X-Eval-Token", ""), token):
                self.reply(403)
                return
            state["pinned"], state["last"], state["contacted"] = client, time.time(), True
            n = int(self.headers.get("Content-Length") or 0)
            req = json.loads(self.rfile.read(n) or b"{}")
            if self.path == "/done":
                self.reply(200)
                stop.set()
                return
            if self.path != "/run" or not isinstance(req.get("cmd"), str):
                self.reply(404)
                return
            timeout = float(req.get("timeout") or 120)
            stdin = req.get("stdin")
            kw = {"input": stdin} if isinstance(stdin, str) else {"stdin": subprocess.DEVNULL}
            try:
                p = subprocess.run(["/bin/bash", "-c", req["cmd"]], capture_output=True, text=True,
                                   timeout=timeout, **kw)
                self.reply(200, {"rc": p.returncode, "out": p.stdout, "err": p.stderr[-4000:]})
            except subprocess.TimeoutExpired:
                self.reply(200, {"rc": None, "timeout": True})
            except OSError as e:  # the command could not start (too long, no bash): a failed command
                self.reply(200, {"rc": 126, "out": "", "err": repr(e)})

    server = http.server.ThreadingHTTPServer((args.bind, args.port), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    print(f"peer-serve: listening on {args.bind}:{args.port} for {args.hold_s} s", flush=True)
    print("peer-serve: localnet " + json.dumps(localnet_probe()), flush=True)
    started = time.time()
    deadline = started + args.hold_s
    first_contact = args.first_contact_s
    while not stop.wait(1):
        if time.time() > deadline:
            print("peer-serve: hold ended", flush=True)
            break
        if first_contact > 0 and not state["contacted"] and time.time() - started > first_contact:
            print(f"peer-serve: no peer connected in {first_contact} s (the other half never dialed "
                  f"{args.bind}:{args.port}; CMUX_PEER_FIRST_CONTACT_S or --first-contact-s sets the bound, "
                  "0 turns it off); giving up so this Mac frees", flush=True)
            server.shutdown()
            server.server_close()
            sys.exit(3)
    else:
        print(f"peer-serve: done from {state['pinned']}", flush=True)
    server.shutdown()


TAILNET_UDP = ("UDP over the tailnet got no answer between the wired fleet pair (2026-11-19, cmux20 to cmux17: "
               "\"no clock replies\" while ping answered); pass the shared Mac's LAN address as --host-ip.")


def tailnet(addr):
    """Whether ADDR is a tailnet (CGNAT 100.64.0.0/10) address."""
    try:
        return ipaddress.ip_address(addr) in ipaddress.ip_network("100.64.0.0/10")
    except ValueError:
        return False


def popen_failure(proc, wait_s=3):
    """`; exit N, stderr: ...` for a Remote.popen process that gave no usable line: how it ended and
    the tail of what it said, which a bare "did not start: None" hid (2026-12-09). Still running at
    WAIT_S, it is ended first; a stderr read that does not finish in a few seconds is left out."""
    try:
        code = proc.wait(timeout=wait_s)
    except subprocess.TimeoutExpired:
        proc.terminate()
        try:
            code = proc.wait(timeout=wait_s)
        except subprocess.TimeoutExpired:
            code = None
    got = []
    t = threading.Thread(target=lambda: got.append(proc.stderr.read() or ""), daemon=True)
    t.start()
    t.join(5)
    err = " ".join((got[0] if got else "").split())[-400:]
    return f"; {child_exit(code)}" + (f", stderr: {err}" if err else ", no stderr")


def readline(proc, deadline):
    """The next stdout line of a Remote.popen process, or None at EOF or the deadline. A spool
    process's lines arrive by polling through the relay, so its deadline gets the relay's lag. Until
    its first line, a plain reach process's deadline also gets the driver host's fan-out admission
    (REACH_ADMIT_S): its command has not started before that; later short polls keep their own bound."""
    left = deadline - time.time() + getattr(proc, "lag_s", 0)
    if not getattr(proc, "spoke", False):
        left += getattr(proc, "admit_s", 0)
    if left <= 0:
        return None
    try:
        line = proc.lines.get(timeout=left)
    except queue.Empty:
        return None
    proc.spoke = True
    return line


class Orchestrator:
    HUB_WAIT = 120  # s for the app viewer's device hub to run with this device registered
    HUB_REFRESH_S = 10  # s between the viewer list re-reads wait_viewable asks for
    WINDOW_FIT = 0.9  # a viewer window under this share of the main display's width is zoomed

    def __init__(self, args):
        self.a = args
        self.ff_rows = []
        self.motion_rows = []  # cmux fps trials: received Mbps and loss under motion
        def make(name):
            # --local-mac: the orchestrator runs on that Mac (a fleet job, scripts/measure/screen-share-vs-pair.sh
            # or screen-stream-eval.sh stage-table=), and only the other one is reached over --via.
            if name == getattr(args, "local_mac", None):
                return Remote(name, "local")
            if args.via == "peer":
                if not (getattr(args, "peer_url", None) and getattr(args, "peer_token_file", None)):
                    raise SystemExit("--via peer needs --peer-url and --peer-token-file")
                return PeerRemote(name, args.peer_url, read_peer_token(args.peer_token_file))
            return SpoolRemote(name) if args.via == "spool" else Remote(name, args.via)
        self.host = make(args.host)
        self.viewer = make(args.viewer)
        self.root = args.root
        self.py = args.python
        self.me = f"{self.root}/screen-share-vs.py"
        self.out = open(args.out, "a") if args.out else None
        self.synthetic = args.source == "synthetic"
        self.scores = []  # frame-score results of the motion trials' last decoded frames
        self.ledgers = []  # per-sample stage ledger rows (ledger_stages), when the build has them
        self.summaries = []  # each counted trial's run stage ledger (the bench's stage_ledger)
        self.presented = None  # cmux-rd observe's latencies (ms) through a visible viewer pane
        self.presented_source = None  # where that pane came from (presented_source())
        self.app_ledger = None  # the app viewer's own stage ledger (--app-viewer), or {"null"}
        self.app_timings = None  # the pane's own frame timings (mac_screen.state), or {"null"}
        self.geometry = None  # the marker's motion-geometry, read from the shared Mac
        self.host_display = {}  # the marker's refresh_hz and mode_hz on the shared Mac
        self.quality_null = None
        self.apple_g2g = None
        self.apple_presented = None  # cmux-rd observe through a visible Screen Sharing.app window
        self.apple_presented_source = None  # which window it read, or {"null": why}
        self.apple_skipped = None
        self.shaped = False  # mac-holds.sh started for this leg and not yet cleared
        self.marker_bin = self.ocr_bin = self.locate_bin = None
        self.rev = getattr(args, "rev", None)
        # Extra `cmux-rd serve` / `cmux-rd bench` flags (HOST_ARGS, VIEWER_ARGS), as given.
        self.host_args = list(getattr(args, "host_arg", None) or [])
        self.viewer_args = list(getattr(args, "viewer_arg", None) or [])
        try:
            loss = getattr(args, "host_test_loss", None)
            self.host_test_loss = test_loss_pct(loss) if loss is not None else None
            self.host_argv = checked_args(self.host_args, HOST_ARGS, "host")
            self.host_env = checked_env(getattr(args, "host_env", None))
            self.viewer_argv = checked_args(self.viewer_args, VIEWER_ARGS, "viewer")
        except ValueError as e:
            raise SystemExit(str(e))
        if getattr(args, "tools", None):
            tools = os.path.expanduser(args.tools)
            if not os.path.isdir(tools):
                raise SystemExit(f"--tools {tools}: not a folder (unpack tools.tar.gz first)")
            if not args.bin:
                args.bin = os.path.join(tools, "cmux-rd")
            if not args.marker_src and os.path.exists(os.path.join(tools, "cmux-rd-marker")):
                self.marker_bin = os.path.join(tools, "cmux-rd-marker")
            if os.path.exists(os.path.join(tools, "screen-eval-ocr")):
                self.ocr_bin = os.path.join(tools, "screen-eval-ocr")
            if os.path.exists(os.path.join(tools, "screen-eval-marker-locate")):
                self.locate_bin = os.path.join(tools, "screen-eval-marker-locate")
        if getattr(args, "apple_viewer", False):
            if not self.locate_bin:
                raise SystemExit("--apple-viewer needs screen-eval-marker-locate (pass --tools with "
                                 "the unpacked tools.tar.gz) to find the marker in the Screen Sharing window")
            if args.apple_presented_pid or args.apple_presented_window:
                raise SystemExit("--apple-viewer finds the window itself: drop --apple-presented-pid/-window")
            if not (args.vnc_user and args.vnc_password_file):
                raise SystemExit("--apple-viewer needs --vnc-user and --vnc-password-file")
        if getattr(args, "app_viewer", None):
            if not self.locate_bin:
                raise SystemExit("--app-viewer needs screen-eval-marker-locate (pass --tools with "
                                 "the unpacked tools.tar.gz) to find the marker in the app's pane")
            if args.presented_pid or args.presented_window:
                raise SystemExit("--app-viewer finds the pane itself: drop --presented-pid/--presented-window")
            if not self.rev and os.path.exists(os.path.join(tools, "rev")):
                with open(os.path.join(tools, "rev")) as f:
                    self.rev = f.read().strip() or None

    def log(self, rec):
        pct = getattr(self, "host_test_loss", None)
        loss = {"host_test_loss_pct": float(pct)} if pct else {}
        env = {"host_env": self.host_env} if getattr(self, "host_env", None) else {}
        hz = getattr(self, "host_display", None) or {}
        display = {f"host_{k}": v for k, v in hz.items()}
        present = getattr(getattr(self, "a", None), "marker_present", "appkit")
        marker = {"marker_present": present} if present != "appkit" else {}
        line = json.dumps({**rec, "host_args": self.host_args, "viewer_args": self.viewer_args, **loss, **env,
                           **display, **marker})
        print(line, flush=True)
        if self.out:
            self.out.write(line + "\n")
            self.out.flush()

    def rig(self, request, timeout=30):
        out = self.host.run(f"{self.py} {self.me} rig-call --root {self.root} "
                            f"{shlex.quote(json.dumps(request))}", timeout=timeout)
        reply = json.loads(out.strip().splitlines()[-1])
        if not reply.get("ok"):
            raise RuntimeError(f"rig {request.get('cmd')}: {reply}")
        return reply

    def setup(self):
        if not self.root.startswith("/"):
            homes = {r.run('printf %s "$HOME"').strip() for r in (self.host, self.viewer)}
            if len(homes) != 1:
                raise SystemExit(f"the two Macs have different homes {homes}: pass an absolute --root")
            self.root = f"{homes.pop()}/{self.root}"
            self.me = f"{self.root}/screen-share-vs.py"
        if not SAFE_ROOT.fullmatch(self.root):
            # The root goes unquoted into every remote command (`python3 ROOT/screen-share-vs.py ...`): a
            # fleet worker step's HOME under "/Library/Application Support/" split it at the space, and the
            # clock server died at its argv with nothing on stdout (2026-12-09).
            raise SystemExit(f"--root {self.root!r} has a character a remote shell splits or expands: "
                             "pass an absolute --root of letters, digits and ._+-/ (a /tmp dir)")
        here = os.path.abspath(__file__)
        for r in (self.host, self.viewer):
            r.put(here, self.me)
        if self.a.bin:
            self.viewer.put(self.a.bin, f"{self.root}/bin/cmux-rd")
        if self.a.bin or self.a.host_bin:
            self.host.put(self.a.host_bin or self.a.bin, f"{self.root}/bin/cmux-rd")
        if self.a.marker_src:
            self.host.put(self.a.marker_src, f"{self.root}/bin/marker-main.swift", "0644")
            self.host.run(f"cd {self.root}/bin && swiftc -O -o cmux-rd-marker marker-main.swift",
                          timeout=600)
        elif self.marker_bin:
            self.host.put(self.marker_bin, f"{self.root}/bin/cmux-rd-marker")
        if self.ocr_bin:
            self.viewer.put(self.ocr_bin, f"{self.root}/bin/screen-eval-ocr")
        if self.locate_bin and (getattr(self.a, "app_viewer", None) or getattr(self.a, "apple_viewer", False)):
            self.viewer.put(self.locate_bin, f"{self.root}/bin/screen-eval-marker-locate")
        if self.a.cua_vnc:
            self.viewer.put(self.a.cua_vnc, f"{self.root}/bin/cua-vnc")
        rfb_viewer = getattr(self.a, "rfb_viewer", None) or RFB_VIEWER
        if not self.a.cua_vnc and os.path.isfile(rfb_viewer):
            self.viewer.put(rfb_viewer, f"{self.root}/bin/rfb-viewer.py", "0644")
        self.viewer.run(f"mkdir -p {shlex.quote(self.root)}/state && chmod 700 {shlex.quote(self.root)}/state")
        if self.synthetic:
            # No rig and no marker app: `cmux-rd serve --source synthetic-*` needs no grant.
            state = shlex.quote(f"{self.root}/state")
            self.host.run(f"mkdir -p {state} && chmod 700 {shlex.quote(self.root)} {state}")
            return
        try:
            self.start_rig(RIG_APPS.get(self.a.rig_launch))
        except RuntimeError as e:
            raise SystemExit(str(e))

    def start_rig(self, app):
        """The rig on the shared Mac: pinged, or, when none answers and APP (a cmux NEXT bundle on the
        shared Mac) is given, started in a workspace of that app through its bundled CLI, so the rig and
        the marker app it launches run in the logged-in session the app holds. RuntimeError naming what
        is missing otherwise."""
        try:
            return self.rig({"cmd": "ping"})
        except Exception:
            if not app:
                raise RuntimeError(
                    "the rig is not running on the shared Mac; start it inside an app that holds "
                    "Screen Recording and Accessibility, or pass --rig-launch cmux-next")
        app_cli = f"{app.rstrip('/')}/Contents/Resources/bin/cmux"
        self.host.run(f"{shlex.quote(app_cli)} workspace create --name rd-share-rig -- "
                      f"/usr/bin/python3 {self.me} rig --root {self.root}")
        for _ in range(50):
            try:
                return self.rig({"cmd": "ping"})
            except Exception:
                time.sleep(0.2)
        raise RuntimeError(f"the rig did not start in {app}")

    CLOCK_TRIES = 3

    def clock(self):
        """The clock probe, tried up to CLOCK_TRIES times. Its control path (a reach call to each Mac)
        can stall for tens of seconds when the fanout is busy, while the pair link itself is fine; one
        slow start or timed-out probe ended a whole run before any trial."""
        errors = []
        for _ in range(self.CLOCK_TRIES):
            try:
                return self.clock_once()
            except Exception as e:  # a slow start, a timed-out probe, no replies
                errors.append(f"{type(e).__name__}: {e}")
                print(f"clock probe try {len(errors)} of {self.CLOCK_TRIES} failed: {errors[-1]}", file=sys.stderr, flush=True)
        raise RuntimeError(f"clock probe failed {len(errors)} times: " + " | ".join(errors))

    def viewer_lan_ip(self):
        """The viewer's LAN address for the probes that dial it directly (clock, localnet). The
        pair job's --peer-url is the rig's peer_relay on 127.0.0.1 since the relay landed, so its host
        is this Mac's loopback: a clock probe there found no clock-serve and every run died at its
        clock (exit 2, 2026-11-30). --peer-lan-ip names the real address."""
        from urllib.parse import urlsplit
        return getattr(self.a, "peer_lan_ip", None) or urlsplit(self.viewer.url).hostname

    def clock_over_peer(self):
        """Whether the clock rides TCP from the host to the viewer's LAN address: a fleet pair job
        (the host local, the viewer a PeerRemote). That is the path the host's peer-serve calls
        already proved; the UDP probe from the viewer died on Local Network privacy over the LAN
        (Errno 65) and got no answer over the tailnet (2026-11-27)."""
        return isinstance(self.viewer, PeerRemote) and getattr(self.host, "via", None) == "local"

    def clock_once(self):
        if self.clock_over_peer():
            return self.clock_once_tcp()
        # Port 0: a clock server still draining from the last probe never collides.
        srv = self.host.popen(f"{self.py} {self.me} clock-serve --bind {self.a.host_ip} "
                              f"--port 0 --seconds 180")
        line = readline(srv, time.time() + 45)
        out, udp = None, ""
        try:
            port = json.loads(line or "{}").get("listening")
            if not port:
                raise RuntimeError(f"clock-serve on {self.a.host} did not start: {line!r}"
                                   + popen_failure(srv))
            try:
                out = self.viewer.run(f"{self.py} {self.me} clock-probe --addr {self.a.host_ip}:{port} "
                                      f"--count {self.a.clock_count} --max-seconds {CLOCK_PROBE_SECONDS}",
                                      timeout=CLOCK_PROBE_SECONDS + 60)
            except RuntimeError as e:
                if tailnet(self.a.host_ip):
                    raise RuntimeError(f"{e}\n{TAILNET_UDP}") from None
                if "no clock replies" not in str(e):
                    raise
                said = readline(srv, time.time() + 2)
                why = (json.loads(said) if (said or "").startswith("{") else {}).get("reply_error")
                udp = str(e) + (f"\nclock-serve on {self.a.host} could not reply: {why}\n{CLOCK_REPLY_REFUSED}"
                                if why else "")
        finally:
            srv.terminate()
        if out is None:
            # The UDP reply was refused or lost; an accepted TCP socket's reply gets through (clock_serve_tcp).
            try:
                r = self.clock_once_tcp_to_host()
            except RuntimeError as e:
                raise RuntimeError(f"{udp}\nthe TCP clock to {self.a.host_ip} failed too: {e}") from None
            r["udp_error"] = udp[-300:]
            return r
        return json.loads(out.strip().splitlines()[-1])

    def clock_once_tcp_to_host(self):
        """The TCP clock in ssh mode: clock-serve --tcp on the host, clock-probe --tcp from the viewer. The offset
        sign is the UDP probe's (host minus viewer): the host serves, as there."""
        srv = self.host.popen(f"{self.py} {self.me} clock-serve --tcp --bind {self.a.host_ip} "
                              f"--port 0 --seconds 180")
        line = readline(srv, time.time() + 45)
        try:
            port = json.loads(line or "{}").get("listening")
            if not port:
                raise RuntimeError(f"clock-serve --tcp on {self.a.host} did not start: {line!r}")
            out = self.viewer.run(f"{self.py} {self.me} clock-probe --tcp --addr {self.a.host_ip}:{port} "
                                  f"--count {self.a.clock_count} --max-seconds {CLOCK_PROBE_SECONDS}",
                                  timeout=CLOCK_PROBE_SECONDS + 60)
        finally:
            srv.terminate()
        r = json.loads(out.strip().splitlines()[-1])
        r["path"] = "tcp viewer->host"
        return r

    def clock_once_tcp(self):
        viewer_ip = self.viewer_lan_ip()
        if ipaddress.ip_address(viewer_ip).is_loopback:
            raise RuntimeError(f"the viewer's address {viewer_ip} is a loopback (a relay's --peer-url); "
                               "pass --peer-lan-ip VIEWER_LAN_IP")
        srv = self.viewer.popen(f"{self.py} {self.me} clock-serve --tcp --bind {viewer_ip} "
                                f"--port 0 --seconds 180")
        line = readline(srv, time.time() + 45)
        try:
            port = json.loads(line or "{}").get("listening")
            if not port:
                raise RuntimeError(f"clock-serve --tcp on {self.a.viewer} did not start: {line!r}"
                                   + popen_failure(srv))
            out = self.host.run(f"{self.py} {self.me} clock-probe --tcp --addr {viewer_ip}:{port} "
                                f"--count {self.a.clock_count} --max-seconds {CLOCK_PROBE_SECONDS}",
                                timeout=CLOCK_PROBE_SECONDS + 60)
        finally:
            srv.terminate()
        r = json.loads(out.strip().splitlines()[-1])
        # The probe measured the viewer's clock minus the host's; every reader wants host minus viewer.
        r["offset_ns"] = -r["offset_ns"]
        r["path"] = "tcp host->viewer"
        return r

    def localnet_check(self):
        """A fleet pair job: whether each Mac's stream process may send UDP to the other's LAN
        address, before any leg. The viewer's bench runs under peer-serve and the host's serve under
        the rig (source=screen) or this step (synthetic); macOS Local Network privacy refuses a
        process with no grant at once (EHOSTUNREACH), and every leg then failed the same way, as "link
        failed: no network path ... sends refused: No route to host (os error 65)" (2026-11-27)."""
        viewer_ip = self.viewer_lan_ip()
        rec = {}
        try:
            out = self.viewer.run(f"{self.py} {self.me} localnet-probe --to {shlex.quote(self.a.host_ip)}", timeout=30)
            rec["viewer"] = json.loads(out.strip().splitlines()[-1])
        except Exception as e:  # noqa: BLE001 - an older peer or a broken probe: unknown, not denied
            rec["viewer"] = {"localnet": "unknown", "error": ends(repr(e), 200)}
        try:
            if self.synthetic:
                out = self.host.run(f"{self.py} {self.me} localnet-probe --to {shlex.quote(viewer_ip)}", timeout=30)
                rec["host"] = json.loads(out.strip().splitlines()[-1])
            else:
                rec["host"] = self.rig({"cmd": "localnet", "to": viewer_ip}).get("localnet") or {}
        except Exception as e:  # noqa: BLE001
            rec["host"] = {"localnet": "unknown", "error": ends(repr(e), 200)}
        self.log({"localnet": rec})
        denied = [side for side in ("viewer", "host") if rec[side].get("localnet") == "denied"]
        if denied:
            names = {"viewer": self.a.viewer, "host": self.a.host}
            raise SystemExit("localnet: " + "; ".join(
                f"the {side} Mac ({names[side]}) may not send to {rec[side].get('to')}" for side in denied)
                + ". " + LOCALNET_FIX)

    # cmux ------------------------------------------------------------------------------

    def cmux_attempt(self, origin, mode, snapshot=None):
        rec = {"stack": "cmux", "mode": mode, "ok": False}
        session = "vs-" + os.urandom(8).hex()
        bench = (f"{self.root}/bin/cmux-rd bench --link 1 --marker-origin {origin[0]},{origin[1]} ")
        if mode == "key":
            bench += bench_input(getattr(self.a, "cmux_input", "key"), self.a.samples,
                                 getattr(self, "marker_at", None))
        else:
            bench += f"--input none --duration-s {self.a.fps_seconds}"
            if getattr(self.a, "marker_log", False):
                bench += " --marker-log 1"
            if snapshot:
                bench += f" --snapshot {snapshot}"
        if self.viewer_argv:
            bench += " " + " ".join(shlex.quote(a) for a in self.viewer_argv)
        viewer = self.viewer.popen(bench)
        host = None
        try:
            line = readline(viewer, time.time() + 20)
            viewer_key = json.loads(line)["key"]
            clipboard = mode == "key" and getattr(self.a, "cmux_input", "key") == "clipboard"
            if clipboard and self.synthetic:
                raise RuntimeError("--cmux-input clipboard needs the rig (a real pasteboard), not --source synthetic-*")
            if clipboard:
                # The shared Mac's other app: it answers each probe on the pasteboard (clip-echo).
                rec["clip_echo_pid"] = self.rig({"cmd": "clip_echo", "seconds": int(self.a.timeout) + 60}).get("pid")
            if self.synthetic:
                host = self.host.popen(self.synthetic_serve(mode))
            else:
                host = self.host.popen(f"{self.py} {self.me} rig-call --root {self.root} "
                                       + shlex.quote(json.dumps({"cmd": "serve", "timing": mode == "key",
                                                                 "flags": {"--profile": "high"},
                                                                 "args": self.host_args,
                                                                 "test_loss_pct": getattr(self, "host_test_loss", None),
                                                                 "env": [f"{k}={v}" for k, v in self.host_env.items()],
                                                                 "link_bind": self.a.link_bind})))
            setup = {"session": session, "peer_key": viewer_key, "scope": "control", "stun": [],
                     "display": "main", "max_fps": self.a.max_fps,
                     "viewer": {"user": "viewer", "install": "screen-share-vs"}}
            if self.a.encode_profile:
                setup["encode_profile"] = self.a.encode_profile
            if clipboard:
                setup["clipboard"] = True  # the person's opt-in (serve.rs Setup.clipboard)
            host.stdin.write(json.dumps(setup) + "\n")
            host.stdin.flush()
            host_key, cands = None, []
            dl = time.time() + 20
            while True:
                line = readline(host, min(dl, time.time() + 0.3) if host_key and cands else dl)
                if not line:
                    break
                msg = json.loads(line)
                if "key" in msg:
                    host_key = msg["key"]
                elif "candidate" in msg:
                    cands.append(msg["candidate"])
                elif msg.get("candidates_done"):
                    break
            rec["host_candidates"] = cands
            if not host_key:
                # Without the host's key the viewer reads a null peer_key and says only "answer
                # line: invalid type: null"; the reason is in the host's stderr (11-27 try 9).
                raise RuntimeError(f"host printed no key in 20 s: {self.host_failure(host)}")
            cands = [c for c in cands if self.a.host_ip in c] or cands
            t0 = time.time()
            viewer.stdin.write(json.dumps({"session": session, "peer_key": host_key, "stun": [],
                                           "candidates": cands}) + "\n")
            viewer.stdin.flush()
            streams = {"host": host, "viewer": viewer}
            deadline = t0 + self.a.timeout
            while streams and time.time() < deadline and "report" not in rec:
                for who, p in list(streams.items()):
                    try:
                        line = p.lines.get(timeout=0.01)
                    except queue.Empty:
                        continue
                    if line is None:
                        del streams[who]
                        continue
                    try:
                        msg = json.loads(line)
                    except ValueError:
                        continue
                    if who == "viewer" and "candidate" in msg:
                        host.stdin.write(json.dumps(msg) + "\n")
                        host.stdin.flush()
                    elif who == "host" and msg.get("connected"):
                        rec["connect_ms"] = round((time.time() - t0) * 1000, 1)
                    elif who == "host" and "path" in msg:
                        rec.setdefault("paths", []).append(msg["path"])
                    elif who == "viewer" and ("g2g_ms" in msg or "marker_fps" in msg):
                        rec["report"] = msg
            rep = rec.pop("report", None)
            if rep:
                rec["ok"] = True
                if isinstance(rep.get("stage_ledger"), dict):
                    rec["stage_ledger"] = rep["stage_ledger"]
                rec["first_frame_ms"] = rep.get("first_frame_ms")
                if mode == "key":
                    rec["g2g_ms"] = rep.get("g2g_ms")
                    rec["lost"] = rep.get("lost")
                    rec["sample_times"] = rep.get("sample_times")
                    rec["first_frame_times"] = rep.get("first_frame_times")
                    rec["frames_per_s"] = rep.get("frames_per_s")
                else:
                    rec["marker_fps"] = rep.get("marker_fps")
                    rec["fps"] = rep.get("fps")
                    rec["mbit_per_s"] = rep.get("bytes", 0) * 8 / max(rep.get("seconds", 1), 1e-3) / 1e6
                    rec.update(motion_link(rep.get("series") or []))
                    if rep.get("series_100ms"):
                        # [ms into the window, Mbit/s received, host target kbps] every 100 ms
                        # (the target is fresh only with the host on --stats-every-ms 100).
                        rec["rate_100ms"] = fine_rate(rep["series_100ms"])
                    if rep.get("marker_log") is not None:
                        rec["marker_log"] = rep["marker_log"]
                        # Each second's end (viewer wall ms) and the host's newest stats then.
                        rec["series_stats"] = [[b.get("unix_ms"), (b.get("host_stats") or {}).get("kbps")]
                                               for b in rep.get("series") or []]
            else:
                rec.update(self.no_report(viewer, host))
        except Exception as e:  # noqa: BLE001 - a broken attempt is a failed attempt
            rec["error"] = repr(e)
        finally:
            for p in (viewer, host):
                if p and p.poll() is None:
                    try:
                        p.stdin.write(json.dumps({"stop": True}) + "\n")
                        p.stdin.flush()
                        p.stdin.close()
                    except Exception:  # noqa: BLE001
                        pass
            for p in (viewer, host):
                if p:
                    try:
                        p.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        p.kill()
                        p.wait()
        return rec

    def no_report(self, viewer, host):
        """A trial the viewer never reported: its error, and the host's side of it. A host that
        sent 0 bytes said why only in its stderr, which the report did not keep (12-16 ultra
        pair: every leg "no marker within 15 s (bytes 0 ...)" and nothing from the host)."""
        err = (viewer.stderr.read() if viewer.poll() is not None else "timeout")[-400:]
        return {"error": err, "host_error": self.host_failure(host)}

    def host_failure(self, host):
        """Why the host side said nothing: its exit status and stderr tail. `cmux-rd serve`
        writes stderr to state/serve.err both as a synthetic serve and under the rig; an exited
        rig-call adds its own pipe."""
        code = host.poll()
        state = "running" if code is None else f"exit {code}"
        try:
            tail = self.host.run(f"tail -c 600 {shlex.quote(self.root + '/state/serve.err')}", timeout=30)
            if not self.synthetic and code is not None:
                tail = (tail or "") + (host.stderr.read() or "")[-600:]
        except Exception as e:  # noqa: BLE001 - the reason is best effort
            tail = f"(stderr unread: {e!r})"
        return f"{state}; stderr: {(tail or '').strip() or '(empty)'}"

    def first_frame_breakdown(self, rec, timing, offset_ns):
        """connect -> first decoded frame, split with the host's log (ms, viewer clock).
        OFFSET_NS: host minus viewer, a number or a trial_clock (read at the session's start)."""
        t = rec.get("first_frame_times")
        opened = next((x for x in timing if "open_us" in x), None)
        f = next((x for x in timing if t and x.get("capture_us", x.get("release_us")) == t.get("capture_us")), None)
        if not (t and opened and f):
            return None
        clock = offset_ns if isinstance(offset_ns, dict) else {"offset_ns": offset_ns}
        off_us = offset_at(clock, t.get("start_ns")) / 1000.0
        start = t["start_ns"] / 1000.0
        arrived = f.get("arrived_us")

        def ms(us):
            return None if us is None else round(us / 1000.0, 3)

        return {
            # the viewer has the answer -> the host opens the session (handshake, hello, start)
            "signal": ms(opened["open_us"] - off_us - start),
            # capture stream and encoder start
            "capture_start": ms(opened["desktop_ready_us"] - opened["open_us"]),
            # the capture's first frame arrives
            "first_capture": ms(arrived - opened["desktop_ready_us"]) if arrived else None,
            "gate": ms(f.get("encode_start_us", f["release_us"]) - arrived) if arrived else None,
            "encode": ms(f["encoded_us"] - f.get("encode_start_us", f["release_us"])),
            "send": ms(f["sent_us"] - f["encoded_us"]),
            "down": ms(t["complete_ns"] / 1000.0 - (f["sent_us"] - off_us)),
            "decode": ms((t["decoded_ns"] - t["complete_ns"]) / 1000.0),
            "total": ms((t["decoded_ns"] - t["start_ns"]) / 1000.0),
            "bytes": f.get("encoded_bytes"),
            "idr": f.get("idr"),
        }

    def breakdown(self, rec, timing, offset_ns):
        """Per key press: where the time went, on the viewer's clock (ms). OFFSET_NS: host minus
        viewer, a number or a trial_clock (read at each press's send, so a drifting pair's
        cross-host spans stay right)."""
        frames = {}
        injects = []
        commits = sorted(x["commit_us"] for x in timing if "commit_us" in x)
        for line in timing:
            if "commit_us" in line:
                continue
            if "inject_us" in line:
                injects.append(line)
            elif "release_us" in line:
                frames[line.get("capture_us", line["release_us"])] = line
        injects.sort(key=lambda x: x["inject_us"])
        rows = []
        clock = offset_ns if isinstance(offset_ns, dict) else {"offset_ns": offset_ns}
        off_us = clock["offset_ns"] / 1000.0

        def v(host_us):  # a host time (µs) on the viewer's clock, at this press's offset
            return host_us - off_us

        def ms(us):
            return None if us is None else round(us / 1000.0, 3)

        for s in rec.get("sample_times") or []:
            f = frames.get(s["capture_us"])
            sent = s["sent_ns"] / 1000.0
            off_us = offset_at(clock, s["sent_ns"]) / 1000.0
            # The first injection the host read after this press was sent (1 ms of slack for
            # the clock estimate).
            inj = next((i for i in injects if i.get("recv_us") and v(i["recv_us"]) >= sent - 1000), None)
            if not f or not inj:
                continue
            shown, arrived = f.get("shown_us"), f.get("arrived_us")
            ready = arrived if arrived is not None else f.get("damage_us")
            # ss-capture's Linux field: when the encode thread began the capture (the readback).
            start = f.get("capture_start_us")
            # The marker's draw for this press: its first commit after the inject (rd.sh's join).
            k = bisect.bisect_left(commits, inj["inject_us"])
            commit = (commits[k] if k < len(commits)
                      and commits[k] - inj["inject_us"] <= COMMIT_JOIN_US else None)
            rows.append({
                "up": ms(v(inj["recv_us"]) - sent),
                "inject": ms(inj["inject_us"] - inj["recv_us"]),
                "draw": ms(shown - inj["inject_us"]) if shown else None,
                "commit": ms(commit - inj["inject_us"]) if commit is not None else None,
                # Below zero when the frame shown was composited before the commit (it holds
                # an earlier draw): counted, not hidden.
                "composite": ms(shown - commit) if shown and commit is not None else None,
                "sck": ms(arrived - shown) if shown and arrived else None,
                "lead": ms(shown - arrived) if shown and arrived else None,
                "gate": ms(f.get("encode_start_us", f["release_us"]) - arrived) if arrived else None,
                "gate_wait": ms((start if start is not None else f["release_us"]) - ready)
                if ready is not None else None,
                # capture start -> encode start, as the row says (a Mac host releases the gate
                # before it takes the frame, so release_us - start was below zero there).
                "readback": ms(f.get("encode_start_us", f["release_us"]) - start)
                if start is not None else None,
                "encode": ms(f["encoded_us"] - f.get("encode_start_us", f["release_us"])),
                "send": ms(f["sent_us"] - f["encoded_us"]),
                "first_packet": ms(s["first_rx_ns"] / 1000.0 - v(f["sent_us"])),
                "down": ms(s["complete_ns"] / 1000.0 - v(f["sent_us"])),
                "decode": ms((s["decoded_ns"] - s["complete_ns"]) / 1000.0),
                "total": ms((s["decoded_ns"] - s["sent_ns"]) / 1000.0),
                "bytes": f.get("encoded_bytes"),
            })
        return rows

    # --source synthetic: the host streams a generated picture (`cmux-rd serve --source
    # synthetic-still|synthetic-tick`), its marker at 0,0, and viewer input bumps the marker.
    # No rig, marker app or grant: any two Macs over ssh.

    def synthetic_timing_path(self):
        return shlex.quote(f"{self.root}/state/timing.jsonl")

    def synthetic_serve(self, mode):
        """The host command of one synthetic attempt: key trials show a still picture whose
        marker counts key presses (the marker app alone); fps trials move the bars and count
        every frame (the marker app's `--tick --motion`)."""
        source = "synthetic-still" if mode == "key" else "synthetic-tick"
        argv = [f"{self.root}/bin/cmux-rd", "serve", "--profile", "high", "--source", source]
        if self.a.synthetic_size:
            argv += ["--synthetic-size", self.a.synthetic_size]
        if getattr(self.a, "synthetic_scene", None):
            argv += ["--synthetic-scene", self.a.synthetic_scene]
        if self.a.link_bind:
            ipaddress.IPv4Address(self.a.link_bind)  # an IPv4 literal, or this attempt fails
            argv += ["--link-bind", f"{self.a.link_bind}:0"]
        argv += self.host_argv
        # Both modes log timing: key trials for the breakdown, fps trials for `host_frames`.
        timing = self.synthetic_timing_path()
        env = f": > {timing} && CMUX_RD_TIMING_LOG={timing} "
        pct = getattr(self, "host_test_loss", None)
        if pct:
            env += f"CMUX_RD_TEST_LOSS_PCT={shlex.quote(pct)} "
        for name, value in self.host_env.items():
            env += f"{name}={shlex.quote(value)} "
        err = shlex.quote(f"{self.root}/state/serve.err")
        return env + " ".join(shlex.quote(a) for a in argv) + f" 2> {err}"

    def marker_flags(self, flags):
        """The marker app's flags for one launch: with --marker-present metal, --metal too, so every
        stack's marker presents the same way."""
        return list(flags) + (["--metal"] if getattr(self.a, "marker_present", "appkit") == "metal" else [])

    def marker(self, flags):
        """The marker's origin for the next attempt: the marker app's (the rig), or 0,0."""
        if self.synthetic:
            return [0, 0]
        reply = self.rig({"cmd": "marker", "flags": self.marker_flags(flags)})
        origin = reply["origin"]
        # click and scroll must land on the marker or it never counts them (the bench's own --at
        # default, 960,600, misses it): the marker's click-at, else its pad from the origin.
        self.marker_at = reply.get("at") or [origin[0] + 32 * (CELLS + 2), origin[1] + 16]
        # The shared Mac's display rate, recorded on every row (log()).
        self.host_display = {k: reply[k] for k in ("refresh_hz", "mode_hz") if k in reply} or self.host_display
        time.sleep(0.5)
        return origin

    def host_commits(self):
        """The marker app's commit times of the last attempt, as timing lines ({"commit_us"}),
        or [] (synthetic, or a rig from before the `commits` command)."""
        if self.synthetic:
            return []
        try:
            reply = self.rig({"cmd": "commits"}, timeout=60)
        except Exception as e:  # an older rig: no Screen split, the rest of the trial stands
            print(f"marker commits unavailable: {e}", file=sys.stderr)
            return []
        return [{"commit_us": t} for t in reply.get("commits") or []]

    def host_timing(self):
        """The host's CMUX_RD_TIMING_LOG lines of the last attempt (then cleared)."""
        if not self.synthetic:
            return self.rig({"cmd": "timing"}, timeout=60).get("lines", [])
        timing = self.synthetic_timing_path()
        out = self.host.run(f"cat {timing} 2>/dev/null; : > {timing}", timeout=60)
        return [json.loads(x) for x in out.splitlines() if x.strip()]

    def finish_trial(self, rec, timing, clock):
        """A key trial's breakdown on its clock (trial_clock's dict); returns its rows."""
        rec["breakdown_clock"] = clock
        rec["breakdown"] = self.breakdown(rec, timing, clock)
        ff = self.first_frame_breakdown(rec, timing, clock)
        if ff:
            rec["first_frame_breakdown"] = ff
            self.ff_rows.append(ff)
        rec.pop("sample_times", None)
        return rec["breakdown"]

    def run_cmux(self, clock):
        firsts, g2g, fps, rows = [], [], [], []
        clipboard = getattr(self.a, "cmux_input", "key") == "clipboard"
        # A trial's cross-host spans read the clock line from its anchor to the next trial's
        # (trial_clock), so a trial with an anchor waits, unlogged, for the next anchor (or the
        # last trial); the records after it wait too, to keep run.jsonl in trial order.
        held, held_anchor, last_anchor = [], None, None

        def release(nxt):
            nonlocal held, held_anchor, last_anchor
            out = []
            for r, t in held:
                if t is not None:
                    out += self.finish_trial(r, t, trial_clock(r, clock, last_anchor, nxt))
                self.log(r)
            held, last_anchor, held_anchor = [], held_anchor or last_anchor, None
            return out
        # The first session after the rig starts can miss every key (the marker window is
        # not key yet), so warm-up attempts are logged but not counted.
        for n in range(1 - self.a.warmup, self.a.trials + 1):
            # --verbose: the marker logs when it committed each draw, for Screen's split.
            origin = self.marker(["--verbose"])
            rec = self.cmux_attempt(origin, "key")
            timing = self.host_timing() + self.host_commits()
            keep = getattr(self.a, "keep_timing", None)
            if keep:
                # Every frame line of the attempt as the host logged it (idr_reason,
                # target_kbps, its times), for per-frame analysis beyond the breakdown's join.
                with open(keep, "a") as f:
                    f.write(json.dumps({"trial": n, "warmup": n < 1, "lines": timing}) + "\n")
            if n < 1:
                rec.pop("sample_times", None)
                self.log(dict(rec, warmup=True))
                continue
            rec["trial"] = n
            if rec["ok"] and clipboard:
                # A copy-paste sample is a round trip to the echo (`echo_ns`): no frame, no
                # first frame, no stage breakdown; the row keeps the bench's `g2g_ms` and `lost`.
                g2g += [(s["echo_ns"] - s["sent_ns"]) / 1e6 for s in rec.get("sample_times") or []]
            elif rec["ok"]:
                firsts.append(rec["first_frame_ms"])
                g2g += [(s["decoded_ns"] - s["sent_ns"]) / 1e6 for s in rec.get("sample_times") or []]
                # A build with the stage ledger hands one per sample; every row then reads it.
                self.ledgers += [ledger_stages(s["ledger"]) for s in rec.get("sample_times") or []
                                 if s.get("ledger")]
                if rec.get("stage_ledger"):
                    self.summaries.append(rec["stage_ledger"])
                anchor = clock_anchor(rec)
                if anchor is not None:
                    rows += release(anchor)
                    held_anchor = anchor
                    held.append((rec, timing))
                elif held:
                    held.append((rec, timing))
                else:  # no anchor (an older bench): the run's offset, at once
                    rows += self.finish_trial(rec, timing, trial_clock(rec, clock))
                    self.log(rec)
                continue
            rec.pop("sample_times", None)
            if held:
                held.append((rec, None))
            else:
                self.log(rec)
        rows += release(None)
        for n in range(1, self.a.fps_trials + 1):
            origin = self.marker(["--tick", "--motion"])
            geo = self.motion_geometry()
            snap = f"{self.root}/state/motion-{n}.ppm" if geo else None
            rec = self.cmux_attempt(origin, "fps", snap)
            rec["trial"] = n
            if self.synthetic:
                lines = self.host_timing()
                rec["host_frames"] = host_frames(lines, self.a.max_fps)
                if getattr(self.a, "marker_log", False):
                    # Frame k of the log carries marker k (tick mode), for stall analysis.
                    rec["host_frame_times"] = [[x["release_us"], x.get("sent_us")]
                                               for x in lines if x.get("release_us") is not None]
            if rec["ok"]:
                fps.append(rec["marker_fps"])
                # Motion trials release every frame, so their ledger holds the most frames.
                if rec.get("stage_ledger"):
                    self.summaries.append(rec["stage_ledger"])
                self.motion_rows.append(rec)
                if geo:
                    rec["quality"] = self.frame_score(snap, geo, origin)
                    self.scores.append(rec["quality"])
            self.log(rec)
        if not self.synthetic:
            self.rig({"cmd": "stop"})
        return firsts, g2g, fps, rows

    def motion_geometry(self):
        """The marker's motion layout from its log on the shared Mac, or None (and why)."""
        if self.synthetic:
            # No marker app: the generated picture has no motion-geometry to score against.
            self.quality_null = ("--source synthetic: the generated picture has no "
                                 "motion-geometry to score against")
            return None
        try:
            geo = motion_geometry(self.host.run(f"cat {self.root}/state/marker.log", timeout=30))
        except Exception as e:  # noqa: BLE001 - quality is null, the run goes on
            self.quality_null = f"could not read the marker's log: {ends(repr(e), 200)}"
            return None
        if not geo:
            self.quality_null = ("the marker on the shared Mac predates motion-geometry "
                                 "(pass --tools or --marker-src from this tree)")
        return geo

    def frame_score(self, snap, geo, origin):
        cmd = (f"{self.py} {self.me} frame-score --ppm {snap} --delete --origin {origin[0]} "
               f"{origin[1]} --cell 32 --ocr {self.root}/bin/screen-eval-ocr "
               f"--geometry {shlex.quote(json.dumps(geo))}")
        try:
            return json.loads(self.viewer.run(cmd, timeout=120).strip().splitlines()[-1])
        except Exception as e:  # noqa: BLE001
            return {"frame_null": f"frame-score failed: {ends(repr(e), 200)}"}

    def app(self, remote, app, action, *extra, timeout=None):
        """`screen-share-vs.py app ACTION` on REMOTE for the app bundle APP: its JSON reply."""
        # The rpc positionals (method, params) come before --app: argparse takes no optional
        # positional after an option.
        cmd = (f"{self.py} {self.me} app {action} "
               + "".join(shlex.quote(str(x)) + " " for x in extra) + f"--app {shlex.quote(app)}")
        return json.loads(remote.run(cmd, timeout=timeout or self.a.timeout).strip().splitlines()[-1])

    def app_rpc(self, remote, app, method, params, timeout=None):
        return self.app(remote, app, "rpc", method, json.dumps(params), timeout=timeout)

    def until(self, seconds, fn, step=1.0):
        """FN's first truthy value within SECONDS (a bounded poll of another Mac's socket)."""
        deadline = time.time() + seconds
        while True:
            value = fn()
            if value or time.time() >= deadline:
                return value
            time.sleep(step)  # bounded by SECONDS

    def host_device(self):
        """The hub device id of the shared Mac: --app-host-device, the host app's own id
        (--app-host-app), or the viewer's online shared device named like the host Mac."""
        a = self.a
        if a.app_host_device:
            return a.app_host_device, "--app-host-device"
        if a.app_host_app:
            st = self.host_hub()
            if st.get("this_device"):
                return st["this_device"], "--app-host-app this_device"
            raise RuntimeError(f"the host app has no hub device id: {st}")
        name = self.host.run("scutil --get ComputerName").strip()
        st = self.viewer_hub()
        hits = [d for d in st.get("devices") or []
                if d.get("name") == name and d.get("online") and d.get("shared") and not d.get("this")]
        if len(hits) != 1:
            raise RuntimeError(f"no single online shared hub device named {name!r} "
                               f"(pass --app-host-device): {st.get('devices')}")
        return hits[0]["id"], f"hub device named {name!r}"

    def host_hub(self):
        """The host app's (--app-host-app) device hub row: `debug.device_hub state` (DEV), or a
        Release app's `mac_screen.state` hub row (this_device, registered, sharing, ...)."""
        a = self.a
        st = self.app_rpc(self.host, a.app_host_app, "debug.device_hub", {"action": "state"})
        if "method_not_found" in str(st.get("error") or ""):  # a Release host: every build's hub row
            st = self.app_rpc(self.host, a.app_host_app, APP_STATE_METHOD, {}).get("hub") or {}
        return st if isinstance(st, dict) else {}

    def wait_viewable(self, device, rec):
        """Waits up to HUB_WAIT for the host app to share and the viewer's hub to list DEVICE
        online and shared (share_blocker), so the connect asks for a Mac the viewer knows as the
        person's own. A viewer whose list lacks DEVICE reads it again (`debug.device_hub refresh`,
        DEV builds; a Release app has no such call and re-reads on its own after a failed read)
        every HUB_REFRESH_S. Raises naming what was still missing and the viewer list's own state."""
        why, last = [None], [{}]
        refreshed = [time.monotonic()]

        def viewable():
            host = self.host_hub() if self.a.app_host_app else {}
            rec["host_sharing"] = {k: host.get(k) for k in ("sharing", "sharing_state", "served_by_cmux_remote")
                                   if k in host}
            viewer = last[0] = self.viewer_hub()
            why[0] = share_blocker(host, viewer, device)
            if why[0] and "does not list" in why[0] and time.monotonic() - refreshed[0] >= self.HUB_REFRESH_S:
                refreshed[0] = time.monotonic()
                rec["viewer_refreshes"] = rec.get("viewer_refreshes", 0) + 1
                if not getattr(self, "app_release", False):
                    self.app_rpc(self.viewer, self.a.app_viewer, "debug.device_hub", {"action": "refresh"})
            return why[0] is None

        if not self.until(self.HUB_WAIT, viewable, 2):
            lst = viewer_list_state(last[0])
            raise RuntimeError(f"the host is not viewable from the app viewer after {self.HUB_WAIT:g} s: {why[0]}"
                               + (f" (the viewer's list: {lst})" if lst else ""))

    def open_app_pane(self, rec):
        """Launch the app viewer, open a full-control Mac Screen pane to the host through the
        app's control socket (debug.device_hub connect), and wait for its first frame. Fills
        REC; returns the pane's state row (window_pid, window_id, transport, ...)."""
        a = self.a
        env = []
        for e in a.app_viewer_env or []:
            env += ["--env", e]
        launch = self.app(self.viewer, a.app_viewer, "launch", "--state", f"{self.root}/state",
                          "--frame", a.app_viewer_frame, "--wait", "120",
                          *(["--encode-profile", APP_PROFILE[a.encode_profile]] if a.encode_profile else []),
                          *(["--background"] if a.app_viewer_background else []), *env,
                          timeout=a.timeout + 180)
        rec["launch"] = launch
        if launch.get("error"):
            raise RuntimeError(launch["error"])
        self.app_launched = not launch.get("reused")
        self.app_release = rec["release"] = bool(launch.get("release"))
        seen = [{}]

        def signed_in():
            st = seen[0] = self.viewer_hub()
            return st if st.get("signed_in") else None

        hub = self.until(self.HUB_WAIT, signed_in, 2)
        if not hub:
            rec["viewer_hub"] = hub_brief(seen[0])
            raise RuntimeError(hub_not_ready(seen[0], self.app_release))
        device, rec["host_device_via"] = self.host_device()
        rec["host_device"] = device
        self.wait_viewable(device, rec)
        tab, row = self.connect_pane(device, rec)
        if self.fit_window(tab, row, rec):
            # The stream size is fixed at the connect from the pane's width: a pane that grew
            # keeps its first stream (1280x720 from a 1100 pt window). A second connect asks
            # again from the wide pane; its open replaces the first session, whose tab is closed.
            first = tab
            rec["window_fit"]["first"] = {"tab": first, "connect": rec.pop("connect", None),
                                          "tab_focus": rec.pop("tab_focus", None)}
            tab, row = self.connect_pane(device, rec)
            rec["window_fit"]["stream_after"] = row.get("frame")
            rec["window_fit"]["close_first"] = self.app_rpc(self.viewer, a.app_viewer, "action.run", {
                "action": "closeTab", "origin": "cli", "target": {"kind": "tab", "id": first}})
        if row.get("session_scope") != "full":
            raise RuntimeError(f"the pane's session is {row.get('session_scope')!r}, not full control")
        if row.get("window_on_primary_display") is False:
            raise RuntimeError("the app's window is not on the main display (marker-locate reads -D 1)")
        rec["tab"] = tab
        return row

    def fit_window(self, tab, row, rec):
        """Fills the main display with the viewer's window when it is narrower than WINDOW_FIT of
        it: the app's zoomWindow (the window's standard frame, the screen's visible frame). A
        launched app's window opens 1100x720 (its test frame env needs CMUX_NEXT_NO_ACTIVATE),
        and a pane under 1280 px asks for a 1280x720 stream, so the host's marker shows at a
        fraction of its size and marker-locate misses it. True when the window grew. Records
        rec["window_fit"]: both frames, the stream size and the zoom."""
        win, screen = nsrect(row.get("window_frame_points")), nsrect(row.get("primary_screen_frame_points"))
        fit = rec["window_fit"] = {"window_before": row.get("window_frame_points"),
                                   "screen": row.get("primary_screen_frame_points"),
                                   "stream_before": row.get("frame")}
        if not win or not screen:
            fit["null"] = "the pane row has no window or screen frame (an app before its window fields)"
            return False
        if win[2] >= self.WINDOW_FIT * screen[2]:
            fit["zoomed"] = False
            return False
        a = self.a
        fit["zoom"] = self.app_rpc(self.viewer, a.app_viewer, "action.run", {"action": "zoomWindow", "origin": "cli"})
        last = [row]

        def grown():
            got = (self.pane_rows(tab) or [{}])[0]
            last[0] = got
            frame = nsrect(got.get("window_frame_points"))
            return got if frame and frame[2] >= self.WINDOW_FIT * screen[2] else None

        fit["zoomed"] = bool(self.until(15, grown, 1))
        fit["window_after"] = last[0].get("window_frame_points")
        return fit["zoomed"]

    def connect_pane(self, device, rec):
        """One connect to DEVICE and the wait for its tab's first frame in a window: (tab, row).
        Raises naming what the pane lacked."""
        a = self.a

        def tabs():
            return {t["tab"] for t in self.pane_rows()}

        before = tabs()
        # One connect: it opens a Mac Screen tab even when it answers "no pane", so a retry
        # would open a second tab that replaces the first session. The new tab is followed.
        if self.app_release:
            # Every build's open: an automation open of the person's own device asks for the
            # scope at once (MacScreenActions.record). Without focus a "cli" open is not a view
            # change (ActionInvocation.allowsViewChange), so the tab opens unselected: it connects
            # and decodes, but its pane is in no window and window_id stays null. focus selects it.
            rec["connect"] = self.app_rpc(self.viewer, a.app_viewer, "action.run", {
                "action": "macScreen.open", "origin": "cli", "focus": True,
                "args": {"device": device, "scope": "full", "autoconnect": True}})
        else:
            rec["connect"] = self.app_rpc(self.viewer, a.app_viewer, "debug.device_hub",
                                          {"action": "connect", "device": device, "scope": "full"})
        new = self.until(15, lambda: tabs() - before) or set()
        if len(new) != 1:
            raise RuntimeError(f"connect opened {len(new)} Mac Screen tabs: {rec['connect']}")
        tab = next(iter(new))

        host_debug = [bool(a.app_host_app)]

        def ready():
            if host_debug[0]:
                st = self.app_rpc(self.host, a.app_host_app, "debug.device_hub", {"action": "state"})
                if "method_not_found" in str(st.get("error") or ""):
                    # A Release host: its saved permission for this viewer decides, no prompt to answer.
                    host_debug[0] = False
                    rec["host_release"] = True
                for req in st.get("pending_requests") or []:
                    self.app_rpc(self.host, a.app_host_app, "debug.device_hub",
                                 {"action": "decide", "session": req["id"], "choice": "always_full"})
            row = (self.pane_rows(tab) or [{}])[0]
            last[0] = row
            if row.get("has_frame") and "window_id" in row and not row["window_id"] and "tab_focus" not in rec:
                # A frame, but the pane is in no window: its tab is not the one shown. Select it once.
                rec["tab_focus"] = self.app_rpc(self.viewer, a.app_viewer, "action.run", {
                    "action": "tab.focus", "origin": "cli", "focus": True,
                    "target": {"kind": "tab", "id": tab}})
            ok = row.get("phase") == "connected" and row.get("has_frame") and row.get("window_id")
            return row if ok else None

        last = [{}]
        row = self.until(a.timeout, ready, 2)
        if not row and self.app_release and last[0].get("has_frame") and "window_id" not in last[0]:
            raise RuntimeError("the Release app's mac_screen.state has no window_id (a NIGHTLY before "
                               "the pane's window fields): observe cannot find its window")
        if not row and last[0].get("has_frame") and "window_id" in last[0] and not last[0]["window_id"]:
            rec["pane"] = pane_brief(last[0])
            # The reason leads with the details: the leg's null keeps only the error's tail.
            raise RuntimeError(f"tab.focus: {json.dumps(rec.get('tab_focus'), sort_keys=True)}; the pane: "
                               f"{json.dumps(rec['pane'], sort_keys=True)}; the app's Mac Screen pane has "
                               "frames of the host, but the pane has no on-screen window (window_id null) "
                               "after its tab was selected, so observe cannot time it")
        if not row:
            rec["pane"] = pane_brief(last[0])
            hint = "" if a.app_host_app else ", or pass --app-host-app"
            raise RuntimeError("the app's Mac Screen pane showed no frame of the host in "
                               f"{a.timeout:g} s (approve it on the host{hint}); the pane: "
                               f"{json.dumps(rec['pane'], sort_keys=True)}")
        return tab, row

    def viewer_hub(self):
        """The viewer app's device hub: `debug.device_hub state` (DEV), or a Release app's
        `mac_screen.state` hub row, signed in once its hub runs and this device is registered."""
        a = self.a
        if not getattr(self, "app_release", False):
            return self.app_rpc(self.viewer, a.app_viewer, "debug.device_hub", {"action": "state"})
        reply = self.app_rpc(self.viewer, a.app_viewer, APP_STATE_METHOD, {})
        if reply.get("error"):  # kept for the failure's reason (hub_not_ready)
            return {"error": reply["error"], "signed_in": False}
        hub = reply.get("hub") or {}
        return dict(hub, signed_in=bool(hub.get("running") and hub.get("registered")))

    def pane_rows(self, tab=None):
        """The viewer app's Mac Screen tab rows (one TAB's, or all): `debug.mac_screen state`, or a
        Release app's `mac_screen.state` (window_pid, window_id, hub_session, session_scope too)."""
        a = self.a
        if getattr(self, "app_release", False):
            st = self.app_rpc(self.viewer, a.app_viewer, APP_STATE_METHOD, {"tab": tab} if tab else {})
        else:
            st = self.app_rpc(self.viewer, a.app_viewer, "debug.mac_screen",
                              {"action": "state", **({"tab": tab} if tab else {})})
        return st.get("tabs") or []

    def read_app_timings(self, tab):
        """The pane's own frame timings from `mac_screen.state` (every build; APP_TIMING_FIELDS, each a
        {count, p50, p95, max} of the last frames): decode, glass (decoded to on glass, the
        drawable's presentedHandler) and decode_present (released to on glass). Waits up to 30 s
        for a full window of APP_TIMING_WINDOW frames; a short window is kept and says so."""
        a = self.a
        last = {}

        def full():
            rows = self.app_rpc(self.viewer, a.app_viewer, APP_STATE_METHOD,
                                {"tab": tab}).get("tabs") or [{}]
            last.update(rows[0])
            dp = rows[0].get("decode_present_ms") or {}
            return rows[0] if (dp.get("count") or 0) >= APP_TIMING_WINDOW else None

        self.until(30, full, 1)
        timings = {k: last[k] for k in APP_TIMING_FIELDS if isinstance(last.get(k), dict)}
        if not timings.get("decode_present_ms"):
            return {"null": "the pane reported no decode_present_ms (an app before cmux#47235?)"}
        n = timings["decode_present_ms"].get("count") or 0
        if n < APP_TIMING_WINDOW:
            timings["short_window"] = n
        return timings

    def app_failure_evidence(self, since):
        """Why the app pane showed no picture, from both Macs: the host app's whole hub row and
        each app's Mac Screen log lines since SINCE (APP_DIAG_CATEGORIES). The pane row's
        hub_phase stream_failed with no hub_reason names neither end; these do. Never raises."""
        a = self.a
        out = {}
        host_app = getattr(a, "app_host_app", None)
        if host_app:
            try:
                out["host_hub"] = self.host_hub()
            except Exception as e:  # noqa: BLE001
                out["host_hub"] = {"null": ends(repr(e), 200)}
        for side, remote, app in (("viewer", self.viewer, a.app_viewer), ("host", self.host, host_app)):
            if not app:
                out[f"{side}_log"] = {"null": "no --app-host-app: no app on the host to read"}
                continue
            try:
                out[f"{side}_log"] = self.app(remote, app, "logs", "--since", f"{since:.0f}", timeout=150)
            except Exception as e:  # noqa: BLE001
                out[f"{side}_log"] = {"null": ends(repr(e), 200)}
        return out

    def close_app_pane(self, rec):
        a = self.a
        row = rec.get("pane") or {}
        try:
            if row.get("hub_session") and not getattr(self, "app_release", False):
                rec["end"] = self.app_rpc(self.viewer, a.app_viewer, "debug.device_hub",
                                          {"action": "end", "session": row["hub_session"]})
            if getattr(self, "app_launched", False):
                # Only the app this run launched; a reused one keeps running.
                rec["quit"] = self.app_rpc(self.viewer, a.app_viewer, "action.run",
                                           {"id": "quitEndSessions"}, timeout=60)
            elif (rec.get("window_fit") or {}).get("zoomed"):
                # A reused app gets its window's own size back: a second zoom restores it.
                rec["window_fit"]["unzoom"] = self.app_rpc(self.viewer, a.app_viewer, "action.run",
                                                           {"action": "zoomWindow", "origin": "cli"})
        except Exception as e:  # noqa: BLE001
            rec["close_error"] = ends(repr(e), 300)

    def run_presented(self):
        """Key press to the presented frame through a visible viewer pane on the viewing Mac
        (cmux-rd observe): the pane --presented-* name, or the cmux NEXT app's own Mac Screen
        pane that --app-viewer opens. The latencies in ms, or None."""
        a = self.a
        app_mode = bool(getattr(a, "app_viewer", None))
        if not app_mode and not (a.presented_pid and a.presented_window and a.presented_origin
                                 and a.presented_at):
            self.presented_source = {"null": "no --app-viewer or --presented-* flags"}
            return None
        if self.synthetic:
            # The viewer pane shows the host's real display (the host app's own share, not the synthetic
            # `cmux-rd serve` of the trials), so this leg needs the marker app there, which the rig runs.
            # A synthetic run starts no rig in setup; this leg starts it in the sharing app
            # (--app-host-app, which holds the session the pane shows) or --rig-launch's.
            launcher = getattr(a, "app_host_app", None) if app_mode else None
            launcher = launcher or RIG_APPS.get(getattr(a, "rig_launch", None))
            try:
                self.start_rig(launcher)
            except Exception as e:  # noqa: BLE001
                why = ("--source synthetic: the presented leg needs the marker app on the host's display, "
                       f"and no rig runs it: {e}")[:300]
                self.presented_source = {"null": why}
                self.log({"skipped": "presented", "why": why})
                return None
        rec = {"stack": "cmux", "mode": "presented"}
        started = time.time()
        try:
            # A rig or app error costs this leg only, never the tables after it.
            if app_mode:
                rec["source"] = "app-viewer"
                row = rec["pane"] = self.open_app_pane(rec)
            self.rig({"cmd": "marker", "flags": self.marker_flags([])})
            time.sleep(0.5)
            if app_mode:
                loc = self.app(self.viewer, a.app_viewer, "locate", "--state", f"{self.root}/state",
                               "--locate", f"{self.root}/bin/screen-eval-marker-locate", "--wait", "10")
                if loc.get("error"):
                    raise RuntimeError(loc["error"])
                pid, window = row["window_pid"], row["window_id"]
                origin, cell, at = loc["origin"], loc["cell"], loc["at"]
            else:
                pid, window = a.presented_pid, a.presented_window
                origin, cell, at = a.presented_origin, a.presented_cell, a.presented_at
            self.presented_source = presented_source(
                "app-viewer" if app_mode else "presented-flags", pid=pid, window=window,
                origin=origin, cell=cell, at=at, input=a.presented_input,
                **({"app": a.app_viewer, "tab": rec.get("tab"), "host_device": rec.get("host_device"),
                    "transport": row.get("transport"), "path": row.get("path"),
                    "encode_profile": a.encode_profile,
                    "encode_profile_applied": (rec.get("launch") or {}).get("encode_profile_applied"),
                    "encode_profile_setting": (rec.get("launch") or {}).get("encode_profile_setting")}
                   if app_mode else {}))
            rec["presented_source"] = self.presented_source
            cmd = (f"{self.root}/bin/cmux-rd observe --pid {int(pid)} "
                   f"--window {int(window)} --input {a.presented_input} --samples {int(a.samples)} "
                   f"--cell-size {int(cell)} "
                   f"--marker-origin {shlex.quote(origin)} --at {shlex.quote(at)}")
            rec["observe"] = cmd
            rep = json.loads(self.viewer.run(cmd, timeout=self.a.timeout).strip().splitlines()[-1])
            rec["ok"] = rep.get("complete") is True
            rec["presented_ms"] = [x / 1000.0 for x in rep.get("samples_us") or []]
            rec.update({k: rep.get(k) for k in ("p50_ms", "p95_ms", "n", "method", "error")
                        if rep.get(k) is not None})
            if app_mode:
                self.app_timings = self.read_app_timings(rec.get("tab"))
                rec["app_timings"] = self.app_timings
                # The app's own stage ledger for this session (logged every 5 s, cumulative).
                time.sleep(5.5)
                led = self.app(self.viewer, a.app_viewer, "ledger", "--pid", int(pid),
                               "--since", f"{started:.0f}")
                self.app_ledger = ({"ledger": led["ledger"], "lines": led.get("lines")}
                                   if led.get("ledger") else
                                   {"null": led.get("error") or "the app logged no stage ledger"})
                rec["app_ledger_lines"] = led.get("lines")
        except Exception as e:  # noqa: BLE001
            rec.update({"ok": False, "error": ends(repr(e), 800)})
            if app_mode:
                rec["evidence"] = self.app_failure_evidence(started)
            if self.presented_source is None:
                self.presented_source = {"null": f"{rec.get('source', 'presented-flags')}: {ends(repr(e), 800)}"}
        finally:
            try:
                self.rig({"cmd": "stop"})  # the marker this leg started
            except Exception as e:  # noqa: BLE001
                rec["stop_error"] = ends(repr(e), 200)
            if app_mode:
                self.close_app_pane(rec)
        self.log(rec)
        if not rec.get("ok") and self.presented_source and "null" not in self.presented_source:
            self.presented_source = {**self.presented_source, "error": rec.get("error") or "observe incomplete"}
        return rec["presented_ms"] if rec.get("ok") else None

    def run_apple_presented(self):
        """The same through a visible Screen Sharing.app window on the viewing Mac, when
        --apple-presented-* name one: Apple's glass to glass. None otherwise."""
        a = self.a
        if getattr(a, "apple_viewer", False):
            return self.run_apple_viewer()
        if not (a.apple_presented_pid and a.apple_presented_window and a.apple_presented_origin
                and a.apple_presented_at):
            self.apple_presented_source = {"null": "no --apple-viewer or --apple-presented-* flags"}
            return None
        self.apple_presented_source = presented_source(
            "presented-flags", pid=a.apple_presented_pid, window=a.apple_presented_window,
            origin=a.apple_presented_origin, cell=a.apple_presented_cell, at=a.apple_presented_at)
        got = self.observe("apple", a.apple_presented_pid, a.apple_presented_window,
                           a.apple_presented_origin, a.apple_presented_cell, a.apple_presented_at)
        if got is None:
            self.apple_presented_source = {**self.apple_presented_source, "null": "observe incomplete"}
        return got

    def apple_cmd(self, action, *extra):
        """`screen-share-vs.py apple ACTION` on the viewing Mac: its JSON reply."""
        cmd = (f"{self.py} {self.me} apple {action} "
               + " ".join(shlex.quote(str(x)) for x in extra))
        return json.loads(self.viewer.run(cmd, timeout=self.a.timeout + 60).strip().splitlines()[-1])

    def run_apple_viewer(self):
        """--apple-viewer: open Screen Sharing.app on the viewing Mac to the host, find its window
        and the marker in it, then observe it like --apple-presented-*. A failure costs Apple's
        presented Total only (its null reason in apple_presented_source), never the other stacks."""
        a = self.a
        rec, win = {"stack": "apple", "mode": "apple-viewer"}, {}
        try:
            self.rig({"cmd": "marker", "flags": self.marker_flags([])})
            time.sleep(0.5)
            try:
                win = rec["open"] = self.apple_cmd(
                    "open", "--host", a.host_ip, "--user", a.vnc_user,
                    "--password-file", a.vnc_password_file, "--state", f"{self.root}/state",
                    "--locate", f"{self.root}/bin/screen-eval-marker-locate",
                    "--wait", a.timeout, "--locate-wait", 10)
            finally:
                self.rig({"cmd": "stop"})  # observe starts its own marker
            if win.get("error"):
                raise RuntimeError(win["error"])
            self.apple_presented_source = presented_source(
                "apple-viewer", pid=win["pid"], window=win["window"], title=win.get("title"),
                origin=win["origin"], cell=win["cell"], at=win["at"], launched=win.get("launched"))
            self.log(rec)
            got = self.observe("apple", win["pid"], win["window"], win["origin"], win["cell"], win["at"])
            if got is None:
                self.apple_presented_source = {**self.apple_presented_source, "null": "observe incomplete"}
            return got
        except Exception as e:  # noqa: BLE001
            why = redact_vnc(str(e))[-300:]
            self.apple_presented_source = {"null": f"--apple-viewer: {why}"}
            rec["error"] = why
            self.log(rec)
            return None
        finally:
            if win.get("pid"):
                try:
                    self.log({"stack": "apple", "close": self.apple_cmd(
                        "close", "--pid", win["pid"], *(["--launched"] if win.get("launched") else []),
                        "--state", f"{self.root}/state")})
                except Exception as e:  # noqa: BLE001
                    self.log({"stack": "apple", "close_error": ends(repr(e), 200)})

    def observe(self, stack, pid, window, origin, cell, at):
        """cmux-rd observe on the viewing Mac against one visible viewer window: key press posted
        to PID -> the ScreenCaptureKit display time of the frame whose marker changed. It never
        reads the stream, so it times any viewer the same way. The latencies in ms, or None."""
        cmd = (f"{self.root}/bin/cmux-rd observe --pid {int(pid)} "
               f"--window {int(window)} --input key --samples {int(self.a.samples)} "
               f"--cell-size {int(cell)} "
               f"--marker-origin {shlex.quote(origin)} --at {shlex.quote(at)}")
        rec = {"stack": stack, "mode": "presented", "observe": cmd}
        try:
            # A rig error costs this leg only, never the tables after it.
            self.rig({"cmd": "marker", "flags": self.marker_flags([])})
            time.sleep(0.5)
            rep = json.loads(self.viewer.run(cmd, timeout=self.a.timeout).strip().splitlines()[-1])
            rec["ok"] = rep.get("complete") is True
            rec["presented_ms"] = [x / 1000.0 for x in rep.get("samples_us") or []]
            rec.update({k: rep.get(k) for k in ("p50_ms", "p95_ms", "n", "method", "error")
                        if rep.get(k) is not None})
        except Exception as e:  # noqa: BLE001
            rec.update({"ok": False, "error": ends(repr(e), 800)})
        finally:
            try:
                self.rig({"cmd": "stop"})  # the marker this leg started
            except Exception as e:  # noqa: BLE001
                rec["stop_error"] = ends(repr(e), 200)
        self.log(rec)
        return rec["presented_ms"] if rec.get("ok") else None

    # macOS Screen Sharing -----------------------------------------------------------------

    def run_apple(self):
        if not (self.a.vnc_user and self.a.vnc_password_file):
            self.apple_skipped = "skipped: no --vnc-user / --vnc-password-file given"
            return None
        firsts, g2g, fps = [], [], []
        env = (f"VNC_USERNAME={shlex.quote(self.a.vnc_user)} "
               f"VNC_PASSWORD_FILE={shlex.quote(self.a.vnc_password_file)} ")
        for mode, trials, flags in (("key", self.a.trials, []),
                                    ("fps", self.a.fps_trials, ["--tick", "--motion"])):
            for n in range(1 - (self.a.warmup if mode == "key" else 0), trials + 1):
                origin = self.rig({"cmd": "marker", "flags": self.marker_flags(flags)})["origin"]
                time.sleep(0.5)
                cmd = (env + f"{self.py} {self.me} rfb-bench --host {self.a.host_ip} "
                       + (f"--cua-vnc {self.root}/bin/cua-vnc " if self.a.cua_vnc
                          else f"--rfb-viewer {self.root}/bin/rfb-viewer.py ")
                       + f"--origin {origin[0]} {origin[1]} "
                       f"--cell 32 --mode {mode} --input {self.a.apple_input} --samples {self.a.samples} "
                       f"--duration-s {self.a.fps_seconds}")
                rec = {"stack": "apple", "mode": mode, "trial": n}
                try:
                    rep = json.loads(self.viewer.run(cmd, timeout=self.a.timeout).strip().splitlines()[-1])
                    rec.update(rep)
                    rec["ok"] = "error" not in rep
                except Exception as e:  # noqa: BLE001
                    rec.update({"ok": False, "error": ends(repr(e), 800)})
                if n < 1:
                    rec["warmup"] = True
                self.log(rec)
                if n < 1:
                    time.sleep(2)
                    continue
                if rec["ok"]:
                    firsts.append(rec["first_frame_ms"])
                    if mode == "key":
                        g2g += rec["key_to_frame_ms"]
                    else:
                        fps.append(rec["marker_fps"])
                # Screen Sharing keeps a closed session's state for a moment.
                time.sleep(2)
        self.rig({"cmd": "stop"})
        self.apple_g2g = g2g
        return firsts, g2g, fps

    def main(self):
        """One leg: setup, the shaped link if --shape names a profile, every stack, the tables.
        Returns the budget record."""
        if tailnet(self.a.host_ip):
            print(f"warning: --host-ip {self.a.host_ip} is a tailnet address. {TAILNET_UDP}",
                  file=sys.stderr, flush=True)
        self.setup()
        try:
            # Inside the try: a start that fails after it applied part of the shaping is cleared
            # now, not by the watchdog after --shape-max-s (self.shaped is set before the start).
            self.shape_start()
            return self.measure()
        finally:
            self.shape_clear()

    def shape_start(self):
        """The leg's link profile: mac-holds.sh (dummynet) on the shared Mac's egress to the
        viewing Mac only, for --shape PROFILE; its detached watchdog clears it after
        --shape-max-s even if this script dies."""
        if not self.a.shape:
            return
        if not self.a.viewer_ip:
            raise SystemExit("--shape needs --viewer-ip (the viewing Mac's address on the link)")
        self.host.put(MAC_HOLDS, f"{self.root}/bin/mac-holds.sh")
        self.shaped = True
        self.shape_run(f"start {shlex.quote(self.a.shape)} {int(self.a.shape_max_s)} "
                       f"{shlex.quote(self.a.viewer_ip)}")
        self.log({"shape": self.a.shape, "peer": self.a.viewer_ip, "max_s": self.a.shape_max_s})

    def shape_clear(self):
        if not self.shaped:
            return
        rec = {"shape_end": self.a.shape}
        try:
            holds = self.shape_run("holds")
            rec["holds"] = [json.loads(x) for x in holds.splitlines() if x.startswith("{")]
        except Exception as e:  # noqa: BLE001 - the holds log is evidence; the clear still runs
            rec["holds_error"] = ends(repr(e), 200)
        try:
            self.shape_run("clear")
            self.shaped = False
        except Exception as e:  # noqa: BLE001
            rec["clear_error"] = ends(repr(e), 800) + " (the watchdog clears it after --shape-max-s)"
        self.log(rec)

    def shape_run(self, verb):
        """mac-holds.sh VERB as root on the shared Mac. --shape-sudo is a prefix run there
        (default `sudo -n`) on MAC_HOLDS_INSTALLED when the Mac has it, else on ROOT/bin's copy;
        or with `local:` a command run here with {host} filled in (`local:fleet-sudo {host}`)."""
        script = f"/bin/bash {self.root}/bin/mac-holds.sh {verb}"
        via = self.a.shape_sudo
        if via.startswith("local:"):
            argv = shlex.split(via[len("local:"):].replace("{host}", self.a.host)) + [script]
            p = subprocess.run(argv, capture_output=True, text=True, timeout=120)
            if p.returncode != 0:
                raise RuntimeError(f"{' '.join(argv)[:120]}: exit {p.returncode}: "
                                   f"{p.stderr.strip()[-400:]}")
            return p.stdout
        installed = shlex.quote(MAC_HOLDS_INSTALLED)
        return self.host.run(f"p={installed}; [ -x \"$p\" ] || p={shlex.quote(self.root + '/bin/mac-holds.sh')}; "
                             f"{via} /bin/bash \"$p\" {verb}", timeout=120)

    def measure(self):
        clock0 = self.clock()
        self.log({"clock": clock0, "host": self.a.host, "viewer": self.a.viewer,
                  "host_ip": self.a.host_ip, "link": self.a.link})
        if self.clock_over_peer():
            self.localnet_check()
        results = {}
        stacks = self.a.stacks.split(",")
        rows = []
        if "cmux" in stacks:
            f, g, fps, rows = self.run_cmux(clock0)
            results["cmux Mac Screen" + (" (synthetic)" if self.synthetic else "")] = (f, g, fps)
            self.presented = self.run_presented()
        if "apple" in stacks and self.synthetic:
            # Screen Sharing shows the real display; the synthetic picture is cmux's alone.
            self.apple_skipped = "--source synthetic streams no display (cmux leg only)"
            self.log({"skipped": "apple", "why": "--source synthetic streams no display"})
        elif "apple" in stacks:
            r = self.run_apple()
            results["macOS Screen Sharing"] = r
            self.apple_presented = self.run_apple_presented()
        try:
            clock1 = self.clock()
            self.log({"clock_end": clock1,
                      "drift_ms": (clock1["offset_ns"] - clock0["offset_ns"]) / 1e6})
        except Exception as e:  # noqa: BLE001 - the drift check never costs the table
            self.log({"clock_end_error": ends(repr(e), 800)})
        self.table(results, clock0, rows)
        return self.budget(stacks, rows, clock0)

    def budget(self, stacks, rows, clock):
        """The design's budget table, printed and written as one {"budget"} line."""
        cmux = apple = None
        if "cmux" in stacks:
            cmux = {"rows": rows, "ledgers": self.ledgers, "summaries": self.summaries,
                    "presented": self.presented, "presented_source": self.presented_source,
                    "app_ledger": self.app_ledger, "app_timings": self.app_timings,
                    "motion_rows": self.motion_rows, "scores": self.scores,
                    "quality_null": self.quality_null}
        if "apple" in stacks:
            apple = ({"skipped": self.apple_skipped} if self.apple_skipped
                     else {"g2g": self.apple_g2g, "presented": self.apple_presented,
                           "presented_source": self.apple_presented_source})
        b = build_budget(cmux, apple, label=self.a.label, rev=self.rev, link=self.a.link,
                         rtt=clock.get("rtt_min_ms"), source=self.a.source,
                         cmux_input=getattr(self.a, "cmux_input", "key"), host=self.a.host,
                         viewer=self.a.viewer, host_args=self.host_args,
                         viewer_args=self.viewer_args,
                         encode_profile=getattr(self.a, "encode_profile", None))
        print()
        print("\n".join(format_budget(b)))
        self.log({"budget": b})
        return b

    def table(self, results, clock, rows):
        rtt = clock.get("rtt_ms") or {}
        print()
        print(f"link {self.a.link} {self.a.host} -> {self.a.viewer} ({self.a.host_ip}): "
              f"udp rtt min {clock['rtt_min_ms']:.2f} ms, p50 {rtt.get('p50')} ms, p95 {rtt.get('p95')} ms")
        if self.host_args or self.viewer_args:
            print(args_text({"host_args": self.host_args, "viewer_args": self.viewer_args}))
        print(f"{'stack':<22} {'first_frame_ms p50/p95':>24} {'key_to_frame_ms p50/p95':>25} "
              f"{'fps (motion) p50':>17} {'n':>10}")
        summ = {}
        for name, r in results.items():
            if r is None:
                print(f"{name:<22} {'skipped: no VNC_USERNAME / VNC_PASSWORD_FILE given':>60}")
                continue
            f, g, fps = r
            sf, sg, sp = summary(f), summary(g), summary(fps)
            summ[name] = {"first_frame_ms": sf, "key_to_frame_ms": sg, "fps": sp}
            fmt = lambda s: f"{s['p50']:.1f} / {s['p95']:.1f}" if s else "-"  # noqa: E731
            print(f"{name:<22} {fmt(sf):>24} {fmt(sg):>25} {(sp['p50'] if sp else '-'):>17} "
                  f"{len(f)}tr/{len(g)}k")
        if self.motion_rows:
            m = self.motion_rows
            peak = [r["mbit_per_s_peak"] for r in m if r.get("mbit_per_s_peak") is not None]
            loss = [r["loss_pct_mean"] for r in m if r.get("loss_pct_mean") is not None]
            loss_max = [r["loss_pct_max"] for r in m if r.get("loss_pct_max") is not None]
            link = {"mbit_per_s_avg": round(statistics.mean(r["mbit_per_s"] for r in m), 2),
                    "mbit_per_s_peak": round(max(peak), 2) if peak else None,
                    "loss_pct_mean": round(statistics.mean(loss), 3) if loss else None,
                    "loss_pct_max": round(max(loss_max), 3) if loss_max else None}
            summ["cmux_motion_link"] = link
            print()
            print(f"cmux under motion ({len(m)} x {self.a.fps_seconds} s): received "
                  f"{link['mbit_per_s_avg']} Mbps avg, {link['mbit_per_s_peak']} Mbps peak (1 s); "
                  f"host loss {link['loss_pct_mean']} % mean, {link['loss_pct_max']} % max")

        def stage_table(title, rows, keys):
            print()
            print(title)
            stages = {}
            for k in keys:
                xs = [row[k] for row in rows if row.get(k) is not None]
                if xs:
                    stages[k] = {"p50": round(pct(xs, 50), 2), "p95": round(pct(xs, 95), 2),
                                 "mean": round(statistics.mean(xs), 2)}
                    print(f"  {k:<13} {stages[k]['p50']:>8} {stages[k]['p95']:>8} {stages[k]['mean']:>8}")
            return stages

        if rows:
            summ["cmux_breakdown"] = stage_table(
                "cmux key-to-frame breakdown (ms, viewer clock; p50 / p95 / mean over samples)", rows,
                ["up", "inject", "draw", "commit", "composite", "sck", "gate", "encode", "send", "first_packet", "down",
                 "decode", "total"])
        if self.ff_rows:
            summ["cmux_first_frame_breakdown"] = stage_table(
                "cmux first-frame breakdown (ms, viewer clock; p50 / p95 / mean over trials)",
                self.ff_rows, ["signal", "capture_start", "first_capture", "gate", "encode", "send",
                               "down", "decode", "total"])
        self.log({"summary": summ, "link": self.a.link, "rtt": clock})


def parse_legs(spec):
    """--legs: comma-separated LINK or LINK=PROFILE (a mac-holds.sh profile). A leg named after a
    profile (wifi-away) is shaped with it; any other name (wired) is not."""
    legs = []
    for item in (spec or "").split(","):
        item = item.strip()
        if not item:
            continue
        name, _, profile = item.partition("=")
        if not profile and name in MAC_HOLDS_PROFILES:
            profile = name
        if profile and profile not in MAC_HOLDS_PROFILES:
            raise SystemExit(f"--legs {item}: unknown profile {profile!r} "
                             f"(mac-holds.sh has {', '.join(MAC_HOLDS_PROFILES)})")
        legs.append((name, profile or None))
    return legs


def cmd_run(args):
    legs = parse_legs(args.legs)
    if not legs:
        Orchestrator(args).main()
        return
    budgets, failed = [], []
    for name, profile in legs:
        leg = argparse.Namespace(**vars(args))
        leg.link, leg.shape = name, profile
        try:
            budgets.append(Orchestrator(leg).main())
        except (Exception, SystemExit) as e:  # noqa: BLE001 - one failed leg must not lose the others
            failed.append(name)
            print(f"leg {name} failed: {e!r}"[:600], file=sys.stderr, flush=True)
            # The ledger keeps why, so a reader of --out alone (the stage table's NOW row) names the failed leg
            # and its cause instead of only missing its table (a wifi-away leg whose `sudo -n` asked for a password).
            if getattr(args, "out", None):
                with open(args.out, "a") as out:
                    out.write(json.dumps({"leg_failed": name, "profile": profile, "error": ends(repr(e), 800)}) + "\n")
    budgets = [b for b in budgets if b]
    if budgets:  # every leg failed: no table, so the failure below is the last line
        print()
        print("\n".join(format_legs(budgets)))
    if failed:
        raise SystemExit(f"legs failed: {', '.join(failed)} (the table holds the rest)")


def app_env(text):
    """--app-viewer-env KEY=VALUE: only the app's own CMUX_* variables."""
    if not APP_ENV.fullmatch(text):
        raise argparse.ArgumentTypeError(f"{text!r}: want CMUX_NAME=value")
    return text


def build_parser():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--host", required=True, help="the shared Mac (reach/ssh name)")
    r.add_argument("--viewer", required=True, help="the viewing Mac (reach/ssh name)")
    r.add_argument("--host-ip", required=True, help="the shared Mac's address on the measured link")
    r.add_argument("--link", default="wired", help="a label for the table")
    r.add_argument("--link-bind", help="bind the shared Mac's link socket to this address (its "
                   "Wi-Fi address when Ethernet shares the subnet), so both directions use it")
    r.add_argument("--via", choices=["reach", "ssh", "spool", "local", "peer"], default="reach",
                   help="spool: reach with no stdin (a lane VM's broker relay; SpoolRemote); "
                   "local: both Macs are this one (run the orchestrator on the shared Mac); "
                   "peer: the other Mac's `peer-serve` at --peer-url (a fleet pair job)")
    r.add_argument("--local-mac", help="this Mac is --host or --viewer NAME: its commands run here, "
                   "and only the other end goes over --via")
    r.add_argument("--peer-url", help="--via peer: http://LAN_IP:PORT of the other Mac's peer-serve")
    r.add_argument("--peer-token-file", help="--via peer: the run token (64 hex), 0600")
    r.add_argument("--peer-lan-ip", help="--via peer: the other Mac's LAN address, when --peer-url is a "
                   "relay on 127.0.0.1 (the pair job's rig peer_relay); the clock and localnet probes dial it")
    r.add_argument("--root", default="cmux-rd-test", help="relative to the remote home")
    r.add_argument("--python", default="/usr/bin/python3")
    r.add_argument("--bin", help="local cmux-rd (macOS arm64, features bench,link) to install")
    r.add_argument("--host-bin", help="install this on the shared Mac instead of --bin (for example a "
                   "script that execs a shipped app's `cmux rd`, so its serve is what is measured)")
    r.add_argument("--marker-src", help="local mac-marker/main.swift to build on the shared Mac")
    r.add_argument("--cua-vnc", help="local cua-vnc/bin/cua-vnc to install on the viewing Mac")
    r.add_argument("--rfb-viewer", help="the Apple leg's RFB client without --cua-vnc "
                                        "(default: this repo's scripts/measure/screen-stream-eval/rfb-viewer.py)")
    r.add_argument("--rig-launch", choices=sorted(RIG_APPS), help="start the rig in cmux NEXT")
    r.add_argument("--stacks", default="cmux,apple")
    r.add_argument("--source", choices=["screen", "synthetic"], default="screen",
                   help="synthetic: the host streams a generated picture with the marker "
                   "(`cmux-rd serve --source synthetic-*`), input bumps the marker; no rig, "
                   "marker app or Screen Recording/Accessibility grant (cmux leg only). The "
                   "presented leg (--app-viewer) still shows the host's display: it starts the "
                   "rig in --app-host-app (or --rig-launch's app) for the marker app")
    r.add_argument("--synthetic-size", help="WxH of the synthetic picture (default 1920x1080)")
    r.add_argument("--marker-log", action="store_true",
                   help="fps trials keep every decoded marker change and, with --source synthetic, "
                   "the host's frame times (frame-by-frame recovery after a stall)")
    r.add_argument("--synthetic-scene", choices=["bars", "text", "noise", "churn"],
                   help="what the synthetic picture shows under the marker (default bars; text "
                   "and noise translate; churn is new content every frame)")
    r.add_argument("--host-arg", action="append", metavar="ARG",
                   help="an extra `cmux-rd serve` flag, repeatable, in the = form since it starts "
                        "with - (--host-arg=--resolution-ladder --host-arg=--max-qp=40); only "
                        + ", ".join(sorted(HOST_ARGS)) + " (a switch is sent as `--flag 1`)")
    r.add_argument("--host-test-loss", type=float, metavar="PCT",
                   help="drop PCT %% of the host's video and parity datagrams (CMUX_RD_TEST_LOSS_PCT "
                        "on its `cmux-rd serve`): a loss leg with no dummynet hold and no sudo. Each "
                        "row records host_test_loss_pct")
    r.add_argument("--keep-timing", metavar="PATH",
                   help="append each key attempt's host CMUX_RD_TIMING_LOG lines to PATH, one JSON "
                        "line per attempt ({trial, warmup, lines})")
    r.add_argument("--host-env", action="append", metavar="NAME=VALUE",
                   help="an environment variable on the host's `cmux-rd serve`, repeatable; only "
                        + ", ".join(sorted(HOST_ENV)) + ". Each row records host_env")
    r.add_argument("--marker-present", choices=("appkit", "metal"), default="appkit",
                   help="how the marker app puts its cells on screen: appkit (an AppKit layer commit) or "
                        "metal (a CAMetalLayer presented at once, display sync off, two drawables: about "
                        "one refresh less Screen stage). A metal row records marker_present")
    r.add_argument("--viewer-arg", action="append", metavar="ARG",
                   help="an extra `cmux-rd bench` flag for the viewer, repeatable, in the = form "
                        "(--viewer-arg=--caps=video.scaled); only " + ", ".join(sorted(VIEWER_ARGS)))
    r.add_argument("--trials", type=int, default=10)
    r.add_argument("--warmup", type=int, default=1, help="uncounted key attempts first")
    r.add_argument("--fps-trials", type=int, default=3)
    r.add_argument("--samples", type=int, default=30)
    r.add_argument("--fps-seconds", type=int, default=10)
    r.add_argument("--max-fps", type=int, default=60)
    r.add_argument("--encode-profile", choices=("standard", "ultra"),
                   help="the cmux stack's profile, asked in the setup line as the app's viewer "
                        "asks it (default: none sent, so the host runs standard)")
    r.add_argument("--clock-count", type=int, default=60,
                   help="clock probes per try; the probe also stops after "
                   f"{CLOCK_PROBE_SECONDS:g} s (the minimum-RTT sample needs few replies)")
    r.add_argument("--timeout", type=float, default=120)
    r.add_argument("--vnc-user", default=os.environ.get("VNC_USERNAME"))
    r.add_argument("--vnc-password-file", help="path on the viewing Mac (0600)")
    r.add_argument("--out", help="JSON lines file; its last line is the budget table (`compare`)")
    r.add_argument("--label", help="before|after (or any name): written into the budget record")
    r.add_argument("--rev", help="the commit the tools were built at (default: --tools DIR/rev)")
    r.add_argument("--tools", help="an unpacked tools/ folder from screen-stream-eval.sh "
                   "tools-only=1: cmux-rd, cmux-rd-marker, screen-eval-ocr")
    r.add_argument("--apple-input", choices=["key", "click"], default="key",
                   help="the Apple leg's timed input (key: after one focus click on the pad)")
    r.add_argument("--cmux-input", choices=["key", "click", "scroll", "clipboard"], default="key",
                   help="the cmux leg's timed input: each kind goes through the host's injector and "
                   "bumps the marker (keyDown, mouseDown, scrollWheel); clipboard: copy-paste round "
                   "trips through the shared Mac's pasteboard (cap clipboard.text, clip-echo there)")
    r.add_argument("--presented-pid", type=int, help="a visible viewer pane's process on the "
                   "viewing Mac: Total then ends at the presented frame (cmux-rd observe)")
    r.add_argument("--presented-window", type=int, help="that pane's CGWindow id")
    r.add_argument("--presented-origin", help="X,Y: the marker in the viewing Mac's capture pixels")
    r.add_argument("--presented-cell", type=int, default=32, help="the marker cell in those pixels")
    r.add_argument("--presented-at", help="X,Y: the marker's gray pad in those pixels")
    r.add_argument("--apple-viewer", action="store_true",
                   help="open Screen Sharing.app on the viewing Mac to --host-ip (--vnc-user, "
                   "--vnc-password-file), find its window and the marker in it, and time it to the "
                   "presented frame like --apple-presented-*; needs --tools (screen-eval-marker-locate)")
    r.add_argument("--apple-presented-pid", type=int, help="Screen Sharing.app's process on the "
                   "viewing Mac, its window showing the shared Mac: Apple's Total then ends at the "
                   "presented frame (cmux-rd observe)")
    r.add_argument("--apple-presented-window", type=int, help="that window's CGWindow id")
    r.add_argument("--apple-presented-origin", help="X,Y: the marker in the viewing Mac's capture pixels")
    r.add_argument("--apple-presented-cell", type=int, default=32, help="the marker cell in those pixels")
    r.add_argument("--apple-presented-at", help="X,Y: the marker's gray pad in those pixels")
    r.add_argument("--legs", help="every stack once per leg, then one table of all legs: "
                   "comma-separated LINK or LINK=PROFILE, e.g. wired,wifi-away; a mac-holds.sh "
                   "profile shapes that leg (needs --viewer-ip)")
    r.add_argument("--shape", choices=MAC_HOLDS_PROFILES, help="shape this run with a mac-holds.sh "
                   "profile (dummynet on the shared Mac's egress to --viewer-ip)")
    r.add_argument("--viewer-ip", help="the viewing Mac's address on the measured link (--shape)")
    r.add_argument("--shape-max-s", type=int, default=3600,
                   help="the shaper's watchdog clears it after this many seconds")
    r.add_argument("--shape-sudo", default="sudo -n", help="how mac-holds.sh gets root: a prefix "
                   "run on the shared Mac, or `local:CMD` run here with {host} filled in "
                   "(`local:fleet-sudo {host}`)")
    r.add_argument("--presented-input", choices=("key", "click"), default="key",
                   help="the presented leg's timed input, posted to the pane's process (no pointer move)")
    r.add_argument("--app-viewer", metavar="APP", help="a cmux NEXT app bundle on the viewing Mac (DEV "
                   "or channel build): launch it (`open -n`), open its Mac Screen pane to the host "
                   "through its control socket, and end Total at the frame it presents")
    r.add_argument("--app-viewer-env", action="append", type=app_env, metavar="CMUX_KEY=VALUE",
                   help="extra launch environment for --app-viewer (repeatable), e.g. "
                   "CMUX_AUTH_CREDENTIALS_FILE=... to sign it in")
    r.add_argument("--app-viewer-frame", default="0,0,1500,950",
                   help="X,Y,W,H of the app's window (CMUX_NEXT_TEST_WINDOW_FRAME)")
    r.add_argument("--app-viewer-background", action="store_true",
                   help="launch it with `open -g` and CMUX_NEXT_NO_ACTIVATE=1 (its window then "
                   "opens behind others, and observe refuses an obscured pane)")
    r.add_argument("--app-host-device", help="the host's hub device id (default: --app-host-app's, "
                   "else the viewer's online shared device named like the host Mac)")
    r.add_argument("--app-host-app", metavar="APP", help="the sharing cmux NEXT app on the host: "
                   "its device id, and it approves the viewer's request (always full)")
    r.set_defaults(fn=cmd_run)
    ap_ = sub.add_parser("app", help="on the viewing Mac: drive a cmux NEXT app (--app-viewer)")
    ap_.add_argument("action", choices=("rpc", "launch", "locate", "ledger", "logs"))
    ap_.add_argument("method", nargs="?", help="rpc: the control socket method")
    ap_.add_argument("params", nargs="?", help="rpc: its params as JSON")
    ap_.add_argument("--app", required=True, help="the app bundle")
    ap_.add_argument("--state", default="~/.cache/cmux-rd-vs/state", help="launch/locate: scratch folder")
    ap_.add_argument("--env", action="append", type=app_env, help="launch: CMUX_KEY=VALUE")
    ap_.add_argument("--frame", help="launch: CMUX_NEXT_TEST_WINDOW_FRAME")
    ap_.add_argument("--background", action="store_true", help="launch: open -g, CMUX_NEXT_NO_ACTIVATE=1")
    ap_.add_argument("--encode-profile", choices=("balanced", "ultra"),
                     help="launch: remote.screenSharingProfile, through a CMUX_NEXT_CONFIG_FILE")
    ap_.add_argument("--wait", type=float, default=120, help="launch/locate: seconds")
    ap_.add_argument("--locate", help="locate: the screen-eval-marker-locate binary")
    ap_.add_argument("--pid", type=int, help="ledger: the app's process")
    ap_.add_argument("--since", type=float, help="ledger/logs: epoch seconds")
    ap_.set_defaults(fn=cmd_app)
    sa = sub.add_parser("apple", help="on the viewing Mac: open or close Screen Sharing.app (--apple-viewer)")
    sa.add_argument("action", choices=("open", "close"))
    sa.add_argument("--host", help="open: the shared Mac's address")
    sa.add_argument("--user", help="open: its VNC user")
    sa.add_argument("--password-file", help="open: the password file on this Mac (never printed)")
    sa.add_argument("--state", default="~/.cache/cmux-rd-vs/state", help="scratch folder")
    sa.add_argument("--locate", help="open: the screen-eval-marker-locate binary")
    sa.add_argument("--wait", type=float, default=60, help="open: seconds for the window")
    sa.add_argument("--locate-wait", type=float, default=10, help="open: seconds for the marker")
    sa.add_argument("--pid", type=int, help="close: Screen Sharing's process")
    sa.add_argument("--launched", action="store_true", help="close: this run started that process")
    sa.set_defaults(fn=cmd_apple)
    t = sub.add_parser("table", help="the stage ledger of every budget record in result files")
    t.add_argument("files", nargs="+")
    t.set_defaults(fn=cmd_table)
    ps = sub.add_parser("peer-serve", help="the other Mac of a pair job: run what the orchestrator posts")
    ps.add_argument("--bind", required=True, help="this Mac's LAN address")
    ps.add_argument("--port", type=int, default=4181)
    ps.add_argument("--token-file", required=True)
    ps.add_argument("--hold-s", type=int, default=7200)
    ps.add_argument("--first-contact-s", type=int,
                    default=int(os.environ.get("CMUX_PEER_FIRST_CONTACT_S") or 600),
                    help="exit 3 when no accepted request arrives in this many seconds (0: off)")
    ps.set_defaults(fn=cmd_peer_serve)
    pr = sub.add_parser("peer-relay", help="the rig's child: forward /run and /done on 127.0.0.1 to peer-serve")
    pr.add_argument("--to", required=True, help="http://VIEWER_LAN_IP:PORT")
    pr.add_argument("--port-file", required=True)
    pr.set_defaults(fn=cmd_peer_relay)
    ln = sub.add_parser("localnet-probe", help="whether this process may send UDP to a LAN address (JSON)")
    ln.add_argument("--to", help="the LAN address (default: the gateway)")
    ln.set_defaults(fn=cmd_localnet_probe)
    m = sub.add_parser("compare", help="two result files side by side")
    m.add_argument("before")
    m.add_argument("after")
    m.add_argument("--json", action="store_true")
    m.set_defaults(fn=cmd_compare)
    fs = sub.add_parser("frame-score")
    fs.add_argument("--ppm", required=True)
    fs.add_argument("--geometry", required=True, help="the marker's motion-geometry JSON")
    fs.add_argument("--origin", type=int, nargs=2, required=True)
    fs.add_argument("--cell", type=int, default=32)
    fs.add_argument("--ocr", help="screen-eval-ocr; without it the text error is null")
    fs.add_argument("--delete", action="store_true", help="remove the PPM when done")
    fs.set_defaults(fn=cmd_frame_score)
    g = sub.add_parser("rig")
    g.add_argument("--root", default="~/cmux-rd-test")
    g.set_defaults(fn=cmd_rig)
    c = sub.add_parser("rig-call")
    c.add_argument("--root", default="~/cmux-rd-test")
    c.add_argument("request")
    c.set_defaults(fn=cmd_rig_call)
    ce = sub.add_parser("clip-echo", help="on the shared Mac (the rig starts it): answer clipboard probes")
    ce.add_argument("--seconds", type=float, default=600)
    ce.add_argument("--every-ms", type=float, default=10)
    ce.set_defaults(fn=cmd_clip_echo)
    s = sub.add_parser("clock-serve")
    s.add_argument("--bind", default="0.0.0.0")
    s.add_argument("--port", type=int, default=47123)
    s.add_argument("--seconds", type=float, default=30)
    s.add_argument("--tcp", action="store_true", help="answer over TCP (a fleet pair job's viewer)")
    s.set_defaults(fn=cmd_clock_serve)
    p = sub.add_parser("clock-probe")
    p.add_argument("--addr", required=True)
    p.add_argument("--count", type=int, default=200)
    p.add_argument("--max-seconds", type=float, default=CLOCK_PROBE_SECONDS,
                   help="stop probing after this long, replies or not (a lossy link)")
    p.add_argument("--gap-ms", type=float, default=5)
    p.add_argument("--tcp", action="store_true", help="ask clock-serve --tcp")
    p.set_defaults(fn=cmd_clock_probe)
    b = sub.add_parser("rfb-bench")
    b.add_argument("--host", required=True)
    b.add_argument("--port", type=int, default=5900)
    b.add_argument("--cua-vnc", help="cua-vnc's client module; without it (or missing), rfb-viewer.py")
    b.add_argument("--rfb-viewer", help="rfb-viewer.py (default: this repo's)")
    b.add_argument("--origin", type=int, nargs=2, required=True)
    b.add_argument("--cell", type=int, default=32)
    b.add_argument("--mode", choices=["key", "fps"], default="key")
    b.add_argument("--input", choices=["key", "click"], default="key",
                   help="key mode's input: a key after one focus click, or a click on the pad")
    b.add_argument("--samples", type=int, default=30)
    b.add_argument("--duration-s", type=float, default=10)
    b.set_defaults(fn=cmd_rfb_bench)
    return ap


def main():
    args = build_parser().parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
