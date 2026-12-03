import CmuxDesignSystem
import CmuxDomain
import CmuxPagedList
import SwiftUI
import UIKit

/// Settings → the team row: the account's teams, the active one marked. A tap switches team.
struct TeamsScreen: View {
    let session: any SessionService

    var body: some View {
        let active = session.activeTeamID
        PagedList(
            direction: .down,
            items: session.teams.map { TeamChoice(team: $0, isSelected: $0.id == active) },
            phase: .loaded,
            edge: .end,
            loadMore: {},
            retry: {}
        ) { choice in
            TeamSwitchRow(choice: choice) { select(choice) }
        }
        // The list starts 16 pt under the bar, as the rows did under the "Teams" title.
        .pagedHeader { Color.clear.frame(height: Spacing.l) }
        .pagedIdentifier("settings.teams")
        .background(Palette.bg.color.ignoresSafeArea())
        .navigationTitle("Teams")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func select(_ choice: TeamChoice) {
        guard !choice.isSelected else { return }
        Haptics.selection()
        Task { await session.selectTeam(choice.team.id) }
    }
}

/// One row of the team list: the team and whether it is the active one, so a switch redraws
/// exactly the two rows it changes.
struct TeamChoice: Identifiable, Equatable, Sendable {
    let team: Team
    let isSelected: Bool

    var id: Team.ID { team.id }
}

/// A team row that switches to its team: `fillPressed` behind it while held, and a menu on a
/// long press.
private struct TeamSwitchRow: View {
    let choice: TeamChoice
    let select: @MainActor () -> Void

    var body: some View {
        Button(action: select) {
            TeamRow(team: choice.team, isSelected: choice.isSelected)
                .animation(Motion.snap.animation.unlessReduceMotion, value: choice.isSelected)
        }
        .buttonStyle(PressFillStyle(cornerRadius: Radius.selectedRow))
        .padding(.horizontal, Sizing.selectedRowInset)
        .contextMenu {
            Button("Copy team name", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = choice.team.name
                Haptics.copy()
            }
        }
        .accessibilityIdentifier("settings.teams.\(choice.team.id)")
    }
}

extension TeamRow {
    /// The design system's team row for a team of the account. The session does not know a
    /// team's Macs, so the row has no presence line.
    init(team: Team, isSelected: Bool) {
        self.init(name: team.name, colorHex: team.colorHex, glyph: team.glyph, isSelected: isSelected)
    }
}
