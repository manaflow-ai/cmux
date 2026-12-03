import CmuxDesignSystem
import CmuxDomain
import SwiftUI
import UIKit

// The team drawer's pieces: a team's row, the "Teams" header with its add menu, and Invite.

/// One row of the drawer's list: the team (its Macs with it, when they are known) and whether it
/// is the active one, so a switch or a Mac coming online redraws exactly the rows it changes.
struct TeamDrawerItem: Identifiable, Equatable, Sendable {
    let team: Team
    let isSelected: Bool
    /// One entry per Mac, true when online. Nil: this team's Macs are not known, and the row has
    /// no presence line.
    let macsOnline: [Bool]?

    var id: Team.ID { team.id }
}

/// A team's row in the drawer: the design system's team row (the avatar, the name, the Macs'
/// presence dots). A tap switches to the team, a long press opens its menu.
struct TeamDrawerRow: View {
    let item: TeamDrawerItem
    /// Invite to this team, when the session can invite and the team takes members.
    let invite: (@MainActor () -> Void)?
    let select: @MainActor () -> Void

    var body: some View {
        Button(action: select) {
            TeamRow(
                name: item.team.name, colorHex: item.team.colorHex, glyph: item.team.glyph,
                macsOnline: item.macsOnline, isSelected: item.isSelected
            )
            .animation(Motion.snap.animation.unlessReduceMotion, value: item.isSelected)
        }
        .buttonStyle(PressFillStyle(cornerRadius: Radius.selectedRow))
        .padding(.horizontal, Sizing.selectedRowInset)
        .contextMenu {
            if let invite {
                Button("Invite to team", systemImage: "person.badge.plus", action: invite)
            }
            Button("Copy team name", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = item.team.name
                Haptics.copy()
            }
        }
        .accessibilityIdentifier("sidebar.team.\(item.team.id)")
    }
}

/// What the drawer shows in place of the list while the account has no team to list: the teams
/// still loading, or none at all. Never "No teams" while they load.
struct TeamDrawerEmptyState: View {
    let phase: LoadPhase
    /// Create team, when the session can create one.
    let create: (@MainActor () -> Void)?

    var body: some View {
        Group {
            switch phase {
            case .loading:
                VStack(spacing: Spacing.s) {
                    Spinner().accessibilityHidden(true)
                    Text("Loading teams…").foregroundStyle(Palette.label2)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("sidebar.teams.loading")
            case .loaded:
                VStack(alignment: .leading, spacing: Spacing.m) {
                    Text(create == nil ? "No teams yet." : "No teams yet. Create one to share Macs and workspaces.")
                        .font(Typeface.rowSubtitle)
                        .foregroundStyle(Palette.label2)
                    if let create {
                        CapsuleButton("Create team", symbol: "plus", size: .inline, action: create)
                    }
                }
                .accessibilityIdentifier("sidebar.teams.empty")
            case .failed:
                // The read failed: neither "loading" nor "none" would be true, so neither is said.
                EmptyView()
            }
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.vertical, Spacing.s)
    }
}

/// "Teams" and the drawer's add menu. The title names what the drawer switches. The add menu is
/// there only when the session can create or join a team.
struct TeamDrawerHeader: View {
    /// Whether the session can create and join teams; without, the `+` is left out.
    let showsAdd: Bool
    let create: @MainActor () -> Void
    let join: @MainActor () -> Void

    var body: some View {
        HStack(spacing: Spacing.s) {
            Text("Teams")
                .font(Typeface.sidebarTitle)
                .foregroundStyle(Palette.label)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Spacing.s)
            if showsAdd {
                Menu {
                    Button("Create team", systemImage: "person.2.badge.plus", action: create)
                    Button("Join with invite link", systemImage: "link", action: join)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: Sizing.glassSymbol, weight: .regular))
                        .foregroundStyle(Palette.label)
                        .frame(width: Sizing.touch, height: Sizing.touch)
                        .contentShape(.circle)
                }
                .glassCircle()
                .accessibilityLabel("Add team")
                .accessibilityIdentifier("sidebar.add")
            }
        }
        // The title sits at the bar's line with or without the `+` beside it.
        .frame(minHeight: Sizing.touch)
        .padding(.horizontal, Spacing.xl)
    }
}

/// Invite, the drawer's bottom toolbar item: a glass capsule, 44 pt tall like the drawer's `+`.
/// It acts on the active team and its label names that team. At accessibility text sizes it is
/// the glyph alone, in a circle, so it keeps its room. While the invitation is being sent the
/// glyph is a spinner and the button does nothing.
struct TeamInviteButton: View {
    let teamName: String
    let isBusy: Bool
    let action: @MainActor () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                ZStack {
                    if isBusy {
                        Spinner()
                    } else {
                        Image(systemName: "person.badge.plus")
                            .font(.system(size: Sizing.glassSymbol, weight: .regular))
                    }
                }
                .frame(width: 24, height: 24)
                if !typeSize.isAccessibilitySize {
                    Text("Invite")
                        .lineLimit(1)
                }
            }
            .font(Typeface.rowTitle)
            .foregroundStyle(Palette.label)
            .padding(.horizontal, typeSize.isAccessibilitySize ? 0 : 14)
            .frame(minWidth: Sizing.touch, minHeight: Sizing.touch)
            // Its natural width, always: "Invite" is never truncated.
            .fixedSize()
            .contentShape(.capsule)
        }
        .buttonStyle(.pressGlass)
        .glassCapsule(interactive: true)
        .disabled(isBusy)
        .accessibilityLabel("Invite to \(teamName)")
        .accessibilityIdentifier("sidebar.invite")
    }
}
