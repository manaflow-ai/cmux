import AppKit
import CmuxNextDesign

/// What the id diff in ``PaletteListView/setSections(_:)`` compares: a header's key, and whether a kept row draws the same.
extension PaletteListView {
    static func headerKey(_ sectionID: String) -> String { "\u{1}header:\(sectionID)" }

    /// Whether two rows draw the same (what `PaletteRowCell.configure` reads).
    static func drawsSame(_ a: DisplayRow, _ b: DisplayRow) -> Bool {
        switch (a, b) {
        case (.header(let x), .header(let y)): x == y
        case (.item(let x), .item(let y)): RowLook(x) == RowLook(y)
        default: false
        }
    }

    /// What a result row draws.
    private struct RowLook: Equatable {
        var title: String, subtitle: String?, accessory: String?, symbol: String?, brand: String?
        var image: ObjectIdentifier?, keycaps: [String]?, swatches: [ThemeRGB], fontFamily: String?
        var ball: PaletteBall?, highlights: [Int], subtitleHighlights: [Int], toggleState: Bool?, isEnabled: Bool

        init(_ row: PaletteRow) {
            let item = row.item
            title = item.title
            subtitle = item.subtitle
            accessory = item.accessory
            symbol = item.symbol
            brand = item.brand
            image = item.image.map { ObjectIdentifier($0) }
            keycaps = item.keycaps
            swatches = item.swatches
            fontFamily = item.fontFamily
            ball = item.ball
            highlights = row.highlights
            subtitleHighlights = item.subtitleHighlights
            toggleState = item.toggleState
            isEnabled = item.isEnabled
        }
    }
}
