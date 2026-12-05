import CmuxNextCompat
import Darwin
import Foundation
import Testing
@testable import CmuxNextDaemon

/// The app side of N daemon connections under a replayed daemon stream: what the `LineTransport` readers cost.
///
/// Opt in with `CMUX_LINE_TRANSPORT_BENCH=1` (skipped otherwise). A python writer in its own process (so its CPU
/// is not this process's) listens on N unix sockets and streams each client a daemon-like mix: attach `output`
/// events (base64 1-4 KB), other events with string ids and nested objects, and replies (200 B to 200 KB, some
/// naming `lines_written_before_read`) to the requests this test sends. It prints one `LINE_TRANSPORT_BENCH {...}`
/// line: reader threads, this process's CPU %, lines read, CPU microseconds per line, request round trip p50/p95.
///
/// Knobs: `CMUX_LINE_TRANSPORT_BENCH_CONNECTIONS` (150), `_EVENTS_PER_SEC` per connection (20),
/// `_REQUESTS_PER_SEC` per connection (2), `_SECONDS` measured (20).
/// Fleet: `cmux-ci run --class light --script scripts/ci/package-test-lane.sh --ref SHA --arg=suite
/// --arg=Packages/macOS/CmuxNext --arg=CmuxNextDaemonTests.LineTransportReaderBench --env CMUX_LINE_TRANSPORT_BENCH=1`.
struct LineTransportReaderBench {
    static let enabled = ProcessInfo.processInfo.environment["CMUX_LINE_TRANSPORT_BENCH"] == "1"

    static func knob(_ name: String, _ fallback: Double) -> Double {
        ProcessInfo.processInfo.environment["CMUX_LINE_TRANSPORT_BENCH_\(name)"].flatMap(Double.init) ?? fallback
    }

    /// Lines one connection read; only its reader thread (and the final read) touch it.
    final class Counter: Sendable {
        let lines = Mutex<UInt64>(0)
    }

    /// Request round trips (milliseconds) and replies, across every connection's request task.
    final class Requests: Sendable {
        let rtts = Mutex<[Double]>([])
        let replies = Mutex<UInt64>(0)
    }

    @Test(.enabled(if: LineTransportReaderBench.enabled), .timeLimit(.minutes(5)))
    func readersUnderAReplayedDaemonStream() async throws {
        let connections = Int(Self.knob("CONNECTIONS", 150))
        let eventsPerSecond = Self.knob("EVENTS_PER_SEC", 20)
        let requestsPerSecond = Self.knob("REQUESTS_PER_SEC", 2)
        let seconds = Self.knob("SECONDS", 20)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ltb-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Short socket paths: sun_path holds 104 bytes.
        let sockDir = URL(fileURLWithPath: "/tmp/ltb\(getpid())")
        try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("writer.py")
        try Self.writerScript.write(to: script, atomically: true, encoding: .utf8)

        let writer = Process()
        writer.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        writer.arguments = ["python3", script.path, sockDir.path, String(connections), String(eventsPerSecond)]
        let out = Pipe()
        writer.standardOutput = out
        try writer.run()
        defer { writer.terminate() }
        // The writer prints READY once every socket listens.
        let ready = out.fileHandleForReading.availableData
        #expect(String(decoding: ready, as: UTF8.self).contains("READY"))

        let threadsBefore = Self.threadCount()
        var transports: [LineTransport] = []
        var counters: [Counter] = []
        for index in 0..<connections {
            let transport = try LineTransport(path: sockDir.appendingPathComponent("s\(index).sock").path)
            let counter = Counter()
            transport.start(onEvent: { _, _, _ in counter.lines.withLock { $0 += 1 } }, onClose: { _ in })
            transports.append(transport)
            counters.append(counter)
        }
        try await Task.sleep(for: .seconds(2))  // warm up: every reader running, the writer streaming
        let readerThreads = Self.threadCount() - threadsBefore

        let requests = Requests()
        let deadline = ContinuousClock.now + .seconds(seconds)
        let eventsStart = counters.reduce(UInt64(0)) { $0 + $1.lines.withLock { $0 } }
        let usageStart = Self.cpuSeconds()
        let wallStart = ContinuousClock.now
        await withTaskGroup(of: Void.self) { group in
            for transport in transports {
                group.addTask {
                    let gap = Duration.seconds(1 / requestsPerSecond)
                    // Spread the first requests over one gap.
                    try? await Task.sleep(for: .milliseconds(Int.random(in: 0..<Int(1000 / requestsPerSecond))))
                    while ContinuousClock.now < deadline {
                        let sent = ContinuousClock.now
                        if (try? await transport.request(cmd: "bench", timeout: .seconds(30), { id in
                            Data(#"{"id":\#(id),"cmd":"bench"}"#.utf8)
                        })) != nil {
                            let ms = (ContinuousClock.now - sent) / .milliseconds(1)
                            requests.rtts.withLock { $0.append(ms) }
                            requests.replies.withLock { $0 += 1 }
                        }
                        try? await Task.sleep(for: gap)
                    }
                }
            }
        }
        let wall = (ContinuousClock.now - wallStart) / .seconds(1)
        let cpu = Self.cpuSeconds() - usageStart
        let events = counters.reduce(UInt64(0)) { $0 + $1.lines.withLock { $0 } } - eventsStart
        for transport in transports { transport.close() }

        let lines = events + requests.replies.withLock { $0 }
        let sorted = requests.rtts.withLock { $0 }.sorted()
        func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        let report: [String: Any] = [
            "connections": connections,
            "events_per_sec_per_conn": eventsPerSecond,
            "requests_per_sec_per_conn": requestsPerSecond,
            "seconds": (wall * 100).rounded() / 100,
            "reader_threads": readerThreads,
            "cpu_percent": (cpu / wall * 1000).rounded() / 10,
            "lines": lines,
            "events": events,
            "replies": requests.replies.withLock { $0 },
            "cpu_us_per_line": lines == 0 ? 0 : (cpu * 1e6 / Double(lines) * 100).rounded() / 100,
            "rtt_p50_ms": (pct(0.5) * 100).rounded() / 100,
            "rtt_p95_ms": (pct(0.95) * 100).rounded() / 100,
        ]
        let json = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        print("LINE_TRANSPORT_BENCH \(String(decoding: json, as: UTF8.self))")
        #expect(lines > 0)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.removeItem(at: sockDir)
    }

    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(usage.ru_utime) + s(usage.ru_stime)
    }

    static func threadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return 0 }
        for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                      vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        return Int(count)
    }

    /// The daemon stand-in: N listening sockets, one paced stream each, replies to requests by id.
    static let writerScript = #"""
import base64, json, os, random, selectors, socket, sys, time, uuid
d, n, rate = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
random.seed(7)
def output_line():
    raw = os.urandom(random.randint(768, 3072))
    return json.dumps({"event": "output", "surface": random.randint(1, 400), "generation": random.randint(1, 9),
                       "data": base64.b64encode(raw).decode()}, separators=(",", ":")).encode() + b"\n"
def other_line():
    return json.dumps({"event": random.choice(["workspace-changed", "surface-title", "agent-status", "notification"]),
                       "workspace": str(uuid.uuid4()), "surface": str(uuid.uuid4()),
                       "title": "build é " + "x" * random.randint(5, 80),
                       "state": {"cwd": "/Users/leo/src/" + "p" * 20, "tags": ["a", "b", "c"],
                                 "git": {"branch": "main", "dirty": random.random() < 0.5, "ahead": 3}}},
                      separators=(",", ":")).encode() + b"\n"
OUT = [output_line() for _ in range(96)]
OTHER = [other_line() for _ in range(48)]
def items(size):
    out, total = [], 0
    while total < size:
        item = {"id": str(uuid.uuid4()), "title": "t" * 40, "n": len(out), "pinned": False,
                "meta": {"cwd": "/tmp/x", "ports": [3000, 5173]}}
        out.append(item); total += 160
    return json.dumps(out, separators=(",", ":"))
SIZES = [(200, 0.55), (2000, 0.3), (20000, 0.12), (200000, 0.03)]
ITEMS = {s: items(s) for s, _ in SIZES}
def reply(rid, lines_written):
    r, acc = random.random(), 0
    for s, w in SIZES:
        acc += w
        if r <= acc: break
    barrier = ',"lines_written_before_read":%d' % lines_written if random.random() < 0.3 else ""
    return ('{"id":%d,"ok":true,"data":{"items":%s%s}}\n' % (rid, ITEMS[s], barrier)).encode()
sel = selectors.DefaultSelector()
listeners = []
for i in range(n):
    p = os.path.join(d, "s%d.sock" % i)
    try: os.unlink(p)
    except FileNotFoundError: pass
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.bind(p); s.listen(4); s.setblocking(False)
    sel.register(s, selectors.EVENT_READ, ("listen", None)); listeners.append(s)
print("READY", flush=True)
conns = {}  # fd -> state
class C:
    def __init__(self, sock): self.sock, self.inbuf, self.out, self.credit, self.written = sock, b"", bytearray(), 0.0, 0
def flush(c):
    if c.out:
        try:
            k = c.sock.send(c.out); del c.out[:k]
        except (BlockingIOError, InterruptedError): pass
        except OSError: drop(c); return
    want = selectors.EVENT_READ | (selectors.EVENT_WRITE if c.out else 0)
    sel.modify(c.sock, want, ("conn", c))
def drop(c):
    try: sel.unregister(c.sock)
    except Exception: pass
    c.sock.close(); conns.pop(id(c), None)
tick, last = 0.01, time.monotonic()
while True:
    for key, mask in sel.select(timeout=tick):
        kind, c = key.data
        if kind == "listen":
            try: s, _ = key.fileobj.accept()
            except BlockingIOError: continue
            s.setblocking(False); c = C(s); conns[id(c)] = c
            sel.register(s, selectors.EVENT_READ, ("conn", c)); continue
        if mask & selectors.EVENT_READ:
            try: data = c.sock.recv(65536)
            except (BlockingIOError, InterruptedError): data = None
            except OSError: data = b""
            if data == b"": drop(c); continue
            if data:
                c.inbuf += data
                while b"\n" in c.inbuf:
                    line, c.inbuf = c.inbuf.split(b"\n", 1)
                    try: rid = json.loads(line)["id"]
                    except Exception: continue
                    c.out += reply(rid, c.written); c.written += 1
        if mask & selectors.EVENT_WRITE: flush(c)
    now = time.monotonic(); dt, last = now - last, now
    for c in list(conns.values()):
        c.credit += rate * dt
        # A slow reader is not fed past 4 MiB queued: the daemon drops such readers; the bench just waits.
        while c.credit >= 1 and len(c.out) < (4 << 20):
            c.credit -= 1; c.written += 1
            c.out += random.choice(OUT) if random.random() < 0.78 else random.choice(OTHER)
        c.credit = min(c.credit, rate)
        flush(c)
"""#
}
