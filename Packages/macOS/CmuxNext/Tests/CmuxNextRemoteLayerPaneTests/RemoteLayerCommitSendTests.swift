@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import QuartzCore
import Testing

/// With commit sends on (`debug.remote_layer resize {live_commit_send: true}`), a size of a live resize goes to the
/// helper when cmux's window commits it: the newest of the steps before that commit, once.
@MainActor @Suite(.serialized)
struct RemoteLayerCommitSendTests {
    final class Sent {
        var widths: [Double] = []
    }

    /// Commits the transaction begun, and the run-loop turn's implicit one around it, if any (its handlers run then).
    func commit() {
        CATransaction.commit()
        CATransaction.flush()
    }

    static func geometry(_ width: Double) -> RemoteLayerMessage.Geometry {
        .init(width: width, height: 300, screenX: 0, screenY: 0, scale: 2)
    }

    @Test func theNewestStepBeforeACommitGoesWithTheCommitOnce() {
        let sent = Sent()
        let commits = RemoteLayerCommitSend { sent.widths.append($0.width) }
        commits.sends = true
        CATransaction.begin()
        #expect(commits.hold(Self.geometry(1)))
        #expect(commits.hold(Self.geometry(2)))
        #expect(commits.hold(Self.geometry(3)))
        #expect(sent.widths.isEmpty)
        commit()
        #expect(sent.widths == [3])
        #expect(commits.held == nil)
        #expect(commits.sent == 1)
        #expect(commits.replaced == 2)
        // The next step waits for a commit of its own.
        CATransaction.begin()
        #expect(commits.hold(Self.geometry(4)))
        commit()
        #expect(sent.widths == [3, 4])
    }

    @Test func inThePostCommitPhaseTheSizeGoesAfterTheCommit() {
        let sent = Sent()
        let commits = RemoteLayerCommitSend { sent.widths.append($0.width) }
        commits.sends = true
        commits.phase = RemoteLayerCommitSend.postCommit
        CATransaction.begin()
        #expect(commits.hold(Self.geometry(1)))
        #expect(commits.hold(Self.geometry(2)))
        commit()
        #expect(sent.widths == [2])
    }

    @Test func theEndOfTheLiveResizeSendsWhatIsHeld() {
        let sent = Sent()
        let commits = RemoteLayerCommitSend { sent.widths.append($0.width) }
        commits.sends = true
        CATransaction.begin()
        _ = commits.hold(Self.geometry(5))
        commits.flush()
        #expect(sent.widths == [5])
        commit()
        #expect(sent.widths == [5])  // nothing held any more at the commit
        CATransaction.begin()
        _ = commits.hold(Self.geometry(6))
        commits.sends = false  // turned off: what is held goes
        #expect(sent.widths == [5, 6])
        commit()
    }

    /// Core Animation keeps a commit handler until the transaction commits: the block must reach it as escaping (one
    /// passed as non-escaping trapped the first live resize that used it, 2026-12-15). A closure literal, in each phase,
    /// runs once when the real transaction commits.
    @Test(arguments: [RemoteLayerCommitSend.preCommit, RemoteLayerCommitSend.postCommit])
    func aClosureForTheCommitRunsOnceTheRealTransactionCommits(phase: UInt32) {
        var ran = 0
        CATransaction.begin()
        #expect(RemoteLayerCommitSend.addCommitHandler(phase: phase) { ran += 1 })
        #expect(ran == 0)
        commit()
        #expect(ran == 1)
        CATransaction.begin()
        commit()
        #expect(ran == 1)
    }

    /// A held size whose commit never came goes with the next step rather than waiting forever.
    @Test func aHeldSizeOlderThanItsCommitGoesWithTheNextStep() {
        let sent = Sent()
        let commits = RemoteLayerCommitSend { sent.widths.append($0.width) }
        commits.sends = true
        CATransaction.begin()
        _ = commits.hold(Self.geometry(7), now: 1_000_000_000)
        _ = commits.hold(Self.geometry(8), now: 1_200_000_000)
        #expect(sent.widths == [7])
        commit()
        #expect(sent.widths == [7, 8])
    }
}
