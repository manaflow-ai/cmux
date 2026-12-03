import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// The Settings tab's root: an inset grouped list on `bgGrouped` with a centered title. The shell
/// supplies the `NavigationStack`; every page here is pushed onto it, so the edge swipe goes back.
///
/// A row is here only when its data and its action are real: the account and its teams
/// (`SessionService`), the Macs (`MacDirectory`), this build (`BuildInfo`) and this iPhone's own
/// preferences (``SettingsPreferences``).
public struct SettingsScreen: View {
    let session: any SessionService
    let macs: any MacDirectory
    let build: BuildInfo
    @State private var preferences = SettingsPreferences()
    #if DEBUG
    /// `-cmux-settings account|teams` (DEBUG) pushes that page at launch, so a UI test or a
    /// screenshot can start on it. (Devices has the shell's `-cmux-open macs`.)
    @State private var launchPage = UserDefaults.standard.string(forKey: "cmux-settings")
    #endif

    public init(session: any SessionService, macs: any MacDirectory, build: BuildInfo) {
        self.session = session
        self.macs = macs
        self.build = build
    }

    public var body: some View {
        List {
            if let account = session.state.account {
                AccountSection(account: account, session: session)
            }
            if let team = session.activeTeam {
                TeamSection(team: team, session: session)
            }
            ConnectionSection(macs: macs)
            AppearanceSection(preferences: preferences)
            #if DEBUG
            DeveloperSection(build: build)
            #endif
            AboutSection(build: build)
            SignOutSection(session: session, build: build)
        }
        .settingsPage("Settings")
        .settingsAppearance()
        .accessibilityIdentifier("settings")
        #if DEBUG
        .navigationDestination(isPresented: launches("account")) { AccountScreen(session: session) }
        .navigationDestination(isPresented: launches("teams")) { TeamsScreen(session: session) }
        #endif
    }

    #if DEBUG
    /// True while the page a DEBUG launch asked for is the one pushed; going back clears it.
    private func launches(_ page: String) -> Binding<Bool> {
        Binding(get: { launchPage == page }, set: { if !$0 { launchPage = nil } })
    }
    #endif
}

/// The account card: initials, name and email. Opens the Account page.
private struct AccountSection: View {
    let account: Account
    let session: any SessionService

    var body: some View {
        Section {
            NavigationLink {
                AccountScreen(session: session)
            } label: {
                HStack(spacing: Spacing.roomy) {
                    Avatar(.initial(of: account.displayName), size: Sizing.accountAvatar, scalesWithText: true)
                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        UnbrokenText(account.displayName, weight: .semibold)
                        if let email = account.email {
                            EmailText(email).font(Typeface.meta).foregroundStyle(Palette.label2)
                        }
                    }
                }
                .padding(.vertical, Spacing.xs)
            }
            .accessibilityIdentifier("settings.account")
        }
    }
}

/// The active team, its avatar centered on the icon column so the name starts where the other
/// titles do. Opens the team list, where a tap switches team.
private struct TeamSection: View {
    let team: Team
    let session: any SessionService

    var body: some View {
        Section {
            NavigationLink {
                TeamsScreen(session: session)
            } label: {
                GutterRow(.grouped) {
                    TeamAvatar(
                        name: team.name, colorHex: team.colorHex, glyph: team.glyph,
                        size: Sizing.teamAvatarSmall, scalesWithText: true
                    )
                } content: {
                    UnbrokenText(team.name)
                }
            }
            .accessibilityIdentifier("settings.team")
        }
    }
}

/// Connection: the account's Macs, counted once they are known.
private struct ConnectionSection: View {
    let macs: any MacDirectory

    var body: some View {
        Section {
            NavigationLink {
                MacsScreen(macs: macs)
            } label: {
                SettingsLabel("Devices", symbol: "laptopcomputer.and.iphone", value: count)
            }
            .accessibilityIdentifier("settings.devices")
        } header: {
            Text("Connection")
        }
    }

    /// No value until the Macs load: "0" while loading would be a lie.
    private var count: String? {
        if macs.macs.isEmpty, macs.phase != .loaded { return nil }
        return String(macs.macs.count)
    }
}

/// Appearance: Light, Dark or System, and haptic feedback.
private struct AppearanceSection: View {
    @Bindable var preferences: SettingsPreferences

    var body: some View {
        Section {
            AppearanceTiles(selection: $preferences.appearance)
                .listRowInsets(EdgeInsets(top: Spacing.roomy, leading: Spacing.l, bottom: Spacing.roomy, trailing: Spacing.l))
            Toggle(isOn: $preferences.hapticsEnabled) {
                SettingsLabel("Haptic feedback", symbol: "iphone.radiowaves.left.and.right")
            }
            .accessibilityIdentifier("settings.haptics")
        } header: {
            Text("Appearance")
        }
    }
}

#if DEBUG
/// Developer (DEBUG builds): the design system's catalog, and which commit this build is.
private struct DeveloperSection: View {
    let build: BuildInfo

    var body: some View {
        Section {
            NavigationLink {
                DesignCatalog()
                    .navigationTitle("Design System")
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                SettingsLabel("Design System", symbol: "swatchpalette")
            }
            .accessibilityIdentifier("settings.developer.designSystem")
            if let commit = build.commit {
                HStack {
                    SettingsLabel("Commit", symbol: "number")
                    Spacer()
                    Text(verbatim: commit)
                        .foregroundStyle(Palette.label3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings.developer.commit")
            }
        } header: {
            Text("Developer")
        }
    }
}
#endif

/// About: help and community links, Copy Logs, the legal pages, Acknowledgements.
private struct AboutSection: View {
    let build: BuildInfo

    var body: some View {
        Section {
            SettingsLinkRow("Help", symbol: "questionmark.circle", url: "https://cmux.com/docs")
            SettingsLinkRow("Troubleshooting and Support", symbol: "lifepreserver", url: "https://cmux.com/support")
            SettingsLinkRow("Join the cmux Discord", symbol: "bubble.left.and.bubble.right", url: "https://discord.gg/xsgFEVrWCZ")
            SettingsLinkRow("Follow @cmux on X", symbol: "at", url: "https://x.com/cmux")
            SettingsLinkRow("cmux on GitHub", symbol: "chevron.left.forwardslash.chevron.right", url: "https://github.com/manaflow-ai/cmux")
            SettingsLinkRow("Send feedback", symbol: "envelope", url: "https://github.com/manaflow-ai/cmux/issues/new")
                .accessibilityIdentifier("settings.sendFeedback")
            CopyLogsRow(build: build)
            SettingsLinkRow("Terms of Use", symbol: "doc.text", url: "https://cmux.com/terms-of-service")
            SettingsLinkRow("Privacy Policy", symbol: "hand.raised", url: "https://cmux.com/privacy-policy")
            NavigationLink {
                AcknowledgementsScreen()
            } label: {
                SettingsLabel("Acknowledgements", symbol: "info.circle")
            }
            .accessibilityIdentifier("settings.acknowledgements")
        } header: {
            Text("About")
        }
    }
}

/// Sign out, behind a confirmation, with the version under it.
private struct SignOutSection: View {
    let session: any SessionService
    let build: BuildInfo
    @State private var confirmsSignOut = false

    var body: some View {
        Section {
            Button(role: .destructive) {
                confirmsSignOut = true
            } label: {
                GutterRow(.grouped) {
                    SettingsIcon("rectangle.portrait.and.arrow.right").accessibilityHidden(true)
                } content: {
                    Text("Sign out").font(Typeface.rowTitle)
                }
                .foregroundStyle(Palette.danger)
            }
            .accessibilityIdentifier("settings.logout")
            .confirmationDialog("Sign out of cmux?", isPresented: $confirmsSignOut, titleVisibility: .visible) {
                Button("Sign out", role: .destructive) { Task { await session.signOut() } }
                Button("Cancel", role: .cancel) {}
            }
        } footer: {
            VersionFooter(build: build)
        }
    }
}
