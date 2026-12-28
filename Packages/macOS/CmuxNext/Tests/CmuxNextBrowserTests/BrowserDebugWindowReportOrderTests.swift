@testable import CmuxNextBrowser
import Foundation
import Testing

@MainActor
struct BrowserDebugWindowReportOrderTests {
    @Test func reportWritesFinishInCaptureOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-debug-report-order-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "report.json")

        let first = Data(String(repeating: "a", count: 64 * 1024).utf8)
        let second = Data(#"{"loading":true,"seq":2}"#.utf8)
        let final = Data(#"{"loading":false,"seq":3}"#.utf8)

        var chain: Task<Void, Never>?
        chain = BrowserDebugWindow.enqueueReportWrite(first, to: file, after: chain)
        chain = BrowserDebugWindow.enqueueReportWrite(second, to: file, after: chain)
        chain = BrowserDebugWindow.enqueueReportWrite(final, to: file, after: chain)
        await chain?.value

        let written = try Data(contentsOf: file)
        #expect(written == final)
    }
}
