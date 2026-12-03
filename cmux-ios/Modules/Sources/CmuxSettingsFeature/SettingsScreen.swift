import CmuxDesignSystem
import CmuxDomain
import SwiftUI

// First-hour Settings: the account, the Macs, haptics, the build, Sign Out. The exact port of
// the current app's Settings replaces this file.

public struct SettingsScreen: View {
    let session: any SessionService
    let macs: any MacDirectory
    let build: BuildInfo
    @AppStorage(Haptics.settingKey) private var hapticsEnabled = true
    @State private var confirmsSignOut = false

    public init(session: any SessionService, macs: any MacDirectory, build: BuildInfo) {
        self.session = session
        self.macs = macs
        self.build = build
    }

    public var body: some View {
        List {
            if let account = session.state.account {
                Section {
                    HStack(spacing: Spacing.m) {
                        Avatar(.initial(of: account.displayName))
                        VStack(alignment: .leading, spacing: Spacing.xxs) {
                            Text(account.displayName).font(Typeface.rowTitleStrong).foregroundStyle(Palette.label)
                            if let email = account.email {
                                Text(email).font(Typeface.rowSubtitle).foregroundStyle(Palette.label2)
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if session.teams.count > 1 {
                Section("Team") {
                    ForEach(session.teams) { team in
                        Button {
                            Task { await session.selectTeam(team.id) }
                        } label: {
                            HStack(spacing: Spacing.m) {
                                TeamAvatar(name: team.name, colorHex: team.colorHex, glyph: team.glyph)
                                Text(team.name).font(Typeface.rowTitle).foregroundStyle(Palette.label)
                                Spacer()
                                if team.id == session.activeTeamID {
                                    Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Palette.label)
                                        .accessibilityLabel("Selected")
                                }
                            }
                        }
                    }
                }
            }
            Section {
                NavigationLink {
                    MacsScreen(macs: macs)
                } label: {
                    SettingsValueRow("Macs", symbol: "desktopcomputer", value: macsSummary)
                }
                Toggle(isOn: $hapticsEnabled) {
                    SettingsLabel("Haptic Feedback", symbol: "hand.tap")
                }
                .switchTint()
            }
            Section("About") {
                SettingsValueRow("Version", symbol: "info.circle", value: "\(build.version) (\(build.build))")
                if let tag = build.tag { SettingsValueRow("Build Tag", symbol: "tag", value: tag) }
                if let commit = build.commit { SettingsValueRow("Commit", symbol: "number", value: commit) }
            }
            Section {
                Button(role: .destructive) {
                    confirmsSignOut = true
                } label: {
                    SettingsLabel("Sign Out", symbol: "rectangle.portrait.and.arrow.right", role: .destructive)
                }
                .accessibilityIdentifier("settings.signOut")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Palette.bgGrouped)
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Sign out of cmux?", isPresented: $confirmsSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) {
                Task { await session.signOut() }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var macsSummary: String {
        let connected = macs.connected.count
        if macs.macs.isEmpty { return "None" }
        return connected == 0 ? "\(macs.macs.count) offline" : "\(connected) connected"
    }
}

/// The account's Macs and the phone's link to each.
public struct MacsScreen: View {
    let macs: any MacDirectory
    @State private var failure: UserFacingError?

    public init(macs: any MacDirectory) {
        self.macs = macs
    }

    public var body: some View {
        Group {
            switch macs.phase {
            case .loading where macs.macs.isEmpty:
                SkeletonList(rows: 4, mark: .dot)
            case let .failed(error) where macs.macs.isEmpty:
                EmptyStateView.failure(title: error.title, message: error.message, retry: { Task { await macs.refresh() } })
            default:
                if macs.macs.isEmpty {
                    EmptyStateView(
                        symbol: "desktopcomputer",
                        title: "Connect your Mac",
                        message: "Open cmux on your Mac and sign in with this account. It shows up here on its own."
                    )
                } else {
                    list
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.bgGrouped)
        .navigationTitle("Macs")
        .navigationBarTitleDisplayMode(.inline)
        .alert(failure?.title ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            if let message = failure?.message { Text(message) }
        }
    }

    private var list: some View {
        List {
            Section {
                ForEach(macs.macs) { mac in
                    HStack(spacing: Spacing.m) {
                        StatusDot(Self.dot(for: mac.link))
                        VStack(alignment: .leading, spacing: Spacing.xxs) {
                            Text(mac.name).font(Typeface.rowTitle).foregroundStyle(Palette.label)
                            Text(Self.words(for: mac.link)).font(Typeface.rowSubtitle).foregroundStyle(Palette.label2)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .swipeActions(edge: .trailing) {
                        Button("Remove", systemImage: "trash", role: .destructive) {
                            Task {
                                do throws(UserFacingError) { try await macs.remove(mac.id) } catch { failure = error }
                            }
                        }
                    }
                }
            } footer: {
                Text("A Mac shows up here when cmux is open on it and signed in with this account.")
            }
        }
        .scrollContentBackground(.hidden)
        .refreshable { await macs.refresh() }
    }

    static func dot(for link: MacLink) -> StatusDot.Kind {
        switch link {
        case .connected: .online
        case .connecting: .working
        case .waitingForApproval: .needsYou
        case .trouble: .failed
        case .offline: .offline
        }
    }

    static func words(for link: MacLink) -> String {
        switch link {
        case .connected: "Connected"
        case .connecting: "Connecting…"
        case .waitingForApproval: "Waiting for approval on the Mac"
        case let .trouble(reason): reason
        case .offline: "Offline"
        }
    }
}
