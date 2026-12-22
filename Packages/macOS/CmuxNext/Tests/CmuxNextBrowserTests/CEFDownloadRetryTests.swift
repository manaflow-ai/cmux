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

    @Test func interruptedDownloadKeepsItsPartialPathForChromiumRetry() async {
        let shim = Shim()
        let downloads = CEFDownloads(shim: { shim.value })
        downloads.directory = { FileManager.default.temporaryDirectory.appending(path: "cef-download-retry-\(UUID().uuidString)") }
        var delivered: [BrowserDownload] = []
        downloads.deliver = { _, item in delivered.append(item) }

        downloads.handle(.started(id: 7, browser: 3, url: "https://example.com/cmux.dmg",
                                 suggestedName: "cmux.dmg", totalBytes: 100))
        for _ in 0..<10 { await Task.yield() }
        #expect(delivered.count == 1)
        guard let item = delivered.first else { return }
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

    @Test func terminalInterruptionFinishesTheDownload() async {
        let shim = Shim()
        let downloads = CEFDownloads(shim: { shim.value })
        downloads.directory = { FileManager.default.temporaryDirectory.appending(path: "cef-download-terminal-\(UUID().uuidString)") }
        var delivered: [BrowserDownload] = []
        downloads.deliver = { _, item in delivered.append(item) }

        downloads.handle(.started(id: 8, browser: 3, url: "https://example.com/cmux.dmg",
                                 suggestedName: "cmux.dmg", totalBytes: 100))
        for _ in 0..<10 { await Task.yield() }
        guard let item = delivered.first else { return }

        // FILE_NO_SPACE is terminal. It must release the row and its partial
        // placement instead of waiting forever for a retry that cannot come.
        downloads.handle(.done(id: 8, end: .interrupted, reason: 3, path: shim.answers.last?.path ?? ""))
        #expect(item.status == .failed("interrupted (3)"))

        downloads.handle(.started(id: 8, browser: 3, url: "https://example.com/cmux.dmg",
                                 suggestedName: "cmux.dmg", totalBytes: 100))
        for _ in 0..<10 { await Task.yield() }
        #expect(delivered.count == 2)
        delivered.last?.complete(.cancelled)
    }
}
