import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// The first load, before any row is known: skeleton rows and what the wait is for.
struct WorkspacesSkeleton: View {
    var caption = "Loading workspaces…"

    var body: some View {
        // placeholder-ok: only while the first page of a list this phone never listed is read.
        VStack(spacing: Spacing.m) {
            SkeletonList(rows: 6)
                .fixedSize(horizontal: false, vertical: true)
            Text(caption)
                .font(Typeface.meta)
                .foregroundStyle(Palette.label2)
            Spacer(minLength: 0)
        }
        .padding(.top, Spacing.s)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(caption)
        .accessibilityIdentifier("workspaces.loading")
    }
}

/// The list could not load and nothing is kept to show.
struct WorkspacesLoadFailure: View {
    let retry: @MainActor () async -> Void
    @State private var isRetrying = false

    var body: some View {
        EmptyStateView(
            symbol: "cloud", title: "Couldn't load workspaces", message: "Check your connection and try again.",
            primary: StateAction("Retry", isLoading: isRetrying) {
                guard !isRetrying else { return }
                isRetrying = true
                Task {
                    await retry()
                    isRetrying = false
                }
            }
        )
        .accessibilityIdentifier("workspaces.retry")
    }
}

/// No Mac on the account yet: the two steps that bring one, and that the phone is waiting.
struct ConnectMacPage: View {
    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: Sizing.emptyStateSymbol))
                .foregroundStyle(Palette.label)
                .accessibilityHidden(true)
            Text("Connect your Mac")
                .font(Typeface.emptyTitle)
                .foregroundStyle(Palette.label)
                .padding(.top, Spacing.l)
                .padding(.bottom, Spacing.xl)
            VStack(alignment: .leading, spacing: 14) {
                step(1, Text("Sign in to cmux on your Mac with this account."))
                step(2, Text("In cmux on your Mac, turn on \(Text("Settings → Mobile → Allow iPhone Connections").fontWeight(.semibold))."))
                HStack(spacing: 10) {
                    Spinner(.small)
                    Text("Waiting for your Mac…")
                }
                .font(Typeface.rowSubtitle)
                .foregroundStyle(Palette.label2)
                .frame(minHeight: 22)
                .padding(.top, 6)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("connect-mac.status")
            }
            .frame(maxWidth: 340, alignment: .leading)
        }
        .padding(.horizontal, Spacing.xl)
        .frame(maxWidth: .infinity)
        .containerRelativeFrame(.vertical) { height, _ in height * 0.8 }
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspaces.connect-mac")
    }

    private func step(_ number: Int, _ text: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
            Text("\(number)")
                .font(.footnote.weight(.semibold).monospacedDigit())
                .foregroundStyle(Palette.label)
                .frame(width: 22, height: 22)
                .background(Palette.fill.color, in: .circle)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 6 }
            text
                .font(Typeface.body)
                .foregroundStyle(Palette.label)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Why the list has no rows, and the one thing to do about it.
struct WorkspacesEmptyState: View {
    enum Kind: Equatable {
        case search(String)
        /// All Macs, and a Mac that takes a new workspace.
        case none(target: String)
        /// All Macs, none of them connected yet.
        case noneYet
        case asleep
        case macOffline(name: String, presence: String)
        case macFailed(name: String)
        case macNotConnected(name: String)
        case macConnecting(name: String)
        case macEmpty(name: String, canCreate: Bool)
    }

    let kind: Kind
    var create: @MainActor () -> Void = {}
    var connect: @MainActor () -> Void = {}
    var retry: @MainActor () -> Void = {}

    var body: some View {
        switch kind {
        case .search(let text):
            ContentUnavailableView.search(text: text)
        case .none(let target):
            EmptyStateView(symbol: "macwindow", title: "No workspaces yet", message: "New workspaces open right away on \(target).",
                           primary: StateAction("New Workspace", action: create))
                .accessibilityIdentifier("workspaces.empty.all")
        case .noneYet:
            EmptyStateView(symbol: "macwindow", title: "No workspaces yet")
                .accessibilityIdentifier("workspaces.empty.all")
        case .asleep:
            EmptyStateView(symbol: "moon.zzz", title: "Your Macs are asleep", message: "Wake a Mac or open cmux on it to see its workspaces.")
                .accessibilityIdentifier("workspaces.empty.asleep")
        case .macOffline(let name, let presence):
            EmptyStateView(symbol: "moon.zzz", title: "\(name) is offline", message: "\(presence). Open cmux on it to see its workspaces.")
                .accessibilityIdentifier("workspaces.empty.offline")
        case .macFailed(let name):
            EmptyStateView(symbol: "bolt.horizontal.circle", title: "Can't connect to \(name)",
                           message: "\(name) is online, but this iPhone can't reach it.", primary: StateAction("Retry", action: retry))
                .accessibilityIdentifier("workspaces.failed")
        case .macNotConnected(let name):
            EmptyStateView(symbol: "link", title: "\(name) isn't connected", message: "Connect to this Mac to view its workspaces.",
                           primary: StateAction("Connect", action: connect))
                .accessibilityIdentifier("workspaces.empty.not-connected")
        case .macConnecting(let name):
            VStack(spacing: Spacing.m) {
                Spinner()
                Text("Connecting to \(name)…")
                    .font(Typeface.rowSubtitle)
                    .foregroundStyle(Palette.label2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("workspaces.empty.connecting")
        case .macEmpty(let name, let canCreate):
            EmptyStateView(symbol: "macwindow", title: "No workspaces on \(name)",
                           message: canCreate ? "New workspaces open right away." : "\(name) can't take new workspaces from this iPhone yet.",
                           primary: canCreate ? StateAction("New Workspace", action: create) : nil)
                .accessibilityIdentifier("workspaces.empty.mac")
        }
    }
}
