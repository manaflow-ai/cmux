public import Foundation

/// The icon a person gave their own action (cmux.json `actions.<name>.icon`): an SF Symbol or a picture file.
public nonisolated enum ActionMenuIcon: Sendable, Hashable {
    case symbol(String)
    case image(URL)
}
