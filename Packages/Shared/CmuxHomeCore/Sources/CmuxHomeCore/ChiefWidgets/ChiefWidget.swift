import Foundation

/// One card Chief composes in its chat (plans/cmux-next/chief-widgets-DESIGN.md): a title, a quiet
/// subtitle, a column of blocks built from a small set of primitives, and at most one primary action.
/// Chief emits it as JSON beside its words; each app draws it natively (AppKit glass on the Mac,
/// SwiftUI glass on the iPhone). A tap never runs anything itself: it sends the action's `reply`
/// back to Chief as the person's answer, with the picks of every option group and toggle.
public struct ChiefWidget: Codable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var subtitle: String?
    /// An SF Symbol name for the card's leading glyph.
    public var symbol: String?
    public var tone: ChiefWidgetTone
    public var blocks: [ChiefWidgetBlock]
    /// The button bar. The app draws one ``ChiefWidgetAction/Role/primary`` at most; the rest are quiet.
    public var actions: [ChiefWidgetAction]
    /// One small line under the buttons ("Default picked: …", "Expires Dec 7").
    public var footnote: String?

    public init(id: String, title: String, subtitle: String? = nil, symbol: String? = nil, tone: ChiefWidgetTone = .neutral,
                blocks: [ChiefWidgetBlock] = [], actions: [ChiefWidgetAction] = [], footnote: String? = nil) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.tone = tone
        self.blocks = blocks
        self.actions = actions
        self.footnote = footnote
    }
}

/// The card's one accent: quiet by default, a color only when the card asks for attention.
public enum ChiefWidgetTone: String, Codable, Hashable, Sendable {
    case neutral, success, attention, danger
}

/// The primitives a card is built from. Each is small and has one job; a card stacks them.
public enum ChiefWidgetBlock: Codable, Hashable, Sendable {
    /// One or two quiet lines (or a monospaced excerpt such as a diff hunk).
    case text(ChiefWidgetText)
    /// A list of rows: a status, a title, a detail, a trailing value, an inline choice.
    case rows([ChiefWidgetRow])
    /// Pick one or many, with the default already picked.
    case options(ChiefWidgetOptionGroup)
    case toggles([ChiefWidgetToggle])
    case slider(ChiefWidgetSlider)
    case progress([ChiefWidgetProgress])
    case table(ChiefWidgetTable)
    case metrics([ChiefWidgetMetric])
    case timeline([ChiefWidgetTimelineItem])
    case images(ChiefWidgetImageGrid)
}

public struct ChiefWidgetText: Codable, Hashable, Sendable {
    public enum Style: String, Codable, Hashable, Sendable { case body, secondary, mono }
    public var text: String
    public var style: Style

    public init(_ text: String, style: Style = .secondary) {
        self.text = text
        self.style = style
    }
}

public struct ChiefWidgetRow: Codable, Hashable, Sendable {
    public var id: String
    /// The leading status dot or glyph's tone; nil draws none.
    public var status: ChiefWidgetTone?
    public var symbol: String?
    public var title: String
    public var detail: String?
    /// A trailing value ("72 green", "$9.12", "4th").
    public var value: String?
    /// An inline choice for this row only (Merge | Hold), its default picked.
    public var choice: ChiefWidgetOptionGroup?
    /// A link the row opens (a pull request, a workspace).
    public var link: String?

    public init(id: String, status: ChiefWidgetTone? = nil, symbol: String? = nil, title: String, detail: String? = nil,
                value: String? = nil, choice: ChiefWidgetOptionGroup? = nil, link: String? = nil) {
        self.id = id
        self.status = status
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.value = value
        self.choice = choice
        self.link = link
    }
}

public struct ChiefWidgetOption: Codable, Hashable, Sendable {
    public var id: String
    public var label: String
    public var detail: String?
    /// A trailing fact that decides the pick ("$9/day", "~3 min").
    public var value: String?
    public var symbol: String?

    public init(id: String, label: String, detail: String? = nil, value: String? = nil, symbol: String? = nil) {
        self.id = id
        self.label = label
        self.detail = detail
        self.value = value
        self.symbol = symbol
    }
}

public struct ChiefWidgetOptionGroup: Codable, Hashable, Sendable {
    public enum Mode: String, Codable, Hashable, Sendable { case one, many }
    /// How the options draw: a list of rows, a segmented control, or a line of chips.
    public enum Style: String, Codable, Hashable, Sendable { case list, segmented, chips, tiles }
    public var id: String
    public var mode: Mode
    public var style: Style
    public var options: [ChiefWidgetOption]
    /// What is picked now: Chief's default, before the person touches it.
    public var picked: [String]
    /// The option Chief recommends; it carries the "Default" mark.
    public var recommended: String?

    public init(id: String, mode: Mode = .one, style: Style = .list, options: [ChiefWidgetOption], picked: [String],
                recommended: String? = nil) {
        self.id = id
        self.mode = mode
        self.style = style
        self.options = options
        self.picked = picked
        self.recommended = recommended
    }
}

public struct ChiefWidgetToggle: Codable, Hashable, Sendable {
    public var id: String
    public var label: String
    public var detail: String?
    public var on: Bool

    public init(id: String, label: String, detail: String? = nil, on: Bool) {
        self.id = id
        self.label = label
        self.detail = detail
        self.on = on
    }
}

public struct ChiefWidgetSlider: Codable, Hashable, Sendable {
    public var id: String
    public var label: String
    public var min: Double
    public var max: Double
    public var step: Double
    public var value: Double
    /// The value's words, with `{v}` for the number ("${v}/day").
    public var format: String
    /// Words under the two ends ("Cheaper", "Faster").
    public var minLabel: String?
    public var maxLabel: String?

    public init(id: String, label: String, min: Double, max: Double, step: Double, value: Double, format: String = "{v}",
                minLabel: String? = nil, maxLabel: String? = nil) {
        self.id = id
        self.label = label
        self.min = min
        self.max = max
        self.step = step
        self.value = value
        self.format = format
        self.minLabel = minLabel
        self.maxLabel = maxLabel
    }

    /// The value in its words.
    public var valueText: String {
        let number = step >= 1 ? String(Int(value.rounded())) : String(format: "%.2f", value)
        return format.replacingOccurrences(of: "{v}", with: number)
    }
}

public struct ChiefWidgetProgress: Codable, Hashable, Sendable {
    public var id: String
    public var label: String
    /// 0...1; nil is indeterminate (queued, waiting).
    public var fraction: Double?
    public var detail: String?
    public var tone: ChiefWidgetTone

    public init(id: String, label: String, fraction: Double?, detail: String? = nil, tone: ChiefWidgetTone = .neutral) {
        self.id = id
        self.label = label
        self.fraction = fraction
        self.detail = detail
        self.tone = tone
    }
}

public struct ChiefWidgetTable: Codable, Hashable, Sendable {
    public var columns: [String]
    public var rows: [[String]]
    /// Columns drawn right-aligned in monospaced digits (numbers).
    public var numeric: [Int]

    public init(columns: [String], rows: [[String]], numeric: [Int] = []) {
        self.columns = columns
        self.rows = rows
        self.numeric = numeric
    }
}

public struct ChiefWidgetMetric: Codable, Hashable, Sendable {
    public var id: String
    public var label: String
    public var value: String
    /// The change ("−58%", "+2"); nil draws none.
    public var delta: String?
    /// Whether the change is good news (green) or bad (red).
    public var deltaGood: Bool
    /// A small line of recent values, oldest first.
    public var spark: [Double]

    public init(id: String, label: String, value: String, delta: String? = nil, deltaGood: Bool = true, spark: [Double] = []) {
        self.id = id
        self.label = label
        self.value = value
        self.delta = delta
        self.deltaGood = deltaGood
        self.spark = spark
    }
}

public struct ChiefWidgetTimelineItem: Codable, Hashable, Sendable {
    public enum State: String, Codable, Hashable, Sendable { case done, now, next, failed }
    public var id: String
    public var time: String
    public var title: String
    public var detail: String?
    public var state: State

    public init(id: String, time: String, title: String, detail: String? = nil, state: State) {
        self.id = id
        self.time = time
        self.title = title
        self.detail = detail
        self.state = state
    }
}

public struct ChiefWidgetImageGrid: Codable, Hashable, Sendable {
    /// One picture. The gallery draws a fixture sketch from `look` and `hue`; a real card carries `url`.
    public struct Item: Codable, Hashable, Sendable {
        public enum Look: String, Codable, Hashable, Sendable { case light, dark }
        public var id: String
        public var caption: String
        public var look: Look
        /// 0...1, the sketch's accent hue.
        public var hue: Double
        public var url: String?
        /// A video: the play mark and its length.
        public var duration: String?

        public init(id: String, caption: String, look: Look = .light, hue: Double = 0.6, url: String? = nil, duration: String? = nil) {
            self.id = id
            self.caption = caption
            self.look = look
            self.hue = hue
            self.url = url
            self.duration = duration
        }
    }

    public var columns: Int
    public var items: [Item]
    /// Column headings over the grid ("Before", "After").
    public var headers: [String]
    /// Pick one of the pictures (a design direction); nil is look only.
    public var pick: ChiefWidgetOptionGroup?

    public init(columns: Int, items: [Item], headers: [String] = [], pick: ChiefWidgetOptionGroup? = nil) {
        self.columns = columns
        self.items = items
        self.headers = headers
        self.pick = pick
    }
}

public struct ChiefWidgetAction: Codable, Hashable, Sendable {
    public enum Role: String, Codable, Hashable, Sendable { case primary, secondary, destructive }
    /// What the step puts at stake. Any risk but `none` makes the person prove it is them (Touch ID on the
    /// Mac, Face ID on the iPhone) before the reply is sent: the requirement follows from this type, never
    /// from the button's words.
    public enum Risk: String, Codable, Hashable, Sendable {
        /// Nothing to prove: a merge, a rerun, an answer.
        case none
        /// It spends money: a budget, a spend limit, paid machines.
        case money
        /// It deletes or stops something that cannot be undone.
        case destructive
        /// It hands over a credential or changes one: a key, a sign-in, a certificate.
        case secret
    }
    public var id: String
    /// Verb and the real object: "Open dev build", "Merge #74358", "Restart a329", never "OK" or "Open".
    public var label: String
    public var role: ChiefWidgetRole
    /// Never `none` on a destructive button: ``init`` and decoding raise it to `destructive`, so a card that
    /// forgets it still asks for Touch ID or Face ID.
    public private(set) var risk: Risk
    /// The words sent to Chief as the person's answer ("merge #74358").
    public var reply: String
    public var symbol: String?
    /// A quiet second line under the label: exactly what it opens or does ("chief-widgets · 6a2e569 · built 4 min
    /// ago"). A primary button with a detail line is the big button: full width, two lines, like a pull
    /// request's "Open dev build".
    public var detail: String?
    /// What the button opens: a page, a dev build, a workspace (`http…`, `cmux://…`). An opening button shows
    /// an arrow and opens it; its reply still goes in the chat.
    public var target: String?

    public init(id: String, label: String, role: ChiefWidgetRole = .secondary, risk: Risk = .none, reply: String,
                symbol: String? = nil, detail: String? = nil, target: String? = nil) {
        self.id = id
        self.label = label
        self.role = role
        self.risk = Self.floor(risk, role: role)
        self.reply = reply
        self.symbol = symbol
        self.detail = detail
        self.target = target
    }

    /// The big two-line button.
    public var isBig: Bool { role != .secondary && detail != nil }
    /// It goes somewhere (a page, a build, a workspace) rather than answering in the chat.
    public var opens: Bool { target != nil }
    /// The person proves it is them (Touch ID, Face ID) before the reply is sent.
    public var requiresBiometrics: Bool { risk != .none }

    /// The glyph to draw: the biometric one when the step needs it (Face ID on the phone, Touch ID on the
    /// Mac), else the action's own.
    public func glyph(faceID: Bool) -> String? {
        requiresBiometrics ? (faceID ? "faceid" : "touchid") : symbol
    }

    private static func floor(_ risk: Risk, role: ChiefWidgetRole) -> Risk {
        role == .destructive && risk == .none ? .destructive : risk
    }

    private enum CodingKeys: String, CodingKey { case id, label, role, risk, reply, symbol, detail, target }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let role = try c.decode(ChiefWidgetRole.self, forKey: .role)
        try self.init(id: c.decode(String.self, forKey: .id), label: c.decode(String.self, forKey: .label), role: role,
                      risk: c.decodeIfPresent(Risk.self, forKey: .risk) ?? .none, reply: c.decode(String.self, forKey: .reply),
                      symbol: c.decodeIfPresent(String.self, forKey: .symbol), detail: c.decodeIfPresent(String.self, forKey: .detail),
                      target: c.decodeIfPresent(String.self, forKey: .target))
    }
}

public typealias ChiefWidgetRole = ChiefWidgetAction.Role
