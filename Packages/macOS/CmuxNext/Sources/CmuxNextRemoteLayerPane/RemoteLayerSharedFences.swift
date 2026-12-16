import Darwin
import Dispatch
import Foundation
import QuartzCore

/// When a pane's new size was known and which vsync its fence's deadline was taken from, for the fence trace
/// (``RemoteLayerPaneFences/trace``). Times are uptime nanoseconds.
struct RemoteLayerFenceStamp: Equatable {
    var asked: UInt64 = 0
    /// `NSScreen.lastDisplayUpdateTimestamp` and `displayUpdateGranularity`, in nanoseconds.
    var vsync: UInt64 = 0
    var period: UInt64 = 0
    /// The window was in a live resize.
    var live = false
}

/// One fence sent, in the DEV trace: when its size was known (`asked`), when it went (`sent`), its deadline, the vsync
/// and period the deadline was computed from, the time making it took (`make`), cmux's commit it holds (`cmuxCommitted`)
/// and the helper's commit that carried it (`committed`, 0 while none did). Uptime nanoseconds.
struct RemoteLayerFenceTrace: Equatable {
    var number: UInt64
    var asked: UInt64
    var sent: UInt64
    var deadline: UInt64
    var vsync: UInt64
    var period: UInt64
    var make: UInt64
    var live: Bool
    var committed: UInt64 = 0
    /// When cmux's transaction that made the fence committed (0: not yet, or QuartzCore has no commit handler).
    var cmuxCommitted: UInt64 = 0
}

/// `+[CATransaction addCommitHandler:forPhase:]`, declared once so its selector is spelled in one place and taken with
/// `#selector`. Nothing conforms to it: ``RemoteLayerSharedFences/afterCommit(_:)`` looks the class method up on
/// `CATransaction` first, so a macOS without it reads as unavailable, never a trap.
@objc protocol RemoteLayerTransactionMethods {
    /// Runs `handler` at `phase` of the current transaction's commit (a class method of `CATransaction`).
    @objc(addCommitHandler:forPhase:) func addCommitHandler(_ handler: @escaping () -> Void, forPhase phase: UInt32)
}

/// One fence per commit of a window, shared by every pane in it, instead of one per pane (a DEV comparison,
/// `debug.remote_layer resize {shared_fence: true}`; ``RemoteLayerPanes`` owns the one its panes share). The first pane
/// that needs a fence in a transaction makes it; the others get a copy of its send right, so each helper holds a right
/// to the same port and the window server shows the commit once every right is gone, as with one fence each. The right
/// kept here for the copies goes right after the transaction commits (`+[CATransaction addCommitHandler:forPhase:]`);
/// without that call, nothing is shared.
@MainActor
final class RemoteLayerSharedFences {
    /// The fence of each window context's next commit, while its transaction is open.
    private var ports: [ObjectIdentifier: mach_port_t] = [:]
    /// Fences made here, and copies handed out of one already made.
    private(set) var made = 0
    private(set) var copies = 0
    private let afterCommit: @MainActor (@escaping @MainActor () -> Void) -> Bool

    init(afterCommit: @escaping @MainActor (@escaping @MainActor () -> Void) -> Bool = RemoteLayerSharedFences.afterCommit) {
        self.afterCommit = afterCommit
    }

    /// A send right to the fence of `source`'s next commit, for one helper: made at the first ask in a transaction, a
    /// copy of it after. 0 when the context makes none.
    func port(for source: any RemoteLayerFenceSource) -> mach_port_t {
        let identity = source.identity
        if let port = ports[identity] {
            guard mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, 1) == KERN_SUCCESS else { return 0 }
            copies += 1
            return port
        }
        let port = source.createFencePort()
        guard port != 0 else { return 0 }
        made += 1
        // One more right, kept for the copies until the transaction commits.
        guard mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, 1) == KERN_SUCCESS else { return port }
        let kept = afterCommit { [weak self] in
            if self?.ports[identity] == port { self?.ports[identity] = nil }
            mach_port_deallocate(mach_task_self_, port)
        }
        if kept {
            ports[identity] = port
        } else {
            mach_port_deallocate(mach_task_self_, port)
        }
        return port
    }

    /// Fences kept for copies now (a test's check that each went with its commit).
    var open: Int { ports.count }

    /// `kCATransactionPhasePostCommit`.
    static let postCommit: UInt32 = 2

    /// Runs `body` on the main thread right after the current transaction commits. False when QuartzCore has no
    /// `+[CATransaction addCommitHandler:forPhase:]` (then `body` never runs).
    static func afterCommit(_ body: @escaping @MainActor () -> Void) -> Bool {
        let selector = #selector(RemoteLayerTransactionMethods.addCommitHandler(_:forPhase:))
        let type: AnyClass = CATransaction.self
        guard let method = class_getClassMethod(type, selector) else { return false }
        // Escaping: Core Animation keeps the block until the commit (a parameter of a function type is non-escaping by
        // default, and Swift traps when Core Animation keeps a non-escaping block past the call).
        typealias Add = @convention(c) (AnyClass, Selector, @escaping @convention(block) () -> Void, UInt32) -> Void
        let add = unsafeBitCast(method_getImplementation(method), to: Add.self)
        add(type, selector, { MainActor.assumeIsolated { body() } }, postCommit)  // main-proof: the main thread's transaction commits on it
        return true
    }
}
