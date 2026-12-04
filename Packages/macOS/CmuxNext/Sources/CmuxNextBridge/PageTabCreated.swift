public import CmuxNextDaemon

/// The store tab a page tab's `new-conversation-tab` created.
public struct PageTabCreated: Sendable, Equatable {
    public var key: String
    public var surface: SurfaceID

    public init(key: String, surface: SurfaceID) {
        self.key = key
        self.surface = surface
    }
}
