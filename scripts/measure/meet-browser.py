#!/usr/bin/env python3
"""The driver half of scripts/measure/meet-browser.sh: what a video-call page needs, per browser.

    meet-browser.py --side SIDE_SH --name NAME --work DIR --out DIR --dmg URL --version V [--call S] [--only a,b] [--record]

Runs (each a fresh page on a local test page served here; 127.0.0.1 is a secure context):
  cmux-chromium       the side copy of the NIGHTLY, a Chromium tab, launched with no extra arguments
  cmux-webkit         the same launch, a WebKit tab
  cmux-chromium-fake  the copy relaunched with Chromium's fake-device switches as app arguments (whether
                      they reach its Chromium is part of the result: a release build ignores
                      CMUX_NEXT_CEF_EXTRA_SWITCHES, CEFSwitches.swift)
  chrome-fake         Google Chrome (installed, else Chrome for Testing) with the fake device and fake UI
  chrome-plain        Chrome with the fake device but no fake UI: a permission prompt nobody answers
Each run records: getUserMedia, permissions.query, Notification.requestPermission, Picture-in-Picture,
getDisplayMedia (clicked with a trusted click: both need a user gesture), and in the primary runs a loopback
WebRTC call (two RTCPeerConnections, a 1280x720 30 fps canvas track) with the browser's CPU from ps, timer drift
while the tab is hidden, and meet.google.com load (navigation start to load event) cold and warm.
cmux is driven through the copy's control socket (browser.page.*, action.run), Chrome through DevTools.
Writes OUT/results.json and OUT/table.md; prints MEET_BROWSER {json}.
"""
from __future__ import annotations

import argparse
import base64
import http.server
import json
import os
import re
import shutil
import signal
import socket
import socketserver
import subprocess
import threading
import time
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
AGENT = "MeetMeasure"
FAKE = ["--use-fake-device-for-media-stream", "--use-fake-ui-for-media-stream"]
GUM_WAIT = 20.0
MEET = "https://meet.google.com/"

PAGE = r"""<!doctype html><html><head><meta charset=utf-8><title>meet-measure</title>
<style>body{font:14px system-ui;margin:16px} button{display:block;margin:6px 0;width:220px;height:36px}</style>
</head><body><h3>meet-measure</h3>
<button id=b-pip onclick="__m.start('pip')">pip</button>
<button id=b-gdm onclick="__m.start('gdm')">gdm</button>
<button id=b-notif onclick="__m.start('notif')">notif</button>
<button id=b-show onclick="__m.start('show')">join call (camera, mic, screen share)</button>
<div id=tiles style="display:flex;gap:8px;flex-wrap:wrap"></div>
<video id=v muted playsinline width=320></video>
<script>
const R = {}; const LABEL = new URLSearchParams(location.search).get('run') || 'x';
const t = () => performance.now();
function put(k, v) { v.vis = document.visibilityState; v.focus = document.hasFocus(); R[k] = v;
  fetch('/r/' + LABEL + '/' + k, {method: 'POST', body: JSON.stringify(v)}).catch(() => {}); }
function canvasStream(w, h, fps) {
  const c = document.createElement('canvas'); c.width = w; c.height = h; const g = c.getContext('2d'); let n = 0;
  setInterval(() => { n++; g.fillStyle = `hsl(${n * 7 % 360},70%,50%)`; g.fillRect(0, 0, w, h); g.fillStyle = '#fff';
    g.font = '80px sans-serif'; g.fillText(String(n), 40, 120);
    for (let i = 0; i < 40; i++) g.fillRect((n * 13 + i * 61) % w, (i * 37 + n * 3) % h, 48, 48); }, 1000 / fps);
  return c.captureStream(fps);
}
function media(key, call) {
  const t0 = t(); put(key, {state: 'pending'});
  let p; try { p = call(); } catch (e) { return put(key, {ok: false, state: 'threw', error: e.name, message: String(e.message).slice(0, 200)}); }
  p.then(s => { put(key, {ok: true, state: 'resolved', ms: Math.round(t() - t0), tracks: s.getTracks().map(x => x.kind + ':' + x.label)});
                setTimeout(() => s.getTracks().forEach(x => x.stop()), 500); },
         e => put(key, {ok: false, state: 'rejected', ms: Math.round(t() - t0), error: e.name, message: String(e.message).slice(0, 200)}));
}
const pipVideo = document.getElementById('v');
try { pipVideo.srcObject = canvasStream(640, 360, 30); pipVideo.play().catch(() => {}); } catch (e) {}
// The WebGL renderer string says whether the page has a hardware GPU (Apple M…) or a software
// fallback (SwiftShader), the first thing to rule out when one browser's renderer burns more CPU.
function glRenderer() {
  try { const g = document.createElement('canvas').getContext('webgl');
    const x = g && g.getExtension('WEBGL_debug_renderer_info');
    return g ? (x ? g.getParameter(x.UNMASKED_RENDERER_WEBGL) : g.getParameter(g.RENDERER)) : 'no webgl'; }
  catch (e) { return 'error ' + e.name; }
}
const steps = {
  info() { put('info', {ua: navigator.userAgent, secure: isSecureContext, mediaDevices: !!navigator.mediaDevices,
    gdm: !!(navigator.mediaDevices && navigator.mediaDevices.getDisplayMedia), pipEnabled: !!document.pictureInPictureEnabled,
    pipFn: typeof pipVideo.requestPictureInPicture, notification: 'Notification' in window ? Notification.permission : 'absent',
    rtc: typeof RTCPeerConnection, gl: glRenderer()}); },
  gum() { if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) return put('gum', {ok: false, state: 'absent'});
    media('gum', () => navigator.mediaDevices.getUserMedia({video: true, audio: true})); },
  devices() { if (!navigator.mediaDevices) return put('devices', {ok: false});
    navigator.mediaDevices.enumerateDevices().then(d => put('devices', {ok: true, list: d.map(x => x.kind + ':' + (x.label || '?'))}),
      e => put('devices', {ok: false, error: e.name})); },
  perms() { const q = n => navigator.permissions ? navigator.permissions.query({name: n}).then(p => p.state, e => 'error:' + e.name) : Promise.resolve('no api');
    Promise.all(['camera', 'microphone', 'notifications'].map(q)).then(v => put('perms', {camera: v[0], microphone: v[1], notifications: v[2]})); },
  notif() { if (!('Notification' in window)) return put('notif', {ok: false, state: 'absent'});
    const before = Notification.permission, t0 = t(); put('notif', {state: 'pending', before});
    let p; try { p = Notification.requestPermission(); } catch (e) { return put('notif', {ok: false, state: 'threw', before, error: e.name}); }
    Promise.resolve(p).then(r => put('notif', {ok: true, state: 'resolved', before, result: r, after: Notification.permission, ms: Math.round(t() - t0)}),
      e => put('notif', {ok: false, state: 'rejected', before, error: e.name})); },
  pip() { if (typeof pipVideo.requestPictureInPicture !== 'function')
      return put('pip', {ok: false, state: 'absent', enabled: !!document.pictureInPictureEnabled});
    const t0 = t(); put('pip', {state: 'pending', enabled: document.pictureInPictureEnabled, paused: pipVideo.paused});
    pipVideo.requestPictureInPicture().then(w => { put('pip', {ok: true, state: 'resolved', ms: Math.round(t() - t0), width: w.width, height: w.height,
        enabled: document.pictureInPictureEnabled}); setTimeout(() => document.exitPictureInPicture().catch(() => {}), 1500); },
      e => put('pip', {ok: false, state: 'rejected', error: e.name, message: String(e.message).slice(0, 200), enabled: document.pictureInPictureEnabled})); },
  gdm() { if (!navigator.mediaDevices || !navigator.mediaDevices.getDisplayMedia) return put('gdm', {ok: false, state: 'absent'});
    media('gdm', () => navigator.mediaDevices.getDisplayMedia({video: true})); },
  // record=1: a call the recording can show, after the measured steps (it changes no number). One click gives
  // the user gesture getDisplayMedia needs; camera and mic go through a loopback peer connection to a remote tile.
  async show() {
    put('show', {state: 'starting'});
    const tiles = document.getElementById('tiles');
    const tile = (name, stream) => { const box = document.createElement('figure'); box.style.margin = '0';
      const v = document.createElement('video'); v.muted = v.autoplay = v.playsInline = true; v.width = 480; v.srcObject = stream;
      const cap = document.createElement('figcaption'); cap.textContent = name; box.append(v, cap); tiles.append(box); v.play().catch(() => {}); return cap; };
    const [screen, cam] = await Promise.all([navigator.mediaDevices.getDisplayMedia({video: true}),
      navigator.mediaDevices.getUserMedia({video: true, audio: true})]);
    tile('camera (local)', cam); tile('screen share', screen);
    const sender = new RTCPeerConnection(), receiver = new RTCPeerConnection();
    sender.onicecandidate = e => e.candidate && receiver.addIceCandidate(e.candidate);
    receiver.onicecandidate = e => e.candidate && sender.addIceCandidate(e.candidate);
    const remote = new MediaStream(); receiver.ontrack = e => remote.addTrack(e.track);
    cam.getTracks().concat(screen.getVideoTracks()).forEach(track => sender.addTrack(track, cam));
    await sender.setLocalDescription(await sender.createOffer()); await receiver.setRemoteDescription(sender.localDescription);
    await receiver.setLocalDescription(await receiver.createAnswer()); await sender.setRemoteDescription(receiver.localDescription);
    const remoteCap = tile('remote (camera over WebRTC)', remote);
    const level = document.createElement('meter'); level.max = 1; level.style.width = '480px'; tiles.append(level);
    const ac = new AudioContext(), an = ac.createAnalyser(); ac.createMediaStreamSource(cam).connect(an);
    const buf = new Float32Array(an.fftSize);
    R.showIv = setInterval(() => { an.getFloatTimeDomainData(buf); level.value = Math.min(1, Math.sqrt(buf.reduce((p, q) => p + q * q, 0) / buf.length) * 8);
      remoteCap.textContent = 'remote (camera over WebRTC) ' + receiver.connectionState; }, 100);
    // The page's own recording of the call (no Screen Recording grant needed): the three tiles, the mic level and
    // the call state drawn on a canvas, with the mic, through MediaRecorder; POSTed to /v/ at showStop.
    const vids = [...tiles.querySelectorAll('video')], names = ['camera (local)', 'screen share', 'remote (camera over WebRTC)'];
    const cv = document.createElement('canvas'); cv.width = 1280; cv.height = 720; const g = cv.getContext('2d');
    R.drawIv = setInterval(() => { g.fillStyle = '#202124'; g.fillRect(0, 0, 1280, 720); g.font = '22px sans-serif';
      vids.forEach((v, i) => { const x = (i % 2) * 640 + 10, y = Math.floor(i / 2) * 360 + 10;
        try { g.drawImage(v, x, y, 620, 310); } catch (e) {} g.fillStyle = '#e8eaed'; g.fillText(names[i], x, y + 336); });
      g.fillStyle = '#e8eaed'; g.fillText('cmux in-app browser, loopback call: ' + receiver.connectionState, 650, 420);
      g.fillText('mic level', 650, 470); g.fillStyle = '#34a853'; g.fillRect(760, 452, 480 * level.value, 24);
      g.fillStyle = '#e8eaed'; g.fillText(new Date().toISOString().slice(11, 23), 650, 530); }, 33);
    R.pageChunks = []; R.pageRec = null;
    try { const mime = ['video/webm;codecs=vp8,opus', 'video/webm', 'video/mp4'].find(m => MediaRecorder.isTypeSupported(m)) || '';
      R.pageRec = new MediaRecorder(new MediaStream(cv.captureStream(30).getVideoTracks().concat(cam.getAudioTracks())),
        {mimeType: mime, videoBitsPerSecond: 2500000});
      R.pageRec.ondataavailable = e => e.data.size && R.pageChunks.push(e.data); R.pageRec.start(1000);
      put('pagerec', {state: 'running', mime: R.pageRec.mimeType});
    } catch (e) { put('pagerec', {ok: false, state: 'threw', error: e.name, message: String(e.message).slice(0, 200)}); }
    R.showStop = async () => { clearInterval(R.showIv);
      if (R.pageRec && R.pageRec.state !== 'inactive') {
        await new Promise(res => { R.pageRec.onstop = res; R.pageRec.stop(); });
        const blob = new Blob(R.pageChunks, {type: R.pageRec.mimeType});
        const r = await fetch('/v/' + LABEL, {method: 'POST', body: blob});
        put('pagerec', {ok: r.ok, state: 'done', mime: R.pageRec.mimeType, bytes: blob.size});
      }
      clearInterval(R.drawIv); sender.close(); receiver.close(); ac.close();
      cam.getTracks().concat(screen.getTracks()).forEach(track => track.stop()); };
    put('show', {state: 'running', tracks: cam.getTracks().concat(screen.getTracks()).map(x => x.kind + ':' + x.label)});
  },
  async showStop() { if (R.showStop) await R.showStop(); put('show', {state: 'done'}); },
  async loop(secs) {
    put('loop', {state: 'starting'});
    const stream = canvasStream(1280, 720, 30);
    const sender = new RTCPeerConnection(), receiver = new RTCPeerConnection();
    const video = document.createElement('video');
    video.muted = video.autoplay = video.playsInline = true;
    video.width = 320;
    document.body.appendChild(video);
    receiver.ontrack = event => { video.srcObject = event.streams[0]; };

    // Exchange complete local descriptions so neither peer receives ICE before its remote SDP.
    async function negotiate(from, to, description) {
      await from.setLocalDescription(description);
      if (from.iceGatheringState !== 'complete') {
        await new Promise(resolve => {
          const timer = setTimeout(resolve, 8000);
          from.onicegatheringstatechange = () => {
            if (from.iceGatheringState === 'complete') { clearTimeout(timer); resolve(); }
          };
        });
      }
      from.onicegatheringstatechange = null;
      if (!from.localDescription.sdp.includes('a=candidate:'))
        throw Error('No local ICE candidates for ' + description.type);
      await to.setRemoteDescription(from.localDescription);
    }

    const previous = new Map();
    function fps(report, counter) {
      if (!report) return null;
      const prior = previous.get(report.id);
      previous.set(report.id, report);
      if (Number.isFinite(report.framesPerSecond)) return report.framesPerSecond;
      if (!prior || report.timestamp <= prior.timestamp ||
          !Number.isFinite(report[counter]) || !Number.isFinite(prior[counter])) return null;
      return (report[counter] - prior[counter]) * 1000 / (report.timestamp - prior.timestamp);
    }
    const isVideo = r => (r.kind || r.mediaType) === 'video';
    const samples = [];
    try {
      sender.addTrack(stream.getVideoTracks()[0], stream);
      await negotiate(sender, receiver, await sender.createOffer());
      await negotiate(receiver, sender, await receiver.createAnswer());
      const t0 = t();
      put('loop', {state: 'running'});
      do {
        await new Promise(resolve => setTimeout(resolve, 1000));
        const [sent, received] = await Promise.all([sender.getStats(), receiver.getStats()]);
        const sendStats = Array.from(sent.values());
        const outbound = sendStats.find(r => r.type === 'outbound-rtp' && isVideo(r));
        const inbound = Array.from(received.values()).find(r => r.type === 'inbound-rtp' && isVideo(r));
        const remote = sent.get(outbound?.remoteId) ||
          sendStats.find(r => r.type === 'remote-inbound-rtp' && outbound && r.localId === outbound.id);
        const transport = sent.get(outbound?.transportId);
        const pair = sent.get(transport?.selectedCandidatePairId) ||
          sendStats.find(r => r.type === 'candidate-pair' && r.nominated && r.state === 'succeeded');
        const rtcpRtt = remote?.roundTripTimeMeasurements === 0 ? null : remote?.roundTripTime;
        samples.push({s: (t() - t0) / 1000, fps: fps(inbound, 'framesDecoded'), encFps: fps(outbound, 'framesEncoded'),
          rtcpRtt, iceRtt: pair?.currentRoundTripTime,
          w: inbound?.frameWidth || video.videoWidth, h: inbound?.frameHeight || video.videoHeight,
          ew: outbound?.frameWidth, limit: outbound?.qualityLimitationReason, encoder: outbound?.encoderImplementation,
          codec: sent.get(outbound?.codecId)?.mimeType,
          decoder: inbound?.decoderImplementation, dropped: inbound?.framesDropped, ice: sender.iceConnectionState});
      } while (t() - t0 < secs * 1000);

      const late = samples.filter(x => x.s >= Math.min(5, secs));
      function median(key) {
        const values = late.map(x => x[key]).filter(Number.isFinite).sort((a, b) => a - b);
        return values.length ? values[Math.floor(values.length / 2)] : null;
      }
      const last = samples[samples.length - 1], decoded = median('fps');
      const rtcpRtt = median('rtcpRtt'), rtt = rtcpRtt ?? median('iceRtt');
      put('loop', {ok: decoded !== null && decoded >= 20 && rtt !== null, state: 'done', secs,
        source: 'canvas', gotTrack: !!video.srcObject, ice: last.ice, fpsMedian: decoded, encFpsMedian: median('encFps'),
        rttSource: rtcpRtt !== null ? 'RTCP' : rtt !== null ? 'ICE' : null,
        rttMsMedian: rtt === null ? null : Math.round(rtt * 10000) / 10,
        size: last.w && last.h ? last.w + 'x' + last.h : null, sentWidth: last.ew,
        limit: last.limit, codec: last.codec, encoder: last.encoder, decoder: last.decoder, dropped: last.dropped, samples});
    } finally {
      sender.close(); receiver.close();
      stream.getTracks().forEach(track => track.stop());
      video.srcObject = null;
      video.remove();
    }
  },
  hiddenStart() { const log = []; let last = t(); R.hiddenLog = log;
    R.hiddenIv = setInterval(() => { const n = t(); log.push([n - last, document.visibilityState]); last = n; }, 100); put('hidden', {state: 'running'}); },
  hiddenStop() { clearInterval(R.hiddenIv); const log = R.hiddenLog || [];
    const part = v => { const d = log.filter(z => z[1] === v).map(z => z[0]).sort((p, q) => p - q);
      return d.length ? {ticks: d.length, meanMs: Math.round(d.reduce((p, q) => p + q, 0) / d.length), p50Ms: Math.round(d[Math.floor(d.length / 2)]), maxMs: Math.round(d[d.length - 1])} : {ticks: 0}; };
    const hid = part('hidden'); put('hidden', {ok: hid.ticks > 0, state: 'done', hidden: hid, visible: part('visible')}); },
};
window.__m = {R, start(n, arg) { try { const r = steps[n](arg); if (r && r.catch) r.catch(e => put(n, {ok: false, state: 'threw', error: e.name, message: String(e.message).slice(0, 200)})); return 'started'; }
  catch (e) { put(n, {ok: false, state: 'threw', error: e.name, message: String(e.message).slice(0, 200)}); return 'threw'; } },
  read(k) { const v = R[k]; return v === undefined ? null : JSON.stringify(v); },
  center(id) { const r = document.getElementById(id).getBoundingClientRect(); return JSON.stringify([r.x + r.width / 2, r.y + r.height / 2]); }};
__m.start('info');
</script></body></html>"""

NAV_JS = ("(() => { const e = performance.getEntriesByType('navigation')[0]; return JSON.stringify(e ? {url: location.href,"
          " title: document.title.slice(0, 80), load: Math.round(e.loadEventEnd), dcl: Math.round(e.domContentLoadedEventEnd),"
          " ttfb: Math.round(e.responseStart), type: e.type, transfer: e.transferSize} : {url: location.href}); })()")


# ---- local server ----------------------------------------------------------------------------------------

RESULTS: dict[str, dict] = {}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = PAGE.encode() if self.path.startswith("/t") else b"<!doctype html><title>blank</title>ok"
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        parts = self.path.split("/")
        data = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if len(parts) == 3 and parts[1] == "v" and re.fullmatch(r"[\w-]+", parts[2]):
            # The page's own recording (record=1): kept beside the screen recording, or in its place.
            (Path(OPTS.out) / f"meet-call-page-{parts[2]}.webm").write_bytes(data)
        elif len(parts) == 4 and parts[1] == "r":
            try:
                RESULTS.setdefault(parts[2], {})[parts[3]] = json.loads(data)
            except ValueError:
                pass
        self.send_response(204)
        self.end_headers()

    def log_message(self, *args):
        pass


def serve() -> int:
    server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server.server_address[1]


def result(run: str, key: str):
    return (RESULTS.get(run) or {}).get(key)


def wait_result(run: str, key: str, seconds: float, done=lambda v: v.get("state") not in ("pending", "starting", "running")):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = result(run, key)
        if value and done(value):
            return value
        time.sleep(0.25)
    value = result(run, key)
    if value and not done(value):
        value = {**value, "ok": False, "state": f"pending after {seconds:g} s"}
    return value or {"ok": False, "state": f"no answer in {seconds:g} s"}


# ---- process CPU -----------------------------------------------------------------------------------------

def cpu_seconds(text: str) -> float:
    days = 0
    if "-" in text:
        d, text = text.split("-", 1)
        days = int(d)
    total = 0.0
    for part in text.split(":"):
        total = total * 60 + float(part)
    return days * 86400 + total


def processes():
    run = subprocess.run(["ps", "-axww", "-o", "pid=,ppid=,time=,command="], capture_output=True, text=True)
    rows = {}
    for line in run.stdout.splitlines():
        m = re.match(r"\s*(\d+)\s+(\d+)\s+(\S+)\s+(.*)", line)
        if m:
            rows[int(m[1])] = (int(m[2]), cpu_seconds(m[3]), m[4])
    return rows


def select(rows, roots: set[int], path: str | None, extra: re.Pattern | None):
    keep = set()
    for pid, (ppid, _, cmd) in rows.items():
        if pid in roots or (path and cmd.startswith(path)) or (extra and extra.search(cmd)):
            keep.add(pid)
    grew = True
    while grew:
        grew = False
        for pid, (ppid, _, _) in rows.items():
            if pid not in keep and ppid in keep:
                keep.add(pid)
                grew = True
    return keep


def cpu_window(seconds: float, roots: set[int], path: str | None, extra: re.Pattern | None = None) -> dict:
    """CPU % of the browser's processes over `seconds` (cumulative CPU time from ps; 100 = one core)."""
    before = processes()
    time.sleep(seconds)  # sleep-ok: the CPU measurement window
    after = processes()
    keep = select(after, roots, path, extra)
    per = []
    for pid in keep:
        ppid, cpu, cmd = after[pid]
        start = before[pid][1] if pid in before and before[pid][2] == cmd else 0.0
        per.append((cpu - start, cmd))
    total = sum(c for c, _ in per)
    per.sort(reverse=True)
    top = [{"pct": round(100 * c / seconds, 1), "cmd": cmd[-110:]} for c, cmd in per[:6]]
    return {"pct": round(100 * total / seconds, 1), "secs": seconds, "procs": len(keep), "top": top}


# ---- cmux side copy --------------------------------------------------------------------------------------

def rpc_at(path, method, params=None, timeout=60):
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
    except (OSError, ValueError) as error:
        return {"error": str(error)}
    result_ = reply.get("result") if reply.get("ok") else {"error": reply.get("error")}
    return result_ if result_ is not None else {}


class Cmux:
    def __init__(self, side: str, name: str, log):
        self.side, self.name, self.log = side, name, log
        self.sock = None
        self.pid = None
        self.eval_errors = 0
        self.app = subprocess.run([side, "path", name], capture_output=True, text=True).stdout.strip()

    def launch(self, args: list[str]):
        argv = [self.side, "launch", self.name, "--front"] + (["--"] + args if args else [])
        run = subprocess.run(argv, capture_output=True, text=True, timeout=120)
        self.log(f"launch {args or '(no arguments)'}: rc={run.returncode} {run.stdout.strip()[-200:]} {run.stderr.strip()[-300:]}")
        root = Path(os.environ["CMUX_SIDE_ROOT"]) / self.name
        try:
            self.pid = int((root / "pid").read_text().strip())
        except (OSError, ValueError):
            self.pid = None
        named = subprocess.run([self.side, "socket", self.name], capture_output=True, text=True).stdout.strip()
        deadline = time.monotonic() + 90
        while time.monotonic() < deadline:
            reply = rpc_at(named, "system.identify", timeout=5)
            if isinstance(reply, dict) and not reply.get("error"):
                self.sock = named
                break
            time.sleep(0.5)
        self.log(f"control socket {self.sock} pid {self.pid}")
        # The first window and its restore are done once the snapshot's topology reads the same twice.
        if self.sock:
            deadline, last = time.monotonic() + 30, None
            while time.monotonic() < deadline:
                snap = self.rpc("snapshot.get", timeout=10)
                current = json.dumps((snap or {}).get("topology", snap) if isinstance(snap, dict) else snap, sort_keys=True)
                if current == last and not (isinstance(snap, dict) and snap.get("error")):
                    break
                last = current
                time.sleep(0.5)
            else:
                self.log("snapshot still changing 30 s after launch")
        return self.sock is not None

    def stop(self):
        subprocess.run([self.side, "stop", self.name, "--force"], capture_output=True, text=True, timeout=120)
        self.sock = None

    def rpc(self, method, params=None, timeout=60):
        return rpc_at(self.sock, method, params, timeout) if self.sock else {"error": "no control socket"}

    def action(self, name, target=None, focus=True, **args):
        params = {"action": name, "origin": "script", "focus": focus, "args": args}
        if target:
            params["target"] = target
        return self.rpc("action.run", params, timeout=90)

    def open(self, engine: str, url: str, near: str | None = None):
        # Right after launch the window's first pane can still be a stand-in whose handle the daemon
        # does not know yet; on a loaded Mac the open then fails with "unknown pane" (run 7, NIGHTLY
        # 4620776893401). Retry that one error until the daemon has the pane, up to 60 s.
        give_up = time.monotonic() + 60
        while True:
            reply = self.action("openBrowser." + engine, target=f"tab:{near}" if near else None, url=url)
            if "unknown pane" not in json.dumps(reply.get("error") or "") or time.monotonic() > give_up:
                break
            time.sleep(1)
        tabs = [c for c in (reply.get("created") or []) if str(c).startswith("tab_")]
        if not tabs:
            self.log(f"open {engine}: {json.dumps(reply)[:400]}")
        return tabs[0] if tabs else None

    def page(self, tab, verb, **params):
        params.update(tab=tab, agent=AGENT)
        return self.rpc("browser.page." + verb, params, timeout=45)

    def js(self, tab, script):
        reply = self.page(tab, "eval", script=script)
        if reply.get("error"):
            self.eval_errors += 1
            if self.eval_errors <= 5:
                self.log(f"eval refused: {json.dumps(reply)[:300]}")
            return None
        return reply.get("value")

    def click(self, tab, element_id):
        """A trusted click (the engine's native mouse), the user gesture pip, gdm and notif need."""
        center = self.js(tab, f"__m.center('{element_id}')")
        try:
            x, y = json.loads(center)
        except (TypeError, ValueError):
            x, y = 110, 80
        reply = self.page(tab, "mouse", kind="click", x=x, y=y)
        if reply.get("error"):
            reply = self.page(tab, "click", selector="#" + element_id)
        return reply

    def focus(self, tab):
        return self.action("tab.focus", target=f"tab:{tab}")

    def close(self, tab):
        return self.action("tab.close", target=f"tab:{tab}")


# ---- Chrome over DevTools --------------------------------------------------------------------------------

class WebSocket:
    def __init__(self, url: str):
        m = re.match(r"ws://([^/:]+):(\d+)(/.*)", url)
        self.conn = socket.create_connection((m[1], int(m[2])), timeout=60)
        key = base64.b64encode(os.urandom(16)).decode()
        self.conn.sendall((f"GET {m[3]} HTTP/1.1\r\nHost: {m[1]}:{m[2]}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                           f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.conn.recv(1)
            if not chunk:
                raise OSError("websocket handshake closed")
            head += chunk
        if b" 101 " not in head.split(b"\r\n", 1)[0]:
            raise OSError("websocket handshake: " + head.split(b"\r\n", 1)[0].decode(errors="replace"))

    def send(self, text: str):
        data = text.encode()
        header = bytearray([0x81])
        if len(data) < 126:
            header.append(0x80 | len(data))
        elif len(data) < 65536:
            header += bytes([0x80 | 126]) + len(data).to_bytes(2, "big")
        else:
            header += bytes([0x80 | 127]) + len(data).to_bytes(8, "big")
        mask = os.urandom(4)
        self.conn.sendall(bytes(header) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def _exact(self, n):
        buf = b""
        while len(buf) < n:
            chunk = self.conn.recv(n - len(buf))
            if not chunk:
                raise OSError("websocket closed")
            buf += chunk
        return buf

    def recv(self) -> str:
        message = b""
        while True:
            b0, b1 = self._exact(2)
            n = b1 & 0x7F
            if n == 126:
                n = int.from_bytes(self._exact(2), "big")
            elif n == 127:
                n = int.from_bytes(self._exact(8), "big")
            payload = self._exact(n)
            opcode = b0 & 0x0F
            if opcode == 8:
                raise OSError("websocket closed by peer")
            if opcode in (0, 1, 2):
                message += payload
                if b0 & 0x80:
                    return message.decode(errors="replace")


class Chrome:
    def __init__(self, binary: str, label: str, flags: list[str], work: Path, url: str, log):
        self.log = log
        self.dir = work / f"chrome-{label}"
        self.dir.mkdir(parents=True, exist_ok=True)
        self.binary = binary
        self.ws = None
        self.pid = None
        self.next_id = 0
        self.http = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        self.stderr = Path(OPTS.out) / (label + "-startup.log")
        bundle = Path(binary).parents[2]
        # Launch through the GUI session, just like cmux. Chrome publishes its own port in this profile.
        argv = ["open", "-n", "-W", "--stderr", str(self.stderr), "-a", str(bundle), "--args",
                f"--user-data-dir={self.dir}", "--remote-debugging-port=0", "--no-first-run",
                "--no-default-browser-check", "--disable-search-engine-choice-screen", "--use-mock-keychain",
                "--window-size=1280,900", *flags, "about:blank"]
        with self.stderr.open("w") as errors:
            self.launcher = subprocess.Popen(argv, stdout=subprocess.DEVNULL, stderr=errors)
        try:
            deadline = time.monotonic() + 60
            while True:
                if self.launcher.poll() is not None:
                    raise RuntimeError(f"Chrome launch exited {self.launcher.returncode}")
                try:
                    self.port = int((self.dir / "DevToolsActivePort").read_text().splitlines()[0])
                    break
                except (FileNotFoundError, IndexError, ValueError) as error:
                    if time.monotonic() >= deadline:
                        raise RuntimeError("Chrome did not publish DevToolsActivePort in 60 s") from error
                    time.sleep(0.2)
            # A fresh profile may show a startup tab. Create our own and navigate it explicitly.
            new_page = urllib.request.Request(f"http://127.0.0.1:{self.port}/json/new?about:blank", method="PUT")
            with self.http.open(new_page, timeout=5) as response:
                page = json.load(response)
            self.target = page["id"]
            self.ws = WebSocket(page["webSocketDebuggerUrl"])
            self.call("Runtime.enable")
            nav = self.call("Page.navigate", {"url": url})
            if nav.get("error") or nav.get("errorText"):
                raise RuntimeError(f"Chrome navigation failed: {nav}")
            info = self.browser_call("SystemInfo.getProcessInfo")
            self.pid = next((p["id"] for p in info.get("processInfo", []) if p["type"] == "browser"), None)
            self.pid = self.pid or self.profile_pid()
            if not self.pid:
                raise RuntimeError("Chrome browser PID unavailable for CPU sampling")
        except Exception as error:
            self.quit()
            tail = self.stderr.read_text(errors="replace")[-600:].strip()
            raise RuntimeError(f"{error}; {self.stderr.name}: {tail}") from error

    def profile_pid(self):
        for pid, (_, _, command) in processes().items():
            if (command.startswith(self.binary + " ") and " --type=" not in command
                    and f" --user-data-dir={self.dir} " in command + " "):
                return pid
        return None

    def call(self, method, params=None, timeout=60):
        self.next_id += 1
        ident = self.next_id
        self.ws.conn.settimeout(timeout)
        self.ws.send(json.dumps({"id": ident, "method": method, "params": params or {}}))
        while True:
            reply = json.loads(self.ws.recv())
            if reply.get("id") == ident:
                return reply.get("result") if "result" in reply else {"error": reply.get("error")}

    def browser_call(self, method, params=None):
        with self.http.open(f"http://127.0.0.1:{self.port}/json/version", timeout=5) as response:
            info = json.load(response)
        ws = WebSocket(info["webSocketDebuggerUrl"])
        with ws.conn:
            ws.conn.settimeout(5)
            ws.send(json.dumps({"id": 1, "method": method, "params": params or {}}))
            while True:
                reply = json.loads(ws.recv())
                if reply.get("id") == 1:
                    return reply.get("result", {"error": reply.get("error")})

    def js(self, script, gesture=False):
        reply = self.call("Runtime.evaluate", {"expression": script, "returnByValue": True, "userGesture": gesture})
        return ((reply or {}).get("result") or {}).get("value")

    def click(self, element_id):
        center = self.js(f"__m.center('{element_id}')")
        try:
            x, y = json.loads(center)
        except (TypeError, ValueError):
            x, y = 110, 80
        for kind in ("mousePressed", "mouseReleased"):
            self.call("Input.dispatchMouseEvent", {"type": kind, "x": x, "y": y, "button": "left", "clickCount": 1})

    def version(self):
        try:
            return json.load(self.http.open(f"http://127.0.0.1:{self.port}/json/version", timeout=5)).get("Browser")
        except Exception:
            return None

    def quit(self):
        if self.ws:
            self.ws.conn.close()
        if hasattr(self, "port"):
            try:
                self.browser_call("Browser.close")
            except (OSError, ValueError):
                pass
        pid = self.profile_pid()
        if pid:
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        try:
            self.launcher.wait(timeout=10)
        except subprocess.TimeoutExpired:
            pid = self.profile_pid()
            if pid:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            self.launcher.terminate()
            self.launcher.wait(timeout=5)


def find_chrome(work: Path, log):
    installed = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    if os.path.exists(installed):
        return installed, "Google Chrome (installed)"
    try:
        feed = json.load(urllib.request.urlopen(
            "https://googlechromelabs.github.io/chrome-for-testing/last-known-good-versions-with-downloads.json", timeout=30))
        url = next(d["url"] for d in feed["channels"]["Stable"]["downloads"]["chrome"] if d["platform"] == "mac-arm64")
        dest = work / "cft"
        dest.mkdir(exist_ok=True)
        subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", str(dest / "chrome.zip"), url], check=True, timeout=600)
        subprocess.run(["ditto", "-x", "-k", str(dest / "chrome.zip"), str(dest)], check=True, timeout=300)
        app = next(dest.glob("chrome-mac-arm64/*.app"))
        subprocess.run(["xattr", "-dr", "com.apple.quarantine", str(app)], capture_output=True)
        exe = next((app / "Contents/MacOS").iterdir())
        return str(exe), f"Chrome for Testing {feed['channels']['Stable']['version']}"
    except Exception as error:
        log(f"no Chrome: {error}")
        return None, None


# ---- runs ------------------------------------------------------------------------------------------------

class Driver:
    """The browser-neutral steps over either kind of browser (`js`, `click`, `hide`, `show`, `navigate`)."""

    def __init__(self, run: str, js, click, hide, show, navigate, cpu, log):
        self.run, self.js, self.click, self.hide, self.show, self.navigate, self.cpu, self.log = (
            run, js, click, hide, show, navigate, cpu, log)

    def step(self, name, wait=GUM_WAIT, button=None, arg=None):
        if button:
            self.click(button)
        else:
            self.js(f"__m.start('{name}', {json.dumps(arg)})")
        value = wait_result(self.run, name, wait)
        self.log(f"  {self.run} {name}: {json.dumps(value)[:300]}")
        return value

    def media(self, out: dict, full: bool):
        out["info"] = wait_result(self.run, "info", 15, done=lambda v: True)
        out["gum"] = self.step("gum")
        out["devices"] = self.step("devices", 5)
        out["perms"] = self.step("perms", 5)
        out["notif"] = self.step("notif", button="b-notif")
        out["pip"] = self.step("pip", 10, button="b-pip")
        if full:
            out["loop"] = self.loop()
            out["hidden"] = self.hidden()
        out["gdm"] = self.step("gdm", button="b-gdm")

    def loop(self):
        secs = OPTS.call
        idle = self.cpu(10)
        self.js(f"__m.start('loop', {secs})")
        started = wait_result(self.run, "loop", 15, done=lambda v: v.get("state") in ("running", "done", "threw"))
        if started.get("state") not in ("running", "done", "threw"):
            self.log(f"  {self.run} loop: call not running 15 s after start")
        busy = self.cpu(max(10, secs - 6))
        value = wait_result(self.run, "loop", secs + 20)
        value = {k: v for k, v in value.items() if k != "samples"} | {"samples": value.get("samples", [])[-5:]}
        value["cpuIdle"], value["cpuCall"] = idle, busy
        self.log(f"  {self.run} loop: fps {value.get('fpsMedian')} rtt {value.get('rttMsMedian')} ms cpu idle {idle['pct']} call {busy['pct']}")
        return value

    def hidden(self):
        self.js("__m.start('hiddenStart')")
        # A visible baseline: 20 visible timer ticks (100 ms each) logged before the tab is covered.
        self.wait_ticks("visible", 20, 15)
        hidden_how = self.hide()
        time.sleep(20)  # sleep-ok: the hidden window, the timer's throttling over 20 s covered is what is measured
        self.show()
        # Uncovered: wait until the page logs visible ticks again (10 of them, after the hidden ones).
        self.wait_ticks("visible", 10, 15, after="hidden")
        self.js("__m.start('hiddenStop')")
        value = wait_result(self.run, "hidden", 10)
        value["how"] = hidden_how
        self.log(f"  {self.run} hidden: {json.dumps(value)[:300]}")
        return value

    def wait_ticks(self, state, count, seconds, after=None):
        """Wait until the page's hidden-test log has `count` ticks in `state` (after the last `after` tick)."""
        expr = (f"(() => {{ const l = __m.R.hiddenLog || []; let i = {json.dumps(after)} ? "
                f"l.map(z => z[1]).lastIndexOf({json.dumps(after)}) : -1; "
                f"return l.slice(i + 1).filter(z => z[1] === {json.dumps(state)}).length; }})()")
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            try:
                if int(self.js(expr) or 0) >= count:
                    return True
            except (TypeError, ValueError):
                pass
            time.sleep(0.1)
        self.log(f"  {self.run} hidden: fewer than {count} {state} ticks in {seconds} s")
        return False

    def record(self, seconds: int) -> dict:
        """record=1: film the page joining a call (camera, mic, screen share, a remote tile), then the signed-out Meet
        page, after every measured step. Two recordings: the fleet screen recorder (CuaDriver, OUT/meet-call.mov|mp4)
        when it holds its grants, and always the page's own MediaRecorder of the call (OUT/meet-call-page.webm, plus
        .mp4 when ffmpeg is here), which needs no Screen Recording grant. Each one's failure reason is in the result."""
        folder = Path(OPTS.work) / "rec"
        logf = Path(OPTS.out) / "rec.log"
        out: dict = {}
        with open(logf, "w") as sink:
            rec = subprocess.Popen(["python3", str(ROOT / "scripts/measure/launch_reveal_record.py"), "record",
                                    str(folder), str(seconds + 60)], stdout=sink, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline and rec.poll() is None and "READY" not in logf.read_text():
            time.sleep(0.2)
        if "READY" not in logf.read_text():
            rec.kill()
            rec = None
            out["screenError"] = "screen recorder did not start: " + logf.read_text()[-300:]
            self.log(f"  {self.run} record: {out['screenError']} (the page's own recording still runs)")
        self.navigate(f"{BASE}/t?run={self.run}-show")
        time.sleep(2)
        self.click("b-show")
        shown = wait_result(f"{self.run}-show", "show", 20, done=lambda v: v.get("state") != "starting")
        self.log(f"  {self.run} record show: {json.dumps(shown)[:300]}")
        out["show"] = shown
        time.sleep(max(10, seconds - 15))  # sleep-ok: the call on screen is what is recorded
        self.js("__m.start('showStop')")
        page = wait_result(f"{self.run}-show", "pagerec", 60, done=lambda v: v.get("state") not in ("running",))
        out["page"] = page
        webm = Path(OPTS.out) / f"meet-call-page-{self.run}-show.webm"
        if webm.is_file() and webm.stat().st_size > 0:
            target = Path(OPTS.out) / "meet-call-page.webm"
            webm.rename(target)
            out["pageVideo"] = target.name
            ffmpeg = shutil.which("ffmpeg") or next((p for p in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg")
                                                     if os.path.isfile(p)), None)
            if ffmpeg:
                conv = subprocess.run([ffmpeg, "-y", "-loglevel", "error", "-i", str(target), "-c:v", "libx264",
                                       "-pix_fmt", "yuv420p", "-c:a", "aac", str(target.with_suffix(".mp4"))],
                                      capture_output=True, text=True, timeout=300)
                if conv.returncode == 0:
                    out["pageVideo"] = target.with_suffix(".mp4").name
                else:
                    out["pageConvertError"] = conv.stderr[-300:]
        else:
            out["pageError"] = "the page posted no recording: " + json.dumps(page)[:300]
        self.navigate(MEET)
        time.sleep(15)  # sleep-ok: the signed-out Meet page on screen
        if rec:
            rec.send_signal(signal.SIGTERM)
            try:
                rec.wait(60)
            except subprocess.TimeoutExpired:
                rec.kill()
            text = logf.read_text()
            video = next((line[6:].strip() for line in text.splitlines() if line.startswith("VIDEO ")), "")
            if video and os.path.isfile(video):
                target = Path(OPTS.out) / ("meet-call" + (Path(video).suffix or ".mp4"))
                subprocess.run(["cp", video, str(target)], check=False)
                out["video"] = target.name
            else:
                out["screenError"] = "no screen video: " + text[-300:]
        out["ok"] = bool(shown.get("state") == "running" and (out.get("video") or out.get("pageVideo")))
        self.log(f"  {self.run} record: {json.dumps(out)[:400]}")
        return out

    def meet(self):
        out = {}
        for phase in ("cold", "warm"):
            started = time.monotonic()
            nav = self.navigate(MEET)
            seen = None
            while time.monotonic() - started < 60:
                try:
                    seen = json.loads(self.js(NAV_JS) or "null")
                except ValueError:
                    seen = None
                if seen and (seen.get("load") or 0) > 0 and urllib.parse.urlsplit(seen.get("url") or "").hostname in (
                        "meet.google.com", "workspace.google.com", "accounts.google.com") and not nav:
                    break
                time.sleep(0.25)
            else:
                seen = None
            ok = bool(seen)
            out[phase] = {"ok": ok, "loadMs": seen.get("load") if seen else None, "dclMs": seen.get("dcl") if seen else None,
                          "ttfbMs": seen.get("ttfb") if seen else None, "url": seen.get("url") if seen else None,
                          "wallS": round(time.monotonic() - started, 2), "nav": nav}
            self.log(f"  {self.run} meet {phase}: {json.dumps(out[phase])[:300]}")
            if phase == "cold":
                self.navigate(f"{BASE}/blank")
                time.sleep(2)
        return out


def open_failure_evidence(cmux: Cmux, run: str, log) -> None:
    """What the app held when its first browser open failed (run 7: "new-frontend-browser-tab failed: unknown
    pane", a pane id the daemon did not know): the app's snapshot, which names the panes and the focused one, and
    the app's own log for the last 3 minutes, both in report.tgz as open-failure-RUN-*."""
    base = Path(OPTS.out) / f"open-failure-{run}"
    try:
        base.with_name(base.name + "-snapshot.json").write_text(json.dumps(cmux.rpc("snapshot.get", timeout=10), indent=1))
    except (OSError, TypeError, ValueError) as error:
        log(f"open failure snapshot: {error}")
    if not cmux.pid:
        return
    try:
        shown = subprocess.run(["log", "show", "--last", "3m", "--style", "compact", "--info", "--debug",
                                "--predicate", f"processID == {cmux.pid}"], capture_output=True, text=True, timeout=120)
        base.with_name(base.name + "-app.log").write_text(shown.stdout[-4_000_000:] + shown.stderr[-2000:])
        hits = [line for line in shown.stdout.splitlines() if re.search(r"pane|new-frontend|daemon|reconnect", line, re.I)]
        log(f"open failure: {len(hits)} pane/daemon log lines; last: " + " | ".join(hits[-5:])[:1500])
    except (OSError, subprocess.SubprocessError) as error:
        log(f"open failure log show: {error}")


def run_cmux(cmux: Cmux, run: str, engine: str, full: bool, meet: bool, log) -> dict:
    out: dict = {"browser": f"cmux {engine}"}
    tab = cmux.open(engine, f"{BASE}/t?run={run}")
    if not tab:
        out["error"] = "tab was not created"
        open_failure_evidence(cmux, run, log)
        return out
    out["tab"] = tab
    wait_result(run, "info", 30, done=lambda v: True)
    covers = []

    def hide():
        cover = cmux.open(engine, f"{BASE}/blank", near=tab)
        if cover:
            covers.append(cover)
        return "a newer tab in the same pane covers it" if cover else "no cover tab"

    def show():
        return cmux.focus(tab)

    def navigate(url):
        reply = cmux.page(tab, "navigate", url=url)
        return reply.get("error")

    app_path = cmux.app + "/" if cmux.app else None
    webkit = re.compile(r"com\.apple\.WebKit\.(WebContent|GPU|Networking)") if engine == "webkit" else None
    driver = Driver(run, lambda s: cmux.js(tab, s), lambda b: cmux.click(tab, b), hide, show, navigate,
                    lambda secs: cpu_window(secs, {cmux.pid} if cmux.pid else set(), app_path, webkit), log)
    driver.media(out, full)
    if meet:
        out["meet"] = driver.meet()
    if OPTS.record and run == "cmux-chromium-fake":
        out["record"] = driver.record(OPTS.call)
    for t in covers + [tab]:
        cmux.close(t)
    return out


def run_chrome(binary: str, label: str, run: str, flags: list[str], full: bool, meet: bool, work: Path, log) -> dict:
    out: dict = {"browser": label, "flags": flags}
    try:
        chrome = Chrome(binary, run, flags, work, f"{BASE}/t?run={run}", log)
    except Exception as error:
        out["error"] = str(error)
        return out
    out["version"] = chrome.version()
    wait_result(run, "info", 30, done=lambda v: True)
    extra: list[str] = []

    def hide():
        reply = chrome.browser_call("Target.createTarget", {"url": f"{BASE}/blank"})
        if reply.get("targetId"):
            extra.append(reply["targetId"])
        return "a new foreground tab in the same window"

    def show():
        chrome.browser_call("Target.activateTarget", {"targetId": chrome.target})
        for target in extra:
            chrome.browser_call("Target.closeTarget", {"targetId": target})
        extra.clear()

    def navigate(url):
        reply = chrome.call("Page.navigate", {"url": url})
        return (reply or {}).get("errorText") or (reply or {}).get("error")

    driver = Driver(run, chrome.js, chrome.click, hide, show, navigate,
                    lambda secs: cpu_window(secs, {chrome.pid}, None), log)
    try:
        driver.media(out, full)
        if meet:
            out["meet"] = driver.meet()
    except Exception as error:
        out["error"] = f"{type(error).__name__}: {error}"
    chrome.quit()
    return out


# ---- table -----------------------------------------------------------------------------------------------

def cell_media(v):
    if not v:
        return "not run"
    state = v.get("state", "?")
    if state == "resolved":
        return f"pass {v.get('ms')} ms"
    if state == "rejected" or state == "threw":
        return f"fail {v.get('error')}"
    return f"fail {state}"


def top_pct(cpu: dict) -> float | None:
    top = cpu.get("top") or []
    return top[0]["pct"] if top else None


def cell(run: dict, key: str) -> str:
    if run.get("error") and key not in run:
        return "error: " + run["error"][:60]
    v = run.get(key)
    if key in ("gum", "gdm"):
        return cell_media(v)
    if key == "pip":
        if not v:
            return "not run"
        enabled = (run.get("info") or {}).get("pipEnabled")
        base = f"pass {v.get('width')}x{v.get('height')}" if v.get("state") == "resolved" else (
            f"fail {v.get('error') or v.get('state')}")
        return f"{base} (enabled={str(enabled).lower()})"
    if key == "notif":
        if not v:
            return "not run"
        if v.get("state") == "resolved":
            return f"{'pass' if v.get('result') == 'granted' else 'fail'} {v.get('before')} -> {v.get('result')}"
        return f"fail {v.get('error') or v.get('state')} (was {v.get('before')})"
    if key == "loop":
        if not v:
            return "not run"
        if v.get("fpsMedian") is None or v.get("rttMsMedian") is None:
            return f"fail: {v.get('message') or v.get('ice') or v.get('state')} (no complete FPS/RTT sample)"
        return (f"{'pass' if v.get('ok') else 'fail'} {v.get('fpsMedian'):.1f} fps, rtt {v.get('rttMsMedian')} ms ({v.get('rttSource')}), "
                f"{v.get('size')}, {v.get('codec') or 'codec ?'}, CPU {v['cpuCall']['pct']}% (idle {v['cpuIdle']['pct']}%, "
                f"busiest process {top_pct(v['cpuCall'])}%)")
    if key == "gl":
        return str((run.get("info") or {}).get("gl") or "not run")
    if key == "hidden":
        if not v:
            return "not run"
        h = v.get("hidden") or {}
        return (f"{'pass' if (h.get('meanMs') or 1e9) < 1100 else 'fail'} mean {h.get('meanMs')} ms, max {h.get('maxMs')} ms "
                f"({h.get('ticks')} ticks)" if h.get("ticks") else "fail: never hidden")
    if key.startswith("meet"):
        m = (run.get("meet") or {}).get(key.split("_")[1])
        if not m:
            return "not run"
        if not m["ok"]:
            return "fail: no completed navigation"
        landed = urllib.parse.urlsplit(m["url"])
        return f"{m['loadMs']} ms ({landed.hostname}{landed.path})"
    return "?"


ROWS = [("getUserMedia (camera+mic)", "gum"), ("getDisplayMedia", "gdm"), ("Picture-in-Picture", "pip"),
        ("Notification.requestPermission", "notif"), ("loopback call 720p", "loop"), ("WebGL renderer", "gl"),
        ("hidden-tab 100 ms timer", "hidden"), ("Signed-out Meet navigation, cold", "meet_cold"),
        ("Signed-out Meet navigation, warm", "meet_warm")]


def table(runs: dict, header: str) -> str:
    names = list(runs)
    lines = [header, "", "| | " + " | ".join(names) + " |", "|---|" + "---|" * len(names)]
    for title, key in ROWS:
        lines.append(f"| {title} | " + " | ".join(cell(runs[n], key) for n in names) + " |")
    lines.append("")
    for n in names:
        flags = runs[n].get("flags")
        lines.append(f"- {n}: {runs[n].get('browser')}{' ' + runs[n]['version'] if runs[n].get('version') else ''}; "
                     f"flags: {' '.join(flags) if flags else 'none'}")
    return "\n".join(lines) + "\n"


# ---- main ------------------------------------------------------------------------------------------------

def main():
    global OPTS, BASE
    parser = argparse.ArgumentParser()
    for flag in ("--side", "--name", "--work", "--out", "--dmg", "--version"):
        parser.add_argument(flag, required=True)
    parser.add_argument("--build-job", default="")
    parser.add_argument("--call", type=int, default=60)
    parser.add_argument("--only", default="")
    parser.add_argument("--record", action="store_true")
    OPTS = parser.parse_args()
    out_dir, work = Path(OPTS.out), Path(OPTS.work)
    only = set(filter(None, OPTS.only.split(",")))
    want = lambda name: not only or name in only  # noqa: E731

    def log(text):
        print(f"MEET {text}", flush=True)

    BASE = f"http://127.0.0.1:{serve()}"
    log(f"test page {BASE}/t")
    runs: dict[str, dict] = {}
    cmux = Cmux(OPTS.side, OPTS.name, log)

    if want("cmux-chromium") or want("cmux-webkit"):
        if cmux.launch([]):
            if want("cmux-chromium"):
                runs["cmux-chromium"] = run_cmux(cmux, "cmux-chromium", "chromium", True, True, log) | {"flags": []}
            if want("cmux-webkit"):
                runs["cmux-webkit"] = run_cmux(cmux, "cmux-webkit", "webkit", True, True, log) | {"flags": []}
        else:
            for n in ("cmux-chromium", "cmux-webkit"):
                if want(n):
                    runs[n] = {"browser": "cmux", "error": "the side copy gave no control socket"}
        cmux.stop()
    if want("cmux-chromium-fake"):
        if cmux.launch(["--cmux-measure-fake-media"]):
            runs["cmux-chromium-fake"] = run_cmux(cmux, "cmux-chromium-fake", "chromium", True, True, log) | {
                "flags": ["--cmux-measure-fake-media (requests CEF fake device and UI)"]}
        else:
            runs["cmux-chromium-fake"] = {"browser": "cmux chromium", "error": "the side copy gave no control socket"}
        cmux.stop()
    if want("chrome-fake") or want("chrome-plain"):
        binary, label = find_chrome(work, log)
        if not binary:
            for n in ("chrome-fake", "chrome-plain"):
                if want(n):
                    runs[n] = {"browser": "Chrome", "error": "no Chrome on this Mac and Chrome for Testing did not download"}
        else:
            if want("chrome-fake"):
                runs["chrome-fake"] = run_chrome(binary, label, "chrome-fake", FAKE, True, True, work, log)
            if want("chrome-plain"):
                runs["chrome-plain"] = run_chrome(binary, label, "chrome-plain", FAKE[:1], True, True, work, log)

    host = subprocess.run(["hostname", "-s"], capture_output=True, text=True).stdout.strip()
    macos = subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip()
    source = f"build {OPTS.build_job}" if OPTS.build_job else "NIGHTLY"
    header = (f"Meet-in-browser measurement: cmux NEXT {source} {OPTS.version} (macOS {macos}), "
              f"local test page on 127.0.0.1, loopback call {OPTS.call} s. CPU is the browser's processes from ps "
              "(100% = one core; cmux: every process of the copy, WebKit adds the system WebContent/GPU/Networking).")
    report = {"host": host, "macos": macos, "dmg": OPTS.dmg or None, "buildJob": OPTS.build_job or None, "version": OPTS.version, "call": OPTS.call, "runs": runs}
    (out_dir / "results.json").write_text(json.dumps(report, indent=2))
    (out_dir / "table.md").write_text(table(runs, header))
    print("MEET_BROWSER " + json.dumps(report)[:20000], flush=True)
    # Permission denials are results. A comparison needs measured frames and RTT on both sides.
    chrome = [r for name, r in runs.items() if name.startswith("chrome-")]
    cmux_rows = [r for name, r in runs.items() if name.startswith("cmux-")]

    def measured(run):
        loop = run.get("loop") or {}
        return (loop.get("fpsMedian") or 0) > 0 and loop.get("rttMsMedian") is not None

    complete = all(map(measured, chrome)) and (not cmux_rows or any(map(measured, cmux_rows)))
    return 0 if runs and complete and not any(r.get("error") for r in runs.values()) else 1


OPTS = None
BASE = ""
if __name__ == "__main__":
    raise SystemExit(main())
