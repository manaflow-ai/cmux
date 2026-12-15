import AppKit
@testable import CmuxNextAgentPane
import CmuxNextCompat
@testable import CmuxNextPages
import Foundation
import Testing

/// An observer that keeps its observation loop in a stored `Task` holds ONE loop: installing it again ends the loop
/// it replaces, and the owner's release ends the last. A page's status-look observer (`PageWebView.observeStatusLook`)
/// and an agent chat's zoom and motion observers assigned a new `Task` over the stored one without cancelling it: the
/// old loop kept its tracking until the next change found its owner gone. Each ran once per owner, so nothing grew, but
/// a second caller would have left one more loop per call, each re-reading on every change for the owner's life.
///
/// The count is ``CancellableTracking/Count``: registrations alive that this task's loops armed (each loop holds one).
/// Fifty installs of each observer leave the count where the first install left it.
@MainActor @Suite(.serialized, .closesItsWindows)
struct StoredObservationTaskTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static let installs = 50

    @Test func anObserverInstalledAgainKeepsOneLoop() async throws {
        let count = CancellableTracking.Count()
        // The counter is task-local: the loops are armed by the tasks this task starts.
        try await CancellableTracking.Count.$current.withValue(count) { try await Self.install(counting: count) }
    }

    private static func install(counting count: CancellableTracking.Count) async throws {
        _ = NSApplication.shared
        func settle() async { for _ in 0..<64 { await Task.yield() } }
        let directory = FileManager.default.temporaryDirectory.appending(path: "stored-task-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "index.html")
        try Data("<html><body>Agent</body></html>".utf8).write(to: file)
        let page = try #require(PageWebView(descriptor: .files, routes: []))
        let chat = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file)))
        defer { chat.close() }
        /// One install of each observer, then the main actor's turns until the replaced loops ended.
        func installAll(_ index: Int) async {
            page.observeStatusLook()
            page.followsChatZoom = index.isMultiple(of: 2) // each change installs the page's scale observer again
            chat.observeMotion()
            chat.observeUIScale()
            await settle()
        }
        // The first installs also arm what a page arms once while it loads.
        for index in 0..<3 { await installAll(index) }
        let armed = count.live
        var most = armed
        for index in 3..<installs + 3 {
            await installAll(index)
            most = max(most, count.live)
        }
        print("stored tasks: \(installs) installs of 4 observers; registrations \(armed) after the first installs, at most \(most), \(count.live) at the end")
        #expect(armed > 0, "the observers' loops are counted")
        // A page still loading may arm one or two of its own; a loop left per install is 50 and more.
        #expect(most <= armed + 3, "an install left the loop it replaced running: \(armed) registrations grew to \(most)")
    }
}
