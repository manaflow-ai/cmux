import Darwin
import Foundation

/// Where a pane's helper comes from (the pane's route, kept across relaunches).
public nonisolated enum RemoteLayerHelperSource: Equatable, Sendable {
    /// cmux starts this executable (or `.app` bundle) and gives it one end of a socket pair on fd 3.
    case launch(path: String, arguments: [String])
    /// A helper that is already running listens on this Unix socket; cmux connects to it.
    case attach(socket: String)

    /// `launch:<path>` (arguments after NUL-free tab separators) or `attach:<socket>`.
    public var route: String {
        switch self {
        case .launch(let path, let arguments): "launch:" + ([path] + arguments).joined(separator: "\t")
        case .attach(let socket): "attach:" + socket
        }
    }

    public init?(route: String) {
        if route.hasPrefix("launch:") {
            let parts = route.dropFirst("launch:".count).split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard let path = parts.first, !path.isEmpty else { return nil }
            self = .launch(path: path, arguments: Array(parts.dropFirst()))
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
