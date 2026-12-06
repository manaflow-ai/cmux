import Foundation

/// One moment in Chief's chat where words were the wrong tool, with the card that replaces them
/// (plans/cmux-next/chief-widgets-DESIGN.md, the ranking). The gallery on the Mac and the iPhone
/// draws every use case from here; `variants` holds two or three directions for the top ones.
public struct ChiefWidgetUseCase: Hashable, Sendable, Identifiable {
    /// One direction: Chief's line above the card and the card.
    public struct Variant: Hashable, Sendable {
        public var name: String
        /// What Chief writes above the card: one short line.
        public var lead: String
        public var widget: ChiefWidget

        public init(name: String, lead: String, widget: ChiefWidget) {
            self.name = name
            self.lead = lead
            self.widget = widget
        }
    }

    public var id: String
    /// Its place in ``ChiefWidgetCatalog/all`` (1 is best), set from ``score``.
    public internal(set) var rank = 0
    public var title: String
    /// What the card is for, one line.
    public var purpose: String
    /// What to look at in its screenshot, one line.
    public var lookAt: String
    /// Messages in Chief's history (Oct 7 to Dec 5, 2026) that match the use case's pattern.
    public var mentions: Int
    /// How much a card helps over words, 1 to 5.
    public var value: Int
    public var variants: [Variant]

    public init(id: String, title: String, purpose: String, lookAt: String, mentions: Int, value: Int, variants: [Variant]) {
        self.id = id
        self.title = title
        self.purpose = purpose
        self.lookAt = lookAt
        self.mentions = mentions
        self.value = value
        self.variants = variants
    }

    /// The rank's score: value times the log of how often it comes up.
    public var score: Double { Double(value) * log1p(Double(mentions)) }
}

/// Every use case, best first.
public struct ChiefWidgetCatalog: Sendable {
    public init() {}

    /// Ranked by score (value times the log of mentions); ties keep the order they are listed in.
    public static let all: [ChiefWidgetUseCase] = (top + work + ops + agents + people)
        .enumerated()
        .sorted { ($0.element.score, -$0.offset) > ($1.element.score, -$1.offset) }
        .enumerated()
        .map { index, entry in
            var useCase = entry.element
            useCase.rank = index + 1
            return useCase
        }

    /// How many the iPhone gallery draws: the top dozen.
    public static let phoneCount = 12

    /// The ones the iPhone gallery draws.
    public static var phone: [ChiefWidgetUseCase] { Array(all.prefix(phoneCount)) }

    /// It is among the iPhone's dozen.
    public static func isOnPhone(_ useCase: ChiefWidgetUseCase) -> Bool { useCase.rank <= phoneCount }

    public static func useCase(_ id: String) -> ChiefWidgetUseCase? { all.first { $0.id == id } }

    // MARK: Small builders the fixtures share.

    /// The main button. With a `detail` line it is the big two-line button.
    static func primary(_ label: String, _ reply: String, detail: String? = nil, symbol: String? = nil,
                        touchID: Bool = false) -> ChiefWidgetAction {
        ChiefWidgetAction(id: "primary", label: label, role: .primary, confirm: touchID ? .touchID : .none, reply: reply,
                          symbol: touchID ? "touchid" : symbol, detail: detail)
    }

    /// The big button that opens something real, as a pull request's "Open dev build": what it opens, the tag or
    /// count under it, an arrow.
    static func openButton(_ label: String, _ detail: String, target: String, symbol: String, reply: String? = nil) -> ChiefWidgetAction {
        ChiefWidgetAction(id: "open", label: label, role: .primary, reply: reply ?? label.lowercased(), symbol: symbol,
                          detail: detail, target: target)
    }

    /// The big red button for a step that deletes or stops something, behind Touch ID.
    static func destroy(_ label: String, _ reply: String, detail: String) -> ChiefWidgetAction {
        ChiefWidgetAction(id: "destroy", label: label, role: .destructive, confirm: .touchID, reply: reply, symbol: "touchid",
                          detail: detail)
    }

    static func quiet(_ id: String, _ label: String, _ reply: String, symbol: String? = nil, target: String? = nil) -> ChiefWidgetAction {
        ChiefWidgetAction(id: id, label: label, role: .secondary, reply: reply, symbol: symbol, target: target)
    }

    static func mergeHold(_ id: String, merge: Bool) -> ChiefWidgetOptionGroup {
        ChiefWidgetOptionGroup(id: id, style: .segmented,
                               options: [ChiefWidgetOption(id: "merge", label: "Merge"), ChiefWidgetOption(id: "hold", label: "Hold")],
                               picked: [merge ? "merge" : "hold"], recommended: merge ? "merge" : "hold")
    }

    static func option(_ id: String, _ label: String, _ detail: String? = nil, value: String? = nil, symbol: String? = nil) -> ChiefWidgetOption {
        ChiefWidgetOption(id: id, label: label, detail: detail, value: value, symbol: symbol)
    }
}
