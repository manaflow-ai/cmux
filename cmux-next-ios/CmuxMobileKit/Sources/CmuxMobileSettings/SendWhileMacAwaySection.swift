#if os(iOS)
import CmuxMobileModel
import SwiftUI

/// Settings > Composer > Send While Mac Is Away (off by default until tried on a real phone):
/// a chat message sent while the Mac can't be reached waits on cmux's server, sealed to the Mac
/// so the server can't read it, and is delivered once the Mac is back
/// (`cmux-next-ios/verify/send-via-server.md`).
struct SendWhileMacAwaySection: View {
    let settings: SettingsStore

    var body: some View {
        @Bindable var settings = settings
        Section {
            Toggle(isOn: $settings.sendWhileMacAway) {
                SettingsLabel("Send While Mac Is Away", symbol: "tray.and.arrow.up")
            }
            .accessibilityIdentifier("settings.composer.sendWhileMacAway")
        } footer: {
            Text("When your Mac can't be reached, messages you send wait on cmux's server, encrypted so only your Mac can read them, and are delivered when your Mac is back. They're deleted from the server once delivered, or after 24 hours.")
        }
    }
}
#endif
