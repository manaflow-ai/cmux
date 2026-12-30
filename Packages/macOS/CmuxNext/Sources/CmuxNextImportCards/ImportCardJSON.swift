import AppKit
import CmuxNextImportSuggestions
import CmuxNextPageContract
import CmuxNextCompat

/// A card list as the web surfaces read it (Settings' host lists `import_suggestions`,
/// `import.list`): the Codable cards, each with its source app's icon as a small
/// `data:image/png` URL (a cmux page's CSP allows `img-src data:` only).
@MainActor
struct ImportCardJSON {
    /// Null for an empty list: the surface draws nothing and keeps no room. A card's `icon` is its app's icon from
    /// `icons` when it is rendered (never rendered here); nil `icons` adds none.
    static func value(_ list: ImportCardList, icons: ImportAppIconCache?, keepEmpty: Bool = false) -> JSONValue {
        guard keepEmpty || !list.cards.isEmpty else { return .null }
        var cards: [JSONValue] = []
        cards.reserveCapacity(list.cards.count)
        for card in list.cards {
            guard let encoded = cardValue(card, icons: icons) else { return .null }
            cards.append(encoded)
        }
        return .object(["title": .string(list.title), "cards": .array(cards)])
    }

    private static func cardValue(_ card: ImportCard, icons: ImportAppIconCache?) -> JSONValue? {
        var fields: [String: JSONValue] = [
            "id": .string(card.id),
            "kind": .string(card.kind.rawValue),
            "title": .string(card.title),
            "facts": .string(card.facts),
            "benefit": .string(card.benefit),
            "state": .string(card.state.rawValue),
            "secondary": .array(card.secondary.map(buttonValue)),
            "dismissed": .bool(card.dismissed),
        ]
        if let app = card.app {
            fields["app"] = .string(app)
            if let icon = icons?.url(app) { fields["icon"] = .string(icon) }
        }
        if let reason = card.reason { fields["reason"] = .string(reason) }
        if let requestedBy = card.requestedBy { fields["requestedBy"] = .string(requestedBy) }
        if let progress = card.progress {
            guard progress.isFinite else { return nil }
            fields["progress"] = .number(progress)
        }
        if let status = card.status { fields["status"] = .string(status) }
        if let primary = card.primary { fields["primary"] = buttonValue(primary) }
        return .object(fields)
    }

    private static func buttonValue(_ button: ImportCard.Button) -> JSONValue {
        .object(["action": .string(button.action.rawValue), "title": .string(button.title)])
    }

    /// The list as JSON text (`import.list`'s `cards` field).
    static func text(_ list: ImportCardList) -> String {
        value(list, icons: nil).compactText
    }
}
