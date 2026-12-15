#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

extension SettingsFeatureRows {
    /// cmux Wrapped: the person's year in cmux as story cards (``WrappedScreen``), full screen.
    static let wrapped = SettingsFeatureRows(id: "wrapped", placement: .top) { context in
        AnyView(WrappedRow(store: context.store))
    }
}

/// Where Wrapped reads the account's sessions: the shell's live backend (set with
/// ``SwiftUI/View/cmuxWrappedSource(_:)``). Nil in mock mode and while signed out.
private struct WrappedSourceKey: EnvironmentKey {
    static let defaultValue: (any WrappedSessionSource)? = nil
}

extension EnvironmentValues {
    var wrappedSource: (any WrappedSessionSource)? {
        get { self[WrappedSourceKey.self] }
        set { self[WrappedSourceKey.self] = newValue }
    }
}

extension View {
    /// Gives Settings' cmux Wrapped the backend it reads the account's Macs through.
    public func cmuxWrappedSource(_ source: (any WrappedSessionSource)?) -> some View {
        environment(\.wrappedSource, source)
    }
}

/// Settings' cmux Wrapped row: a hue tile and the year; opens Wrapped full screen.
private struct WrappedRow: View {
    let store: AppStore
    @Environment(\.wrappedSource) private var source
    @State private var presented: WrappedPresentation?
    #if DEBUG
    @MainActor private static var openedAtLaunch = false
    #endif

    /// The year Wrapped is about: last year's in January, this year's from February on.
    static func year(now: Date = Date(), calendar: Calendar = .current) -> Int {
        let parts = calendar.dateComponents([.year, .month], from: now)
        return (parts.month ?? 12) == 1 ? (parts.year ?? 2026) - 1 : (parts.year ?? 2026)
    }

    var body: some View {
        Button { present() } label: {
            HStack(spacing: CmuxMobileListColumn.groupedGap) {
                WrappedTile()
                VStack(alignment: .leading, spacing: 2) {
                    Text(wl("cmux Wrapped \(String(Self.year()))"))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(theme.colors.label)
                    Text(wl("Your year in agents, projects and streaks"))
                        .font(.footnote)
                        .foregroundStyle(theme.colors.label2)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(theme.colors.label3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.wrapped")
        .fullScreenCover(item: $presented) { presentation in
            WrappedScreen(source: presentation.source, macs: presentation.macs, snapshot: presentation.snapshot,
                          year: presentation.year) { presented = nil }
        }
        .onAppear {
            #if DEBUG
            // Once per launch: the row appears again when Wrapped closes.
            if ProcessInfo.processInfo.arguments.contains("-cmux-mobile-wrapped"), !Self.openedAtLaunch {
                Self.openedAtLaunch = true
                present()
            }
            #endif
        }
    }

    private func present() {
        let year = Self.year()
        let macs = MacRoster.acrossTeams(store.teams, activeTeamID: store.activeTeamID).map { (id: $0.id, name: $0.name) }
        var presentation = WrappedPresentation(
            source: source, macs: macs, snapshot: WrappedSnapshot.of(workspaces: store.workspaces, macs: macs.count), year: year)
        #if DEBUG
        if let kind = WrappedFixtureSource.requested() ?? (source == nil && DeveloperOptions.mockData ? .full : nil) {
            presentation.source = WrappedFixtureSource(kind: kind, year: year)
            presentation.macs = WrappedFixtureSource.macs
            presentation.snapshot = kind == .empty ? WrappedSnapshot(macs: 1, workspaces: 2, terminals: 3) : WrappedFixtureSource.snapshot
        }
        #endif
        presented = presentation
    }
}

private struct WrappedPresentation: Identifiable {
    let id = UUID()
    var source: (any WrappedSessionSource)?
    var macs: [(id: String, name: String)]
    var snapshot: WrappedSnapshot
    var year: Int
}

/// The row's icon: the summary card's two hues, a prompt glyph on top.
private struct WrappedTile: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WrappedPalette.of(.summary, scheme: .dark)
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(LinearGradient(colors: palette.hues, startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                Text(verbatim: "❯")
                    .font(.system(size: 16, weight: .black, design: .monospaced))
                    .foregroundStyle(.black.opacity(0.85))
            }
            .frame(width: 30, height: 30)
            .accessibilityHidden(true)
    }
}
#endif
