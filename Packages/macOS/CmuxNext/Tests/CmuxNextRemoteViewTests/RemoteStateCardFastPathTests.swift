import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor
@Suite struct RemoteStateCardFastPathTests {
    @Test func stateCardSkipsSubviewRebuildAcrossIdenticalConfigureCalls() throws {
        _ = NSApplication.shared
        let card = RemoteStateCard(frame: NSRect(x: 0, y: 0, width: 420, height: 220))
        card.appearance = NSAppearance(named: .aqua)
        card.layout()
        #expect(card.subviews.first?.frame == card.bounds)

        var colors = RemotePaneColors()
        colors.textPrimary = .black
        colors.textSecondary = .darkGray
        colors.attention = .systemOrange
        colors.selectionFill = .systemBlue
        colors.hoverFill = .lightGray

        card.configure(overlay: .connecting, host: "mac-studio", colors: colors)
        let firstKey = try #require(card.appliedRenderKey)
        let firstIcon = try #require(card.content.first)

        // Identical configure retains the exact same subview instances (no spinner restart/teardown).
        card.configure(overlay: .connecting, host: "mac-studio", colors: colors)
        #expect(card.appliedRenderKey == firstKey)
        #expect(card.content.first === firstIcon)

        // Overlay change rebuilds subviews and updates appliedRenderKey.
        card.configure(overlay: .waitingForConsent, host: "mac-studio", colors: colors)
        #expect(card.appliedRenderKey != firstKey)
        #expect(card.content.first !== firstIcon)

        // Color change rebuilds with updated palette.
        let consentKey = card.appliedRenderKey
        let consentIcon = card.content.first
        colors.textPrimary = .white
        card.configure(overlay: .waitingForConsent, host: "mac-studio", colors: colors)
        #expect(card.appliedRenderKey != consentKey)
        #expect(card.content.first !== consentIcon)
    }
}
