import CmuxNextWakeups
import Darwin
import Foundation
import CmuxNextCompat

/// What a pooled socket's reader does with its bytes. The pool calls both on its loop thread, one call at a time
/// per reader, in socket order.
protocol PooledSocketReader: AnyObject, Sendable {
    /// Bytes just read from the socket. False ends the reader (an oversize line): `finish` follows.
    func consume(_ bytes: UnsafeRawBufferPointer) -> Bool
    /// EOF, a read error, or a refused `consume` (`detail` nil: the reader knows why): the pool forgot the
    /// descriptor, the reader closes it. Called once.
    func finish(detail: String?)
}

/// Reads every daemon socket of the app on a few threads instead of one blocked thread per socket.
///
/// The app held one `LineTransport` reader thread per daemon connection: 142 on a busy laptop (2026-11-30
/// profile), each with its own 256 KiB buffer and stack, and a new thread per short connection. The pool runs
/// ``loopCount`` kqueue loops; a socket joins the loop with the fewest sockets and stays on it, so its lines keep
/// their order. A loop reads a socket only when kqueue reports bytes, at most what it reports and one buffer at a
/// time (the descriptor stays blocking, for ``SocketWriter``), so one busy socket cannot starve its loop mates.
///
/// A reader that must stop reading (a terminal view behind on output) pauses its socket (``LineReaderHandle``)
/// instead of blocking the loop: the socket stops draining, as a blocked thread's did, and the daemon drops the
/// slow view.
final class LineReaderPool: Sendable {
    /// The app's pool.
    static let shared = LineReaderPool(loopCount: defaultLoopCount)

    /// Loops in the app's pool: enough for decode work to spread over cores, few enough to stay a handful.
    static var defaultLoopCount: Int { min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 4)) }

    private let loops: [ReaderLoop]

    init(loopCount: Int) {
        loops = (0..<max(1, loopCount)).map { ReaderLoop(index: $0) }
    }

    /// Starts reading `fd` into the reader `makeReader` returns; it gets its handle first, so it can pause from its
    /// first line on. The loop holds the reader until it calls `finish`.
    @discardableResult
    func register(fd: Int32, _ makeReader: (LineReaderHandle) -> any PooledSocketReader) -> LineReaderHandle {
        let loop = loops.min { $0.socketCount < $1.socketCount } ?? loops[0]
        return loop.add(fd: fd, makeReader)
    }

    /// Sockets each loop reads now (tests, diagnostics).
    var socketCounts: [Int] { loops.map(\.socketCount) }

    /// Threads the pool started so far: at most one per loop (tests, diagnostics).
    var threadCount: Int { loops.filter(\.started).count }

    /// Reads, bytes and time spent routing them since launch, summed over the loops (`cmux app perf doctor`).
    var counters: ReaderCounters {
        loops.reduce(into: ReaderCounters()) { sum, loop in
            let one = loop.counters
            sum.reads &+= one.reads
            sum.bytes &+= one.bytes
            sum.routeNanoseconds &+= one.routeNanoseconds
        }
    }
}

/// Cumulative reader work: a reader of two snapshots divides the difference.
struct ReaderCounters: Sendable, Equatable {
    var reads: UInt64 = 0
    var bytes: UInt64 = 0
    /// Splitting, decoding and routing what was read (the decode cost per line lives here).
    var routeNanoseconds: UInt64 = 0
}

/// The app's daemon reader pool, for the perf probes: threads, sockets and what reading cost.
public struct DaemonReaderStats {
    public init() {}
    public static func snapshot() -> [String: Int] {
        let pool = LineReaderPool.shared
        let counters = pool.counters
        return [
            "daemon_reader_threads": pool.threadCount,
            "daemon_reader_sockets": pool.socketCounts.reduce(0, +),
            "daemon_reader_reads": Int(truncatingIfNeeded: counters.reads),
            "daemon_reader_bytes": Int(truncatingIfNeeded: counters.bytes),
            "daemon_reader_route_us": Int(truncatingIfNeeded: counters.routeNanoseconds / 1000),
        ]
    }
}

/// One socket's place in a pool: pause and resume its reading from any thread.
final class LineReaderHandle: Sendable {
    fileprivate let token: UInt64
    fileprivate let loop: ReaderLoop
    /// The reader asked to stop reading. The loop applies it before its next read of this socket.
    fileprivate let paused = Mutex(false)

    fileprivate init(token: UInt64, loop: ReaderLoop) {
        self.token = token
        self.loop = loop
    }

    /// Stops reading after the bytes already read: no further `consume` until ``resume()``.
    func pause() { paused.withLock { $0 = true } }

    /// Reads again. Harmless when not paused or after the reader finished.
    func resume() {
        let was = paused.withLock { paused -> Bool in
            defer { paused = false }
            return paused
        }
        if was { loop.reconcile(token) }
    }

    var isPaused: Bool { paused.withLock { $0 } }
}

/// One kqueue and the thread that waits on it.
private final class ReaderLoop: Sendable {
    private enum Command {
        case add(UInt64, Int32, any PooledSocketReader, LineReaderHandle)
        case reconcile(UInt64)
    }

    private struct Shared {
        var commands: [Command] = []
        var socketCount = 0
        var nextToken: UInt64 = 1
        var started = false
    }

    /// The loop thread's state: a local of ``run()``, passed down, never stored where another thread can reach it.
    private struct Owned {
        struct Entry {
            var fd: Int32
            var reader: any PooledSocketReader
            var handle: LineReaderHandle
            var disabled = false
        }

        var entries: [UInt64: Entry] = [:]
        /// One read buffer for every socket of the loop.
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
    }

    private static let wakeIdent: UInt = 0x636D_7578  // "cmux"

    private let index: Int
    private let kq: Int32
    private let shared = Mutex(Shared())
    /// Written by the loop thread once per read; read by the perf probes.
    private let tally = Mutex(ReaderCounters())

    init(index: Int) {
        self.index = index
        kq = kqueue()
        var wake = Self.change(ident: Self.wakeIdent, filter: EVFILT_USER, flags: EV_ADD | EV_CLEAR)
        _ = kevent(kq, &wake, 1, nil, 0, nil)
    }

    var socketCount: Int { shared.withLock { $0.socketCount } }
    var started: Bool { shared.withLock { $0.started } }
    var counters: ReaderCounters { tally.withLock { $0 } }

    func add(fd: Int32, _ makeReader: (LineReaderHandle) -> any PooledSocketReader) -> LineReaderHandle {
        let token = shared.withLock { shared -> UInt64 in
            defer { shared.nextToken += 1 }
            shared.socketCount += 1
            return shared.nextToken
        }
        let handle = LineReaderHandle(token: token, loop: self)
        let reader = makeReader(handle)
        let start = shared.withLock { shared -> Bool in
            shared.commands.append(.add(token, fd, reader, handle))
            defer { shared.started = true }
            return !shared.started
        }
        if start {
            let thread = Thread { [self] in run() }
            thread.name = "cmux-tui reader pool \(index)"
            thread.qualityOfService = .userInteractive
            thread.start()
        }
        wake()
        return handle
    }

    func reconcile(_ token: UInt64) {
        shared.withLock { $0.commands.append(.reconcile(token)) }
        wake()
    }

    private func wake() {
        var trigger = Self.change(ident: Self.wakeIdent, filter: EVFILT_USER, flags: 0, fflags: UInt32(truncatingIfNeeded: NOTE_TRIGGER))
        _ = kevent(kq, &trigger, 1, nil, 0, nil)
    }

    private static func change(ident: UInt, filter: Int32, flags: Int32, fflags: UInt32 = 0, token: UInt64 = 0) -> Darwin.kevent {
        Darwin.kevent(ident: ident, filter: Int16(truncatingIfNeeded: filter), flags: UInt16(truncatingIfNeeded: flags), fflags: fflags, data: 0,
               udata: UnsafeMutableRawPointer(bitPattern: UInt(truncatingIfNeeded: token)))
    }

    // MARK: - Loop thread

    private func run() {
        var owned = Owned()
        // `[kevent]` alone parses as an array of the kevent function.
        var events = [Darwin.kevent](repeating: Darwin.kevent(), count: 64)
        // wakeup-allow: kevent waits for socket bytes or a command; the thread serves the app's daemon sockets for its life
        while true {
            let count = kevent(kq, nil, 0, &events, Int32(truncatingIfNeeded: events.count), nil)
            if count < 0 { continue }  // EINTR
            for event in events.prefix(Int(truncatingIfNeeded: count)) {
                if event.filter == Int16(truncatingIfNeeded: EVFILT_USER) {
                    applyCommands(&owned)
                } else {
                    serve(&owned, token: UInt64(truncatingIfNeeded: UInt(bitPattern: event.udata)), event: event)
                }
            }
        }
    }

    private func applyCommands(_ owned: inout Owned) {
        let commands = shared.withLock { shared -> [Command] in
            defer { shared.commands.removeAll() }
            return shared.commands
        }
        for command in commands {
            switch command {
            case .add(let token, let fd, let reader, let handle):
                owned.entries[token] = Owned.Entry(fd: fd, reader: reader, handle: handle)
                var change = Self.change(ident: UInt(truncatingIfNeeded: fd), filter: EVFILT_READ, flags: EV_ADD, token: token)
                if kevent(kq, &change, 1, nil, 0, nil) < 0 {
                    finish(&owned, token, detail: "read: \(String(cString: strerror(errno)))")
                }
            case .reconcile(let token):
                applyPause(&owned, token)
            }
        }
    }

    /// Makes the socket's kqueue filter match its handle: disabled while paused.
    @discardableResult
    private func applyPause(_ owned: inout Owned, _ token: UInt64) -> Bool {
        guard var entry = owned.entries[token] else { return true }
        let paused = entry.handle.isPaused
        guard paused != entry.disabled else { return paused }
        var change = Self.change(ident: UInt(truncatingIfNeeded: entry.fd), filter: EVFILT_READ, flags: paused ? EV_DISABLE : EV_ENABLE, token: token)
        _ = kevent(kq, &change, 1, nil, 0, nil)
        entry.disabled = paused
        owned.entries[token] = entry
        return paused
    }

    private func serve(_ owned: inout Owned, token: UInt64, event: Darwin.kevent) {
        guard let entry = owned.entries[token] else { return }
        // A pause set since the last read takes effect before this one.
        if applyPause(&owned, token) { return }
        let eof = event.flags & UInt16(truncatingIfNeeded: EV_EOF) != 0
        let available = Int(truncatingIfNeeded: event.data)
        // Without EOF, a read of a blocking socket with nothing to read would park the loop.
        guard available > 0 || eof else { return }
        let want = min(max(available, 1), owned.buffer.count)
        let (count, code) = owned.buffer.withUnsafeMutableBytes { raw -> (Int, Int32) in
            let count = Darwin.read(entry.fd, raw.baseAddress, want)
            return (count, count < 0 ? errno : 0)
        }
        if count == 0 { return finish(&owned, token, detail: "EOF") }
        if count < 0 {
            if code == EINTR || code == EAGAIN { return }
            return finish(&owned, token, detail: "read: \(String(cString: strerror(code)))")
        }
        let began = DispatchTime.now().uptimeNanoseconds
        let kept = owned.buffer.withUnsafeBytes { raw in
            entry.reader.consume(UnsafeRawBufferPointer(rebasing: raw.prefix(count)))
        }
        let spent = DispatchTime.now().uptimeNanoseconds &- began
        tally.withLock { tally in
            tally.reads &+= 1
            tally.bytes &+= UInt64(truncatingIfNeeded: count)
            tally.routeNanoseconds &+= spent
        }
        if !kept { finish(&owned, token, detail: nil) }
    }

    /// Forgets the socket and tells its reader; `detail` nil: the reader already knows why.
    private func finish(_ owned: inout Owned, _ token: UInt64, detail: String?) {
        guard let entry = owned.entries.removeValue(forKey: token) else { return }
        var change = Self.change(ident: UInt(truncatingIfNeeded: entry.fd), filter: EVFILT_READ, flags: EV_DELETE, token: token)
        _ = kevent(kq, &change, 1, nil, 0, nil)
        shared.withLock { $0.socketCount -= 1 }
        entry.reader.finish(detail: detail)
    }
}
