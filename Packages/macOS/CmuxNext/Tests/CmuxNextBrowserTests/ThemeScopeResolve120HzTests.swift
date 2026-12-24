import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

@MainActor
@Suite(.serialized, .closesItsWindows) struct ThemeScopeResolve120HzTests {
    private static func percentiles(_ samplesNs: [Double]) -> (p50: Double, p95: Double, p99: Double, max: Double) {
        let sorted = samplesNs.sorted()
        func at(_ p: Double) -> Double {
            let idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * p))
            return sorted[idx] / 1_000_000.0
        }
        return (at(0.50), at(0.95), at(0.99), (sorted.last ?? 0) / 1_000_000.0)
    }

    private static func makeDeepHierarchy(depth: Int) -> (window: NSWindow, root: NSView, leaf: NSView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        window.contentView = root
        var current = root
        for _ in 0..<depth {
            let child = NSView(frame: current.bounds)
            current.addSubview(child)
            current = child
        }
        return (window, root, current)
    }

    @Test func resolvePreservesNearestViewAndWindowScopePrecedence() {
        let (window, root, leaf) = Self.makeDeepHierarchy(depth: 6)
        defer { window.closeAfterTest() }
        #expect(leaf.themeScope === ThemeScope.app)

        let windowScope = ThemeScope(level: .room, parent: .app)
        ThemeScopeRegistry.setScope(windowScope, of: window)
        defer { ThemeScopeRegistry.setScope(nil, of: window) }
        #expect(leaf.themeScope === windowScope)

        let workspaceScope = ThemeScope(level: .workspace, parent: windowScope)
        ThemeScopeRegistry.setScope(workspaceScope, of: root)
        defer { ThemeScopeRegistry.setScope(nil, of: root) }
        #expect(leaf.themeScope === workspaceScope)

        ThemeScopeRegistry.setScope(nil, of: root)
        #expect(leaf.themeScope === windowScope)
    }

    @Test func themeScopeResolutionStaysWellWithin120HzBudget() {
        let (window, root, leaf) = Self.makeDeepHierarchy(depth: 12)
        defer { window.closeAfterTest() }
        _ = window
        let clock = ContinuousClock()

        var emptySamples: [Double] = []
        emptySamples.reserveCapacity(60)
        for _ in 0..<60 {
            let d = clock.measure {
                for _ in 0..<400 { _ = leaf.themeScope }
            }
            emptySamples.append(Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9)
        }
        let e = Self.percentiles(emptySamples)

        let scope = ThemeScope(level: .workspace, parent: .app)
        ThemeScopeRegistry.setScope(scope, of: root)
        defer { ThemeScopeRegistry.setScope(nil, of: root) }
        var rootedSamples: [Double] = []
        rootedSamples.reserveCapacity(60)
        for _ in 0..<60 {
            let d = clock.measure {
                for _ in 0..<400 { _ = leaf.themeScope }
            }
            rootedSamples.append(Double(d.components.seconds) * 1e9 + Double(d.components.attoseconds) / 1e9)
        }
        let r = Self.percentiles(rootedSamples)

        print(String(format: "AFTER theme_scope_resolve_400_leaves_empty: p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", e.p50, e.p95, e.p99, e.max))
        print(String(format: "AFTER theme_scope_resolve_400_leaves_rooted: p50=%.4f p95=%.4f p99=%.4f max=%.4f ms", r.p50, r.p95, r.p99, r.max))

        #expect(e.p95 < 0.25, "empty themeScope resolve 400 leaves p95=\(e.p95) ms")
        #expect(r.p95 < 0.25, "rooted themeScope resolve 400 leaves p95=\(r.p95) ms")
    }
}
