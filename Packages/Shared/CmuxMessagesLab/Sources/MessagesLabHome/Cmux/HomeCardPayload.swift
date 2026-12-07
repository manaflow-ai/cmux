import CmuxHomeCore
import Foundation

/// What a chat card's row stores (``HomeCardRowProvider``): the card's JSON as the agent wrote it, and what
/// this Mac knows about it now. The mapping writes the body only; the projection fills ``live``
/// (HomeProjection+Cards.swift) and redraws the row when it changes, so the row bitmap stays a pure
/// function of the payload.
struct HomeCardPayload: Codable, Equatable, Sendable {
    /// What this Mac knows about a card now.
    struct Live: Codable, Equatable, Sendable {
        /// A Screen Sharing card: whether the machine answers; nil while it is checked.
        var online: Bool?
        /// A page card: the thumbnail's file once taken.
        var thumbnail: String?
        /// A page card: the thumbnail is being taken.
        var loading = false
        /// A page card: no thumbnail could be taken.
        var failed = false
        /// A page card shows large, in place.
        var expanded = false
        /// A question card: where it stands in its chat; nil until the projection read the chat.
        var question: Question?
    }

    /// A question card's state as stored (``ChatCardQuestionState``).
    enum Question: Codable, Equatable, Sendable {
        case open
        case answered(choice: String?)
        case replaced
        /// The click's reply is on its way.
        case sending(choice: String)
    }

    /// The fence's JSON body.
    var body: String
    var live = Live()

    /// The card the body describes (nil: no longer a card, which the mapping never stores).
    var card: ChatCard? { try? ChatCard.parse(body).get() }
}
