import Foundation

// ResizeSurfaceRequest is generated (bindings.json, family TerminalIO); its response stays here.
extension ResizeSurfaceRequest {
    public struct Response: Decodable, Sendable, Equatable {
        public var accepted: Bool
    }
}

public enum LeaseOutcome: String, Sendable, Codable {
    case applied, passive, superseded
}

// ResizeAttachedViewRequest is generated (bindings.json, family TerminalIO); its response stays here.
extension ResizeAttachedViewRequest {
    public struct Response: Decodable, Sendable, Equatable {
        public var accepted: Bool
        public var outcome: LeaseOutcome?
    }
}
