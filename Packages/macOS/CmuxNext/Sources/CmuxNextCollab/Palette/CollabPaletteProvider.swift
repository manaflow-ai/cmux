public import CmuxNextActions
public import CmuxNextPalette
public import Foundation

/// Native `⌘⇧P` Command Palette option picker for `Teams & Channels…`.
///
/// Mirrors cmux's native choice-picker submenu pattern (`SettingsPaletteProvider.valuesPage` / `PalettePageSpec`):
/// - Searchable even while `Off` (`showsItemsForEmptyQuery = false`, `isDemoted = false`).
/// - Opens a native submenu listing `Off` (default) + integrated sidebar variants only.
/// - Shows a native radio indicator (`circle.inset.filled` vs `circle`) and active checkmark (`✓`) on the current choice.
/// - Supports full keyboard navigation, mouse click, and `Escape` to cancel without side effects.
@MainActor
public final class CollabPaletteProvider: PaletteProvider {
    public let id = "collab.teamsAndChannels"
    public let showsItemsForEmptyQuery = false

    private let currentVariant: @MainActor () -> CollabSidebarVariant
    private let onPreview: @MainActor (CollabSidebarVariant?) -> Void
    private let onSelect: @MainActor (CollabSidebarVariant) -> Void

    public init(
        currentVariant: @escaping @MainActor () -> CollabSidebarVariant,
        onPreview: @escaping @MainActor (CollabSidebarVariant?) -> Void,
        onSelect: @escaping @MainActor (CollabSidebarVariant) -> Void
    ) {
        self.currentVariant = currentVariant
        self.onPreview = onPreview
        self.onSelect = onSelect
    }

    nonisolated deinit {}

    public var immediateItems: [PaletteItem]? { [rootItem()] }
    public func items() async -> [PaletteItem] { [rootItem()] }

    /// Root `⌘⇧P` command row (`Teams & Channels…`) pushing the native option picker submenu.
    public func rootItem() -> PaletteItem {
        let current = currentVariant()
        let readCurrent = currentVariant
        let preview = onPreview
        let select = onSelect
        var item = PaletteItem(
            id: "collab:teamsAndChannels",
            title: CollabStrings.palettePickerMenuTitle,
            subtitle: CollabStrings.palettePickerSubtitle,
            accessory: CollabStrings.variantTitle(current),
            symbol: current.isEnabled ? "number.square.fill" : "number.square",
            section: RegistryPaletteProvider.section(for: .settings),
            keywords: [
                "teams", "channels", "teams and channels", "collab", "collaboration",
                "sidebar", "multiplayer", "shared", "workspace", "presence", "slack",
                "off", "integrated", "compact", "quiet", "variant", "style",
            ],
            isEnabled: true,
            primary: PaletteCommand(
                id: "choose",
                title: CollabStrings.palettePickerMenuTitle,
                symbol: "return",
                effect: .deferred {
                    .push(Self.variantsPage(
                        current: readCurrent(),
                        onPreview: preview,
                        onSelect: select
                    ))
                }
            ),
            frecencyKey: "collab:teamsAndChannels"
        )
        item.isDemoted = false
        return item
    }

    /// Native `⌘⇧P` submenu listing `Off` (default) and integrated sidebar variants with radio indicators.
    public static func variantsPage(
        current: CollabSidebarVariant,
        onPreview: @escaping @MainActor (CollabSidebarVariant?) -> Void,
        onSelect: @escaping @MainActor (CollabSidebarVariant) -> Void
    ) -> PalettePageSpec {
        let section = PaletteSection(id: "collab-variants", title: CollabStrings.palettePickerTitle, order: 0)
        let items: [PaletteItem] = CollabSidebarVariant.allCases.map { variant in
            let isCurrent = variant == current
            var item = PaletteItem(
                id: Self.optionID(for: variant),
                title: CollabStrings.variantTitle(variant),
                subtitle: CollabStrings.variantSubtitle(variant),
                accessory: isCurrent ? "✓" : nil,
                symbol: isCurrent ? "circle.inset.filled" : "circle",
                section: section,
                keywords: variant.paletteKeywords,
                isEnabled: true,
                primary: PaletteCommand(
                    id: "choose",
                    title: CollabStrings.paletteChoose,
                    symbol: "return",
                    effect: .perform { onSelect(variant) }
                ),
                frecencyKey: nil
            )
            item.isDemoted = false
            return item
        }
        var page = PalettePageSpec(
            id: "collab:teamsAndChannels.variants",
            title: CollabStrings.palettePickerTitle,
            placeholder: CollabStrings.palettePickerPlaceholder,
            symbol: "number.square",
            providers: [StaticPaletteProvider(id: "collab-variants", items: items)],
            keepsSectionOrder: true,
            emptyQuerySelection: CollabSidebarVariant.allCases.firstIndex(of: current) ?? 0,
            emptyQuerySelectionID: Self.optionID(for: current)
        )
        page.onHighlight = { item in
            onPreview(item.flatMap(Self.variant(for:)))
        }
        page.onLeave = {
            onPreview(nil)
        }
        return page
    }

    /// Stable palette row ID for a variant choice.
    public static func optionID(for variant: CollabSidebarVariant) -> String {
        "option:\(variant.rawValue)"
    }

    /// Parses a variant choice back from a submenu row item.
    public static func variant(for item: PaletteItem) -> CollabSidebarVariant? {
        guard item.id.hasPrefix("option:") else { return nil }
        return CollabSidebarVariant(rawValue: String(item.id.dropFirst("option:".count)))
    }
}
