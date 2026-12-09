import AppKit
@testable import CmuxNextAgentPane
import CmuxNextDesign
import Foundation
import Testing

/// Verifies `AgentPaneView` defers `applyZoom()` while under a hidden ancestor and flushes the
/// pending zoom immediately when reparented into a visible superview (`viewDidMoveToSuperview`).
@MainActor @Suite(.serialized) struct AgentPaneHiddenDeferralTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @Test func hiddenAncestorDefersZoomAndReparentToVisibleSuperviewFlushes() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "agent-hidden-defer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "index.html")
        try Data("<!doctype html><title>Agent</title>".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: dir) }

        let design = DesignSettings.shared
        let savedScale = design.uiScale
        defer { design.uiScale = savedScale }
        design.uiScale = 1.0

        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file), pageHost: false))
        defer { view.close() }
        #expect(abs(Double(view.webView.pageZoom) - 1.0) < 1e-6)

        // Place under a hidden ancestor: uiScale changes defer zoom push.
        let hiddenParent = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        hiddenParent.isHidden = true
        hiddenParent.addSubview(view)
        #expect(view.isHiddenOrHasHiddenAncestor)

        design.uiScale = 1.5
        for _ in 0..<20 { await Task.yield() }
        #expect(abs(Double(view.webView.pageZoom) - 1.0) < 1e-6, "hidden AgentPaneView defers applyZoom")

        // Reparent into a visible superview: viewDidMoveToSuperview flushes deferred zoom immediately.
        let visibleParent = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        visibleParent.addSubview(view)
        #expect(!view.isHiddenOrHasHiddenAncestor)
        #expect(abs(Double(view.webView.pageZoom) - 1.5) < 1e-6, "reparent to visible superview flushes deferred zoom")
    }
}
