import Darwin
import Foundation
import os

// Resizing in step (PROTOCOL.md): cmux holds its frame with a pane's new size on screen until the helper commits the
// same size. The hold is a Core Animation fence: a Mach port cmux's window context makes for its next commit, which
// the window server shows only together with a commit of the helper's context that carries the same port. A Unix
// socket cannot carry a Mach port, so the ports take their own path: the helper checks a receive port in under a
// bootstrap name it makes up (``RemoteLayerFenceInbox``) and names it in `ready`; cmux looks the name up
// (``RemoteLayerFenceOutbox``) and sends each fence there, numbered, right before the `geometry` that names it.

/// `bootstrap_check_in` and `bootstrap_look_up`. Swift does not import <servers/bootstrap.h>; both are exported by
/// libSystem, so they are found at run time. A missing symbol reads as no fences (the pane resizes without waiting).
enum RemoteLayerBootstrap {
    typealias Call = @convention(c) (mach_port_t, UnsafePointer<CChar>, UnsafeMutablePointer<mach_port_t>) -> kern_return_t

    static let checkIn: Call? = symbol("bootstrap_check_in")
    static let lookUp: Call? = symbol("bootstrap_look_up")

    private static func symbol(_ name: String) -> Call? {
        // RTLD_DEFAULT is the C macro ((void *)-2), which Swift does not import.
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(address, to: Call.self)
    }

    /// Runs `call` with this task's bootstrap port and releases the send right after.
    static func withPort<T>(_ call: (mach_port_t) -> T) -> T? {
        var port: mach_port_t = 0
        guard task_get_special_port(mach_task_self_, TASK_BOOTSTRAP_PORT, &port) == KERN_SUCCESS, port != 0 else { return nil }
        defer { mach_port_deallocate(mach_task_self_, port) }
        return call(port)
    }
}

/// One fence on the wire: a port descriptor that moves the fence's send right, the fence's number, and the deadline
/// (`DispatchTime` uptime nanoseconds, a clock every process shares) by which the helper commits it or lets it go.
struct RemoteLayerFenceMessage {
    static let id: mach_msg_id_t = 0x524C_4646  // "RLFF"

    var header = mach_msg_header_t()
    var body = mach_msg_body_t()
    var port = mach_msg_port_descriptor_t()
    var fence: UInt64 = 0
    var deadline: UInt64 = 0
}

/// A received fence with the audit trailer, which names the sending process.
struct RemoteLayerFenceReceipt {
    var message = RemoteLayerFenceMessage()
    var trailer = mach_msg_audit_trailer_t()
}

/// The helper's end: a receive port checked in under a fresh bootstrap name, which takes the fence ports cmux sends.
/// Only ports from `sender` (the process on the other end of the pane's socket) are taken; anything else that reaches
/// the name is dropped.
///
/// A fence holds cmux's whole window on screen, so the inbox keeps none past its deadline, on its own thread: the
/// helper's main thread may be drawing, or hung, when one comes. It lets a fence go (so cmux's frame shows without the
/// helper's) when its deadline passes before the main thread takes it, and at once, without holding cmux at all, when
/// the helper cannot draw in time: the main thread is still drawing an older size and the time a draw takes
/// (``drawStarted()``, ``drawEnded()``) would end past the deadline, or the main thread let the last fence lapse and
/// has not taken one since. `onReleased` gets each fence let go that way, on the inbox's thread (or the main thread's,
/// for one that lapsed just before it took it).
public final class RemoteLayerFenceInbox: Sendable {
    /// The bootstrap name, for `ready.fenceInbox`.
    public let name: String
    private let core: Core
    private let source: any DispatchSourceMachReceive
    private let timer: any DispatchSourceTimer

    /// Checks a port in for fences from `sender`. Nil when the bootstrap server refuses (a sandboxed helper, say):
    /// the helper then names no fence service and cmux resizes without waiting for it.
    public init?(sender: pid_t, onReleased: @escaping @Sendable (UInt64) -> Void = { _ in }) {
        guard sender > 0, let checkIn = RemoteLayerBootstrap.checkIn else { return nil }
        // This process's pid: cmux takes only a name with the pid it reads off the socket (``RemoteLayerFenceOutbox``).
        let name = "\(RemoteLayerFenceOutbox.servicePrefix)\(getpid()).\(UInt64.random(in: 1...UInt64.max))"
        var port: mach_port_t = 0
        let result = RemoteLayerBootstrap.withPort { bootstrap in name.withCString { checkIn(bootstrap, $0, &port) } }
        guard result == KERN_SUCCESS, port != 0 else { return nil }
        // Room for a whole live resize of fences; the sender never blocks on a full queue.
        var limits = mach_port_limits_t(mpl_qlimit: mach_port_msgcount_t(MACH_PORT_QLIMIT_LARGE))
        _ = withUnsafeMutablePointer(to: &limits) {
            $0.withMemoryRebound(to: integer_t.self, capacity: MemoryLayout<mach_port_limits_t>.size / MemoryLayout<integer_t>.size) {
                mach_port_set_attributes(mach_task_self_, port, MACH_PORT_LIMITS_INFO, $0,
                                         mach_msg_type_number_t(MemoryLayout<mach_port_limits_t>.size / MemoryLayout<integer_t>.size))
            }
        }
        self.name = name
        let queue = DispatchQueue(label: "cmux.remote-layer.fences", qos: .userInteractive)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let core = Core(port: port, sender: sender, timer: timer, onReleased: onReleased)
        let source = DispatchSource.makeMachReceiveSource(port: port, queue: queue)
        source.setEventHandler { core.received() }
        timer.setEventHandler { core.expire() }
        // The receive right goes once nothing reads it any more (fences still queued in it go with it).
        source.setCancelHandler { mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_RECEIVE, -1) }
        self.core = core
        self.source = source
        self.timer = timer
        timer.schedule(deadline: .distantFuture)
        timer.activate()
        source.activate()
    }

    /// Gone at once: the fences held are released, and the port takes no more (a send is refused at once, and cmux's
    /// outbox releases the fence it carried), before the source stops reading it.
    deinit {
        core.close()
        timer.cancel()
        source.cancel()
    }

    /// Fence `number` and every older one still held, newest first, owned by the caller from here. Call it right
    /// before the commit that draws the size `number` names, after drawing: the first goes in that commit
    /// (`setFencePort:`); release them all (``RemoteLayerFenceInbox/release(_:)``) only after the commit is flushed, so
    /// cmux's frames held on the older ones (sizes drawn over by this one) show together with it. A fence whose
    /// deadline passed is let go here instead of handed over. The first one's number is the fence to answer: it may be
    /// older than `number` when that one never came or was let go.
    public func take(through number: UInt64) -> [(number: UInt64, port: mach_port_t)] {
        core.take(through: number)
    }

    /// The main thread starts drawing a new size; ``drawEnded()`` once its commit is sent. How long draws take tells
    /// the inbox which fences the helper cannot meet.
    public func drawStarted() { core.drawStarted() }
    public func drawEnded() { core.drawEnded() }

    /// Fences let go without a commit (late, or out of reach).
    public var released: Int { core.state.withLock { $0.released } }

    /// The deadline fence `number` came with, for one of the newest fences received (taken, held or let go); nil for
    /// an older one, or one that never came. For measuring how close the helper's commits come to their deadlines.
    public func deadline(of number: UInt64) -> UInt64? {
        core.state.withLock { $0.deadlines[number] }
    }

    /// Releases a fence port taken with ``take(through:)``.
    public static func release(_ fence: mach_port_t) {
        mach_port_deallocate(mach_task_self_, fence)
    }

    /// The inbox's state, behind one lock: its thread and the helper's main thread both use it.
    final class Core: Sendable {
        struct Held {
            var port: mach_port_t
            var deadline: UInt64
        }

        struct State {
            var held: [UInt64: Held] = [:]
            /// How long a draw takes, smoothed (nanoseconds).
            var drawTime: UInt64 = 0
            var drawingSince: UInt64?
            /// A fence lapsed and the main thread has not taken one since: it is behind, new fences cannot wait for it.
            var behind = false
            var released = 0
            var closed = false
            /// The newest fences' deadlines, by number (``RemoteLayerFenceInbox/deadline(of:)``).
            var deadlines: [UInt64: UInt64] = [:]
        }

        /// How many fences' deadlines ``State/deadlines`` keeps.
        static let keptDeadlines: UInt64 = 64

        let port: mach_port_t
        let sender: pid_t
        let state = OSAllocatedUnfairLock(initialState: State())
        private let timer: any DispatchSourceTimer
        private let onReleased: @Sendable (UInt64) -> Void

        init(port: mach_port_t, sender: pid_t, timer: any DispatchSourceTimer, onReleased: @escaping @Sendable (UInt64) -> Void) {
            self.port = port
            self.sender = sender
            self.timer = timer
            self.onReleased = onReleased
        }

        static var now: UInt64 { DispatchTime.now().uptimeNanoseconds }

        /// The least time a fence must have left to be handed to the main thread: its commit and flush come after.
        static let commitAllowance: UInt64 = 1_000_000

        /// Fences came (the inbox's thread).
        func received() {
            let released: [UInt64] = state.withLock { state in
                let now = Self.now
                var released: [UInt64] = []
                for fence in drain(&state) {
                    Self.keep(fence.deadline, of: fence.number, in: &state)
                    // The size this fence names is drawn after the draw under way, if any, ends.
                    let start = state.drawingSince.map { max(now, $0 + state.drawTime) } ?? now
                    if state.behind || (fence.deadline != 0 && start + state.drawTime > fence.deadline) {
                        Self.release(fence.port, as: fence.number, in: &state, into: &released)
                    } else if let old = state.held.updateValue(Held(port: fence.port, deadline: fence.deadline), forKey: fence.number) {
                        mach_port_deallocate(mach_task_self_, old.port)
                    }
                }
                arm(state)
                return released
            }
            released.forEach(onReleased)
        }

        /// The earliest deadline came (the inbox's thread): every fence past its deadline goes.
        func expire() {
            let released: [UInt64] = state.withLock { state in
                let released = lapse(&state, before: Self.now)
                if !released.isEmpty { state.behind = true }
                arm(state)
                return released
            }
            released.forEach(onReleased)
        }

        func take(through number: UInt64) -> [(number: UInt64, port: mach_port_t)] {
            let (taken, lapsed): ([(number: UInt64, port: mach_port_t)], [UInt64]) = state.withLock { state in
                for fence in drain(&state) {
                    Self.keep(fence.deadline, of: fence.number, in: &state)
                    if let old = state.held.updateValue(Held(port: fence.port, deadline: fence.deadline), forKey: fence.number) {
                        mach_port_deallocate(mach_task_self_, old.port)
                    }
                }
                state.behind = false
                // A fence with less than the commit's own time left would hold cmux past its deadline: it goes now.
                let lapsed = lapse(&state, before: Self.now + Self.commitAllowance)
                let numbers = state.held.keys.filter { $0 <= number }.sorted(by: >)
                let taken = numbers.compactMap { fence in state.held.removeValue(forKey: fence).map { (fence, $0.port) } }
                arm(state)
                return (taken, lapsed)
            }
            lapsed.forEach(onReleased)
            return taken
        }

        func drawStarted() {
            state.withLock { $0.drawingSince = Self.now }
        }

        func drawEnded() {
            state.withLock { state in
                guard let since = state.drawingSince else { return }
                let took = Self.now - min(since, Self.now)
                // Rises fast with slow draws and falls slowly, so one slow draw does not let the next frames' fences go.
                state.drawTime = took > state.drawTime ? (state.drawTime + took) / 2 : (state.drawTime * 3 + took) / 4
                state.drawingSince = nil
            }
        }

        func close() {
            state.withLock { state in
                state.closed = true
                for fence in state.held.values { mach_port_deallocate(mach_task_self_, fence.port) }
                state.held = [:]
            }
            // A queue of 0 messages: a sender that does not wait is refused at once.
            var limits = mach_port_limits_t(mpl_qlimit: 0)
            _ = withUnsafeMutablePointer(to: &limits) {
                $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                    mach_port_set_attributes(mach_task_self_, port, MACH_PORT_LIMITS_INFO, $0, 1)
                }
            }
        }

        /// Lets every fence whose deadline is before `time` go; their numbers, oldest first.
        private func lapse(_ state: inout State, before time: UInt64) -> [UInt64] {
            var released: [UInt64] = []
            for (number, fence) in state.held.sorted(by: { $0.key < $1.key }) where fence.deadline != 0 && fence.deadline <= time {
                state.held[number] = nil
                Self.release(fence.port, as: number, in: &state, into: &released)
            }
            return released
        }

        /// Keeps fence `number`'s deadline, and drops those of fences ``keptDeadlines`` or more older.
        private static func keep(_ deadline: UInt64, of number: UInt64, in state: inout State) {
            state.deadlines[number] = deadline
            if state.deadlines.count > Int(keptDeadlines) * 2 {
                state.deadlines = state.deadlines.filter { $0.key + keptDeadlines > number }
            }
        }

        private static func release(_ port: mach_port_t, as number: UInt64, in state: inout State, into released: inout [UInt64]) {
            mach_port_deallocate(mach_task_self_, port)
            state.released += 1
            released.append(number)
        }

        /// The timer, at the earliest deadline still held.
        private func arm(_ state: State) {
            let earliest = state.held.values.lazy.map(\.deadline).filter { $0 != 0 }.min()
            timer.schedule(deadline: earliest.map { DispatchTime(uptimeNanoseconds: $0) } ?? .distantFuture, leeway: .nanoseconds(0))
        }

        /// Every fence port that came since the last drain, without waiting. A message that does not fit (anything but
        /// a fence) is dropped by the kernel and the drain goes on to what is queued behind it.
        private func drain(_ state: inout State) -> [(number: UInt64, port: mach_port_t, deadline: UInt64)] {
            guard !state.closed else { return [] }
            var fences: [(number: UInt64, port: mach_port_t, deadline: UInt64)] = []
            let trailerOptions = Int32(bitPattern: (UInt32(MACH_MSG_TRAILER_FORMAT_0) & 0xF) << 28 | (UInt32(MACH_RCV_TRAILER_AUDIT) & 0xF) << 24)
            // At most the queue's length: the loop always ends.
            for _ in 0..<Int(MACH_PORT_QLIMIT_LARGE) {
                var receipt = RemoteLayerFenceReceipt()
                let result = withUnsafeMutablePointer(to: &receipt) {
                    $0.withMemoryRebound(to: mach_msg_header_t.self, capacity: 1) {
                        mach_msg($0, MACH_RCV_MSG | MACH_RCV_TIMEOUT | trailerOptions, 0,
                                 mach_msg_size_t(MemoryLayout<RemoteLayerFenceReceipt>.size), port, 0, mach_port_name_t(MACH_PORT_NULL))
                    }
                }
                // Too large, or rights that could not be received: dequeued and destroyed; the rest is still queued.
                if result == MACH_RCV_TOO_LARGE || result == MACH_RCV_HEADER_ERROR || result == MACH_RCV_BODY_ERROR { continue }
                guard result == MACH_MSG_SUCCESS else { break }
                let complex = receipt.message.header.msgh_bits & MACH_MSGH_BITS_COMPLEX != 0
                let fence = complex && receipt.message.body.msgh_descriptor_count == 1 ? receipt.message.port.name : 0
                // audit_token_t.val[5] is the sender's pid.
                guard receipt.message.header.msgh_id == RemoteLayerFenceMessage.id,
                      receipt.trailer.msgh_audit.val.5 == UInt32(bitPattern: sender), fence != 0 else {
                    mach_msg_destroy(withUnsafeMutablePointer(to: &receipt) { $0.withMemoryRebound(to: mach_msg_header_t.self, capacity: 1) { $0 } })
                    continue
                }
                fences.append((receipt.message.fence, fence, receipt.message.deadline))
            }
            return fences
        }
    }
}

/// cmux's end: a send right to a helper's fence inbox. Used on the main thread.
///
/// The helper names its inbox (`ready.fenceInbox`), and cmux sends Mach messages to that name, so the name must be the
/// helper's own: `com.cmuxterm.remote-layer.fence.<pid>.<token>`, with `<pid>` the pid of the process on the other end
/// of the pane's socket as cmux reads it there (`LOCAL_PEERPID`), never what the helper says. A name under another pid
/// could be another process's (an SDK helper of another pane, or anything that checked a name in under the prefix), and
/// cmux would hand it fences that hold cmux's window. Any other name gets no outbox: the pane works, and resizes without
/// waiting for the helper.
public final class RemoteLayerFenceOutbox {
    /// Every fence inbox's name starts with this.
    public static let servicePrefix = "com.cmuxterm.remote-layer.fence."

    let port: mach_port_t

    /// Whether `service` is a fence inbox name of process `peer`: ``servicePrefix``, `peer` in decimal, a dot, and a
    /// token of 1 to 64 ASCII letters, digits, `_` or `-`.
    public static func isService(_ service: String, of peer: pid_t) -> Bool {
        guard peer > 0, service.hasPrefix(servicePrefix) else { return false }
        let rest = service.utf8.dropFirst(servicePrefix.utf8.count)
        let pid = "\(peer).".utf8
        guard rest.starts(with: pid) else { return false }
        let token = rest.dropFirst(pid.count)
        return (1...64).contains(token.count) && token.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-")
        }
    }

    /// Looks `service` up, when it is a fence inbox name of `peer` (``isService(_:of:)``), the pid of the process on
    /// the other end of the pane's socket as the kernel reports it. Nil for any other name, and when nothing is checked
    /// in under it.
    public init?(service: String, peer: pid_t) {
        guard Self.isService(service, of: peer), let lookUp = RemoteLayerBootstrap.lookUp else { return nil }
        var port: mach_port_t = 0
        let result = RemoteLayerBootstrap.withPort { bootstrap in service.withCString { lookUp(bootstrap, $0, &port) } }
        guard result == KERN_SUCCESS, port != 0 else { return nil }
        self.port = port
    }

    deinit {
        mach_port_deallocate(mach_task_self_, port)
    }

    /// Moves fence port `fence` (a send right) to the helper as fence `number`, to be committed or let go by `deadline`
    /// (`DispatchTime` uptime nanoseconds; 0: none). Never waits: when the helper's queue is full or the helper is gone,
    /// the port is released here at once (so the held frame shows) and this returns false.
    public func send(_ fence: mach_port_t, number: UInt64, deadline: UInt64) -> Bool {
        var message = RemoteLayerFenceMessage()
        message.header.msgh_bits = mach_msg_bits_t(MACH_MSG_TYPE_COPY_SEND) | MACH_MSGH_BITS_COMPLEX
        message.header.msgh_size = mach_msg_size_t(MemoryLayout<RemoteLayerFenceMessage>.size)
        message.header.msgh_remote_port = port
        message.header.msgh_local_port = mach_port_t(MACH_PORT_NULL)
        message.header.msgh_id = RemoteLayerFenceMessage.id
        message.body.msgh_descriptor_count = 1
        message.port.name = fence
        message.port.disposition = mach_msg_type_name_t(MACH_MSG_TYPE_MOVE_SEND)
        message.port.type = mach_msg_descriptor_type_t(MACH_MSG_PORT_DESCRIPTOR)
        message.fence = number
        message.deadline = deadline
        let result = withUnsafeMutablePointer(to: &message) {
            $0.withMemoryRebound(to: mach_msg_header_t.self, capacity: 1) {
                mach_msg($0, MACH_SEND_MSG | MACH_SEND_TIMEOUT, mach_msg_size_t(MemoryLayout<RemoteLayerFenceMessage>.size), 0,
                         mach_port_name_t(MACH_PORT_NULL), 0, mach_port_name_t(MACH_PORT_NULL))
            }
        }
        switch result {
        case MACH_MSG_SUCCESS:
            return true
        case MACH_SEND_TIMED_OUT, MACH_SEND_INTERRUPTED, MACH_SEND_INVALID_NOTIFY:
            // Copied in, then handed back (a pseudo-receive): the fence's right is ours again under the name the message
            // now holds, which may be a new one. Destroying the message releases it.
            withUnsafeMutablePointer(to: &message) {
                $0.withMemoryRebound(to: mach_msg_header_t.self, capacity: 1) { mach_msg_destroy($0) }
            }
        default:
            // Refused before it was copied in: the right is still ours under its own name.
            var refs: mach_port_urefs_t = 0
            if mach_port_get_refs(mach_task_self_, fence, MACH_PORT_RIGHT_SEND, &refs) == KERN_SUCCESS, refs > 0 {
                mach_port_deallocate(mach_task_self_, fence)
            }
        }
        return false
    }
}
