import CmuxNextActions
@testable import CmuxNextApps
import CmuxNextDesign
@testable import CmuxNextSettings
import CmuxNextSidebar
import Foundation
import Testing
@testable import CmuxNextApp

/// Each sidebar card changes the effective preference and clears its override on return to the default.
@MainActor @Suite(.serialized) struct SidebarPrototypeStoreCardsTests {
    static let cards: [(id: String, reads: @MainActor () -> Bool)] = [
        ("sidebar.workspacesAsTabs", { SidebarTunables.workspacesAsTabsOn }),
        ("sidebar.chromeGroups", { SidebarTunables.groupChromeShapeOn }),
        ("sidebar.sideBySide", { SidebarTunables.multiViewOn }),
    ]

    @Test func eachCardTurnsItsSidebarFeatureOnAndOff() async throws {
        let (settings, home) = try await AppStoreFeaturesTests.make()
        defer { try? FileManager.default.removeItem(at: home) }
        let bridge = SettingsAppFeatures(settings: { settings })
        let saved = DesignSettings.shared.sidebarSections
        defer { DesignSettings.shared.sidebarSections = saved }
        for card in Self.cards {
            let feature = try AppStoreFeaturesTests.feature(card.id)
            #expect(feature.category == .sidebar)
            let defaultOn = card.id == "sidebar.workspacesAsTabs"
            #expect(bridge.isAvailable(feature))
            #expect(bridge.isOn(feature) == defaultOn)
            try await bridge.set(feature, on: !defaultOn)
            #expect(settings.fileRoot.value(at: feature.path) == .bool(!defaultOn))
            DesignSettings.shared.sidebarSections = settings.snapshot.sidebarSections
            #expect(card.reads() == !defaultOn, "\(card.id) reaches the sidebar")
            try await bridge.set(feature, on: defaultOn)
            #expect(settings.fileRoot.value(at: feature.path) == nil)
            DesignSettings.shared.sidebarSections = settings.snapshot.sidebarSections
            #expect(card.reads() == defaultOn, "\(card.id) returns to its default")
        }
    }
}
