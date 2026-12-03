import CmuxCore
import CmuxDesignSystem
import FeatureSupport
import SwiftUI

/// The app's appearance choice.
public enum AppearanceChoice: String, Sendable, Hashable, CaseIterable {
    case system, light, dark

    public static let settingKey = "cmux.settings.appearance"

    var title: LocalizedStringKey {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    /// nil follows the system.
    public var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

/// A page Settings can push.
enum SettingsRoute: Hashable {
    case account, devices, designSystem, about
}

/// The Settings tab.
public struct SettingsScreen: View {
    let account: Account
    let macs: Loadable<[Mac]>
    let isSampleData: Bool
    let version: String
    let signOut: () -> Void
    @State private var path: [SettingsRoute] = []
    @State private var confirmsSignOut = false
    @AppStorage(AppearanceChoice.settingKey) private var appearance = AppearanceChoice.system
    @AppStorage(Haptics.settingKey) private var hapticsEnabled = true
    @Environment(\.theme) private var theme

    public init(account: Account, macs: Loadable<[Mac]>, isSampleData: Bool, version: String, signOut: @escaping () -> Void) {
        self.account = account
        self.macs = macs
        self.isSampleData = isSampleData
        self.version = version
        self.signOut = signOut
    }

    public var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    NavigationLink(value: SettingsRoute.account) { AccountCard(account: account) }
                }
                Section("Connection") {
                    NavigationLink(value: SettingsRoute.devices) {
                        HStack {
                            SettingsLabel("Devices", systemImage: "laptopcomputer.and.iphone")
                            Spacer()
                            if let macs = macs.value { RowValue(Text(macs.count, format: .number)) }
                        }
                    }
                }
                Section("Appearance") {
                    AppearancePicker(selection: $appearance)
                    Toggle(isOn: $hapticsEnabled) {
                        SettingsLabel("Haptic feedback", systemImage: "iphone.radiowaves.left.and.right")
                    }
                }
                Section("Developer") {
                    NavigationLink(value: SettingsRoute.designSystem) {
                        SettingsLabel("Design System", systemImage: "paintpalette")
                    }
                    if isSampleData {
                        HStack {
                            SettingsLabel("Data", systemImage: "cylinder.split.1x2")
                            Spacer()
                            RowValue(Text("Sample"))
                        }
                    }
                }
                Section("About") {
                    NavigationLink(value: SettingsRoute.about) {
                        SettingsLabel("About cmux", systemImage: "info.circle")
                    }
                }
                Section {
                    Button { confirmsSignOut = true } label: {
                        SettingsLabel("Sign out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive)
                    }
                } footer: {
                    Text(verbatim: version)
                        .font(theme.type.meta)
                        .foregroundStyle(theme.colors.label3)
                        .frame(maxWidth: .infinity)
                        .padding(.top, theme.metrics.spacing.l)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .tabRootChrome("Settings", grouped: true)
            .navigationDestination(for: SettingsRoute.self) { route in
                switch route {
                case .account: AccountPage(account: account)
                case .devices: DevicesPage(macs: macs)
                case .designSystem: DesignSystemGallery()
                case .about: AboutPage(version: version)
                }
            }
            .confirmationDialog("Sign out of cmux?", isPresented: $confirmsSignOut, titleVisibility: .visible) {
                Button("Sign out", role: .destructive, action: signOut)
            } message: {
                Text("You can sign in again with this or another account.")
            }
        }
    }
}

/// The account row at the top of Settings: initials, name, email.
struct AccountCard: View {
    let account: Account
    @Environment(\.theme) private var theme

    var body: some View {
        ListRow(Text(verbatim: account.name), subtitle: Text(verbatim: account.email)) {
            ZStack {
                Circle().fill(theme.colors.fillSelected)
                Text(verbatim: account.initials).font(theme.type.chip).foregroundStyle(theme.colors.label)
            }
            .frame(width: theme.metrics.accountAvatar, height: theme.metrics.accountAvatar)
        }
    }
}

/// Light, Dark and System as three tiles.
struct AppearancePicker: View {
    @Binding var selection: AppearanceChoice
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.metrics.spacing.s) {
            ForEach(AppearanceChoice.allCases, id: \.self) { choice in
                let isSelected = choice == selection
                Button {
                    theme.haptics.selection()
                    selection = choice
                } label: {
                    VStack(spacing: theme.metrics.spacing.s) {
                        Image(systemName: choice.symbol).font(.system(size: 20))
                        Text(choice.title).font(theme.type.meta.weight(.medium))
                    }
                    .foregroundStyle(theme.colors.label)
                    .frame(maxWidth: .infinity, minHeight: 68)
                    .background(isSelected ? theme.colors.fillSelected : theme.colors.fill, in: .rect(cornerRadius: theme.metrics.radii.input, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: theme.metrics.radii.input, style: .continuous)
                            .strokeBorder(theme.colors.label, lineWidth: isSelected ? 1.5 : 0)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .listRowSeparator(.hidden)
    }
}

extension View {
    /// A Settings sub-page: inset-grouped on the grouped ground with an inline title.
    func settingsPage(_ title: LocalizedStringKey) -> some View {
        modifier(SettingsPage(title: title))
    }
}

private struct SettingsPage: ViewModifier {
    let title: LocalizedStringKey
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(theme.colors.backgroundGrouped)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

struct AccountPage: View {
    let account: Account

    var body: some View {
        List {
            Section { AccountCard(account: account) }
            Section("Sign-in methods") {
                HStack {
                    SettingsLabel("Email", systemImage: "envelope")
                    Spacer()
                    RowValue(verbatim: account.email)
                }
            }
        }
        .settingsPage("Account")
    }
}

struct DevicesPage: View {
    let macs: Loadable<[Mac]>
    @Environment(\.theme) private var theme

    var body: some View {
        List {
            Section("Macs") {
                switch macs {
                case .idle, .loading:
                    ProgressView().frame(maxWidth: .infinity)
                case let .failed(message):
                    Text(verbatim: message).font(theme.type.rowSubtitle).foregroundStyle(theme.colors.dangerText)
                case let .loaded(macs):
                    ForEach(macs) { mac in
                        ListRow(Text(verbatim: mac.name), subtitle: Text(mac.isOnline ? "Online" : "Offline")) {
                            Image(systemName: "laptopcomputer")
                                .foregroundStyle(theme.colors.label)
                                .frame(width: theme.metrics.settingsIconFrame)
                        } trailing: {
                            StatusDot(mac.isOnline ? .online : .offline)
                        }
                    }
                }
            }
        }
        .settingsPage("Devices")
    }
}

struct AboutPage: View {
    let version: String
    @Environment(\.theme) private var theme

    var body: some View {
        List {
            Section {
                VStack(spacing: theme.metrics.spacing.m) {
                    LogoMark().fill(theme.colors.label).frame(width: 40, height: 56)
                    Text(verbatim: "cmux").font(theme.type.sidebarTitle).foregroundStyle(theme.colors.label)
                    Text(verbatim: version).font(theme.type.meta).foregroundStyle(theme.colors.label2)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, theme.metrics.spacing.l)
                .listRowBackground(Color.clear)
            }
            Section {
                Link(destination: URL(string: "https://cmux.com/terms")!) { SettingsLabel("Terms of Use", systemImage: "doc.text") }
                Link(destination: URL(string: "https://cmux.com/privacy")!) { SettingsLabel("Privacy Policy", systemImage: "hand.raised") }
            }
        }
        .settingsPage("About")
    }
}
