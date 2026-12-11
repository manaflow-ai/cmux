import Darwin
import Foundation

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

/// One fence on the wire: a port descriptor that moves the fence's send right, and the fence's number.
struct RemoteLayerFenceMessage {
    static let id: mach_msg_id_t = 0x524C_4645  // "RLFE"

    var header = mach_msg_header_t()
    var body = mach_msg_body_t()
    var port = mach_msg_port_descriptor_t()
    var fence: UInt64 = 0
}

/// A received fence with the audit trailer, which names the sending process.
struct RemoteLayerFenceReceipt {
    var message = RemoteLayerFenceMessage()
    var trailer = mach_msg_audit_trailer_t()
}

/// The helper's end: a receive port checked in under a fresh bootstrap name, which takes the fence ports cmux sends.
/// Only ports from `sender` (the process on the other end of the pane's socket) are taken; anything else that reaches
/// the name is dropped. Used on the main thread.
public final class RemoteLayerFenceInbox {
    /// The bootstrap name, for `ready.fenceService`.
    public let name: String
    private let port: mach_port_t
    private let sender: pid_t
    /// Fences received and not yet used, by number.
    private var held: [UInt64: mach_port_t] = [:]

    /// Checks a port in for fences from `sender`. Nil when the bootstrap server refuses (a sandboxed helper, say):
    /// the helper then names no fence service and cmux resizes without waiting for it.
    public init?(sender: pid_t) {
        guard sender > 0, let checkIn = RemoteLayerBootstrap.checkIn else { return nil }
        let name = "com.cmuxterm.remote-layer.fence.\(getpid()).\(UInt64.random(in: 1...UInt64.max))"
        var port: mach_port_t = 0
        let result = RemoteLayerBootstrap.withPort { bootstrap in name.withCString { checkIn(bootstrap, $0, &port) } }
        guard result == KERN_SUCCESS, port != 0 else { return nil }
        // Room for a whole live resize of fences while the main thread is busy; the sender never blocks on a full one.
        var limits = mach_port_limits_t(mpl_qlimit: mach_port_msgcount_t(MACH_PORT_QLIMIT_LARGE))
        _ = withUnsafeMutablePointer(to: &limits) {
            $0.withMemoryRebound(to: integer_t.self, capacity: MemoryLayout<mach_port_limits_t>.size / MemoryLayout<integer_t>.size) {
                mach_port_set_attributes(mach_task_self_, port, MACH_PORT_LIMITS_INFO, $0,
                                         mach_msg_type_number_t(MemoryLayout<mach_port_limits_t>.size / MemoryLayout<integer_t>.size))
            }
        }
        self.name = name
        self.port = port
        self.sender = sender
    }

    deinit {
        drain()
        for fence in held.values { mach_port_deallocate(mach_task_self_, fence) }
        mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_RECEIVE, -1)
    }

    /// Fence `number` and every older one still here, newest first, owned by the caller from here. The first goes in
    /// the commit that draws the size `number` names (`setFencePort:`); release them all
    /// (``RemoteLayerFenceInbox/release(_:)``) only after that commit is flushed: cmux's frames held on the older ones
    /// (sizes drawn over by this one) then show together with it, never before it with an older picture. Empty when
    /// none came. The first one's number is the fence to answer: it may be older than `number` when that one never came.
    public func take(through number: UInt64) -> [(number: UInt64, port: mach_port_t)] {
        drain()
        let taken = held.keys.filter { $0 <= number }.sorted(by: >)
        return taken.compactMap { fence in held.removeValue(forKey: fence).map { (fence, $0) } }
    }

    /// Releases a fence port taken with ``take(through:)``.
    public static func release(_ fence: mach_port_t) {
        mach_port_deallocate(mach_task_self_, fence)
    }

    /// Every fence port that came since the last drain, without waiting. A message that does not fit (anything but a
    /// fence) is dropped by the kernel and the drain goes on to what is queued behind it.
    private func drain() {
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
            guard result == MACH_MSG_SUCCESS else { return }
            let complex = receipt.message.header.msgh_bits & MACH_MSGH_BITS_COMPLEX != 0
            let fence = complex && receipt.message.body.msgh_descriptor_count == 1 ? receipt.message.port.name : 0
            // audit_token_t.val[5] is the sender's pid.
            guard receipt.message.header.msgh_id == RemoteLayerFenceMessage.id, receipt.trailer.msgh_audit.val.5 == UInt32(bitPattern: sender),
                  fence != 0 else {
                mach_msg_destroy(withUnsafeMutablePointer(to: &receipt) { $0.withMemoryRebound(to: mach_msg_header_t.self, capacity: 1) { $0 } })
                continue
            }
            if let old = held.updateValue(fence, forKey: receipt.message.fence) { mach_port_deallocate(mach_task_self_, old) }
        }
    }
}

/// cmux's end: a send right to a helper's fence inbox. Used on the main thread.
public final class RemoteLayerFenceOutbox {
    private let port: mach_port_t

    /// Looks `service` up. Nil when nothing is checked in under it.
    public init?(service: String) {
        guard service.hasPrefix("com.cmuxterm.remote-layer.fence."), let lookUp = RemoteLayerBootstrap.lookUp else { return nil }
        var port: mach_port_t = 0
        let result = RemoteLayerBootstrap.withPort { bootstrap in service.withCString { lookUp(bootstrap, $0, &port) } }
        guard result == KERN_SUCCESS, port != 0 else { return nil }
        self.port = port
    }

    deinit {
        mach_port_deallocate(mach_task_self_, port)
    }

    /// Moves fence port `fence` (a send right) to the helper as fence `number`. Never waits: when the helper's queue is
    /// full or the helper is gone, the port is released here at once (so the held frame shows) and this returns false.
    public func send(_ fence: mach_port_t, number: UInt64) -> Bool {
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
