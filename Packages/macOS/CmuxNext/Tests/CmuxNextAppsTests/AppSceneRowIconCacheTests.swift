import AppKit
@testable import CmuxNextApps
import Testing

/// Caches leading icon and trailing accessory ``NSImage`` lookups on ``AppSceneRowNSView``.
@MainActor @Suite struct AppSceneRowIconCacheTests {
    @Test func appSceneRowCachesIconAndAccessoryAcrossRepeatConfigure() {
        let initial = AppSceneNode(type: .row, props: [
            "title": .string("Inbox"),
            "symbol": .string("tray"),
            "accessory": .string("chevron.right"),
        ])
        let row = AppSceneRowNSView(id: "row-1", node: initial)
        var lookups: [String] = []
        row.resolveIcon = { symbol, _ in
            lookups.append(symbol)
            return NSImage(size: NSSize(width: 14, height: 14))
        }

        row.configure(initial)
        #expect(lookups == ["tray", "chevron.right"])

        // Unchanged symbols across title/unread updates hit cache.
        let updatedTitle = AppSceneNode(type: .row, props: [
            "title": .string("Inbox (2)"),
            "unread": .bool(true),
            "symbol": .string("tray"),
            "accessory": .string("chevron.right"),
        ])
        row.configure(updatedTitle)
        #expect(lookups == ["tray", "chevron.right"])

        // Changing symbol invalidates only the changed slot.
        let updatedSymbol = AppSceneNode(type: .row, props: [
            "title": .string("Inbox (2)"),
            "symbol": .string("star"),
            "accessory": .string("chevron.right"),
        ])
        row.configure(updatedSymbol)
        #expect(lookups == ["tray", "chevron.right", "star"])

        // Clearing accessory drops its image; restoring resolves it again.
        let noAccessory = AppSceneNode(type: .row, props: [
            "title": .string("Inbox (2)"),
            "symbol": .string("star"),
        ])
        row.configure(noAccessory)
        #expect(row.accessory.image == nil)
        row.configure(updatedSymbol)
        #expect(lookups == ["tray", "chevron.right", "star", "chevron.right"])
    }
}
