import CmuxRemoteLayerWire
import Foundation
import ObjectiveC
import QuartzCore

/// Sends a pane's geometry to its helper when cmux's window commits it, not at the resize step (a measuring switch,
/// `debug.remote_layer resize {live_commit_send: true}` in DEV builds; off by default). In a live resize AppKit runs
/// several resize steps before Core Animation commits the window (with eight helper panes, 2 to 7 a commit, 2026-12-15
/// floor stream): each step sent its size at once, the helpers drew it and committed, and the window server showed a
/// helper's picture of a step before cmux's frame of that step, the picture ahead of its pane in 392 of 396 out-of-step
/// frames. Sent from the commit's pre-commit phase instead, a size reaches the helper with the frame that shows it: the
/// helper's picture can no longer come before its pane's frame, and a helper draws once a commit, not once a step.
///
/// The phase hook is QuartzCore's `+[CATransaction addCommitHandler:forPhase:]` (private, as WebKit uses it), looked up
/// first: without it every size goes at once, as before.
@MainActor
final class RemoteLayerCommitSend {
    /// The newest geometry waiting for the commit.
    private(set) var held: RemoteLayerMessage.Geometry?
    /// Geometries sent from a commit, and steps that a later step of the same commit replaced (`remoteLayer.state`).
    private(set) var sent = 0
    private(set) var replaced = 0
    var sends = false {
        didSet { if !sends { flush() } }
    }
    /// The commit phase the size goes in: QuartzCore's pre-commit (1, before the commit is encoded, the default) or
    /// post-commit (2, once it is sent to the window server, so the helper's commit can only come after it).
    var phase = RemoteLayerCommitSend.preCommit
    private let send: @MainActor (RemoteLayerMessage.Geometry) -> Void

    init(send: @escaping @MainActor (RemoteLayerMessage.Geometry) -> Void) {
        self.send = send
    }

    /// When the held geometry was first held (uptime nanoseconds).
    private var heldSince: UInt64 = 0

    /// `geometry` waits for the current transaction's commit; false when it cannot (no phase hook) and must go now.
    /// `opened` runs when this is the commit's first step, once its handler is in (commit fences make the commit's fence
    /// there, inside the transaction it holds).
    func hold(_ geometry: RemoteLayerMessage.Geometry, now: UInt64 = DispatchTime.now().uptimeNanoseconds,
              opened: () -> Void = {}) -> Bool {
        // A commit that never came for the one held (a transaction that never committed): it goes, and this one waits
        // for a commit of its own.
        if held != nil, now > heldSince + 100_000_000 { flush() }
        if held != nil {
            replaced += 1
            held = geometry
            return true
        }
        heldSince = now
        guard Self.addCommitHandler(phase: phase, { [weak self] in
            // main-proof: the main thread's transaction runs its commit handlers on the main thread, in its commit.
            MainActor.assumeIsolated { self?.flush(fromCommit: true) }
        }) else { return false }
        held = geometry
        opened()
        return true
    }

    /// The held geometry goes now (the commit came, or the live resize ended).
    func flush(fromCommit: Bool = false) {
        guard let geometry = held else { return }
        held = nil
        if fromCommit { sent += 1 }
        send(geometry)
    }

    /// QuartzCore's commit phases (`CATransactionPhase`: pre-layout 0, pre-commit 1, post-commit 2).
    nonisolated static let preCommit: UInt32 = 1
    nonisolated static let postCommit: UInt32 = 2

    /// `+[CATransaction addCommitHandler:forPhase:]` on the current transaction.
    static func addCommitHandler(phase: UInt32, _ handler: @escaping @convention(block) () -> Void) -> Bool {
        let selector = NSSelectorFromString("addCommitHandler:forPhase:")
        let type: AnyClass = CATransaction.self
        guard let method = class_getClassMethod(type, selector) else { return false }
        // Escaping: Core Animation keeps the block until the commit. A parameter of a function type is non-escaping by
        // default, and Swift traps when Core Animation keeps a non-escaping block past the call: the fences stream's
        // block for after cmux's commit, passed that way, crashed cmux at the first live resize (2026-12-15, 7c1b80ee).
        typealias Add = @convention(c) (AnyClass, Selector, @escaping @convention(block) () -> Void, UInt32) -> Void
        unsafeBitCast(method_getImplementation(method), to: Add.self)(type, selector, handler, phase)
        return true
    }

    var report: [String: Any] {
        ["live_commit_send": sends, "commit_send_phase": Int(phase), "commit_sends": sent, "commit_send_replaced": replaced]
    }
}
