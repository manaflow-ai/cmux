@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import Darwin
import Foundation
import os
import Testing

/// A relaunch whose last quit left a Chromium page on screen (a restored agent chat) reads Chromium's framework from
/// the app's `main` and lets `CefInitialize` run before the first frame (`CEFLaunchPrefetch`), instead of reading it at
/// the page's first ask and holding `CefInitialize` behind the frame that page is part of. These pin both halves and
/// the "nothing new without a saved page" rule; the read is a spy, so no framework loads.
@MainActor @Suite(.serialized)
struct CEFLaunchPrefetchTests {
    static let work = BackgroundWork(label: "test.cef-launch-prefetch")
    nonisolated static let layout: CEFRuntimeLayout = {
        let root = URL(filePath: "/nonexistent/cef-launch-prefetch")
        return CEFRuntimeLayout(frameworksDirectory: root, mainBundle: root, helperApp: root)
    }()

    /// A first-frame gate whose backstop never fires on its own.
    static func gate() -> FirstFrameGate { FirstFrameGate(backstop: DemandTimer(owner: "test", clock: ManualClock())) }

    /// Each read's thread: true on the main thread.
    nonisolated final class Reads: Sendable {
        private let state = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        var onMain: [Bool] { state.withLock { $0 } }
        func read(_: CEFRuntimeLayout) { state.withLock { $0.append(pthread_main_np() != 0) } }
    }

    /// Runs `start`'s lane item to its end: a later item at the same priority runs after it (the lane is serial).
    static func drain() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            work.post(.userVisible, mayBlock: .files) { done.resume() }
        }
    }

    @Test func aSavedPageReadsTheFrameworkOffMainAndLetsCefInitializeRunBeforeTheFirstFrame() async {
        let reads = Reads(), firstFrame = Self.gate()
        let prefetch = CEFLaunchPrefetch(locate: { Self.layout }, read: { reads.read($0) })
        prefetch.start(on: Self.work) { true }
        await Self.drain()
        var preparations = 0
        #expect(reads.onMain == [false], "the framework was not read once, off the main thread")
        #expect(prefetch.initializeGate(firstFrame) { preparations += 1 } == nil)
        await Self.mainTurn()
        #expect(preparations == 1)
    }

    /// A launch whose last quit saved no page (Home, a terminal) reads nothing and keeps the first-frame gate.
    @Test func noSavedPageReadsNothingAndKeepsTheFirstFrameGate() async {
        let reads = Reads(), firstFrame = Self.gate()
        let prefetch = CEFLaunchPrefetch(locate: { Self.layout }, read: { reads.read($0) })
        prefetch.start(on: Self.work) { false }
        await Self.drain()
        #expect(reads.onMain.isEmpty, "a launch with no saved page read Chromium's framework")
        #expect(prefetch.initializeGate(firstFrame) { Issue.record("unexpected restore preparation") } === firstFrame)
    }

    /// The engine asked before the lane answered and the last quit saved no page: the gate opens with the first frame,
    /// never before it.
    @Test func anUnansweredLaneWithNoSavedPageOpensWithTheFirstFrame() async {
        let firstFrame = Self.gate()
        let prefetch = CEFLaunchPrefetch(locate: { Self.layout }, read: { _ in })
        let gate = try! #require(prefetch.initializeGate(firstFrame) { Issue.record("unexpected restore preparation") })
        prefetch.start(on: Self.work) { false }
        await Self.drain()
        await Self.mainTurn()
        #expect(!gate.isOpen, "a launch with no saved page let CefInitialize run before the first frame")
        firstFrame.open()
        #expect(gate.isOpen, "the gate did not open with the first frame")
    }

    /// The engine asked before the lane answered and the lane then found a saved page (a loaded launch whose lane ran
    /// behind `finishLaunching`): the gate opens at the answer, not after the frame that page is part of.
    @Test func anUnansweredLaneThatFindsASavedPageOpensTheGateBeforeTheFirstFrame() async {
        let firstFrame = Self.gate()
        let prefetch = CEFLaunchPrefetch(locate: { Self.layout }, read: { _ in })
        var preparations = 0
        let gate = try! #require(prefetch.initializeGate(firstFrame) { preparations += 1 })
        #expect(!gate.isOpen)
        #expect(preparations == 0)
        prefetch.start(on: Self.work) { true }
        await Self.drain()
        await Self.mainTurn()
        #expect(gate.isOpen, "a restored chat's CefInitialize still waited for the first frame")
        #expect(!firstFrame.isOpen)
        #expect(preparations == 1)
    }

    /// One main-queue turn: the lane's answer reaches the main thread through `MainDelivery`.
    static func mainTurn() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { done.resume() } }
    }
}
