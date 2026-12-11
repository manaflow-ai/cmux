import Foundation

/// `terminal-ports` (`terminal-ports-v1`, cmux-tui/spec/commands.md): the dev-server ports terminal `surface`
/// shows that accept a connect on its own machine's loopback, newest mention first. The daemon reads the PTY it
/// holds and connects; it scans no process and keeps no poller (plans/cmux-next/workspace-proxy-DESIGN.md 6).
public nonisolated struct TerminalPortsRequest: DaemonRequest {
    public static let command = "terminal-ports"
    public static let requiredCapability: String? = "terminal-ports-v1"
    public var surface: SurfaceID

    public init(surface: SurfaceID) {
        self.surface = surface
    }

    public struct Response: Decodable, Sendable, Equatable {
        public var surface: SurfaceID
        /// Ports that accept, newest mention first.
        public var listeners: [Listener]
        /// Ports the text names that refused.
        public var closed: [UInt16]
    }

    /// One accepting port: `url` is the address as the terminal printed it (`http://localhost:5173/`).
    public struct Listener: Decodable, Sendable, Equatable {
        public var port: UInt16
        public var host: String
        public var url: String
        /// The loopback address that accepted (`127.0.0.1` or `::1`).
        public var bound: String
    }
}
