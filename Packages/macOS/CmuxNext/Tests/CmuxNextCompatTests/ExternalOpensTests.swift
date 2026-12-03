#if canImport(AppKit)
import AppKit
@testable import CmuxNextCompat
import Testing

/// A test process never hands a URL or a file to another app: a `swift test` run of StarPromptOnceTests opened the
/// repository's page in the default browser (2026-12-02), and its window stayed on a CI Mac's screen. The test
/// called the star card's button with the center's default opener, ``NSWorkspace/openInBackground(_:completion:)``.
/// Every sanctioned open and reveal (NSWorkspace+Background.swift) now answers "not opened" in a test process.
struct ExternalOpensTests {
    /// `swift test` runs Swift Testing in `swiftpm-testing-helper`: this very process refuses.
    @Test func thisTestProcessRefusesEveryExternalOpen() {
        #expect(ExternalOpens.refusedHere)
    }

    @Test(arguments: ["swiftpm-testing-helper", "xctest"])
    func swiftTestRunnersAreTestProcesses(name: String) {
        #expect(ExternalOpens.refuses(processName: name, environment: [:]))
    }

    @Test func anXCTestHostIsATestProcess() {
        #expect(ExternalOpens.refuses(processName: "cmux", environment: ["XCTestConfigurationFilePath": "/tmp/run.xctestconfiguration"]))
        #expect(ExternalOpens.refuses(processName: "cmux", environment: ["XCTestSessionIdentifier": "1"]))
    }

    @Test func theAppStillOpens() {
        #expect(!ExternalOpens.refuses(processName: "cmux", environment: ["HOME": "/Users/someone"]))
    }

    /// A refused open still answers its caller, on the main actor, with false (as an open no app takes).
    @MainActor @Test func aRefusedOpenAnswersNotOpened() async throws {
        // Never reach LaunchServices from here: without the gate this would open a browser window.
        try #require(ExternalOpens.refusedHere)
        let url = try #require(URL(string: "https://example.invalid/cmux-test"))
        let opened = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            NSWorkspace.shared.openInBackground(url) { done.resume(returning: $0) }
        }
        #expect(!opened)
        #expect(!NSWorkspace.shared.openInForeground(url))
    }
}
#endif
