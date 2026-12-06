import CoreGraphics

/// The tab drawer's geometry and what goes where in it (`TabDrawer`): the active chip's capsule in
/// the top bar opens into a card nearly as wide as the screen, and closes back into the chip.
struct TabDrawerLayout: Equatable {
    /// The card's gap from the screen's side edges.
    static let sideMargin: CGFloat = 6
    /// How far the card's top sits above the chip's.
    static let topLift: CGFloat = 5
    /// The card's widest: a landscape phone or an iPad gets a card this wide, centered on the chip,
    /// not a band across the screen.
    static let maxWidth: CGFloat = 430
    /// The open card's corner radius; the chip's own is half its height.
    static let radius: CGFloat = 24
    /// The quick buttons under the header: at most this many.
    static let quickCount = 4

    /// The chip's capsule, in the screen's coordinates.
    var chip: CGRect
    /// The open card.
    var card: CGRect

    /// - Parameters:
    ///   - chip: the active chip's capsule.
    ///   - size: the screen.
    ///   - bottomLimit: the lowest the card may reach (above the keyboard or the home indicator).
    ///   - contentHeight: the card's full height; a taller one than fits scrolls.
    init(chip: CGRect, size: CGSize, bottomLimit: CGFloat, contentHeight: CGFloat) {
        self.chip = chip
        let width = max(chip.width, min(size.width - 2 * Self.sideMargin, Self.maxWidth))
        let x = min(max(Self.sideMargin, chip.midX - width / 2), max(Self.sideMargin, size.width - Self.sideMargin - width))
        let top = max(2, chip.minY - Self.topLift)
        let height = max(chip.height, min(contentHeight, bottomLimit - top))
        card = CGRect(x: x, y: top, width: width, height: height)
    }

    /// The card's frame when `expanded`, the chip's when not.
    func frame(expanded: Bool) -> CGRect { expanded ? card : chip }

    /// The rows the menu marked as quick buttons (`TabsKitMenuItem.quickTitle`), in the menu's
    /// order, and the rows left in each group. At most `quickCount` buttons: a marked row past
    /// them stays a row. Fewer than two marked rows: no buttons, every row stays a row (one button
    /// alone would be a row drawn wide).
    static func split<Item>(_ groups: [[Item]], isQuick: (Item) -> Bool, id: (Item) -> String) -> (quick: [Item], rows: [[Item]]) {
        let quick = Array(groups.joined().filter(isQuick).prefix(quickCount))
        guard quick.count >= 2 else { return ([], groups.filter { !$0.isEmpty }) }
        let taken = Set(quick.map(id))
        let rows = groups.map { $0.filter { !taken.contains(id($0)) } }.filter { !$0.isEmpty }
        return (quick, rows)
    }
}
