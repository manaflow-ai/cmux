#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings → Folders on Macs: whether this iPhone may browse each Mac's folders (`MacFolderAccess`).
/// Allow All Macs on top (onboarding's "Access all folders on your Macs"), then one row per Mac
/// with its choice (Default, Allow, Don't Allow), as iOS Settings > Privacy & Security lists each
/// app's access. The Mac keeps its own record and switch; the Mac's page says what it allows.
struct FolderAccessPage: View {
    let store: AppStore
    var access: MacFolderAccess = .shared

    private var macs: [MacDevice] {
        MacRoster.acrossTeams(store.teams, activeTeamID: store.activeTeamID)
    }

    var body: some View {
        List {
            Section {
                Toggle(isOn: Binding(get: { access.allowsAllMacs }, set: { access.setAllowsAllMacs($0) })) {
                    SettingsLabel("Allow All Macs")
                }
                .accessibilityIdentifier("settings.folders.allMacs")
            } footer: {
                Text("Every Mac without a choice of its own below shows its folders on this \(CmuxMobileDevice.name) without asking.", bundle: .module)
            }
            Section {
                // While the account's Macs are on their way the section stays empty (last-known
                // state or nothing, ios-placeholder-bounds): not "No Macs.", and no spinner.
                if macs.isEmpty, !store.awaitsAccountData {
                    Text("No Macs.", bundle: .module)
                        .foregroundStyle(theme.colors.label2)
                        .accessibilityIdentifier("settings.folders.none")
                }
                ForEach(macs) { mac in
                    NavigationLink(value: SettingsRoute.folderAccessMac(mac.id)) {
                        SettingsLabel(verbatim: mac.name, value: access.choice(for: mac.id).title)
                    }
                    .accessibilityIdentifier("settings.folders.mac.\(mac.id)")
                }
            } header: {
                Text("Macs", bundle: .module)
            } footer: {
                Text("This \(CmuxMobileDevice.name) can browse the folders cmux can open on a Mac and start a workspace in one. On each Mac, Let iPhones Browse Folders must be on in cmux Settings > Mobile.", bundle: .module)
            }
        }
        .settingsPage("Folders on Macs")
    }

    /// The Settings row's value: All Macs, else how many Macs are allowed.
    static func value(_ access: MacFolderAccess, macs: [MacDevice]) -> String? {
        if access.allowsAllMacs { return String(localized: "All Macs", bundle: .module) }
        let allowed = macs.filter { access.choice(for: $0.id) == .allow }.count
        return allowed == 0 ? nil : String(localized: "\(allowed) Allowed", bundle: .module)
    }
}

/// Settings → Folders on Macs → one Mac: Default, Allow or Don't Allow, and whether the Mac lets
/// iPhones browse its folders at all.
struct FolderAccessMacPage: View {
    let macID: String
    let store: AppStore
    var access: MacFolderAccess = .shared

    private var name: String {
        store.teams.lazy.flatMap(\.macs).first { $0.id == macID }?.name ?? String(localized: "Mac", bundle: .module)
    }

    /// What this Mac's `version` said about its Let iPhones Browse Folders switch.
    private var macSwitch: String {
        switch MacFolderSupport(capabilities: store.macCapabilities[macID]) {
        case .serves: String(localized: "\(name) lets iPhones browse its folders. Turning off Let iPhones Browse Folders in cmux Settings > Mobile on that Mac stops every iPhone at once.", bundle: .module)
        case .switchedOff: String(localized: "Let iPhones Browse Folders is off on \(name). Turn it on in cmux Settings > Mobile on that Mac.", bundle: .module)
        case .older: String(localized: "On the Mac, Let iPhones Browse Folders must be on, in cmux Settings > Mobile. An older cmux on the Mac can't share its folders.", bundle: .module)
        }
    }

    var body: some View {
        List {
            Section {
                ForEach(MacFolderChoice.allCases) { choice in
                    Button {
                        access.setChoice(choice, for: macID)
                        theme.haptics.selection()
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(choice.title).foregroundStyle(theme.colors.label)
                                Text(choice.detail)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            if access.choice(for: macID) == choice {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.cmuxPressFill)
                    .accessibilityAddTraits(access.choice(for: macID) == choice ? .isSelected : [])
                    .accessibilityIdentifier("settings.folders.choice.\(choice.rawValue)")
                }
            } header: {
                Text("Folders on This \(CmuxMobileDevice.name)", bundle: .module)
            } footer: {
                Text(macSwitch)
                    .accessibilityIdentifier("settings.folders.macSwitch")
            }
        }
        .settingsPage("\(name)")
    }
}

#if DEBUG
/// `-cmux-mobile-folder-access settings` (MacFolderAccessDemoRoot): Settings → Folders on Macs on its
/// own navigation stack, with a fixture's Macs, for the shots of each state.
public struct FolderAccessSettingsDemoStack: View {
    let store: AppStore
    let access: MacFolderAccess
    @State private var path: [SettingsRoute]

    public init(store: AppStore, access: MacFolderAccess, openMac: String? = nil) {
        self.store = store
        self.access = access
        _path = State(initialValue: openMac.map { [.folderAccessMac($0)] } ?? [])
    }

    public var body: some View {
        NavigationStack(path: $path) {
            FolderAccessPage(store: store, access: access)
                .navigationDestination(for: SettingsRoute.self) { route in
                    if case .folderAccessMac(let id) = route {
                        FolderAccessMacPage(macID: id, store: store, access: access)
                    }
                }
        }
    }
}
#endif
#endif
