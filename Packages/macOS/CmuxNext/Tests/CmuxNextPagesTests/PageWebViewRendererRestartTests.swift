import AppKit
@testable import CmuxNextPages
import CmuxNextTestSupport
import Darwin
import Foundation
import Testing
import WebKit

/// Fleet, 2026-12-02 (macOS 27, SDK 27.2, AgentPaneDocumentCoverTests): app health's renderer restart called
/// WebKit's `_killWebContentProcess`, the call returned, and 30 s later the page's web content process still
/// ran with the same pid. No termination came, so the restart never reloaded the page it was to repair.
/// The restart must end the real process, and the page must load again.
@MainActor
@Suite(.closesItsWindows)
struct PageWebViewRendererRestartTests {
    private let root: URL
    private let descriptor = PageDescriptor(id: "test.renderer-restart", resource: "renderer-restart", namespaces: [])

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("page-renderer-restart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("<!doctype html><title>Page</title><p>page</p>".utf8).write(to: root.appendingPathComponent("index.html"))
    }

    private static func settle(_ bound: Duration, until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + bound
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }

    @Test(.timeLimit(.minutes(2)))
    func appHealthsRestartEndsTheRealWebContentProcessAndThePageLoadsAgain() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = NSApplication.shared
        let view = try #require(PageWebView(descriptor: descriptor, root: root, testRoot: true, routes: []))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        window.contentView = view
        window.orderFrontRegardless()
        defer { view.close(); window.close() }

        try await Self.settle(.seconds(30)) { view.loaded && PageTermination.webContentPid(of: view.webView) != 0 }
        let pid = PageTermination.webContentPid(of: view.webView)
        try #require(view.loaded && pid != 0, "the page never loaded in WebKit (loaded=\(view.loaded) pid=\(pid))")

        #expect(view.restartRenderer())
        try await Self.settle(.seconds(15)) { kill(pid, 0) != 0 }
        #expect(kill(pid, 0) != 0, "web content process \(pid) still runs 15 s after app health's restart (termination=\(String(describing: view.lastTermination)))")

        try await Self.settle(.seconds(30)) { view.loaded && PageTermination.webContentPid(of: view.webView) != pid }
        let now = PageTermination.webContentPid(of: view.webView)
        #expect(view.loaded && now != 0 && now != pid, "the page did not load again in a new process (loaded=\(view.loaded) pid \(pid) → \(now))")
        #expect(!view.holdsCrash, "app health's restart left the page held as a crash")
        #expect(!view.rendererRestartPending)
    }
}
