#!/usr/bin/env python3
"""Screen Sharing under netem: the real `cmux-rd serve` host and `cmux-rd bench --link`
viewer, in two network namespaces joined by a veth whose ends carry `tc netem`.

  sudo screen-share-netem.py BIN --rtt MS --loss PCT [--attempts N] [--samples S]
                             [--blip-at S --blip-s S]
                             [--drop-seconds S --drop-seconds S]
                             [--workload marker|motion] [--size WxH]
                             [--out FILE.jsonl]
  sudo screen-share-netem.py BIN --probe --out FILE.jsonl

--probe is goals/screen-share-fast.md's probe (cmuxterm-hq goals/screen-share-netem.md): 50 ms RTT and 1 % loss,
a baseline row of fresh sessions, then a drop-10s and a drop-60s row (a full drop 3 s after connect), 10 sessions
each, a drop-300s row of 5 (the 5 min drop of cmuxterm-hq goals/screen-share-netem-1s-nightly.md), and a switch row
of 10: 3 s after connect the viewer's address moves (10.77.0.2 -> 10.77.0.3, the old one removed), the way a laptop
that leaves Wi-Fi for a hotspot comes back with a new source address on the same socket. Its --out file is what
cmuxterm-hq screen_share_fast_receipt.py extract --format netem publishes as NOW's screen_share_fast.netem_unmet and
screen_share_fast.netem_1s_unmet.

It is the connectivity harness's netem leg (cmuxterm-hq docs/architecture/connectivity-harness)
applied to Mac Screen's own session path: `serve` is the host Mac Screen runs (`CmuxNextMacScreen`),
the device hub's signaling is played by this script the way `hub-session-local.py` does, and the
link is cmux-rd-link over UDP between the namespaces. Only the capture differs: an Xvfb display with
`cmux-rd testapp` drawing the marker, not ScreenCaptureKit.

Each attempt is one fresh session (new keys, new link). Per attempt it records:
  benchmark_profile  workload, display size, effective sample budget, topology, trigger and timeout
                     (use distinct build labels when custom host arguments differ)
  connect_ms      answer handed to the viewer -> host prints {"connected":true}
  first_frame_ms  the viewer's own clock: first-frame wait start -> first decoded marker
  first_frame_stages_ms  available viewer-clock intervals within that wait, without raw timestamps
  g2g_ms          key press -> decoded marker, p50/p95 (input to photon)
  g2g_samples_ms  individual shown key-to-marker durations when the viewer reports complete samples
  input_sent      total sampled inputs (shown and lost)
  g2g_with_lost_ms  viewer latency distribution including lost inputs at its reported wait bound
  frames_per_s, mbit_per_s
  stalls_ms       with --blip-at: 100 % loss both ways for the selected drop duration, then the time from
                  the first lost key press to the next one that showed
  recovered_after_drop
                  true when a marker arrived after the selected full-drop interval
  recovery_ms     the longest stall minus the drop itself: how long frames took to come back once
                  the network did
  switch row      recovered_after_drop is true when a key press sent after the address moved came back
                  as a marker and the host did not end the session; recovery_ms is the longest stall
With --gate-recovery-ms MS every drop row is a gate: the run exits 1, naming each attempt, when an
attempt did not recover or took longer than MS to. CI runs the 10 s and 60 s rows this way
(screen-share-drop-gate.yml), so a change that breaks the reconnect after a drop fails its PR.
An attempt that does not connect, or ends before its samples, counts as a failed connect.
"""
import argparse, json, os, select, shutil, subprocess, sys, time
from bisect import bisect_left

HOST_NS, VIEW_NS = "rdshare-h", "rdshare-v"
HOST_IP, VIEW_IP = "10.77.0.1", "10.77.0.2"
# The viewer's address after the switch row's move: same veth, same subnet, the old address removed.
SWITCH_IP = "10.77.0.3"
SWITCH = "switch"
# How long the switch row keeps the bench running past the move: room for a reconnect and its samples.
SWITCH_WINDOW_S = 10


def _readable(fds, timeout=None):
    """The FDS (fds or objects with fileno()) ready to read within TIMEOUT seconds (None: no limit), as
    select.select's first list. Through poll(): select.select() refuses an fd at or above FD_SETSIZE (1024)."""
    import select
    poller = select.poll()
    for f in fds:
        poller.register(f, select.POLLIN)
    got = {fd for fd, _ in poller.poll(None if timeout is None else min(max(0.0, timeout) * 1000, 2**31 - 1))}
    return [f for f in fds if (f if isinstance(f, int) else f.fileno()) in got]


def sh(cmd, check=True):
    return subprocess.run(cmd, shell=True, check=check, capture_output=True, text=True)


# Exit status when the link could not be set up (a kernel with no sch_netem, a missing netns): no attempt ran,
# so the gate's step names the setup, not a drop that "did not recover".
SETUP_FAILED = 3


class SetupError(Exception):
    pass


def setup_sh(cmd):
    """sh() for setup steps: a failure names the command and its stderr (tc's "Specified qdisc kind is unknown"
    on a kernel without sch_netem) instead of a bare CalledProcessError with the output swallowed."""
    r = sh(cmd, check=False)
    if r.returncode != 0:
        raise SetupError(f"`{cmd}` exited {r.returncode}: {(r.stderr or r.stdout).strip() or 'no output'}")
    return r


def netem(rtt, loss, extra=""):
    half = rtt / 2
    for ns, dev in ((HOST_NS, "vh"), (VIEW_NS, "vv")):
        sh(f"ip netns exec {ns} tc qdisc replace dev {dev} root netem delay {half}ms "
           f"loss {loss}% {extra} limit 100000")


def setup_link(args):
    teardown()
    setup_sh(f"ip netns add {HOST_NS}")
    setup_sh(f"ip netns add {VIEW_NS}")
    setup_sh(f"ip link add vh netns {HOST_NS} type veth peer name vv netns {VIEW_NS}")
    for ns, dev, ip in ((HOST_NS, "vh", HOST_IP), (VIEW_NS, "vv", VIEW_IP)):
        setup_sh(f"ip netns exec {ns} ip link set lo up")
        setup_sh(f"ip netns exec {ns} ip addr add {ip}/24 dev {dev}")
        setup_sh(f"ip netns exec {ns} ip link set {dev} mtu 1500 up")
        sh(f"ip netns exec {ns} ethtool -K {dev} gso off tso off gro off", check=False)
    # Removing the viewer's first address must leave the added one (the switch row), not flush it.
    sh(f"ip netns exec {VIEW_NS} sysctl -qw net.ipv4.conf.vv.promote_secondaries=1", check=False)
    # A pool VM can have sch_netem built as a module that nothing loaded yet; a kernel without it fails below.
    sh("modprobe sch_netem", check=False)
    half = args.rtt / 2
    for ns, dev in ((HOST_NS, "vh"), (VIEW_NS, "vv")):
        setup_sh(f"ip netns exec {ns} tc qdisc replace dev {dev} root netem delay {half}ms "
                 f"loss {args.loss}% limit 100000")


def setup(args):
    try:
        setup_link(args)
    except SetupError as error:
        teardown()
        print(f"screen-share-netem: could not set up the netem link on {os.uname().release}: {error}",
              file=sys.stderr, flush=True)
        sys.exit(SETUP_FAILED)
    disp = args.display
    if not shutil.which("Xvfb"):
        sys.exit("screen-share-netem: Xvfb is not installed; the host has no display to capture")
    xvfb = subprocess.Popen(["ip", "netns", "exec", HOST_NS, "Xvfb", disp, "-screen", "0",
                             f"{args.size}x24", "-nolisten", "tcp"],
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    # The display is up when its socket is; a fixed sleep lost that race on a loaded runner
    # (testapp: "Connection refused").
    sock = f"/tmp/.X11-unix/X{disp.lstrip(':').split('.')[0]}"
    deadline = time.monotonic() + 10
    while not os.path.exists(sock) and xvfb.poll() is None and time.monotonic() < deadline:
        time.sleep(0.05)
    started(xvfb, "Xvfb " + disp)
    app = subprocess.Popen(["ip", "netns", "exec", HOST_NS, args.bin, "testapp", "--display", disp,
                            "--workload", args.workload],
                           stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    time.sleep(1.0)
    started(app, "testapp", others=[xvfb])
    return [app, xvfb]


def started(proc, what, others=()):
    """Stops the run when a helper exited during start-up: every attempt after it would fail
    with the host's "Connection refused" and say nothing of why. OTHERS, the helpers already
    started, are stopped too: an Xvfb left running holds its display, and the next run exits
    at start with "Server is already active"."""
    if proc.poll() is None:
        return
    err = (proc.stderr.read() if proc.stderr else "").strip()
    for other in others:
        if other.poll() is None:
            other.kill()
            other.wait()
    teardown()
    sys.exit(f"screen-share-netem: {what} exited {proc.returncode} at start: {err[-400:]}")


def run_status(records):
    """The run's exit status: 1 when no attempt reached a first frame (it measured nothing)."""
    return 0 if any(r.get("ok") for r in records) else 1


def teardown():
    for ns in (HOST_NS, VIEW_NS):
        sh(f"ip netns del {ns}", check=False)


class Lines:
    """Lines from a child's stdout, read off the descriptor itself. A buffered pipe's readline()
    pulls every line that has arrived into Python's buffer, where select() no longer sees them:
    a host that printed displays, key and candidates in one write left the key there, and the
    attempt timed out with no key ("answer line: invalid type: null"), about one session in
    ten, or half of them on a busy machine."""

    def __init__(self, pipe):
        self.fd = pipe.fileno()
        self.buf = b""
        self.eof = False

    def fileno(self):
        return self.fd

    def ready(self):
        """A whole line is buffered, or the pipe ended: next() returns at once."""
        return b"\n" in self.buf or self.eof

    def fill(self):
        """One read of what the descriptor has (call it when select says readable)."""
        chunk = os.read(self.fd, 65536)
        self.buf += chunk
        self.eof = self.eof or not chunk

    def take(self):
        """The next buffered line, or "" at the end of the pipe, or None when neither."""
        if b"\n" in self.buf:
            line, self.buf = self.buf.split(b"\n", 1)
            return line.decode(errors="replace") + "\n"
        if self.eof:
            rest, self.buf = self.buf, b""
            return rest.decode(errors="replace")
        return None


def readline(lines, deadline):
    """Read by the monotonic deadline; return "" at EOF or None on timeout."""
    while True:
        line = lines.take()
        if line is not None:
            return line
        left = deadline - time.monotonic()
        if left <= 0:
            return None
        r, _, _ = (_readable([lines], left), [], [])
        if r:
            lines.fill()


def sample_budget(base_samples, drop_s, trigger_s=0):
    """Keep the bench alive through the trigger, full drop, and requested successes."""
    if drop_s is None:
        return base_samples
    # The bench counts each second without a marker as a lost sample. Reserve a
    # conservative ten samples per trigger second, one loss slot per dropped
    # second, then retain the requested successful samples.
    return max(base_samples, int(trigger_s * 10) + int(drop_s) + base_samples)


def recovered_after_drop(drop_s, drop_restored, stalls_ms, host_ended):
    """Only count a post-drop stall when the link was restored and stayed alive."""
    return drop_s is None or (drop_restored and not host_ended and bool(stalls_ms))


def move_viewer(to_ip, from_ip):
    """The switch row's network move: the viewer's veth gains TO_IP and loses FROM_IP, so its next
    datagram leaves with a new source address and the host must follow it."""
    sh(f"ip netns exec {VIEW_NS} ip addr add {to_ip}/24 dev vv")
    sh(f"ip netns exec {VIEW_NS} ip addr del {from_ip}/24 dev vv")


def recovered_after_switch(switch_ns, sample_times, host_ended):
    """A switch attempt recovered when a key press sent after the move (CLOCK_MONOTONIC, the
    bench's own clock on this machine) came back as a marker, and the host kept the session."""
    if switch_ns is None or host_ended:
        return False
    return any(s.get("sent_ns", 0) > switch_ns and s.get("decoded_ns") for s in sample_times or [])


def input_latencies_ms(report):
    """Keep durations on the viewer's clock, without retaining its raw timestamps."""
    stats = report.get("g2g_ms") or {}
    samples = report.get("sample_times")
    if not isinstance(samples, list) or len(samples) != stats.get("n", 0):
        return None
    if not samples:
        sent, lost = report.get("input_sent"), report.get("lost")
        if type(sent) is not int or type(lost) is not int or sent <= 0 or sent != lost:
            return None
    durations = []
    for sample in samples:
        if not isinstance(sample, dict):
            return None
        sent, decoded = sample.get("sent_ns"), sample.get("decoded_ns")
        if type(sent) is not int or type(decoded) is not int or not 0 <= sent <= decoded:
            return None
        durations.append((decoded - sent) / 1e6)
    return durations


def retain_first_frame_evidence(rec, report):
    """Preserve viewer-clock phase durations, without copying raw timestamps."""
    rec["first_frame_ms"] = report.get("first_frame_ms")
    times = report.get("first_frame_times")
    if not isinstance(times, dict):
        return
    start, decoded = times.get("start_ns"), times.get("decoded_ns")
    if type(start) is not int or type(decoded) is not int or not 0 < start <= decoded:
        return

    def in_window(name):
        value = times.get(name)
        return value if type(value) is int and start <= value <= decoded else None

    first_rx = in_window("first_rx_ns")
    complete = in_window("complete_ns")
    if first_rx is not None and complete is not None and first_rx > complete:
        return  # Contradictory phase ordering cannot describe one frame.
    spans = {}
    for name, before, after in (
        ("wait_to_first_receive", start, first_rx),
        ("first_receive_to_complete", first_rx, complete),
        ("complete_to_decode", complete, decoded),
    ):
        if before is not None and after is not None:
            spans[name] = (after - before) / 1e6
    if spans:
        rec["first_frame_stages_ms"] = spans


def retain_input_evidence(rec, report):
    """Preserve delivered durations and the viewer's loss accounting."""
    rec["g2g_ms"] = report.get("g2g_ms")
    rec["lost"] = report.get("lost")
    for key in ("input_sent", "g2g_with_lost_ms"):
        if key in report:
            rec[key] = report[key]
    durations = input_latencies_ms(report)
    if durations is not None:
        rec["g2g_samples_ms"] = durations


def row_name(row):
    if row == SWITCH:
        return SWITCH
    return f"drop-{row:g}s" if row is not None else "baseline"


def recovery_ms(drop_s, stalls_ms):
    """The time past the drop itself that frames took to come back: the longest stall spans the
    drop (from the first key it swallowed) and then the recovery."""
    if drop_s is None or not stalls_ms:
        return None
    return round(max(0.0, max(stalls_ms) - drop_s * 1000), 1)


def valid_duration_ms(value):
    return type(value) in (int, float) and 0 <= value < float("inf")


def drop_gate(records, bound_ms):
    """Each drop attempt that failed the gate, as one line: it never connected, it did not
    recover with a valid timing measurement, or it took longer than bound_ms to."""
    if not valid_duration_ms(bound_ms):
        raise ValueError("recovery bound must be finite and nonnegative")
    failures = []
    for rec in records:
        drop_s = rec.get("drop_s")
        if drop_s is None and rec.get("row") != SWITCH:
            continue
        name = f"attempt {rec.get('attempt')} ({rec.get('row')})"
        if "connect_ms" not in rec:
            failures.append(f"{name}: never connected: {rec.get('error') or 'no report'}")
        elif not valid_duration_ms(rec["connect_ms"]):
            failures.append(f"{name}: missing or invalid connection timing")
        elif not rec.get("recovered_after_drop"):
            why = rec.get("host_ended") or rec.get("error") or "no marker after the network came back"
            failures.append(f"{name}: did not recover: {why}")
        elif not valid_duration_ms(rec.get("recovery_ms")):
            failures.append(f"{name}: missing or invalid recovery timing")
        elif rec["recovery_ms"] > bound_ms:
            failures.append(f"{name}: recovered in {rec['recovery_ms']:.0f} ms, over {bound_ms:.0f} ms")
    return failures


STAGES = ("up", "inject", "draw_damage", "gate", "capture", "encode", "send", "down", "decode",
          "total")


def capture_end(line):
    """When a timing-log frame's capture ended: `capture_us`, or `release_us` on an older host
    (before it became the gate's release it was the capture end). None on a non-frame line."""
    return line.get("capture_us", line.get("release_us")) if "encoded_us" in line else None


def stage_samples(samples, log_lines):
    """Per key press, where its time went: the bench's sample_times (viewer, ns) joined with the
    host's CMUX_RD_TIMING_LOG (µs) on the frame's capture end: `capture_us` on both (an older host
    logs it as `release_us`).

      up           key sent -> host read the input datagram
      inject       read -> XTest injected
      draw_damage  injected -> the session saw X damage (the app draws, the X server reports it)
      gate         damage seen -> capture start (settle window, frame-rate cap, encoder busy);
                   a host without `capture_start_us` counts the capture here, to encode start
      capture      capture start -> encode start (XShm readback and I420 convert)
      encode       encode start -> bitstream (OpenH264)
      send         bitstream -> last datagram handed to the carrier (pacer)
      down         last datagram handed over -> frame complete on the viewer
      decode       complete -> decoded
    A sample gets a stage only when both ends are known; every value is in ms."""
    frames = {capture_end(d): d for d in log_lines if capture_end(d) is not None}
    injects = sorted((d for d in log_lines if "inject_us" in d and d.get("recv_us")),
                     key=lambda d: d["recv_us"])
    recv_times = [d["recv_us"] for d in injects]
    out = []
    for s in samples:
        sent_us = s["sent_ns"] / 1000
        f = frames.get(s.get("capture_us"))
        i = bisect_left(recv_times, sent_us)
        inj = injects[i] if i < len(injects) else None
        row = {"total": (s["decoded_ns"] - s["sent_ns"]) / 1e6}
        if inj and (f is None or inj["inject_us"] <= capture_end(f)):
            row["up"] = (inj["recv_us"] - sent_us) / 1000
            row["inject"] = (inj["inject_us"] - inj["recv_us"]) / 1000
            if f and f.get("damage_us"):
                row["draw_damage"] = (f["damage_us"] - inj["inject_us"]) / 1000
        if f:
            start = f.get("capture_start_us")
            if f.get("damage_us"):
                row["gate"] = ((start or capture_end(f)) - f["damage_us"]) / 1000
            if start:
                row["capture"] = (capture_end(f) - start) / 1000
            row["encode"] = (f["encoded_us"] - (f.get("encode_start_us") or capture_end(f))) / 1000
            if f.get("sent_us"):
                row["send"] = (f["sent_us"] - f["encoded_us"]) / 1000
                if s.get("complete_ns"):
                    row["down"] = (s["complete_ns"] / 1000 - f["sent_us"]) / 1000
            row["idr"] = f.get("idr")
            row["bytes"] = f.get("encoded_bytes")
        if s.get("complete_ns"):
            row["decode"] = (s["decoded_ns"] - s["complete_ns"]) / 1e6
        out.append(row)
    return out


def stage_table(rows):
    def pct(xs, q):
        xs = sorted(xs)
        return xs[min(len(xs) - 1, int(round(q / 100 * (len(xs) - 1))))] if xs else None
    lines = ["| stage | n | p50 ms | p95 ms |", "| --- | --- | --- | --- |"]
    for st in STAGES:
        xs = [r[st] for r in rows if r.get(st) is not None]
        if xs:
            lines.append(f"| {st} | {len(xs)} | {pct(xs, 50):.2f} | {pct(xs, 95):.2f} |")
    idr = sum(1 for r in rows if r.get("idr"))
    sizes = [r["bytes"] for r in rows if r.get("bytes")]
    lines.append(f"key frames that were IDR: {idr}/{len(rows)}; frame bytes p50 {pct(sizes, 50)}")
    return "\n".join(lines)


def benchmark_profile(args, budget, row):
    """Record the effective workload and sampling configuration for comparisons."""
    return {"workload": args.workload, "size": args.size, "sample_budget": budget,
            "one_ns": args.one_ns, "trigger_s": (args.blip_at or 0) if row is not None else None,
            "timeout_s": args.timeout}


def attempt(args, n, drop_s=None):
    """One fresh session. DROP_S is the row: None (baseline), a full-drop duration, or SWITCH."""
    switch = drop_s == SWITCH
    if switch:
        drop_s = None
    rec = {"attempt": n, "rtt_ms": args.rtt, "loss_pct": args.loss, "ok": False}
    rec["row"] = row_name(SWITCH if switch else drop_s)
    if drop_s is not None:
        rec["drop_s"] = drop_s
    session = "netem-" + os.urandom(8).hex()
    budget = sample_budget(args.samples, SWITCH_WINDOW_S if switch else drop_s, args.blip_at or 0)
    rec["benchmark_profile"] = benchmark_profile(args, budget, SWITCH if switch else drop_s)
    bench_args = [args.bin, "bench", "--link", "1", "--samples", str(budget),
                  "--input", "key"]
    viewer = subprocess.Popen(["ip", "netns", "exec", HOST_NS if args.one_ns else VIEW_NS, *bench_args], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
    host = None
    try:
        viewer_out = Lines(viewer.stdout)
        line = readline(viewer_out, time.monotonic() + 10)
        try:
            viewer_key = json.loads(line)["key"]
        except (ValueError, KeyError, TypeError):
            # The viewer's own words (a build without `bench` says so), not a JSONDecodeError.
            err = (line or "").strip() or (viewer.stderr.read() if viewer.poll() is not None else "")
            raise RuntimeError(f"viewer did not start: {err.strip()[-400:] or 'no output'}") from None
        timing_env = ["env", f"CMUX_RD_TIMING_LOG={args.timing_log}"] if args.timing_log else []
        host = subprocess.Popen(["ip", "netns", "exec", HOST_NS, *timing_env, *args.host_wrap.split(), args.bin, "serve", "--display",
                                 args.display, "--profile", "baseline", *args.serve_arg],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, bufsize=1)
        host_out = Lines(host.stdout)
        host.stdin.write(json.dumps({"session": session, "peer_key": viewer_key, "scope": "control",
                                     "stun": [], "display": args.display,
                                     "viewer": {"user": "viewer", "install": "bench"}}) + "\n")
        host.stdin.flush()
        host_key, cands = None, []
        dl = time.monotonic() + 10
        while True:
            # Once the key and a candidate are in, wait only briefly for more: serve with
            # no STUN prints no candidates_done, and the handshake clock is already running.
            line = readline(host_out, min(dl, time.monotonic() + 0.2) if host_key and cands else dl)
            if not line:
                break
            msg = json.loads(line)
            if "key" in msg:
                host_key = msg["key"]
            elif "candidate" in msg:
                cands.append(msg["candidate"])
            elif msg.get("candidates_done"):
                break
        # Only the veth's own candidate: what a LAN pair or a punched path gives.
        rec["host_candidates"] = cands
        cands = [c for c in cands if HOST_IP in c or args.one_ns] or cands
        t0 = time.monotonic()
        viewer.stdin.write(json.dumps({"session": session, "peer_key": host_key, "stun": [],
                                       "candidates": cands}) + "\n")
        viewer.stdin.flush()
        blip_done = args.blip_at is None or drop_s is None
        switch_ns = None
        blip_until = None
        drop_restored = drop_s is None
        streams = {host_out: "host", viewer_out: "viewer"}
        deadline = t0 + args.timeout
        while streams and time.monotonic() < deadline:
            if not blip_done and "connect_ms" in rec and time.monotonic() - t0 >= args.blip_at:
                netem(args.rtt, 100)
                blip_until = time.monotonic() + drop_s
                blip_done = True
                rec["blip_s"] = drop_s
            if switch and switch_ns is None and "connect_ms" in rec and time.monotonic() - t0 >= (args.blip_at or 0):
                move_viewer(SWITCH_IP, VIEW_IP)
                switch_ns = time.monotonic_ns()
                rec["switch_at_ms"] = round((time.monotonic() - t0) * 1000, 1)
            if blip_until and time.monotonic() >= blip_until:
                netem(args.rtt, args.loss)
                blip_until = None
                drop_restored = True
            r = [s for s in streams if s.ready()]
            if not r:
                r, _, _ = (_readable(list(streams), 0.05), [], [])
                for s in r:
                    s.fill()
            for s in r:
                line = s.take()
                if line is None:
                    continue
                if not line:
                    del streams[s]
                    continue
                who = streams[s]
                try:
                    msg = json.loads(line)
                except ValueError:
                    continue
                if who == "viewer" and "candidate" in msg:
                    rec.setdefault("viewer_candidates", []).append(msg["candidate"])
                    host.stdin.write(json.dumps(msg) + "\n")
                    host.stdin.flush()
                elif who == "host" and msg.get("connected"):
                    rec["connect_ms"] = round((time.monotonic() - t0) * 1000, 1)
                elif who == "host" and "path" in msg:
                    rec.setdefault("paths", []).append(msg["path"])
                elif who == "host" and "ended" in msg:
                    rec["host_ended"] = msg["ended"]
                elif who == "viewer" and "g2g_ms" in msg:
                    rec["report"] = msg
                    streams.pop(viewer_out, None)
            if "report" in rec:
                break
        if blip_until:
            netem(args.rtt, args.loss)
        rep = rec.get("report")
        if rep:
            retain_first_frame_evidence(rec, rep)
            retain_input_evidence(rec, rep)
            rec["stalls_ms"] = rep.get("stalls_ms")
            if switch:
                rec["recovered_after_drop"] = recovered_after_switch(
                    switch_ns, rep.get("sample_times"), rec.get("host_ended"))
                rec["recovery_ms"] = round(max(rec["stalls_ms"] or [0.0]), 1)
            else:
                rec["recovered_after_drop"] = recovered_after_drop(
                    drop_s, drop_restored, rec["stalls_ms"], rec.get("host_ended")
                )
            if drop_s is not None:
                rec["recovery_ms"] = recovery_ms(drop_s, rec["stalls_ms"])
            rec["frames_per_s"] = rep.get("frames_per_s")
            rec["mbit_per_s"] = rep.get("mbit_per_s")
            rec["ended"] = rep.get("ended")
            rec["decode_ms"] = rep.get("decode_ms")
            if args.timing_log:
                rec["sample_times"] = rep.get("sample_times")
            rec["ok"] = bool(rep.get("g2g_ms")) and "connect_ms" in rec
            rec.pop("report")
        else:
            err = viewer.stderr.read() if viewer.poll() is not None else ""
            rec["error"] = err.strip()[-400:]
            if args.debug and host and host.poll() is not None:
                rec["host_stderr"] = host.stderr.read().strip()[-1500:]
    except Exception as e:  # noqa: BLE001 - a broken attempt is a failed attempt
        rec["error"] = repr(e)
    finally:
        if switch:
            # Back to the first address for the next session (promote_secondaries keeps it).
            sh(f"ip netns exec {VIEW_NS} ip addr add {VIEW_IP}/24 dev vv", check=False)
            sh(f"ip netns exec {VIEW_NS} ip addr del {SWITCH_IP}/24 dev vv", check=False)
        for p in (viewer, host):
            if p and p.poll() is None:
                try:
                    p.stdin.write(json.dumps({"stop": True}) + "\n")
                    p.stdin.flush()
                except Exception:  # noqa: BLE001
                    pass
        for p in (viewer, host):
            if p:
                try:
                    p.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()
    return rec


PROBE_RTT_MS, PROBE_LOSS_PCT, PROBE_DROPS, PROBE_BLIP_AT, PROBE_ATTEMPTS = 50, 1, (10, 60, 300), 3, 10
# The 5 min drop row runs fewer sessions: 5 x ~5.5 min keeps the whole probe near 45 min on a nightly.
PROBE_ROW_ATTEMPTS = {300.0: 5}
DEFAULT_ATTEMPTS = 50


def row_attempts(args, row):
    """Sessions in ROW: --attempts, capped for the probe's long drop row."""
    cap = PROBE_ROW_ATTEMPTS.get(row) if args.probe and row != SWITCH else None
    return min(args.attempts, cap) if cap else args.attempts


def plan(args, error):
    """The rows to run: one drop duration per row, None for a baseline row with no drop. --probe fixes the link and
    the rows (goals/screen-share-fast.md plan step 1); it also sets the timeout to cover the longest drop."""
    if args.probe:
        if args.drop_seconds is not None:
            error("--probe sets its own rows; drop --drop-seconds")
        args.rtt, args.loss = PROBE_RTT_MS, PROBE_LOSS_PCT
        args.blip_at = PROBE_BLIP_AT if args.blip_at is None else args.blip_at
        if args.attempts == DEFAULT_ATTEMPTS:
            args.attempts = PROBE_ATTEMPTS
        drop_seconds = [None, *map(float, PROBE_DROPS), SWITCH]
    else:
        if args.drop_seconds is not None and args.blip_at is None:
            error("--drop-seconds requires --blip-at")
        drop_seconds = args.drop_seconds
        if drop_seconds is None:
            drop_seconds = [args.blip_s] if args.blip_at is not None else [None]
    drops = [d for d in drop_seconds if d is not None and d != SWITCH]
    if any(duration <= 0 for duration in drops):
        error("drop durations must be positive")
    if args.blip_at is not None and drops:
        # Leave enough wall time for the full loss interval and one recovery sample.
        args.timeout = max(args.timeout, args.blip_at + max(drops) + 30)
    return drop_seconds


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("bin")
    ap.add_argument("--rtt", type=float, default=50)
    ap.add_argument("--loss", type=float, default=0)
    ap.add_argument("--attempts", type=int, default=DEFAULT_ATTEMPTS)
    ap.add_argument("--samples", type=int, default=20)
    ap.add_argument("--workload", default="marker")
    ap.add_argument("--display", default=":173")
    ap.add_argument("--size", default="1920x1080", help="the host display, WxH: a smaller one keeps "
                    "the encode off the critical path when the run measures the transport")
    ap.add_argument("--blip-at", type=float, default=None)
    ap.add_argument("--blip-s", type=float, default=2)
    ap.add_argument(
        "--drop-seconds",
        type=float,
        action="append",
        default=None,
        metavar="SECONDS",
        help="run a fresh-session row for each full-drop duration (repeat for 10 and 60)",
    )
    ap.add_argument("--gate-recovery-ms", type=float, default=None, metavar="MS",
                    help="fail the run when a drop attempt does not recover, or takes longer than MS "
                         "after the network is back")
    ap.add_argument("--probe", action="store_true",
                    help="the published probe: --rtt 50 --loss 1, a baseline row, 10 s, 60 s and 300 s full drops, "
                         "then a mid-session address switch")
    ap.add_argument("--timeout", type=float, default=90)
    ap.add_argument("--serve-arg", action="append", default=[])
    ap.add_argument("--out")
    ap.add_argument("--debug", action="store_true")
    ap.add_argument("--one-ns", action="store_true")
    ap.add_argument("--host-wrap", default="")
    ap.add_argument("--timing-log", help="the host's CMUX_RD_TIMING_LOG; with it each attempt keeps "
                    "the bench's sample_times and the run ends with the per-stage table (one machine, "
                    "one CLOCK_MONOTONIC: the join needs no clock probe)")
    args = ap.parse_args()
    drop_seconds = plan(args, ap.error)
    if args.gate_recovery_ms is not None and not valid_duration_ms(args.gate_recovery_ms):
        ap.error("--gate-recovery-ms must be finite and nonnegative")
    if args.gate_recovery_ms is not None and args.blip_at is None:
        ap.error("--gate-recovery-ms requires --blip-at (it gates the drop rows)")
    procs = setup(args)
    out = open(args.out, "a") if args.out else None
    samples = []
    records = []
    try:
        n = 0
        for drop_s in drop_seconds:
            for _ in range(row_attempts(args, drop_s)):
                n += 1
                rec = attempt(args, n, drop_s)
                records.append(rec)
                samples += rec.get("sample_times") or []
                line = json.dumps(rec)
                print(line, flush=True)
                if out:
                    out.write(line + "\n")
                    out.flush()
        if args.timing_log and samples:
            with open(args.timing_log) as f:
                log = [json.loads(line) for line in f if line.startswith("{")]
            rows = stage_samples(samples, log)
            print(stage_table(rows), flush=True)
            if out:
                out.write(json.dumps({"stages": rows}) + "\n")
    finally:
        for p in procs:
            p.terminate()
            try:
                p.wait(timeout=5)
            except subprocess.TimeoutExpired:
                p.kill()
        teardown()
    if run_status(records):
        sys.exit(f"screen-share-netem: none of {len(records)} attempts reached a first frame")
    if args.gate_recovery_ms is not None:
        failures = drop_gate(records, args.gate_recovery_ms)
        if failures:
            sys.exit("screen-share-netem: drop gate failed:\n  " + "\n  ".join(failures))
        print(f"screen-share-netem: drop gate passed: every drop attempt recovered within "
              f"{args.gate_recovery_ms:.0f} ms", flush=True)


if __name__ == "__main__":
    main()
