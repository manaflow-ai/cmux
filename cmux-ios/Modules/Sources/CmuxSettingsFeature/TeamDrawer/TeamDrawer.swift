import CmuxDesignSystem
import CmuxDomain
import CmuxPagedList
import SwiftUI

/// The team drawer's page (docs/team-drawer.md): a "Teams" header, the account's teams with
/// their avatars and their Macs' presence dots, and Invite (to the active team, never the
/// personal space) at the bottom trailing edge. Team switching only: another team is invited
/// from its row's menu.
///
/// The shell puts it under the tabs and pushes the tabs aside to show it. The drawer knows
/// nothing of that: it tells the shell a switch is coming (`willSwitch`), asks to be closed
/// (`close`), and hands it what to say (`notify`).
public struct TeamDrawer: View {
    let session: any SessionService
    let macs: any MacDirectory
    let willSwitch: @MainActor () -> Void
    let close: @MainActor () -> Void
    let notify: @MainActor (Toast) -> Void
    @State private var creatingTeam = false
    @State private var joiningTeam = false
    @State private var newTeamName = ""
    @State private var inviteLink = ""
    /// The team the invite question is up for.
    @State private var inviting: Team?
    @State private var inviteEmail = ""
    @State private var isSendingInvite = false

    /// - Parameters:
    ///   - willSwitch: The person picked another team: called before the change, while the old
    ///     team's screens still show.
    ///   - close: Closes the drawer.
    ///   - notify: Shows a short message over the app (an invitation sent, a failure).
    public init(
        session: any SessionService,
        macs: any MacDirectory,
        willSwitch: @escaping @MainActor () -> Void,
        close: @escaping @MainActor () -> Void,
        notify: @escaping @MainActor (Toast) -> Void
    ) {
        self.session = session
        self.macs = macs
        self.willSwitch = willSwitch
        self.close = close
        self.notify = notify
    }

    private var canInvite: Bool { session.teamCapabilities.contains(.invite) }
    private var canAddTeams: Bool { session.teamCapabilities.contains(.membership) }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TeamDrawerHeader(showsAdd: canAddTeams, create: { creatingTeam = true }, join: { joiningTeam = true })
            if session.teams.isEmpty {
                // 16 pt under the header, where the first row would start.
                emptyState.padding(.top, Spacing.l)
            } else {
                list
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.bg.color.ignoresSafeArea())
        .alert("Create team", isPresented: $creatingTeam) {
            TextField("Team name", text: $newTeamName)
                // Names are code-like: no autocorrect, no capitals.
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("Cancel", role: .cancel) { newTeamName = "" }
            Button("Create") { createTeam() }
                .keyboardShortcut(.defaultAction)
        } message: {
            Text("Teams share Macs and workspaces.")
        }
        .alert("Join with invite link", isPresented: $joiningTeam) {
            TextField("Invite link", text: $inviteLink)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
            Button("Cancel", role: .cancel) { inviteLink = "" }
            Button("Join") { joinTeam() }
                .keyboardShortcut(.defaultAction)
        }
        .alert("Invite to \(inviting?.name ?? "team")", isPresented: invitingShown) {
            TextField("Email", text: $inviteEmail)
                .textInputAutocapitalization(.never)
                .keyboardType(.emailAddress)
            Button("Cancel", role: .cancel) { inviteEmail = "" }
            Button("Send") { sendInvite() }
                .keyboardShortcut(.defaultAction)
        } message: {
            Text("They'll get an email invitation to join.")
        }
    }

    private var emptyState: TeamDrawerEmptyState {
        var create: (@MainActor () -> Void)?
        if canAddTeams { create = { creatingTeam = true } }
        return TeamDrawerEmptyState(phase: session.teamsPhase, create: create)
    }

    private var list: some View {
        let active = session.activeTeamID
        let items = session.teams.map {
            TeamDrawerItem(team: $0, isSelected: $0.id == active, macsOnline: macsOnline(in: $0))
        }
        return PagedList(direction: .down, items: items, phase: .loaded, edge: .end, loadMore: {}, retry: {}) { item in
            row(item)
        }
        // The header names the list; no second "Teams" label, 16 pt above the first row.
        .pagedHeader { Color.clear.frame(height: Spacing.l) }
        .pagedIdentifier("sidebar.teams")
        // The drawer's bottom toolbar: Invite at the trailing edge, over the list's end, at the
        // tab bar's line.
        .safeAreaInset(edge: .bottom, spacing: 0) { inviteBar }
    }

    private func row(_ item: TeamDrawerItem) -> TeamDrawerRow {
        var invite: (@MainActor () -> Void)?
        // The personal space is just you: nobody to invite.
        if canInvite, !item.team.isPersonal {
            invite = { inviting = item.team }
        }
        return TeamDrawerRow(item: item, invite: invite, select: { select(item) })
    }

    @ViewBuilder private var inviteBar: some View {
        if canInvite, let team = session.activeTeam, !team.isPersonal {
            HStack {
                Spacer(minLength: 0)
                TeamInviteButton(teamName: team.name, isBusy: isSendingInvite) { inviting = team }
            }
            .padding(.horizontal, Spacing.xl)
            .padding(.bottom, Spacing.s)
        }
    }

    /// A team's Macs, online or not: what the session knows of the team, else the Mac directory
    /// for the active team (it lists the active team's Macs).
    private func macsOnline(in team: Team) -> [Bool]? {
        if let known = team.macsOnline { return known }
        guard team.id == session.activeTeamID, macs.phase == .loaded else { return nil }
        return macs.macs.map(\.link.isOnline)
    }

    private var invitingShown: Binding<Bool> {
        Binding(get: { inviting != nil }, set: { if !$0 { inviting = nil } })
    }

    /// A row tap: a selection tick, the highlight moves, the drawer closes and the app crossfades
    /// to the new team. A tap on the active team only closes.
    private func select(_ item: TeamDrawerItem) {
        guard !item.isSelected else {
            close()
            return
        }
        Haptics.selection()
        switchTeam(to: item.team.id)
    }

    private func switchTeam(to id: Team.ID) {
        willSwitch()
        close()
        Task { await session.selectTeam(id) }
    }

    private func createTeam() {
        let name = newTeamName.trimmingCharacters(in: .whitespacesAndNewlines)
        newTeamName = ""
        guard canAddTeams, !name.isEmpty else { return }
        Task {
            do throws(UserFacingError) {
                let team = try await session.createTeam(named: name)
                Haptics.success()
                switchTeam(to: team.id)
            } catch {
                fail(error)
            }
        }
    }

    private func joinTeam() {
        let link = inviteLink
        inviteLink = ""
        guard canAddTeams else { return }
        Task {
            do throws(UserFacingError) {
                try await session.joinTeam(inviteLink: link)
                notify(Toast("Joined the team", symbol: "checkmark"))
                Haptics.success()
            } catch {
                fail(error)
            }
        }
    }

    private func sendInvite() {
        let address = inviteEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        inviteEmail = ""
        guard canInvite, let team = inviting, !address.isEmpty, !isSendingInvite else { return }
        isSendingInvite = true
        Task {
            defer { isSendingInvite = false }
            do throws(UserFacingError) {
                try await session.invite(email: address, to: team.id)
                notify(Toast("Invitation sent to \(address)", symbol: "envelope"))
                Haptics.success()
            } catch {
                fail(error)
            }
        }
    }

    private func fail(_ error: UserFacingError) {
        notify(Toast(error.title, symbol: "exclamationmark.circle"))
        Haptics.error()
    }
}
