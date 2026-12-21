public import CmuxNextDesign
public import CmuxNextPalette
import CmuxNextSidebar

/// The Create a Space page's Set Space Background step (Lucas 2026-12-08, after the palette's Set Space Theme step):
/// Same as App, None and Desktop Wallpaper, then every still picture the app's Background setting lists under its
/// collection (the bundled art, the person's own images, the macOS wallpapers), each with its thumbnail in the row's
/// tile and a check on the space's own pick. A value is one `appearance.background` takes, or `inherit` for Same as
/// App. Moving pictures, living and live wallpapers stay in Settings. The App shows the step and runs the picks.
public struct SpaceComposerBackgroundStep {
    public init() {}
    /// The value of Same as App: the space has no background of its own.
    public static let inheritValue = "inherit"
    /// The value of None: no picture behind the space's windows.
    public static let noneValue = "none"

    /// The step for a space whose own background is `current` (nil: Same as App), from the app's background
    /// choices (`BackdropCatalogStore.catalog.choices`). `choose` gets the pick (nil: Same as App). `preview` gets the
    /// highlighted row's value (`.some(nil)`: Same as App), and nil when the step goes, to show the saved one again.
    public static func page(catalog: [BackdropSelection], current: String?,
                            choose: @escaping @MainActor (String?) -> Void,
                            preview: @escaping @MainActor (_ value: String??) -> Void) -> PalettePageSpec {
        PaletteImageChoicePage.make(
            id: "spaceComposer.background", title: SpaceComposerView.setBackgroundTitle,
            placeholder: SpaceComposerView.chooseBackgroundTitle, symbol: "photo",
            choices: choices(catalog), current: current ?? inheritValue,
            choose: { value in choose(value == inheritValue ? nil : value) },
            preview: { value in preview(value.map { $0 == inheritValue ? nil : $0 }) })
    }

    /// What the Background row shows for the space's own `value`: nil for none of its own ("Same as App").
    public static func title(_ value: String?) -> String? {
        guard let value else { return nil }
        if value == noneValue { return SpaceComposerView.backgroundNoneTitle }
        return BackdropSelection(id: value)?.title ?? value
    }

    static func choices(_ catalog: [BackdropSelection]) -> [PaletteImageChoice] {
        let first = PaletteSection(id: "background", title: SpaceComposerView.backgroundTitle, order: 0)
        var rows = [
            PaletteImageChoice(id: inheritValue, title: SpaceComposerView.sameAsAppTitle, section: first, symbol: "macwindow"),
            PaletteImageChoice(id: noneValue, title: SpaceComposerView.backgroundNoneTitle, section: first, symbol: "circle.slash"),
            PaletteImageChoice(id: BackdropSelection.desktopID, title: BackdropSelection.desktop.title, section: first, symbol: "menubar.dock.rectangle"),
        ]
        var sections: [String: PaletteSection] = [:]
        for selection in catalog where !selection.isVideo {
            switch selection {
            case .art, .file, .system: break
            default: continue
            }
            guard let group = selection.pickerCollection else { continue }
            let section = sections[group.id] ?? PaletteSection(id: group.id, title: group.title, order: sections.count + 1)
            sections[group.id] = section
            rows.append(PaletteImageChoice(id: selection.id, title: selection.title, section: section, symbol: "photo",
                                           imageURL: { selection.thumbnailURL }))
        }
        return rows
    }
}
