import Foundation
import Testing
@testable import CmuxMobileModel

/// Settings' choice names (Appearance's cards and row, Composer's follow-up, Ultra mode, the
/// transports, the notification permission) come from the Model catalog. They were String
/// literals: a German phone showed "Light", "Dark", "Queue", "Always" and "Not set".
@Suite struct SettingTitleTests {
    @Test func englishIsUnchanged() {
        #expect(AppearanceMode.allCases.map(\.title) == ["Light", "Dark", "System"])
        #expect(FollowUpBehavior.allCases.map(\.title) == ["Queue", "Steer"])
        #expect(TransportKind.webrtc.title == "WebRTC only")
        #expect(TransportKind.tailscale.title == "Tailscale only")
        #expect(NotificationPermission.notDetermined.title == "Not set")
    }

    #if os(iOS)
    /// The catalog is compiled only in the Apple build; Linux reads the English defaults above.
    @Test func germanComesFromTheCatalog() throws {
        let path = try #require(Bundle.module.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        func de(_ key: String) -> String { german.localizedString(forKey: key, value: "-", table: nil) }
        #expect(de("mobile.appearance.light") == "Hell")
        #expect(de("mobile.appearance.dark") == "Dunkel")
        #expect(de("mobile.followUp.queue") == "Warteschlange")
        #expect(de("mobile.ultra.always") == "Immer")
        #expect(de("mobile.notifications.permission.notSet") == "Nicht festgelegt")
    }

    /// The workspace color menus and each colored row's VoiceOver label read `WorkspaceColor.title`;
    /// it capitalized the raw value, so a German phone's Set Workspace Color menu read "Grey", "Blue".
    @Test func workspaceColorTitleUsesTheCatalog() {
        for color in WorkspaceColor.allCases {
            #expect(color.title == WorkspaceTab.TabGroupRef.colorTitle(color.rawValue))
        }
    }
    #endif
}
