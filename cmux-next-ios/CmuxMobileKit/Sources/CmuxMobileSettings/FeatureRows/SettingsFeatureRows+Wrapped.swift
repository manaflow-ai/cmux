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
        let presentation = WrappedPresentation(
            source: source, macs: macs, snapshot: WrappedSnapshot.of(workspaces: store.workspaces, macs: macs.count), year: year)
        #if DEBUG
        if let kind = WrappedFixtureSource.requested() ?? (source == nil && DeveloperOptions.mockData ? .full : nil) {
            presentation.source = WrappedFixtureSource(kind: kind, year: year)
            presentation.macs = WrappedFixtureSource.macs
            presentation.snapshot = kind == .empty ? WrappedSnapshot(macs: 1, workspaces: 2, terminals: 3) : WrappedFixtureSource.snapshot
        }
        #endif
        WrappedPresenter.shared.presentation = presentation
    }
}

/// One showing of cmux Wrapped: what it reads, the read itself and the card on screen. It lives in
/// ``WrappedPresenter``, not in a view, so a Settings row SwiftUI rebuilds never starts the story over.
@MainActor
@Observable
final class WrappedPresentation: Identifiable {
    @ObservationIgnored var source: (any WrappedSessionSource)?
    var macs: [(id: String, name: String)]
    var snapshot: WrappedSnapshot
    let year: Int
    let loader = WrappedLoader()
    var cardIndex = 0
    /// The read, owned here and not by a view: a view SwiftUI rebuilds mid-read never cancels it.
    @ObservationIgnored private var reading: Task<Void, Never>?

    /// Reads the year once (again after a failed or cut-short read).
    func load() {
        guard reading == nil else { return }
        reading = Task { [weak self] in
            guard let self else { return }
            await loader.load(source: source, macs: macs, snapshot: snapshot, year: year)
            reading = nil
        }
    }

    /// While the unreachable screen is shown: reads again on a jittered backoff, quietly, until a Mac answers or
    /// the screen goes (cancelling this). Nobody is asked to press Try Again.
    func keepRetrying() async {
        var attempt = 0
        while case .unreachable = loader.state, !Task.isCancelled {
            let delay = WrappedLoader.retryDelay(attempt: attempt, jitter: .random(in: 0...1))
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, reading == nil else { return }
            await loader.load(source: source, macs: macs, snapshot: snapshot, year: year, quiet: true)
            attempt += 1
        }
    }

    /// Stops a read still going (Wrapped closed).
    func cancel() {
        reading?.cancel()
        reading = nil
    }

    init(source: (any WrappedSessionSource)?, macs: [(id: String, name: String)], snapshot: WrappedSnapshot, year: Int) {
        self.source = source
        self.macs = macs
        self.snapshot = snapshot
        self.year = year
    }
}

/// The Wrapped showing, if any: Settings presents it full screen from its own root (``WrappedCoverHost``).
@MainActor
@Observable
final class WrappedPresenter {
    static let shared = WrappedPresenter()
    var presentation: WrappedPresentation?
}

/// Presents ``WrappedPresenter``'s showing over Settings.
struct WrappedCoverHost: ViewModifier {
    @State private var presenter = WrappedPresenter.shared

    func body(content: Content) -> some View {
        content.fullScreenCover(item: $presenter.presentation) { presentation in
            WrappedScreen(presentation: presentation) {
                presentation.cancel()
                presenter.presentation = nil
            }
        }
    }
}

/// The row's icon: the intro card in small, a blue tile with a lime disc and a W.
private struct WrappedTile: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(WrappedInk.blue)
            .overlay(alignment: .topTrailing) {
                Circle().fill(WrappedInk.lime).frame(width: 22, height: 22).offset(x: 7, y: -7)
            }
            .overlay(alignment: .bottomLeading) {
                Text(verbatim: "W")
                    .font(.system(size: 17, weight: .black).width(.compressed))
                    .foregroundStyle(WrappedInk.paper)
                    .padding(.leading, 5)
                    .padding(.bottom, 1)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .frame(width: 30, height: 30)
            .accessibilityHidden(true)
    }
}
#endif
