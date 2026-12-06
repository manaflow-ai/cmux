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
    public var rank: Int
    public var title: String
    /// What the card is for, one line.
    public var purpose: String
    /// What to look at in its screenshot, one line.
    public var lookAt: String
    /// Messages in Chief's history (Oct 7 to Dec 5, 2026) that match the use case's pattern.
    public var mentions: Int
    /// How much a card helps over words, 1 to 5.
    public var value: Int
    /// The iPhone gallery draws it too (the top ten).
    public var onPhone: Bool
    public var variants: [Variant]

    public init(id: String, rank: Int, title: String, purpose: String, lookAt: String, mentions: Int, value: Int,
                onPhone: Bool = false, variants: [Variant]) {
        self.id = id
        self.rank = rank
        self.title = title
        self.purpose = purpose
        self.lookAt = lookAt
        self.mentions = mentions
        self.value = value
        self.onPhone = onPhone
        self.variants = variants
    }

    /// The rank's score: value times the log of how often it comes up.
    public var score: Double { Double(value) * log1p(Double(mentions)) }
}

/// Every use case, best first.
public struct ChiefWidgetCatalog: Sendable {
    public init() {}

    public static let all: [ChiefWidgetUseCase] = (top + work + ops).sorted { $0.rank < $1.rank }

    /// The ten the iPhone gallery draws.
    public static var phone: [ChiefWidgetUseCase] { all.filter(\.onPhone) }

    public static func useCase(_ id: String) -> ChiefWidgetUseCase? { all.first { $0.id == id } }

    // MARK: Small builders the fixtures share.

    static func primary(_ label: String, _ reply: String, symbol: String? = nil, touchID: Bool = false) -> ChiefWidgetAction {
        ChiefWidgetAction(id: "primary", label: label, role: .primary, confirm: touchID ? .touchID : .none, reply: reply, symbol: symbol)
    }

    static func quiet(_ id: String, _ label: String, _ reply: String) -> ChiefWidgetAction {
        ChiefWidgetAction(id: id, label: label, role: .secondary, reply: reply)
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
