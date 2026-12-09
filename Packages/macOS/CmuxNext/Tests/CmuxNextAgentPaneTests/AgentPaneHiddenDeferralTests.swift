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
        // Let the initial unprimed ObservationStream settle while the view is still visible.
        for _ in 0..<5 { await Task.yield() }
        let beforeZoom = Double(view.webView.pageZoom)

        // Place under a hidden ancestor: uiScale changes defer zoom push.
        let hiddenParent = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        hiddenParent.isHidden = true
        hiddenParent.addSubview(view)
        #expect(view.isHiddenOrHasHiddenAncestor)

        let targetScale: CGFloat = abs(beforeZoom - 1.5) < 0.01 ? 1.25 : 1.5
        design.uiScale = targetScale
        for _ in 0..<20 { await Task.yield() }
        #expect(abs(Double(view.webView.pageZoom) - beforeZoom) < 1e-6, "hidden AgentPaneView defers applyZoom")

        // Reparent into a visible superview: pin uiScale synchronously right before reparent so no
        // concurrent suite can interleave before viewDidMoveToSuperview flushes the deferred zoom.
        design.uiScale = targetScale
        let visibleParent = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        visibleParent.addSubview(view)
        #expect(!view.isHiddenOrHasHiddenAncestor)
        #expect(abs(Double(view.webView.pageZoom) - Double(targetScale)) < 1e-6, "reparent to visible superview flushes deferred zoom")
    }
}
