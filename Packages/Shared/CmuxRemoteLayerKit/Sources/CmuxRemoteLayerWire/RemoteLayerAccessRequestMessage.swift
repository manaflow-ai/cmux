import Foundation

extension RemoteLayerMessage {
    /// Helper to cmux: please ask the person for `access` (`see` or `control`) on cmux's card. cmux answers with an
    /// ``Access`` whose `request` is `id`. It only asks: a level changes when cmux says so, never by this message, and
    /// it carries nothing but the id and the level asked for.
    public struct AccessRequest: Codable, Equatable, Sendable {
        public var id: Int
        public var access: AccessLevel
        public init(id: Int, access: AccessLevel) {
            self.id = id
            self.access = access
        }
    }
}
