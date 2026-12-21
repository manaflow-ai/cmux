import Foundation

extension PaletteModel {
    /// Footer title for Return: what it does, and to what when the row's own subject is the target
    /// ("Switch to Tab “Fix the login bug”"). A command row's title is already its outcome.
    public var primaryTitle: String? {
        guard let item = selectedItem, item.isEnabled else { return nil }
        return item.primary.namesRow ? PaletteStrings.primaryNamingRow(item.primary.title, item.title) : item.primary.title
    }

    /// The footer's scope hints one by one, the prefix apart from a short title ("," and "Settings"), so the footer
    /// draws the two in different inks (Lucas 2026-12-07: a more concise footer). Empty when `prefixHints` is nil.
    var prefixHintItems: [PaletteFooterHint] {
        guard prefixHints != nil else { return [] }
        return navigation.graph.children(of: .root).compactMap { scope in
            guard let prefix = scope.prefix else { return nil }
            let title = scope.id == PaletteScopeID.settings ? PaletteStrings.footHintSettings : scope.title
            return PaletteFooterHint(prefix: prefix, title: title)
        }
    }
}
