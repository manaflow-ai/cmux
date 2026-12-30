import AppKit
@testable import CmuxNextApps
import Testing

/// ``AppSceneIconNSView`` shares one system-symbol lookup across `configure` and `paint` and keeps
/// its rendered symbol/template caches across steady-state scene diffs.
@MainActor @Suite struct AppSceneIconCacheTests {
    @Test func singleLookupOnFirstRenderAndZeroOnSteadyStateSceneDiff() {
        let view = AppSceneIconNSView(id: "icon-1", node: AppSceneNode(type: .icon))
        var symbolLookups: [String] = []
        var templateLookups = 0
        let base = NSImage(size: NSSize(width: 14, height: 14))
        view.resolveSystemSymbol = { name in
            symbolLookups.append(name)
            return base
        }
        view.resolveTemplateIcon = { _, _ in
            templateLookups += 1
            return NSImage(size: NSSize(width: 14, height: 14))
        }

        let hierarchical = AppSceneNode(type: .icon, props: [
            "symbol": .string("cloud.fill"),
            "symbolRendering": .string("hierarchical"),
            "size": .number(16),
        ])

        view.configure(hierarchical)
        view.paint()
        #expect(symbolLookups == ["cloud.fill"])
        #expect(templateLookups == 0)

        // Repeat scene diff with identical props must not re-query CoreUI.
        view.configure(hierarchical)
        view.paint()
        #expect(symbolLookups == ["cloud.fill"])
        #expect(templateLookups == 0)

        // Switching to a new symbol resolves once.
        let sun = AppSceneNode(type: .icon, props: [
            "symbol": .string("sun.max.fill"),
            "symbolRendering": .string("multicolor"),
            "size": .number(16),
        ])
        view.configure(sun)
        view.paint()
        #expect(symbolLookups == ["cloud.fill", "sun.max.fill"])
    }

    @Test func cachesTemplateIconAcrossRepeatDiffsAndClearsWhenSwitchingModes() {
        let view = AppSceneIconNSView(id: "icon-2", node: AppSceneNode(type: .icon))
        var templateCalls: [(String, CGFloat)] = []
        var symbolLookups = 0
        view.resolveTemplateIcon = { symbol, side in
            templateCalls.append((symbol, side))
            return NSImage(size: NSSize(width: side, height: side))
        }
        view.resolveSystemSymbol = { _ in
            symbolLookups += 1
            return NSImage(size: NSSize(width: 16, height: 16))
        }

        let plain = AppSceneNode(type: .icon, props: ["symbol": .string("star"), "size": .number(14)])
        view.configure(plain)
        view.paint()
        view.configure(plain)
        view.paint()
        #expect(templateCalls.count == 1)
        #expect(templateCalls.first?.0 == "star")
        #expect(templateCalls.first?.1 == 14)

        // Switching to hierarchical and back rebuilds the template cleanly.
        let colored = AppSceneNode(type: .icon, props: [
            "symbol": .string("star"),
            "symbolRendering": .string("hierarchical"),
            "size": .number(14),
        ])
        view.configure(colored)
        view.paint()
        #expect(symbolLookups == 1)

        view.configure(plain)
        view.paint()
        #expect(templateCalls.count == 2)
    }

    @Test func doesNotPermanentlyCacheMissingSystemSymbols() {
        let view = AppSceneIconNSView(id: "icon-3", node: AppSceneNode(type: .icon))
        var available = false
        var symbolLookups = 0
        var templateLookups = 0
        view.resolveSystemSymbol = { _ in
            symbolLookups += 1
            return available ? NSImage(size: NSSize(width: 16, height: 16)) : nil
        }
        view.resolveTemplateIcon = { _, _ in
            templateLookups += 1
            return NSImage(size: NSSize(width: 16, height: 16))
        }

        let node = AppSceneNode(type: .icon, props: [
            "symbol": .string("custom.missing"),
            "symbolRendering": .string("hierarchical"),
            "size": .number(16),
        ])
        view.configure(node)
        view.paint()
        #expect(symbolLookups == 1)
        #expect(templateLookups == 1)

        available = true
        view.configure(node)
        view.paint()
        #expect(symbolLookups == 2)
        #expect(templateLookups == 1)
    }
}
