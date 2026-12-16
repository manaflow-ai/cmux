import Foundation
import Testing
@testable import CmuxMobileTransport

/// The composer's uploads (ChatGPT's composer): each attachment uploads as it is added, its chip
/// drawn from the link's own progress, Send held until every one is on the Mac; cancel, retry and
/// remove act on one attachment alone, and at most `maxConcurrent` run at once.
@MainActor @Suite struct AttachmentUploadsTests {
    /// An upload the test drives: it reports what the test says and ends when the test says.
    @MainActor final class Gate {
        struct Call { let name: String; let progress: LinkUpload.OnProgress }
        private var waiting: [String: CheckedContinuation<String, any Error>] = [:]
        private(set) var calls: [Call] = []
        private(set) var cancelled: [String] = []

        var uploader: AttachmentUploads.Uploader {
            { [self] _, name, progress in
                calls.append(Call(name: name, progress: progress))
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { waiting[name] = $0 }
                } onCancel: {
                    Task { @MainActor in self.cancel(name) }
                }
            }
        }

        var started: [String] { calls.map(\.name) }
        func report(_ name: String, _ sent: Int, of total: Int) { calls.last { $0.name == name }?.progress(sent, total) }
        func finish(_ name: String) { waiting.removeValue(forKey: name)?.resume(returning: "/mac/" + name) }
        func fail(_ name: String) {
            waiting.removeValue(forKey: name)?.resume(throwing: LinkUpload.Failure(code: "offline", message: "The connection dropped."))
        }
        private func cancel(_ name: String) {
            cancelled.append(name)
            waiting.removeValue(forKey: name)?.resume(throwing: CancellationError())
        }
    }

    private func settle(_ until: @MainActor () -> Bool) async {
        for _ in 0..<10_000 where !until() { await Task.yield() }
    }

    /// A clock the test moves, and backoffs that end at once: the automatic retries run in order.
    @MainActor final class Time {
        var now = ContinuousClock.now
        func advance(_ by: Duration) { now = now.advanced(by: by) }
    }

    /// Uploads whose failures show at once (no quiet bound) and whose automatic retries wait an hour:
    /// the tests of the manual Retry path.
    private func showingFailures(_ uploader: AttachmentUploads.Uploader?) -> AttachmentUploads {
        let uploads = AttachmentUploads(uploader: uploader)
        uploads.retryPolicy.quiet = .zero
        uploads.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }
        return uploads
    }

    private func driven(_ uploader: AttachmentUploads.Uploader?, _ time: Time) -> AttachmentUploads {
        let uploads = AttachmentUploads(uploader: uploader)
        uploads.clock = { time.now }
        uploads.jitter = { 0.5 }
        uploads.sleep = { _ in await Task.yield() }
        return uploads
    }

    @Test func anAttachmentUploadsAsItIsAddedAndHoldsSendUntilItIsOnTheMac() async {
        let gate = Gate()
        let uploads = AttachmentUploads(uploader: gate.uploader)
        uploads.add(id: "a", payload: .data(Data(count: 10)), name: "a.log")
        #expect(uploads.blocksSend, "Send waits for the upload")
        await settle { gate.started == ["a.log"] }
        #expect(gate.started == ["a.log"], "the upload started at once, before any Send")
        gate.finish("a.log")
        await settle { uploads.phase("a")?.isDone == true }
        #expect(uploads.path("a") == "/mac/a.log")
        #expect(!uploads.blocksSend, "on the Mac: Send goes")
    }

    @Test func theRingFollowsTheLinksProgressAndNeverRunsBackwards() async {
        let gate = Gate()
        let uploads = AttachmentUploads(uploader: gate.uploader)
        uploads.add(id: "v", payload: .data(Data(count: 1000)), name: "clip.mov")
        await settle { !gate.started.isEmpty }
        gate.report("clip.mov", 250, of: 1000)
        await settle { uploads.phase("v") == .uploading(sent: 250, total: 1000) }
        #expect(uploads.phase("v")?.fraction == 0.25)
        gate.report("clip.mov", 600, of: 1000)
        await settle { uploads.phase("v") == .uploading(sent: 600, total: 1000) }
        #expect(uploads.phase("v")?.fraction == 0.6)
        // A late report of an earlier chunk (its main-actor hop landed after a later one) is dropped.
        gate.report("clip.mov", 400, of: 1000)
        for _ in 0..<200 { await Task.yield() }
        #expect(uploads.phase("v") == .uploading(sent: 600, total: 1000))
    }

    @Test func cancelStopsOneUploadAndRetrySendsItAgain() async {
        let gate = Gate()
        let uploads = AttachmentUploads(uploader: gate.uploader)
        uploads.add(id: "a", payload: .data(Data(count: 10)), name: "a.log")
        uploads.add(id: "b", payload: .data(Data(count: 10)), name: "b.log")
        await settle { gate.started.count == 2 }
        uploads.cancel("a")
        #expect(uploads.phase("a") == .cancelled)
        await settle { gate.cancelled == ["a.log"] }
        #expect(gate.cancelled == ["a.log"], "the cancelled upload's task stopped (its channel closes)")
        #expect(uploads.phase("b")?.isActive == true, "the other upload goes on")
        #expect(uploads.blocksSend, "a cancelled attachment holds Send until it is retried or removed")
        uploads.retry("a")
        await settle { gate.started.filter { $0 == "a.log" }.count == 2 }
        #expect(gate.started.filter { $0 == "a.log" }.count == 2, "Retry sends it again")
        gate.finish("a.log")
        gate.finish("b.log")
        await settle { !uploads.blocksSend }
        #expect(uploads.path("a") == "/mac/a.log")
    }

    @Test func aFailureSaysWhyAndRetryRecovers() async {
        let gate = Gate()
        let uploads = showingFailures(gate.uploader)
        uploads.add(id: "a", payload: .data(Data(count: 10)), name: "a.log")
        await settle { !gate.started.isEmpty }
        gate.fail("a.log")
        await settle { uploads.phase("a") == .failed(message: "The connection dropped.") }
        #expect(uploads.phase("a") == .failed(message: "The connection dropped."))
        #expect(uploads.blocksSend)
        uploads.retry("a")
        #expect(uploads.phase("a") == .waiting)
        await settle { gate.started.count == 2 }
        gate.finish("a.log")
        await settle { uploads.phase("a")?.isDone == true }
        #expect(!uploads.blocksSend)
    }

    @Test func atMostMaxConcurrentRunAndTheRestWaitTheirTurnInOrder() async {
        let gate = Gate()
        let uploads = AttachmentUploads(maxConcurrent: 2, uploader: gate.uploader)
        for name in ["1", "2", "3", "4"] { uploads.add(id: name, payload: .data(Data(count: 1)), name: name) }
        await settle { gate.started.count == 2 }
        for _ in 0..<200 { await Task.yield() }
        #expect(gate.started == ["1", "2"])
        #expect(uploads.phase("3") == .waiting && uploads.phase("4") == .waiting)
        gate.finish("1")
        await settle { gate.started.count == 3 }
        #expect(gate.started == ["1", "2", "3"], "the next in line starts as one ends")
        uploads.remove("2")
        await settle { gate.started.count == 4 }
        #expect(gate.started == ["1", "2", "3", "4"], "a removed upload frees its place")
        #expect(uploads.phase("2") == nil)
    }

    @Test func keepOnlyStopsTheUploadsOfRemovedAttachments() async {
        let gate = Gate()
        let uploads = AttachmentUploads(uploader: gate.uploader)
        uploads.add(id: "a", payload: .data(Data(count: 1)), name: "a")
        uploads.add(id: "b", payload: .data(Data(count: 1)), name: "b")
        await settle { gate.started.count == 2 }
        uploads.keep(only: ["b"])
        await settle { gate.cancelled == ["a"] }
        #expect(uploads.phase("a") == nil)
        #expect(uploads.phase("b")?.isActive == true)
        // A result that comes after the removal changes nothing.
        gate.finish("a")
        for _ in 0..<200 { await Task.yield() }
        #expect(uploads.phase("a") == nil)
    }

    @Test func anAttachmentThatNeedsNoUploadIsReadyAndAPreparedOneWaits() async {
        let gate = Gate()
        let uploads = AttachmentUploads(uploader: gate.uploader)
        uploads.markReady("image")
        #expect(!uploads.blocksSend, "an image that goes inside the message holds nothing")
        uploads.prepare(id: "video")
        #expect(uploads.blocksSend, "a video Photos is still handing over holds Send")
        #expect(gate.started.isEmpty)
        uploads.start(id: "video", payload: .data(Data(count: 1)), name: "video.mov")
        await settle { gate.started == ["video.mov"] }
        gate.finish("video.mov")
        await settle { !uploads.blocksSend }
        #expect(uploads.path("video") == "/mac/video.mov")
    }

    @Test func aPreparedAttachmentCancelledWhileReadWaitsForRetry() async {
        let gate = Gate()
        let uploads = AttachmentUploads(uploader: gate.uploader)
        uploads.prepare(id: "video")
        uploads.cancel("video")
        uploads.start(id: "video", payload: .data(Data(count: 1)), name: "video.mov")
        for _ in 0..<200 { await Task.yield() }
        #expect(gate.started.isEmpty, "the person stopped it: it does not start by itself")
        #expect(uploads.phase("video") == .cancelled)
        uploads.retry("video")
        await settle { gate.started == ["video.mov"] }
        #expect(gate.started == ["video.mov"])
    }

    @Test func withoutAnUploaderAnAttachmentFailsSayingSo() {
        let uploads = showingFailures(nil)
        uploads.add(id: "a", payload: .data(Data(count: 1)), name: "a")
        #expect(uploads.phase("a") == .failed(message: uploads.offlineMessage))
    }

    @Test func aFailureInsideTheQuietBoundRetriesByItselfWhileTheChipKeepsWaiting() async {
        let gate = Gate(), time = Time()
        let uploads = driven(gate.uploader, time)
        uploads.add(id: "a", payload: .data(Data(count: 10)), name: "a.log")
        await settle { gate.started.count == 1 }
        gate.fail("a.log")
        await settle { gate.started.count == 2 }
        #expect(gate.started.count == 2, "it tried again by itself")
        #expect(uploads.phase("a")?.isActive == true, "a blip inside the quiet bound never shows as a failure")
        time.advance(.seconds(3))
        gate.fail("a.log")
        await settle { gate.started.count == 3 }
        #expect(uploads.phase("a")?.isActive == true)
        gate.finish("a.log")
        await settle { uploads.phase("a")?.isDone == true }
        #expect(!uploads.blocksSend)
    }

    @Test func pastTheQuietBoundTheChipSaysItFailedWhileABackgroundTryLandsIt() async {
        let gate = Gate(), time = Time()
        let uploads = driven(gate.uploader, time)
        uploads.add(id: "a", payload: .data(Data(count: 100)), name: "a.log")
        await settle { gate.started.count == 1 }
        gate.fail("a.log")
        await settle { gate.started.count == 2 }
        time.advance(.seconds(11))
        gate.fail("a.log")
        await settle { gate.started.count == 3 }
        #expect(uploads.phase("a") == .failed(message: "The connection dropped."), "past the bound it says so")
        #expect(uploads.blocksSend)
        gate.report("a.log", 40, of: 100)
        await settle { false }
        #expect(uploads.phase("a") == .failed(message: "The connection dropped."),
                "a background try stays out of sight: the chip keeps its Retry, never a Cancel under the finger")
        gate.finish("a.log")
        await settle { uploads.phase("a")?.isDone == true }
        #expect(uploads.path("a") == "/mac/a.log")
    }

    @Test func pastGiveUpItStopsRetryingUntilTheTap() async {
        let gate = Gate(), time = Time()
        let uploads = driven(gate.uploader, time)
        uploads.add(id: "a", payload: .data(Data(count: 10)), name: "a.log")
        await settle { gate.started.count == 1 }
        gate.fail("a.log")
        await settle { gate.started.count == 2 }
        time.advance(.seconds(121))
        gate.fail("a.log")
        await settle { false }
        #expect(gate.started.count == 2, "no more tries by itself")
        #expect(uploads.phase("a") == .failed(message: "The connection dropped."))
        uploads.retry("a")
        await settle { gate.started.count == 3 }
        #expect(gate.started.count == 3, "Retry starts it again")
    }

    @Test func theBackoffDoublesWithJitterUpToItsLongest() {
        let policy = AttachmentUploads.RetryPolicy()
        #expect(policy.delay(attempt: 0, jitter: 0.5) == .milliseconds(500))
        #expect(policy.delay(attempt: 1, jitter: 0.5) == .seconds(1))
        #expect(policy.delay(attempt: 0, jitter: 0) == .milliseconds(375))
        #expect(policy.delay(attempt: 0, jitter: 1) == .milliseconds(625))
        #expect(policy.delay(attempt: 30, jitter: 0.5) == .seconds(8))
    }

    @Test func theMeterPostsOncePerPercentAndTheLastByte() {
        let posted = Posted()
        let meter = ProgressMeter { sent, _ in posted.add(sent) }
        let report = meter.report
        for sent in stride(from: 0, through: 1_000_000, by: 1_000) { report(sent, 1_000_000) }
        #expect(posted.values.count == 101, "0...100 percent, once each")
        #expect(posted.values.last == 1_000_000)
    }

    final class Posted: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Int] = []
        func add(_ value: Int) { lock.withLock { list.append(value) } }
        var values: [Int] { lock.withLock { list } }
    }
}

/// ``LinkUpload`` reports progress on its plain path as well as its resumable one: the composer's
/// ring for a small file, or for a Mac without `upload-resume`, moves with the bytes the link took.
@Suite struct LinkUploadProgressTests {
    final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Int] = []
        func add(_ value: Int) { lock.withLock { list.append(value) } }
        var values: [Int] { lock.withLock { list } }
    }

    @Test func thePlainUploadReportsEachChunkTheLinkTook() async throws {
        let link = LinkUploadTests.UploadLink()
        let size = LinkUpload.chunkBytes * 3 + 10
        let sent = Sent()
        let path = try await LinkUpload.upload(.data(Data(count: size)), name: "big.bin", cwd: nil, over: link,
                                               progress: { bytes, total in
                                                   #expect(total == size)
                                                   sent.add(bytes)
                                               })
        #expect(path.hasPrefix("/"))
        #expect(sent.values == [0, LinkUpload.chunkBytes, LinkUpload.chunkBytes * 2, LinkUpload.chunkBytes * 3, size])
    }

    @Test func theThrottledDemoLinkMovesTheRingAndRefusesAFailingName() async throws {
        let ok = Sent()
        let link = ThrottledUploadLink(bytesPerSecond: 64 << 20, failing: ["bad"], failFor: .zero)
        let path = try await LinkUpload.upload(.data(Data(count: 1 << 20)), name: "good.log", cwd: nil, over: link,
                                               progress: { bytes, _ in ok.add(bytes) })
        #expect(path.hasSuffix("/good.log"))
        #expect(ok.values.last == 1 << 20)
        await #expect(throws: LinkUpload.Failure.self) {
            _ = try await LinkUpload.upload(.data(Data(count: 1 << 20)), name: "bad.log", cwd: nil, over: link)
        }
        let again = try await LinkUpload.upload(.data(Data(count: 1 << 20)), name: "bad.log", cwd: nil, over: link)
        #expect(again.hasSuffix("/bad.log"), "its retry goes")
    }

    /// A UI test's hold (`CMUX_MOBILE_DEMO_UPLOAD_HOLD`): the upload stops halfway and stays
    /// there, so a test reads the composer while it surely still uploads, then lands on release.
    @Test func aHeldDemoUploadStopsHalfwayUntilReleased() async throws {
        let hold = DemoUploadHold()
        let sent = Sent()
        let link = ThrottledUploadLink(bytesPerSecond: 64 << 20, hold: hold)
        let size = LinkUpload.chunkBytes * 4
        let upload = Task {
            try await LinkUpload.upload(.data(Data(count: size)), name: "held.log", cwd: nil, over: link,
                                        progress: { bytes, _ in sent.add(bytes) })
        }
        for _ in 0..<200 where (sent.values.last ?? 0) < size / 2 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(sent.values.last == size / 2, "held halfway: \(sent.values)")
        hold.release()
        let path = try await upload.value
        #expect(path.hasSuffix("/held.log"))
        #expect(sent.values.last == size)
    }

    @Test func aHeldDemoUploadCanStillBeCancelled() async {
        let hold = DemoUploadHold()
        let link = ThrottledUploadLink(bytesPerSecond: 64 << 20, hold: hold)
        let upload = Task {
            try await LinkUpload.upload(.data(Data(count: LinkUpload.chunkBytes * 4)), name: "held.log", cwd: nil, over: link)
        }
        try? await Task.sleep(for: .milliseconds(200))
        upload.cancel()
        await #expect(throws: (any Error).self) { _ = try await upload.value }
        #expect(!hold.isReleased)
    }

    @Test func onlyTheEnvironmentAsksForTheHold() {
        #expect(DemoUploadHold.fromEnvironment([:]) == nil)
        #expect(DemoUploadHold.fromEnvironment(["CMUX_MOBILE_DEMO_UPLOAD_HOLD": "1"]) === DemoUploadHold.shared)
    }
}
