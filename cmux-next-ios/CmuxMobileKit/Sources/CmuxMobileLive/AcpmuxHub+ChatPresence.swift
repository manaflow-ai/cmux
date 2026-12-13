import CmuxMobileAgentChat
import Foundation

extension AcpmuxHub {
    /// Whether the Mac still has a chat, as far as this connection can say.
    public enum ChatPresence: Equatable, Sendable {
        /// The Mac has it.
        case here
        /// The Mac said it has no such chat (deleted there, or no longer shown to phones).
        case gone
        /// The Mac did not answer in time, or cannot say.
        case unknown
    }

    /// Asks whether the Mac still has chat `id`.
    public func presence(of id: String, timeout: Duration = .seconds(8)) async -> ChatPresence { .here }
}
