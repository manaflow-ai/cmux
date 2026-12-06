/// Why a ```` ```cmux-card ```` body is not a card: the fence then stays code, as written.
public enum ChatCardRefusal: Error, Sendable, Hashable {
    /// The body is longer than ``ChatCard/maxBodyBytes``.
    case tooLong
    /// A field is missing or wrong; its JSON name (`json` when the body is no JSON object, `card` for an unknown kind).
    case field(String)

    /// The field's name, as `schemas/chat-card/vectors.json` names it (`json` for a body that is too long).
    public var name: String {
        switch self {
        case .tooLong: "json"
        case .field(let name): name
        }
    }
}
