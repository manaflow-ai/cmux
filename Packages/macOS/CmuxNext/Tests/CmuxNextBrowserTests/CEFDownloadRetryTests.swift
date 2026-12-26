import Foundation
@testable import CmuxNextBrowser
import Testing

/// A transient Chromium interruption must keep the partial file and the
/// BrowserDownload row. Chromium re-issues OnBeforeDownload with the same
/// request-context/id and continues into that path.
@MainActor @Suite(.serialized) struct CEFDownloadRetryTests {
    final class Shim {
        var answers: [(id: Int32, path: String)] = []
        lazy var value = CEFDownloadShim(start: { _, _ in true },
                                         answer: { [unowned self] id, path in answers.append((id, path)) },
                                         control: { _, _ in })
    }

    /// Waits for what the download does, not for a number of main-actor turns: its name is looked up off the main
    /// thread, and on a busy Mac that lookup outlasts any count of yields.
    private static func until(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "\(what) never happened")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func interruptedDownloadKeepsItsPartialPathForChromiumRetry() async throws {
        let shim = Shim()
        let downloads = CEFDownloads(shim: { shim.value })
        downloads.directory = { FileManager.default.temporaryDirectory.appending(path: "cef-download-retry-\(UUID().uuidString)") }
        var delivered: [BrowserDownload] = []
        downloads.deliver = { _, item in delivered.append(item) }

        downloads.handle(.started(id: 7, browser: 3, url: "https://example.com/cmux.dmg",
                                 suggestedName: "cmux.dmg", totalBytes: 100))
        try await Self.until("the download's delivery") { !delivered.isEmpty }
        #expect(delivered.count == 1)
        let item = try #require(delivered.first)
        let partialPath = shim.answers.last?.path
        #expect(partialPath?.isEmpty == false)

        downloads.handle(.progress(id: 7, receivedBytes: 42, totalBytes: 100, bytesPerSecond: 1, paused: false))
        downloads.handle(.done(id: 7, end: .interrupted, reason: 21, path: partialPath ?? ""))
        #expect(item.status == .inProgress)
        #expect(item.receivedBytes == 42)
        #expect(delivered.count == 1)

        downloads.handle(.started(id: 7, browser: 3, url: "https://example.com/cmux.dmg",
                                 suggestedName: "cmux.dmg", totalBytes: 100))
        #expect(delivered.count == 1)
        #expect(shim.answers.last?.path == partialPath)
        item.complete(.cancelled)
    }

    @Test func terminalInterruptionFinishesTheDownload() async throws {
        let shim = Shim()
        let downloads = CEFDownloads(shim: { shim.value })
        downloads.directory = { FileManager.default.temporaryDirectory.appending(path: "cef-download-terminal-\(UUID().uuidString)") }
        var delivered: [BrowserDownload] = []
        downloads.deliver = { _, item in delivered.append(item) }

        downloads.handle(.started(id: 8, browser: 3, url: "https://example.com/cmux.dmg",
                                 suggestedName: "cmux.dmg", totalBytes: 100))
        try await Self.until("the download's delivery") { !delivered.isEmpty }
        let item = try #require(delivered.first)

        // FILE_NO_SPACE is terminal. It must release the row and its partial
        // placement instead of waiting forever for a retry that cannot come.
        downloads.handle(.done(id: 8, end: .interrupted, reason: 3, path: shim.answers.last?.path ?? ""))
        #expect(item.status == .failed("interrupted (3)"))

        downloads.handle(.started(id: 8, browser: 3, url: "https://example.com/cmux.dmg",
                                 suggestedName: "cmux.dmg", totalBytes: 100))
        try await Self.until("the second download's delivery") { delivered.count > 1 }
        #expect(delivered.count == 2)
        delivered.last?.complete(.cancelled)
    }
}
