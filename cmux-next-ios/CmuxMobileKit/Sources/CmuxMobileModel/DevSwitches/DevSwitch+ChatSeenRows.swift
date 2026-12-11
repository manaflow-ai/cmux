import Foundation

extension DevSwitch {
    /// A row in the reader's viewport that a reload left at an estimated height (past the list's
    /// measure bound, in a turn put in as it was, or where a seek's page opens). `late`: it takes
    /// its height when that lands, on screen. `measured`: it is measured before the frame that
    /// shows it, after each reload has placed the reader and at each scroll step while any row waits.
    public static let chatSeenRows = DevSwitch("chat.seenRows", title: "Chat Rows on Screen Without a Height", default: "late", [
        "late": "Take their height when it lands", "measured": "Measured before they are drawn",
    ])
}
