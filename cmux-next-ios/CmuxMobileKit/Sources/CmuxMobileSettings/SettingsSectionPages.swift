#if os(iOS)
import CmuxMobileAuth
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

// The pages the Settings root's rows push, for the rows that used to sit in the root's own sections
// (Aziz, 2026-12-15: "each section its own navigation push"). Every row keeps its control, binding and
// accessibility identifier; only the page it sits on moved.

/// Settings → General: how the app's lists and touch feel.
struct GeneralPage: View {
    let settings: SettingsStore
    let context: SettingsRowContext
    @AppStorage(UnfinishedFeature.longPressMenus.switchKey) private var longPressMenusSwitch = ""

    var body: some View {
        @Bindable var settings = settings
        List {
            Section {
                // The Mac's Compact Workspace List: one line per workspace.
                Toggle(isOn: $settings.compactWorkspaceList) {
                    SettingsLabel("Compact workspace list", detail: "One line per workspace, as on the Mac.")
                }
                .accessibilityIdentifier("settings.compactWorkspaceList")
                .settingsRow("general.compactWorkspaceList")
                // Rows features register (SettingsFeatureRowCatalog.swift), each in its own file.
                SettingsFeatureRowList(placement: .general, context: context)
            } header: {
                Text("Workspaces")
            }
            Section {
                Toggle(isOn: $settings.hapticsEnabled) {
                    SettingsLabel("Haptic feedback")
                }
                .accessibilityIdentifier("settings.haptics")
                .settingsRow("general.haptics")
                if UnfinishedFeature.longPressMenus.isEnabled(stored: longPressMenusSwitch) {
                    NavigationLink(value: SettingsRoute.longPressMenus) {
                        SettingsLabel("Long-Press Menus")
                    }
                    .accessibilityIdentifier("settings.longPressMenus")
                    .settingsRow("general.longPressMenus")
                }
            } header: {
                Text("Touch")
            }
        }
        .settingsPage("General")
    }
}

/// Settings → Appearance: Light, Dark or System, the accent, and the Home Screen icon's picker.
struct AppearancePage: View {
    let settings: SettingsStore
    let accents: CmuxMobileAccentTheme
    private let appIcons = AppIconStore.shared
    @Bindable private var macTheme = CmuxMobileMacTheme.shared
    @AppStorage(UnfinishedFeature.matchMacTheme.switchKey) private var matchMacThemeSwitch = ""

    var body: some View {
        @Bindable var settings = settings
        List {
            Section {
                // cmux windows on the Mac, the chosen one the key window (I39, Aziz 2026-12-04).
                AppearanceCards(selection: $settings.appearance)
                    .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 14, trailing: 16))
            } header: {
                Text("Theme")
            }
            Section {
                // ask-87d30da8e5: the accent (until one is picked) and the terminals take the Mac's theme;
                // the app's own backgrounds stay the stock ones.
                if UnfinishedFeature.matchMacTheme.isEnabled(stored: matchMacThemeSwitch) {
                    Toggle(isOn: $macTheme.matchesMac) {
                        SettingsLabel("Match Mac theme")
                    }
                    .accessibilityIdentifier("settings.matchMacTheme")
                    .settingsRow("appearance.matchMac")
                }
                NavigationLink(value: SettingsRoute.accentColor) {
                    SettingsLabel("Accent color", value: AccentColorPage.title(accents))
                }
                .accessibilityIdentifier("settings.accentColor")
                .settingsRow("appearance.accent")
            } header: {
                Text("Color")
            }
            if appIcons.isSupported {
                // The Home Screen icon, picked here (Aziz, 2026-12-19: no page of its own).
                AppIconSection(store: appIcons)
            }
        }
        .settingsPage("Appearance")
        .onAppear { appIcons.refresh() }
    }
}

/// Settings → Privacy & Security: the app lock, which Macs' folders this iPhone may browse, and (where the
/// person has the choice) diagnostics sharing.
struct PrivacyPage: View {
    let settings: SettingsStore
    let store: AppStore

    var body: some View {
        @Bindable var settings = settings
        List {
            Section {
                Toggle(isOn: $settings.requireFaceID) {
                    SettingsLabel("Require Face ID", detail: "Face ID or your passcode opens cmux on this iPhone.")
                }
                .accessibilityIdentifier("settings.requireFaceID")
                .settingsRow("privacy.faceID")
                // Which Macs' folders this iPhone may browse (Browse Folders…'s first-use alert, Aziz 2026-12-04).
                NavigationLink(value: SettingsRoute.folderAccess) {
                    SettingsLabel("Folders on Macs",
                                  value: FolderAccessPage.value(.shared, macs: MacRoster.acrossTeams(store.teams, activeTeamID: store.activeTeamID)))
                }
                .accessibilityIdentifier("settings.folderAccess")
                .settingsRow("privacy.folders")
            } header: {
                Text("This iPhone")
            }
            Section {
                DiagnosticsSharingRow().settingsRow("privacy.diagnostics")
            } footer: {
                DiagnosticsSharingPolicyLink()
            }
        }
        .settingsPage("Privacy & Security")
    }
}

/// Settings → Developer: DEBUG and Demo builds' developer rows; elsewhere only the Session Timeline, for an
/// account the service granted it (``SessionTimelineDeveloperSection``).
struct DeveloperPage: View {
    let auth: CmuxMobileAuthModel
    let store: AppStore
    let context: SettingsRowContext

    var body: some View {
        List {
            #if DEBUG
            DeveloperSection(auth: auth, store: store, context: context)
            #else
            SessionTimelineDeveloperSection()
            #endif
        }
        .settingsPage("Developer")
    }

    /// Whether the root shows the row: always in DEBUG, else only while the session timeline is granted.
    @MainActor static var isAvailable: Bool {
        #if DEBUG
        return true
        #else
        return SessionTimelineSettings.shared.status.grant == .granted
        #endif
    }
}

/// Settings → About: the app's mark and version, the community links, the legal pages and Acknowledgements.
struct AboutPage: View {
    var body: some View {
        List {
            Section {
                AboutHeader()
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
            }
            Section {
                // The brands' own logos, drawn as the pages' line icons are.
                LinkRow("Join the cmux Discord", glyph: .brand("BrandDiscord"), url: "https://discord.gg/xsgFEVrWCZ")
                    .settingsRow("about.discord")
                LinkRow("Follow @cmux on X", glyph: .brand("BrandX"), url: "https://x.com/cmux")
                    .settingsRow("about.x")
                LinkRow("cmux on GitHub", glyph: .brand("BrandGitHub"), url: "https://github.com/manaflow-ai/cmux")
                    .settingsRow("about.github")
            } header: {
                Text("Community")
            }
            Section {
                LinkRow("Terms of Use", symbol: "doc.text", url: "https://cmux.com/terms-of-service")
                    .settingsRow("about.terms")
                LinkRow("Privacy Policy", symbol: "hand.raised", url: "https://cmux.com/privacy-policy")
                    .settingsRow("about.privacyPolicy")
                NavigationLink(value: SettingsRoute.acknowledgements) {
                    // An icon like the Legal links beside it, so the card's titles start at one x.
                    SettingsLabel(verbatim: String(localized: "Acknowledgements"), action: "heart")
                }
                .accessibilityIdentifier("settings.acknowledgements")
                .settingsRow("about.acknowledgements")
            } header: {
                Text("Legal")
            }
        }
        .settingsPage("About")
    }
}

/// The About page's top: the app icon as the person's home screen shows it (the alternate icon they
/// picked under Appearance › App Icon, else the primary, ``HomeScreenIcon``), the name and the full version line. Read on every
/// appearance, so a newly picked icon shows the next time About opens.
private struct AboutHeader: View {
    @ScaledMetric(relativeTo: .largeTitle) private var mark: CGFloat = 76
    @State private var icon: UIImage? = HomeScreenIcon.current()
    private let appIcons = AppIconStore.shared

    var body: some View {
        let side = min(mark, 120)
        VStack(spacing: 10) {
            Group {
                // A picked alternate icon has no loose PNG beside the binary (actool keeps alternate
                // Icon Composer icons in Assets.car only), so it draws from the App Icon picker's preview.
                if appIcons.choice != .automatic {
                    AppIconPreview(choice: appIcons.choice, side: side)
                        .padding(-(AppIconPreview.ringGap + AppIconPreview.ringWidth))
                        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                } else if let icon {
                    // The home screen's mask: a continuous corner at 22.4% of the side.
                    Image(uiImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: side, height: side)
                        .clipShape(RoundedRectangle(cornerRadius: side * 0.224, style: .continuous))
                        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                        .accessibilityHidden(true)
                } else {
                    drawnMark(side)
                }
            }
            .onAppear {
                appIcons.refresh()
                icon = HomeScreenIcon.current()
            }
            Text(verbatim: "cmux")
                .font(.title2.weight(.semibold))
                .foregroundStyle(theme.colors.label)
            Text(verbatim: VersionFooter.line)
                .font(theme.type.meta)
                .foregroundStyle(theme.colors.label2)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.about.header")
    }

    /// The cmux mark on a dark tile, outside an app bundle (package tests, previews) where there is no icon PNG.
    private func drawnMark(_ side: CGFloat) -> some View {
        CmuxMark()
            .fill(.white)
            .frame(width: side * 0.34, height: side * 0.48)
            .frame(width: side, height: side)
            .background(LinearGradient(colors: [Color(white: 0.22), Color(white: 0.06)], startPoint: .top, endPoint: .bottom),
                        in: RoundedRectangle(cornerRadius: side * 0.24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: side * 0.24, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
            .accessibilityHidden(true)
    }
}
#endif
