public import CmuxNextDesignTokens

/// Where the "cmux Updated!" card shows the update's changes (Debug Settings
/// `sidebar.updatedCard.preview`).
///
/// Leo 2026-12-11, on the What's New hover: the shipped look keeps the quick-access list in the
/// card, where it can scroll through the full update without opening another surface. The beside
/// popover and the other looks remain available to compare.
public nonisolated enum UpdatedCardPreviewMode: String, Sendable, CaseIterable, Hashable, TunableChoice {
    /// Resting on the card opens its changes beside the sidebar, in the hover card window: the
    /// header (the full version, What's New), then each change's title and detail.
    case beside
    /// The same popover with each change's title alone.
    case besideTitles = "beside-titles"
    /// The card's second line is the full version; resting on it opens the changes beside it.
    case version
    /// No change list: the card's second line is "See What's New ↗", and the card opens the page.
    case quiet
    /// The list grows up out of the card over the sidebar's rows (the look before).
    case above

    /// The look that ships.
    public static let shipped: UpdatedCardPreviewMode = .above

    /// Whether the changes open in the hover card window beside the sidebar.
    public var opensBeside: Bool {
        switch self {
        case .beside, .besideTitles, .version: true
        case .quiet, .above: false
        }
    }

    public var tunableTitle: String {
        switch self {
        case .beside: "Beside the sidebar (popover)"
        case .besideTitles: "Beside the sidebar, titles only"
        case .version: "Full version on the card, popover beside"
        case .quiet: "No list: See What's New"
        case .above: "Scrollable list in the card"
        }
    }

    public static let tunable = Tunable<UpdatedCardPreviewMode>.choice(
        "sidebar.updatedCard.preview", .sidebar, "Updated card changes",
        help: "Where the \"cmux Updated!\" card shows the update's changes: in a scrollable list in the card, in a popover beside the sidebar, with the full version on the card, or not at all. Applies to the next card that shows.",
        default: .shipped, code: "UpdatedCardPreviewMode.tunable")
}
