import AppKit
@testable import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing

/// Leo's NIGHTLY, 2026-11-30 02:18:57Z: a transport reconnect dropped the page host's sends, the claim of a
/// new tab went unanswered for 250 ms, and the host reloaded the visible page with no cover. Three more new
/// tabs reloaded the same way in the next 30 min (4 in 1.64 h). Leo: "every now and then the entire chat
/// re-renders. every now andthen the settings page refreshes. why? we can't be having these weird
/// intermittent refreshes". A live document that answers late is claimed, never reloaded.
@MainActor @Suite(.serialized) struct ClaimDuringReconnectTests {
    private let root: URL
    private let descriptor = PageDescriptor(id: "test.claim-reconnect", resource: "claim-reconnect", namespaces: [])

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("page-claim-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("<!doctype html><title>Page</title>".utf8).write(to: root.appendingPathComponent("index.html"))
    }

    /// A claimed page whose document is live, with the claim's answers and reloads in the test's hands.
    private func page(_ answers: ClaimAnswers) async throws -> (PageWebView, StepClock, Reloads) {
        let view = try #require(PageWebView(descriptor: descriptor, root: root, testRoot: true, routes: [], route: "#/"))
        // The view loads its fixture document itself; that document's commit ends any pending claim
        // (`documentCommitted`), so the claim starts only once it finished, as a parked spare's does.
        _ = await view.waitUntilLoaded(within: .seconds(10))
        let clock = StepClock()
        let reloads = Reloads()
        view.claimState.clock = clock
        view.claimState.call = { _ in try await answers.next() }
        view.claimState.reloadOverride = { reloads.count += 1 }
        view.loaded = true
        return (view, clock, reloads)
    }

    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(10))
    }

    @Test func aClaimAnsweredTwoSecondsLateDuringAReconnectReloadsNothing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        // The first send fails (the sender's context is gone mid-reconnect); the later ones wait for the page.
        let answers = ClaimAnswers(first: .failure(PageError.closed))
        let (view, clock, reloads) = try await page(answers)
        view.claimDocument(documentAttributes: [:])
        await settle()
        for step in [Duration.milliseconds(250), .milliseconds(750), .milliseconds(1000)] {
            clock.advance(by: step)
            await settle()
            #expect(reloads.count == 0, "a live page whose claim was unanswered for \(clock.now.offset) was reloaded")
        }
        // 2 s in, the transport is back and the document answers the claim it got.
        answers.answer(.success(["claimed": .bool(true)]))
        await settle()
        #expect(view.lastClaim?.path == .acknowledged, "the late answer was not taken: \(String(describing: view.lastClaim))")
        #expect(reloads.count == 0)
        // A deadline after the claim ended does nothing.
        clock.advance(by: .seconds(10))
        await settle()
        #expect(reloads.count == 0)
        view.close()
    }

    @Test func aResentClaimTheDocumentAlreadyTookIsAcknowledgedNotReloaded() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let answers = ClaimAnswers(first: nil)
        let (view, clock, reloads) = try await page(answers)
        view.claimDocument(documentAttributes: [:])
        await clock.sleeping()
        clock.advance(by: .milliseconds(250))
        await settle()
        // The first send reached the page (its reply was lost); the resend hears that it already ran.
        answers.answer(.failure(PageError(code: PageWebView.notParkedCode, message: "the document already ran")), last: true)
        await settle()
        #expect(view.lastClaim?.path == .acknowledged)
        #expect(reloads.count == 0)
        view.close()
    }

    @Test func aDocumentSilentThroughEverySendIsReloadedOnce() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (view, clock, reloads) = try await page(ClaimAnswers(first: nil))
        view.claimDocument(documentAttributes: [:])
        await clock.sleeping()
        clock.advance(by: PageWebView.claimAcknowledgementBudget)
        await settle()
        for delay in PageWebView.claimResendDelays {
            #expect(reloads.count == 0)
            await clock.sleeping()
            clock.advance(by: delay)
            await settle()
        }
        #expect(view.lastClaim?.path == .timedOut)
        #expect(reloads.count == 1, "a document that never answered its claim was not brought back")
        view.close()
    }

    @Test func aDocumentThatAlreadyRanStillReloadsAtOnce() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (view, _, reloads) = try await page(ClaimAnswers(first: .failure(PageError(code: PageWebView.notParkedCode, message: "ran"))))
        view.claimDocument(documentAttributes: [:])
        await settle()
        #expect(view.lastClaim?.path == .refused)
        #expect(reloads.count == 1)
        view.close()
    }

    @Test func aDocumentWhoseProcessEndedIsLeftToTheCrashPath() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (view, clock, reloads) = try await page(ClaimAnswers(first: nil))
        view.claimDocument(documentAttributes: [:])
        // The web content process ended: the crash path (contentProcessTerminated) reloads it itself.
        view.loaded = false
        await clock.sleeping()
        clock.advance(by: PageWebView.claimAcknowledgementBudget)
        await settle()
        #expect(view.lastClaim?.path == .timedOut, "a claim of a dead document kept waiting")
        #expect(reloads.count == 0, "the claim reloaded a page the crash path reloads too")
        view.close()
    }
}

@MainActor private final class Reloads { var count = 0 }

/// The document's answers to the claim's sends: `first` answers the first send at once (nil: it waits);
/// every other send waits for ``answer(_:last:)``.
@MainActor private final class ClaimAnswers {
    private var first: Result<JSONValue, any Error>?
    private var waiting: [CheckedContinuation<JSONValue, any Error>] = []

    init(first: Result<JSONValue, any Error>?) { self.first = first }

    func next() async throws -> JSONValue {
        if let first {
            self.first = nil
            return try first.get()
        }
        return try await withCheckedThrowingContinuation { waiting.append($0) }
    }

    /// Answers the oldest waiting send (`last`: the newest).
    func answer(_ result: Result<JSONValue, any Error>, last: Bool = false) {
        guard !waiting.isEmpty else { return }
        (last ? waiting.removeLast() : waiting.removeFirst()).resume(with: result)
    }
}

/// A clock that moves only by ``advance(by:)``.
private final class StepClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var sleepers: [(Instant, CheckedContinuation<Void, any Error>)] = []
    private var watchers: [CheckedContinuation<Void, Never>] = []

    var now: Instant { lock.withLock { current } }

    /// Returns once a deadline sleeps on this clock. A DemandTimer arms on a task of its own, so the
    /// test waits for it before it moves the clock past the deadline (else the deadline is counted
    /// from after the move and never fires).
    func sleeping() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let armed = lock.withLock { () -> Bool in
                if !sleepers.isEmpty { return true }
                watchers.append(continuation)
                return false
            }
            if armed { continuation.resume() }
        }
    }

    var minimumResolution: Duration { .nanoseconds(1) }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let due = lock.withLock { () -> Bool in
                if deadline <= current { return true }
                sleepers.append((deadline, continuation))
                return false
            }
            if due { continuation.resume() }
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                guard !due else { return [] }
                defer { watchers.removeAll() }
                return watchers
            }
            waiting.forEach { $0.resume() }
        }
    }

    func advance(by duration: Duration) {
        let due = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
            current = current.advanced(by: duration)
            let ready = sleepers.filter { $0.0 <= current }.map(\.1)
            sleepers.removeAll { $0.0 <= current }
            return ready
        }
        due.forEach { $0.resume() }
    }
}
