import CmuxNextActions
import CmuxNextDesign
import CmuxNextSettings
import Foundation
import Testing

/// Every Appearance and Sidebar toggle and choice on the Settings page changes what the app draws from. "Sidebar
/// background doesn't work when I change it" (2026-12-08) was one of several appearance settings a person could
/// change with nothing following, so this walks the schema rather than one row: each non-default value of each
/// `appearance.*` and `sidebar.*` toggle or choice, loaded the way a settings load applies it, must change the
/// applied design (``DesignSettings``, every stored property, on a fresh instance so no other test's load leaks in).
/// A row that applies somewhere else is listed in ``appliedElsewhere`` with where, so a new row that reaches
/// nothing fails here. Rendered-view checks for single rows live in their own suites (`SidebarSurfaceTests`).
@MainActor struct AppearanceSettingsReachTheAppTests {
    /// Rows the applier hands to another owner than the design, and that owner.
    static let appliedElsewhere: [String: String] = [:]

    /// The rows walked: Appearance and Sidebar toggles and choices a person sees on the Settings page.
    static var rows: [SettingDescriptor] {
        SettingsSchema.all.filter { row in
            guard row.isShownOnSettingsPage, row.id.hasPrefix("appearance.") || row.id.hasPrefix("sidebar.") else { return false }
            switch row.kind {
            case .toggle, .choice: return appliedElsewhere[row.id] == nil
            default: return false
            }
        }
    }

    /// Each value of `row` other than its default.
    static func otherValues(_ row: SettingDescriptor) -> [JSONValue] {
        switch row.kind {
        case .toggle: return [.bool(!(row.defaultValue?.boolValue ?? false))]
        case let .choice(choices): return choices.map { JSONValue.string($0.value) }.filter { $0 != row.defaultValue }
        default: return []
        }
    }

    /// `value` at `path` in an otherwise empty file.
    static func root(_ path: [String], _ value: JSONValue) -> JSONValue {
        path.reversed().reduce(value) { inner, key in .object([key: inner]) }
    }

    /// What the app draws from after a load of `root`, as text: every stored property of a fresh design the
    /// applier wrote.
    static func applied(_ root: JSONValue, registry: ActionRegistry) -> String {
        let design = DesignSettings()
        let snapshot = CmuxConfigSnapshot.parse(root, validDensities: SettingsApplier.validDensities, validMetrics: SettingsApplier.validMetrics)
        _ = SettingsApplier(design: design, registry: registry).apply(snapshot)
        let properties = Mirror(reflecting: design).children.compactMap { child -> String? in
            guard let label = child.label, label != "_$observationRegistrar" else { return nil }
            return "\(label)=\(String(reflecting: child.value))"
        }
        return properties.sorted().joined(separator: "\n")
    }

    @Test func everyAppearanceAndSidebarChoiceChangesWhatTheAppDraws() {
        let registry = ActionRegistry.standard()
        // The applier also sets a few process-wide inputs; leave them as an empty file has them.
        defer { _ = Self.applied(.object([:]), registry: registry) }
        let base = Self.applied(.object([:]), registry: registry)
        var unapplied: [String] = []
        for row in Self.rows {
            for value in Self.otherValues(row) where Self.applied(Self.root(row.path, value), registry: registry) == base {
                unapplied.append("\(row.id) = \(value)")
            }
        }
        #expect(!Self.rows.isEmpty)
        #expect(unapplied.isEmpty, "these settings change nothing the app draws from:\n\(unapplied.joined(separator: "\n"))")
    }
}
