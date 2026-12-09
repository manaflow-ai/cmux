import AppKit
import CmuxNextDesign
@testable import CmuxNextPages
import Foundation
import Testing

/// Verifies `PageWebView` defers `applyUIScale()` while under a hidden ancestor and flushes the
/// pending zoom immediately when reparented into a visible superview (`viewDidMoveToSuperview`).
@MainActor @Suite(.serialized) struct PageWebViewHiddenDeferralTests {
    @Test func hiddenAncestorDefersUIScaleAndReparentToVisibleSuperviewFlushes() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "page-hidden-defer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("<!doctype html><title>Page</title>".utf8).write(to: root.appending(path: "index.html"))
        defer { try? FileManager.default.removeItem(at: root) }

        let design = DesignSettings.shared
        let savedScale = design.uiScale
        defer { design.uiScale = savedScale }
        design.uiScale = 1.0

        let descriptor = PageDescriptor(id: "test.hidden-defer", resource: "hidden-defer", namespaces: [])
        let page = try #require(PageWebView(descriptor: descriptor, root: root, routes: [], chromium: nil))
        defer { page.close() }
        // Let the initial unprimed ObservationStream settle while the view is still visible.
        for _ in 0..<5 { await Task.yield() }
        let beforeZoom = Double(page.webKitView.pageZoom)

        // Place under a hidden ancestor: uiScale changes must defer instead of touching WKWebView.
        let hiddenParent = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        hiddenParent.isHidden = true
        hiddenParent.addSubview(page)
        #expect(page.isHiddenOrHasHiddenAncestor)

        let targetScale: CGFloat = abs(beforeZoom - 1.5) < 0.01 ? 1.25 : 1.5
        design.uiScale = targetScale
        for _ in 0..<20 { await Task.yield() }
        #expect(abs(Double(page.webKitView.pageZoom) - beforeZoom) < 1e-6, "hidden PageWebView defers applyUIScale")

        // Reparent into a visible superview: pin uiScale synchronously right before reparent so no
        // concurrent suite can interleave before viewDidMoveToSuperview flushes the deferred zoom.
        design.uiScale = targetScale
        let visibleParent = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        visibleParent.addSubview(page)
        #expect(!page.isHiddenOrHasHiddenAncestor)
        #expect(abs(Double(page.webKitView.pageZoom) - Double(targetScale)) < 1e-6, "reparent to visible superview flushes deferred zoom")
    }
}
