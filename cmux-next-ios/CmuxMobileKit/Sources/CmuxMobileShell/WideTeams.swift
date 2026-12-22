#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileSettings
import SwiftUI

/// PROTOTYPE (DEV switch `duo.teams`): where team switching lives on a wide window (iPhone Duo's
/// inner display, iPad). There the Teams drawer slid over the Workspaces list, a second sidebar
/// beside the first, opened by ≡ while the side bar's own sidebar button showed and hid the list.
///
/// - `drawer`: today's drawer (the default, and every phone and the folded Duo whatever the switch).
/// - `settings`: no ≡; Settings → the team's page lists the teams to switch to, as Mail and
///   Calendar keep accounts in Settings.
/// - `tab`: no ≡; Teams is a tab of its own in the side bar.
/// - `menu`: ≡ becomes the active team's avatar, a menu of the teams (Slack's and Discord's
///   workspace switcher in a single button); no drawer.
enum WideTeams: String, Equatable, Sendable {
    case drawer, settings, tab, menu

    /// The mode for a stored switch value and a layout class: the drawer on the phone layout.
    static func mode(_ stored: String, layout: CmuxMobileLayoutClass) -> WideTeams {
        guard layout == .wide else { return .drawer }
        let value = DevSwitch.duoTeams.allows(stored) ? stored : DevSwitch.duoTeams.defaultValue
        return WideTeams(rawValue: value) ?? .drawer
    }
}

extension ShellModel {
    /// Takes a new ``WideTeams`` mode: the drawer closes and stops opening when it is not the
    /// switcher, and the Teams tab, gone, leaves for Workspaces.
    func applyWideTeams(_ mode: WideTeams) {
        wideTeams = mode
        sidebar.drawerEnabled = mode == .drawer
        if mode != .drawer, sidebar.isOpen { sidebar.close() }
        if mode != .tab, tab == .teams { tab = .workspaces }
    }

    /// What a root's Teams button does (Chief's header circle, the tabs' leading button).
    func openTeams() {
        switch wideTeams {
        case .drawer: sidebar.open()
        case .tab: tab = .teams
        case .settings, .menu: navigate([.tab(.settings), .settings([.team])])
        }
    }
}

/// The tabs' leading button for each ``WideTeams`` mode: ≡ for the drawer, the team menu for
/// `menu`, nothing where Teams is a tab or in Settings.
struct TeamsToolbarItem: ToolbarContent {
    let shell: ShellModel

    var body: some ToolbarContent {
        if shell.wideTeams == .menu {
            ToolbarItem(placement: .topBarLeading) { TeamSwitcherMenu(shell: shell) }
        } else if shell.wideTeams == .drawer {
            SidebarToolbarItem(sidebar: shell.sidebar)
        }
    }
}

/// `menu`: the active team's avatar in a circle; its menu is a native inline picker of the teams
/// (the system checkmark on the active one, each team's avatar beside its name) and Manage Teams
/// (Settings → the team's page).
struct TeamSwitcherMenu: View {
    let shell: ShellModel
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let store = shell.store
        Menu {
            Picker("Teams", selection: Binding(
                get: { store.activeTeamID },
                set: { shell.switchTeam(to: $0) }
            )) {
                ForEach(store.teams) { team in
                    Label {
                        Text(team.name)
                    } icon: {
                        TeamMenuIcon.image(for: team, scale: displayScale, colorScheme: colorScheme)
                    }
                    .tag(team.id)
                }
            }
            .pickerStyle(.inline)
            Section {
                Button("Manage Teams", systemImage: "gearshape") {
                    shell.navigate([.tab(.settings), .settings([.team])])
                }
            }
        } label: {
            if let team = store.activeTeam {
                TeamAvatar(name: team.name, colorHex: team.appearance.colorHex, emoji: team.appearance.emoji,
                           size: 30, transparent: team.appearance.isTransparent, circular: true)
            } else {
                Image(systemName: "person.2")
            }
        }
        .accessibilityLabel("Team")
        .accessibilityIdentifier("teams.menu")
    }
}

/// A team's avatar as a picture for a menu row: a system menu draws only images, not views, so the
/// avatar is rendered once and kept in its own colors (no template tint).
@MainActor
enum TeamMenuIcon {
    static func image(for team: Team, scale: CGFloat, colorScheme: ColorScheme) -> Image {
        // still-renderer-allow: TeamAvatar is SwiftUI shapes and Text only (no UIKit-drawn view), its
        // theme is the static CmuxMobileTheme.standard, and the one environment value it reads
        // (light or dark, for its dynamic colors) is passed in here.
        let renderer = ImageRenderer(content: TeamAvatar(
            name: team.name, colorHex: team.appearance.colorHex, emoji: team.appearance.emoji,
            size: 24, transparent: team.appearance.isTransparent, circular: true)
            .environment(\.colorScheme, colorScheme))
        renderer.scale = scale
        guard let image = renderer.uiImage else { return Image(systemName: "person.2") }
        return Image(uiImage: image).renderingMode(.original)
    }
}

/// `tab`: the Teams tab's page, the drawer's list (``TeamSidebar``) at a readable width.
struct TeamsTabContent: View {
    let shell: ShellModel

    var body: some View {
        TeamSidebar(store: shell.store, shell: shell, sidebar: shell.sidebar)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(CmuxMobileTheme.standard.colors.bg.color.ignoresSafeArea())
    }
}
#endif
