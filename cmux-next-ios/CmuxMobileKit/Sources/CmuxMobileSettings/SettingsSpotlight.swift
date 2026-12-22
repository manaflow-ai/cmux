#if os(iOS)
import CmuxMobileDesign
import Observation
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The Settings row being pointed at: its page scrolls to it and it is tinted for a moment. Voice opens a
/// setting this way; it never changes one.
@MainActor
@Observable
public final class SettingsSpotlight {
    public static let shared = SettingsSpotlight()

    /// The row's ``SettingsPlace/id``, and a count so the same row can be asked for twice.
    public private(set) var row: String?
    private(set) var request = 0
    /// The rows drawn so far on the page showing (tests: every place has a row).
    @ObservationIgnored public private(set) var drawn: Set<String> = []

    static let shown: Duration = .seconds(2)

    public func show(_ row: String) {
        self.row = row
        request += 1
    }

    func drew(_ id: String) { drawn.insert(id) }

    func clear(_ request: Int) {
        if self.request == request { row = nil }
    }
}

extension View {
    /// Marks a page's row as `id` (a ``SettingsPlace/id``), so ``SettingsSpotlight`` can scroll to it.
    func settingsRow(_ id: String) -> some View { modifier(SettingsSpotlitRow(place: id)) }
}

private struct SettingsSpotlitRow: ViewModifier {
    let place: String
    private let spotlight = SettingsSpotlight.shared

    func body(content: Content) -> some View {
        content
            .id(place)
            .listRowBackground(spotlight.row == place ? theme.colors.accent.color.opacity(0.22) : nil)
            .onAppear { spotlight.drew(place) }
    }
}

/// A Settings page that follows ``SettingsSpotlight``: the row asked for comes to the middle, once the page
/// is on screen.
struct SettingsSpotlightPage<Page: View>: View {
    @ViewBuilder let page: Page
    private let spotlight = SettingsSpotlight.shared

    var body: some View {
        ScrollViewReader { proxy in
            page.task(id: spotlight.request) {
                guard let row = spotlight.row else { return }
                let request = spotlight.request
                // The list has its rows a layout after the page appears.
                await Task.yield()
                withAnimation(theme.motion.gentle.animation.unlessReduceMotion) { proxy.scrollTo(row, anchor: .center) }
                try? await Task.sleep(for: SettingsSpotlight.shown)
                guard !Task.isCancelled else { return }
                withAnimation(theme.motion.gentle.animation.unlessReduceMotion) { spotlight.clear(request) }
            }
        }
    }
}
#endif
