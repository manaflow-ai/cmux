import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Darwin
import Dispatch
import QuartzCore
import Testing

/// Commit fences (`debug.remote_layer resize {live_commit_send: true, commit_fence: true}`): in a live resize the
/// helper gets the newest size of each of cmux's commits from that commit, with one fence made at the commit's first
/// step, inside the transaction it holds (Core Animation makes no fence in the commit itself: with commit sends and
/// per-step fences no fence was made in the whole drag, fences stream build 8, 2026-12-16).
@MainActor @Suite(.serialized)
struct RemoteLayerCommitFenceTests {
    typealias StandInContext = RemoteLayerPaneFencesTests.StandInContext

    /// Commits the transaction begun, and the run-loop turn's implicit one around it, if any (its handlers run then).
    func commit() {
        CATransaction.commit()
        CATransaction.flush()
    }

    static func geometry(_ width: Double) -> RemoteLayerMessage.Geometry {
        .init(width: width, height: 300, screenX: 0, screenY: 0, scale: 2)
    }

    /// Resizing in step with a real fence inbox behind it, commit fences on.
    static func resizing() throws -> (RemoteLayerPaneResizing, RemoteLayerFenceInbox) {
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()))
        let resizing = RemoteLayerPaneResizing(clock: ManualClock())
        _ = resizing.started()
        resizing.ready(fenceInbox: inbox.name, peer: getpid())
        resizing.fencesCommits = true
        return (resizing, inbox)
    }

    /// What a pane does: each live-resize step is held for the commit, the commit's first step makes the fence, and the
    /// commit sends its newest size with it.
    final class Pane {
        let resizing: RemoteLayerPaneResizing
        let context = StandInContext()
        var made: RemoteLayerMadeFence?
        var sent: [(width: Double, fence: UInt64?)] = []
        private(set) lazy var commits = RemoteLayerCommitSend { [unowned self] geometry in
            let made = self.made
            self.made = nil
            let fence = self.resizing.fence(from: self.context, deadline: RemoteLayerPaneFencesTests.deadline(), liveResize: true, made: made)
            self.sent.append((geometry.width, fence))
        }

        init(_ resizing: RemoteLayerPaneResizing) {
            self.resizing = resizing
            commits.sends = true
        }

        func step(_ width: Double) -> Bool {
            commits.hold(RemoteLayerCommitFenceTests.geometry(width)) { made = resizing.makeCommitFence(from: context) }
        }
    }

    @Test func aCommitsNewestSizeGoesWithTheOneFenceMadeAtItsFirstStep() throws {
        let (resizing, inbox) = try Self.resizing()
        let pane = Pane(resizing)
        CATransaction.begin()
        #expect(pane.step(1))
        #expect(pane.step(2))
        #expect(pane.step(3))
        // One fence for the commit, made at its first step, before the commit; nothing sent yet.
        #expect(pane.context.made.count == 1)
        #expect(pane.sent.isEmpty)
        commit()
        #expect(pane.sent.map { $0.width } == [3])
        #expect(pane.sent.map { $0.fence } == [1])
        #expect(inbox.take(through: 1).map(\.number) == [1])
        // The next commit makes a fence of its own.
        CATransaction.begin()
        #expect(pane.step(4))
        commit()
        #expect(pane.context.made.count == 2)
        #expect(pane.sent.map { $0.fence } == [1, 2])
        inbox.take(through: 2).forEach { RemoteLayerFenceInbox.release($0.port) }
        #expect(resizing.report["commit_fences_made"] as? Int == 2)
        #expect(resizing.report["commit_fences_sent"] as? Int == 2)
        #expect(resizing.report["fences_sent"] as? Int == 2)
        // No per-step fence: with fences in live resize off (the default), sizes of a step go without one.
        #expect(resizing.liveResizeSizes == 0)
        resizing.end()
    }

    /// Off (the default), commit sends make no fence: the commit's size goes without one.
    @Test func withCommitFencesOffACommitsSizeGoesWithoutAFence() throws {
        let (resizing, inbox) = try Self.resizing()
        resizing.fencesCommits = false
        let pane = Pane(resizing)
        CATransaction.begin()
        #expect(pane.step(1))
        #expect(pane.step(2))
        commit()
        #expect(pane.context.made.isEmpty)
        #expect(pane.sent.map { $0.width } == [2])
        #expect(pane.sent.map { $0.fence } == [nil])
        #expect(resizing.report["commit_fences_made"] as? Int == 0)
        // Resizing in step off for a comparison: none either.
        resizing.fencesCommits = true
        resizing.inStep = false
        #expect(resizing.makeCommitFence(from: pane.context) == nil)
        #expect(pane.context.made.isEmpty)
        _ = inbox
    }

    /// A fence made for a commit whose size never goes with one (the size came back, or the helper is not up) is let go
    /// as soon as nothing holds it, so the commit it was made for is never held.
    @Test func aCommitFenceThatIsNeverSentIsReleased() throws {
        let (resizing, inbox) = try Self.resizing()
        let context = StandInContext()
        var made = resizing.makeCommitFence(from: context)
        let port = try #require(context.made.first)
        var refs: mach_port_urefs_t = 0
        mach_port_get_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, &refs)
        #expect(refs == 1)
        #expect(made != nil)
        made = nil
        mach_port_get_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, &refs)
        #expect(refs == 0)
        // One that went is not sent again.
        let sent = try #require(resizing.makeCommitFence(from: context))
        #expect(resizing.fence(from: context, deadline: RemoteLayerPaneFencesTests.deadline(), liveResize: true, made: sent) == 1)
        #expect(resizing.fence(from: context, deadline: RemoteLayerPaneFencesTests.deadline(), liveResize: true, made: sent) == nil)
        #expect(resizing.report["commit_fences_sent"] as? Int == 1)
        inbox.take(through: 1).forEach { RemoteLayerFenceInbox.release($0.port) }
        resizing.end()
    }

    /// `opened` runs at a commit's first step only, and only once its handler is in.
    @Test func theCommitsFirstStepOpensItOnce() {
        var opened = 0
        let commits = RemoteLayerCommitSend { _ in }
        commits.sends = true
        CATransaction.begin()
        #expect(commits.hold(Self.geometry(1)) { opened += 1 })
        #expect(commits.hold(Self.geometry(2)) { opened += 1 })
        #expect(opened == 1)
        commit()
        CATransaction.begin()
        #expect(commits.hold(Self.geometry(3)) { opened += 1 })
        #expect(opened == 2)
        commit()
    }

    /// With skip-late on, a commit within the time to composite of its vsync goes without its fence: a fence there is due
    /// at the next vsync, so a hold would cost the one cmux's frame can still make.
    @Test func aLateCommitsFenceIsDueAfterTheVsyncItCanStillMake() throws {
        let second: UInt64 = 1_000_000_000
        let period = 1.0 / 60
        // Vsyncs at 10 s + n/60. Early in the frame: due before the next vsync.
        let earlyNow = 10 * second + 1_000_000
        let early = RemoteLayerPaneFences.vsyncDeadline(now: earlyNow, last: 10, period: period)
        #expect(!RemoteLayerPaneFences.holdsPastNextVsync(deadline: early, now: earlyNow, period: period))
        // 2.5 ms before the vsync (within the 2.08 ms margin and the commit's 1 ms): due a vsync later.
        let lateNow = 10 * second + UInt64((1.0 / 60 - 0.0025) * 1e9)
        let late = RemoteLayerPaneFences.vsyncDeadline(now: lateNow, last: 10, period: period)
        #expect(RemoteLayerPaneFences.holdsPastNextVsync(deadline: late, now: lateNow, period: period))
        // Right at the vsync: the next one is the one its frame makes.
        let atNow = 10 * second + UInt64((1.0 / 60 - 0.0002) * 1e9)
        let at = RemoteLayerPaneFences.vsyncDeadline(now: atNow, last: 10, period: period)
        #expect(!RemoteLayerPaneFences.holdsPastNextVsync(deadline: at, now: atNow, period: period))
        let (resizing, inbox) = try Self.resizing()
        #expect(!resizing.skipsLateCommitFence(deadline: late, now: lateNow, period: period))  // off by default
        resizing.commitFencesSkipLate = true
        #expect(resizing.skipsLateCommitFence(deadline: late, now: lateNow, period: period))
        #expect(!resizing.skipsLateCommitFence(deadline: early, now: earlyNow, period: period))
        #expect(resizing.report["commit_fences_late"] as? Int == 1)
        _ = inbox
    }

    /// A session sends a commit's size with the fence made at the commit's first step; a size that did not change
    /// carries none, and its fence is let go.
    @Test func aSessionSendsACommitsSizeWithTheFenceMadeAtItsFirstStep() async throws {
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        let session = RemoteLayerPaneSession(source: RemoteLayerPaneSessionTests.source, launcher: launcher)
        let window = RemoteLayerPaneSessionTests.host(session)
        try await RemoteLayerPaneSessionTests.until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        try await RemoteLayerPaneSessionTests.until { helper.messages.contains { $0.type == "hello" } }
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()))
        helper.send(.ready(.init(pid: 42, name: "Stand In", fenceInbox: inbox.name)))
        helper.send(.context(.init(id: 77)))
        try await RemoteLayerPaneSessionTests.until { session.phase == .running }
        func geometries() -> [RemoteLayerMessage.Geometry] {
            helper.messages.compactMap { if case .geometry(let geometry) = $0 { geometry } else { nil } }
        }
        let context = StandInContext()
        // Off: no fence is made at a step.
        #expect(session.makeCommitFence(fenceSource: context) == nil)
        session.resizing.fencesCommits = true
        var bigger = try #require(session.view.hello()).geometry
        bigger.width += 40
        let later = DispatchTime.now().uptimeNanoseconds + 30_000_000_000
        let made = session.makeCommitFence(fenceSource: context)
        #expect(context.made.count == 1)
        session.sendGeometry(bigger, sizeChanged: true, deadline: later, liveResize: true, commitFence: made, fenceSource: context)
        try await RemoteLayerPaneSessionTests.until { geometries().count == 1 }
        #expect(geometries().last?.fence == 1)
        #expect(context.made.count == 1)  // the size carried the commit's fence, no new one
        #expect(inbox.take(through: 1).map(\.number) == [1])
        helper.send(.resized(.init(width: bigger.width, height: bigger.height, fence: 1, committed: DispatchTime.now().uptimeNanoseconds)))
        try await RemoteLayerPaneSessionTests.until { (session.report["fences_carried"] as? Int) == 1 }
        // A move alone: the commit's fence is let go unsent.
        var moved = bigger
        moved.screenX += 10
        var unused = session.makeCommitFence(fenceSource: context)
        let port = try #require(context.made.last)
        session.sendGeometry(moved, sizeChanged: false, liveResize: true, commitFence: unused, fenceSource: context)
        try await RemoteLayerPaneSessionTests.until { geometries().count == 2 }
        #expect(geometries().last?.fence == nil)
        unused = nil
        var refs: mach_port_urefs_t = 0
        mach_port_get_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, &refs)
        #expect(refs == 0)
        #expect(session.report["commit_fences_made"] as? Int == 2)
        #expect(session.report["commit_fences_sent"] as? Int == 1)
        session.close()
        #expect(context.invalidations == 0)
        window.close()
    }
}
