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
                .motion(Motion.snap, value: choice.isSelected)
        }
        .buttonStyle(PressFillButtonStyle(cornerRadius: TeamRow.selectionRadius))
        .padding(.horizontal, TeamRow.selectionInset)
        .contextMenu {
            Button("Copy team name", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = choice.team.name
                Haptics.copy()
            }
        }
        .accessibilityIdentifier("settings.teams.\(choice.team.id)")
    }
}

/// A team row: a 36 pt avatar and the team's name, 60 pt tall; the selected row has a
/// `fillSelected` rounded background and a semibold name.
struct TeamRow: View {
    let team: Team
    let isSelected: Bool

    /// The gap from the avatar column to the name.
    static let avatarGap: CGFloat = 12
    /// A team row's height.
    static let height: CGFloat = 60
    /// How far the selected row's background sits inside the screen's edges.
    static let selectionInset: CGFloat = 10
    static let selectionRadius: CGFloat = Radius.input

    var body: some View {
        HStack(spacing: Self.avatarGap) {
            TeamAvatar(name: team.name, colorHex: team.colorHex, glyph: team.glyph, size: Sizing.teamAvatar)
            Text(verbatim: team.name)
                .font(Typeface.rowTitle.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(Palette.label)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.xl - Self.selectionInset)
        .frame(height: Self.height)
        .background {
            RoundedRectangle(cornerRadius: Self.selectionRadius, style: .continuous)
                .fill(Palette.fillSelected)
                .opacity(isSelected ? 1 : 0)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: team.name))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}
