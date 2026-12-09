public import Foundation

/// One row a Chief's introduction puts in its own transcript (Meet Chief): a greeting bubble from the Chief, a
/// message of the person's that waits, or a card of controls (the model pill, the starter prompts, the ways to
/// connect an agent, a setup failure). The rows are rows of the transcript itself, in the same list as the messages,
/// so the first message the person sends lands under them and nothing already on screen moves (user 2026-12-08:
/// "ideally it's the same screen and states at all different states, so we need to build it all in to the
/// virtualization lazy message list renderer thing").
///
/// They are the person's only: nothing is sent, so the Chief never reads them. A greeting whose ``id`` is the client
/// id of a stored message is that message once the owner holds it (``HomeStore/setIntroRows(_:author:in:)``).
public struct HomeIntroRow: Hashable, Sendable {
    public enum Content: Hashable, Sendable {
        /// A bubble from the Chief.
        case text(String)
        /// A bubble from the person, shown as on its way.
        case sent(String)
        /// A drawn card of controls.
        case card(HomeIntroCard)
    }

    /// The row's key in the transcript. A greeting's is the client id its stored message has.
    public var id: String
    public var content: Content

    public init(id: String, content: Content) {
        self.id = id
        self.content = content
    }

    /// Who a card row is from: the introduction itself, never a participant (no name, no avatar, no bubble tail).
    public static let cardAuthor = ParticipantID("cmux.intro")

    /// The words VoiceOver and Copy read for the row.
    var plainText: String {
        switch content {
        case .text(let text), .sent(let text): text
        case .card(let card): card.label
        }
    }

    func item(author: ParticipantID, me: ParticipantID, date: Date) -> TranscriptItem {
        let from: ParticipantID
        var delivery = TranscriptItem.Delivery.committed
        switch content {
        case .text: from = author
        case .sent:
            from = me
            delivery = .sending
        case .card: from = Self.cardAuthor
        }
        var item = TranscriptItem(key: IdempotencyKey(id), seq: nil, author: from, parts: [.text(plainText)], createdAt: date,
                                  delivery: delivery)
        item.isReadOnly = true
        item.introRow = self
        return item
    }
}

/// A drawn card of an introduction (``HomeIntroRow/Content/card(_:)``): a column of elements, each a plain value the
/// renderer measures and draws in the row's bitmap. The host writes the words (already in the person's language) and
/// gets a click back as the row's id and the element's id.
public struct HomeIntroCard: Codable, Hashable, Sendable {
    public struct Button: Codable, Hashable, Sendable {
        public enum Style: String, Codable, Hashable, Sendable {
            /// The accent's fill.
            case primary
            /// A quiet fill with a hairline.
            case secondary
        }

        public var id: String
        public var title: String
        public var style: Style
        /// False draws it dimmed and takes no click.
        public var isEnabled: Bool

        public init(id: String, title: String, style: Style = .secondary, isEnabled: Bool = true) {
            self.id = id
            self.title = title
            self.style = style
            self.isEnabled = isEnabled
        }
    }

    public struct Fact: Codable, Hashable, Sendable {
        public var label: String
        public var value: String

        public init(label: String, value: String) {
            self.label = label
            self.value = value
        }
    }

    public enum Element: Codable, Hashable, Sendable {
        /// A small muted label.
        case caption(String)
        /// A sentence in the body font.
        case text(String)
        /// Label and value lines, the values in a fixed-width font.
        case facts([Fact])
        /// A capsule with an icon, a title, a muted detail and a chevron: a click opens something.
        case pill(id: String, icon: String?, title: String, detail: String)
        /// Buttons: one under the other (`stacked`), or side by side, wrapping.
        case buttons([Button], stacked: Bool)
        /// A wide row with an icon, a title over a subtitle and, at its end, an action's name or (nil) an arrow.
        case option(id: String, icon: String?, title: String, subtitle: String, action: String?, prominent: Bool)
    }

    public var elements: [Element]
    /// Draws the elements on a card of their own (a setup failure); false draws them on the chat's page.
    public var framed: Bool
    /// The words VoiceOver and Copy read for the row.
    public var label: String

    public init(elements: [Element], framed: Bool = false, label: String) {
        self.elements = elements
        self.framed = framed
        self.label = label
    }
}

/// A conversation's introduction rows and where they sit.
struct HomeIntroBlock {
    var rows: [HomeIntroRow]
    /// The Chief the greetings are from.
    var author: ParticipantID
    /// The message the rows come after (the newest one when they first showed); nil: the conversation's start.
    var after: IdempotencyKey?
    /// The rows' time (when they first showed).
    var date: Date

    /// `items` with the rows in their place. A greeting the owner now holds as a message (same key) is that message,
    /// in the row's place and at the row's time, so storing the greeting moves and changes nothing on screen.
    func inserting(into items: [TranscriptItem], me: ParticipantID) -> [TranscriptItem] {
        guard !rows.isEmpty else { return items }
        let keys = Set(rows.map { IdempotencyKey($0.id) })
        var stored: [IdempotencyKey: TranscriptItem] = [:]
        var rest: [TranscriptItem] = []
        rest.reserveCapacity(items.count)
        for item in items {
            if keys.contains(item.key), item.delivery == .committed { stored[item.key] = item } else { rest.append(item) }
        }
        let block = rows.map { row -> TranscriptItem in
            guard case .text = row.content, var item = stored[IdempotencyKey(row.id)] else { return row.item(author: author, me: me, date: date) }
            item.createdAt = date
            return item
        }
        var at = 0
        if let after {
            // The message they came after left the window (an older page was dropped): they wait with it.
            guard let index = rest.firstIndex(where: { $0.key == after }) else { return items }
            at = rest.index(after: index)
        }
        rest.insert(contentsOf: block, at: at)
        return rest
    }
}
