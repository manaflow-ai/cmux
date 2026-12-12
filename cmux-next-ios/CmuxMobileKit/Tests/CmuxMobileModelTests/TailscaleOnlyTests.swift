import Foundation
import Testing
@testable import CmuxMobileModel

/// Settings → Transport → Tailscale only (PROTOCOL.md "Tailscale-only links"): the choice
/// and its fallback switch. What the link says when Tailscale can't carry the dial is
/// CmuxMobileLiveTests' TailscaleOnlyCopyTests.
@Suite struct TailscaleOnlyTests {
    func defaults() -> UserDefaults {
        let name = "tailscale-only-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @MainActor @Test func theChoiceAndItsFallbackPersistAndDefaultOff() {
        let store = defaults()
        let settings = SettingsStore(defaults: store)
        #expect(settings.transport == .wireguard)
        #expect(settings.tailscaleFallback == false)
        settings.transport = .tailscale
        settings.tailscaleFallback = true
        let again = SettingsStore(defaults: store)
        #expect(again.transport == .tailscale)
        #expect(again.tailscaleFallback)
        // The dial reads the fallback through this key (`TailscaleOnly.fallbackKey`).
        #expect(store.bool(forKey: "cmuxMobile.settings.tailscaleFallback"))
    }

    @Test func thePickerNamesItAndTheDeveloperRelayDoesNotApply() {
        #expect(TransportKind.allCases == [.wireguard, .webrtc, .tailscale])
        #expect(TransportKind.tailscale.pickerTitle == "Tailscale only")
        #expect(TransportKind.tailscale.pickerDetail != nil)
        #expect(TransportKind.wireguard.pickerDetail == nil)
        #expect(TransportKind.tailscale.settingsValue(blockUDP: true, relayOnly: true) == "Tailscale only")
    }
}
