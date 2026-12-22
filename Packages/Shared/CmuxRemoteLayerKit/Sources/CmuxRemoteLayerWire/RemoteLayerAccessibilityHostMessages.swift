public import Foundation

// MARK: - The helper's own accessibility elements in cmux's tree

extension RemoteLayerMessage {
    /// cmux shows the helper's own elements in its accessibility tree (`axHost`): `parent` names the pane and `window`
    /// cmux's window, as ``RemoteLayerRemoteElement/token(for:)`` makes them. Sent once the helper shows a picture, and
    /// again when the pane moves to another window. A helper that can answers ``AccessibilityElement``; one that
    /// cannot (an older SDK) skips it, and cmux goes on showing its copy of ``AccessibilityTree``. `windowNumber` is
    /// the window server's number of cmux's window (nil from an older cmux).
    public struct AccessibilityHost: Codable, Equatable, Sendable {
        public var parent: Data
        public var window: Data
        public var windowNumber: Int?
        public init(parent: Data, window: Data, windowNumber: Int? = nil) {
            self.parent = parent
            self.window = window
            self.windowNumber = windowNumber
        }
    }

    /// The helper's view as an element for cmux's tree (`axElement`): `token` names it.
    public struct AccessibilityElement: Codable, Equatable, Sendable {
        public var token: Data
        public init(token: Data) { self.token = token }
    }
}
