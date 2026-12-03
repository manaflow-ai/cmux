import CmuxCore
import CmuxDesignSystem
import SwiftUI

/// What a feature can ask the shell to do. The shell sets these; a feature only calls them, so no
/// feature knows another feature or the shell's layout.
public struct ShellActions: Sendable {
    /// Opens the team switcher.
    public var openTeams: @MainActor @Sendable () -> Void
    /// Shows a toast over the current tab.
    public var showToast: @MainActor @Sendable (Toast) -> Void

    public init(
        openTeams: @escaping @MainActor @Sendable () -> Void = {},
        showToast: @escaping @MainActor @Sendable (Toast) -> Void = { _ in }
    ) {
        self.openTeams = openTeams
        self.showToast = showToast
    }
}

extension EnvironmentValues {
    @Entry public var shellActions = ShellActions()
}

/// The Teams button every tab root carries at its leading edge.
public struct TeamsToolbarItem: ToolbarContent {
    @Environment(\.shellActions) private var shell

    public init() {}

    public var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button { shell.openTeams() } label: { Label("Teams", systemImage: "line.3.horizontal") }
        }
    }
}

extension View {
    /// A tab root's chrome: an inline title, a ground (the plain one unless `grouped`), and the Teams button.
    public func tabRootChrome(_ title: LocalizedStringKey, grouped: Bool = false) -> some View {
        modifier(TabRootChrome(title: title, grouped: grouped))
    }
}

private struct TabRootChrome: ViewModifier {
    let title: LocalizedStringKey
    let grouped: Bool
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content
            .background(grouped ? theme.colors.backgroundGrouped : theme.colors.background)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { TeamsToolbarItem() }
    }
}

extension Date {
    /// The short time a row shows: the time today, the weekday this week, else the date.
    public func rowTimestamp(now: Date = .now, calendar: Calendar = .current) -> String {
        if calendar.isDate(self, inSameDayAs: now) {
            return formatted(date: .omitted, time: .shortened)
        }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: self), to: calendar.startOfDay(for: now)).day, days < 7 {
            return days == 1 ? String(localized: "Yesterday") : formatted(.dateTime.weekday(.wide))
        }
        return formatted(date: .numeric, time: .omitted)
    }
}

extension Activity {
    /// The status dot for this activity; nil when there is nothing to say.
    public var tone: StatusTone? {
        switch self {
        case .idle: nil
        case .working: .working
        case .needsYou: .needsYou
        case .finished: .online
        case .failed: .failed
        }
    }
}
