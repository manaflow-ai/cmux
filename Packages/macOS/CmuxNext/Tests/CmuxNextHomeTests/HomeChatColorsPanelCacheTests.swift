import AppKit
import CmuxNextDesign
@testable import CmuxNextHome
import CmuxNextHomeModel
import CmuxNextTestSupport
import Foundation
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct HomeChatColorsPanelCacheTests {
    @Test func reusesHostViewForSameConversationAndInvalidatesOnConversationScaleOrDrift() throws {
        _ = NSApplication.shared
        let defaults = try #require(UserDefaults(testSuiteName: "HomeChatColorsPanelCacheTests.\(UUID().uuidString)"))
        let store = HomeChatColorStore(defaults: defaults)
        let panel = HomeChatColorsPanel(store: store, design: DesignSettings())
        defer {
            panel.window?.orderOut(nil)
            panel.window?.close()
        }

        panel.show(conversation: "chat-a", name: "Ada", over: nil)
        let window = try #require(panel.window)
        let firstHost = try #require(window.contentView)
        #expect(panel.hostBuildCount == 1)
        #expect(window.title.contains("Ada"))

        // Re-showing for the same conversation reuses the existing host view and still updates title.
        panel.show(conversation: "chat-a", name: "Ada", over: nil)
        #expect(panel.hostBuildCount == 1)
        #expect(window.contentView === firstHost)

        panel.show(conversation: "chat-a", name: "Ada Lovelace", over: nil)
        #expect(panel.hostBuildCount == 1)
        #expect(window.contentView === firstHost)
        #expect(window.title.contains("Ada Lovelace"))

        // Switching to a different conversation rebuilds the host view.
        panel.show(conversation: "chat-b", name: "Grace", over: nil)
        let secondHost = try #require(window.contentView)
        #expect(panel.hostBuildCount == 2)
        #expect(secondHost !== firstHost)

        // Changing chrome font size invalidates Typography.userScale and rebuilds.
        let design = DesignSettings.shared
        let previous = design.overrides[.chromeFontSize]
        defer { design.setOverride(.chromeFontSize, previous) }
        design.setOverride(.chromeFontSize, (previous ?? Metrics.tokens.bodySize) + 2)
        panel.show(conversation: "chat-b", name: "Grace", over: nil)
        #expect(panel.hostBuildCount == 3)

        // External contentView drift invalidates and rebuilds.
        window.contentView = NSView()
        panel.show(conversation: "chat-b", name: "Grace", over: nil)
        #expect(panel.hostBuildCount == 4)
    }
}
