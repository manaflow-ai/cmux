#if os(iOS)
import CmuxMobileArtifacts
import Foundation
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// The narrow-grid bug through the real screen (`TerminalViewController`) and its output pump:
/// the Mac's screen arrives before the page has its first size. The screen holds it until the
/// surface has the page's size, then feeds it with the row shift worked out at that grid, so
/// Claude Code's view fills the page's width and sits where the Mac drew it.
/// (`TerminalSurfaceFirstSizeTests` checks the surface on its own.)
@MainActor
@Suite(.serialized) struct TerminalScreenFirstSizeTests {
    /// A Mac terminal at a known grid that writes what the test says, when it says.
    @MainActor
    final class MacSession: TerminalSession {
        let programName = "claude"
        var isAlternateScreen = false
        let remoteColumns: Int?
        let remoteRows: Int?
        private(set) var handler: (@MainActor (TerminalSessionEvent) -> Void)?
        private(set) var pauses: [Bool] = []
        init(columns: Int, rows: Int) {
            remoteColumns = columns
            remoteRows = rows
        }
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) { self.handler = handler }
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) {}
        func stop() {}
        func setOutputPaused(_ paused: Bool) { pauses.append(paused) }
        func write(_ data: Data) { handler?(.output(data)) }
    }

    static func waitUntil(_ seconds: Double, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10)) // test: polls the screen until a deadline
        }
    }

    /// Claude Code's idle view on the Mac's alternate screen, drawn with absolute rows as it
    /// draws it: the transcript, a rule, the prompt, a rule, the mode line.
    static func agentScreen(columns: Int, rows: Int) -> String {
        let rule = String(repeating: "─", count: columns)
        var text = "\u{1B}[?1049h\u{1B}[H\u{1B}[2J"
        text += "\u{1B}[1;1H  The terminal renders on the phone with Ghostty."
        text += "\u{1B}[\(rows - 5);1H" + rule
        text += "\u{1B}[\(rows - 4);1H❯ "
        text += "\u{1B}[\(rows - 3);1H" + rule
        text += "\u{1B}[\(rows - 2);1H  ⏵⏵ bypass permissions on (shift+tab to cycle)"
        text += "\u{1B}[\(rows - 4);3H"
        return text
    }

    /// The screen made, its session started, and the Mac's screen written while the page has no
    /// size yet (the attach answered before the tab's first layout); then the page is laid out.
    @Test func theMacsScreenBeforeTheFirstLayoutFillsThePage() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 956))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        // The page's grid: a screen laid out at the window's width.
        let probeSession = MacSession(columns: 1, rows: 1)
        let probe = TerminalViewController(model: TerminalModel(session: probeSession, artifactSource: MockArtifactSource(), title: "probe"))
        root.addChild(probe)
        probe.view.frame = window.bounds
        root.view.addSubview(probe.view)
        probe.didMove(toParent: root)
        try await Self.waitUntil(5) { probeSession.handler != nil }
        let columns = probe.hostLayout.phoneColumns
        probe.view.removeFromSuperview()
        probe.removeFromParent()
        try #require(columns > 40)

        let rows = 40
        let session = MacSession(columns: columns, rows: rows)
        let screen = TerminalViewController(model: TerminalModel(session: session, artifactSource: MockArtifactSource(), title: "claude"))
        root.addChild(screen)
        root.view.addSubview(screen.view)
        screen.didMove(toParent: root)
        // In the window at no size: the surface exists, Ghostty has no size from it yet.
        screen.view.frame = .zero
        try await Self.waitUntil(2) { screen.surface.surface != nil }
        try #require(screen.surface.surface != nil, "libghostty created no surface")
        #expect(!screen.surface.hasSize)
        // The Mac's screen arrives through the session the screen started, or the one it starts.
        if session.handler == nil {
            screen.view.frame = CGRect(x: 0, y: 0, width: 440, height: 1)
            screen.view.layoutIfNeeded()
        }
        try await Self.waitUntil(5) { session.handler != nil }
        try #require(session.handler != nil, "the screen never started its session")
        session.isAlternateScreen = true
        session.write(Data(Self.agentScreen(columns: columns, rows: rows).utf8))
        try await Task.sleep(for: .milliseconds(100))
        // The page's layout.
        screen.view.frame = window.bounds
        screen.view.layoutIfNeeded()
        try await Self.waitUntil(5) { screen.surface.debugActiveRows().contains { $0.contains("bypass permissions") } }
        let rules = screen.surface.debugActiveRows().map { $0.filter { $0 == "─" }.count }.filter { $0 > 0 }
        let text = screen.surface.debugActiveRows()
        #expect(screen.surface.terminalGrid.columns >= columns, "the terminal parses at \(screen.surface.terminalGrid.columns) columns, the Mac's grid is \(columns)")
        #expect(rules == [columns, columns], "the agent's two rules, \(columns) columns each, are \(rules): \(text.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.prefix(10))")
        #expect(text.contains { $0.contains("bypass permissions on (shift+tab to cycle)") }, "the mode line wrapped: \(text.filter { !$0.isEmpty }.prefix(10))")
        // Backpressure: the screen never asked the Mac to go on while it held output it could not feed.
        #expect(!session.pauses.contains(false) || session.pauses.first == true, "pauses: \(session.pauses)")
        screen.view.removeFromSuperview()
        screen.removeFromParent()
    }
}
#endif
