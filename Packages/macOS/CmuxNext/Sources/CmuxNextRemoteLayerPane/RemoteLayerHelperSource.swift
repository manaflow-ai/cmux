import Darwin
import Foundation

/// Where a pane's helper comes from (the pane's route, kept across relaunches).
public nonisolated enum RemoteLayerHelperSource: Equatable, Sendable {
    /// cmux starts this executable (or `.app` bundle) and gives it one end of a socket pair on fd 3.
    case launch(path: String, arguments: [String])
    /// A helper that is already running listens on this Unix socket; cmux connects to it.
    case attach(socket: String)

    /// `launch:<path>`, `launch-args:<path>&<argument>&...` (each percent-encoded) or `attach:<socket>`. The daemon keeps a
    /// tab's route only without control characters; a tab whose route it refuses has no lasting id and is not restored.
    public var route: String {
        switch self {
        case .launch(let path, let arguments):
            if arguments.isEmpty, path.rangeOfCharacter(from: .controlCharacters) == nil { return "launch:" + path }
            return Self.withArguments + ([path] + arguments).map(Self.encoded).joined(separator: "&")
        case .attach(let socket): return "attach:" + socket
        }
    }

    private static let withArguments = "launch-args:"

    private static func encoded(_ part: String) -> String {
        part.addingPercentEncoding(withAllowedCharacters: CharacterSet.controlCharacters.union(["%", "&"]).inverted) ?? part
    }

    public init?(route: String) {
        if route.hasPrefix(Self.withArguments) {
            let encoded = route.dropFirst(Self.withArguments.count).split(separator: "&", omittingEmptySubsequences: false)
            let parts = encoded.compactMap { String($0).removingPercentEncoding }
            guard parts.count == encoded.count, let path = parts.first, !path.isEmpty else { return nil }
            self = .launch(path: path, arguments: Array(parts.dropFirst()))
        } else if route.hasPrefix("launch:") {
            let path = String(route.dropFirst("launch:".count))
            guard !path.isEmpty else { return nil }
            self = .launch(path: path, arguments: [])
        } else if route.hasPrefix("attach:") {
            let socket = String(route.dropFirst("attach:".count))
            guard !socket.isEmpty else { return nil }
            self = .attach(socket: socket)
        } else {
            return nil
        }
    }

    /// The executable or app cmux starts, nil for a helper reached by its socket.
    public var launchPath: String? {
        if case .launch(let path, _) = self { return path }
        return nil
    }

    /// The name shown before the helper names itself.
    public var displayName: String {
        switch self {
        case .launch(let path, _):
            let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            return name.isEmpty ? path : name
        case .attach(let socket): return (socket as NSString).lastPathComponent
        }
    }
}

/// How a helper's connection ended.
public nonisolated enum RemoteLayerHelperExit: Equatable, Sendable, CustomStringConvertible {
    case exited(Int32)
    case signaled(Int32)
    /// An attached helper closed the socket (cmux does not own its process).
    case disconnected

    public var description: String {
        switch self {
        case .exited(let status): "exit status \(status)"
        case .signaled(let signal): "signal \(signal) (\(String(cString: strsignal(signal))))"
        case .disconnected: "disconnected"
        }
    }

    /// A clean end: the helper quit on its own with status 0, or closed the socket.
    public var isClean: Bool { self == .exited(0) || self == .disconnected }
}
