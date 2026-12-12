import Foundation

/// The arguments `cmux omo` hands to OpenCode.
///
/// OpenCode 1 starts its API server on the port given by a top-level
/// `--port`, which oh-my-openagent reaches through `OPENCODE_PORT`. OpenCode 2
/// removed that flag: `opencode --port 4096` prints help and exits, and the TUI
/// runs behind its own background server instead
/// (https://github.com/manaflow-ai/cmux/issues/74559).
public struct OpenCodeOMOLaunchArguments: Equatable, Sendable {
    /// The first major version that has no top-level `--port`.
    public static let firstMajorVersionWithoutPortFlag = 2

    public let userArguments: [String]
    public let openCodePort: String
    public let majorVersion: Int?

    public init(
        userArguments: [String],
        openCodePort: String,
        majorVersion: Int?
    ) {
        self.userArguments = userArguments
        self.openCodePort = openCodePort
        self.majorVersion = majorVersion
    }

    /// OpenCode's major version, read from `opencode --version` output such as
    /// `2.4.4` or `opencode 1.14.20`. Nil when the output names no version.
    public static func majorVersion(fromVersionOutput output: String) -> Int? {
        for word in output.split(whereSeparator: { $0.isWhitespace }) {
            let trimmed = word.hasPrefix("v") || word.hasPrefix("V") ? word.dropFirst() : word[...]
            let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count >= 2,
                  !parts[0].isEmpty,
                  parts[0].allSatisfy({ $0.isASCII && $0.isNumber }),
                  let major = Int(parts[0]),
                  parts[1].first.map({ $0.isASCII && $0.isNumber }) == true else { continue }
            return major
        }
        return nil
    }

    /// Whether the user already chose a port, as `--port 4096` or `--port=4096`.
    public static func requestsPort(_ arguments: [String]) -> Bool {
        arguments.contains { $0 == "--port" || $0.hasPrefix("--port=") }
    }

    /// The user's arguments, plus `--port <openCodePort>` for OpenCode 1. An
    /// unknown version keeps the OpenCode 1 behavior, and a user's own `--port`
    /// is always passed through untouched.
    public var resolvedArguments: [String] {
        guard !Self.requestsPort(userArguments) else { return userArguments }
        if let majorVersion, majorVersion >= Self.firstMajorVersionWithoutPortFlag {
            return userArguments
        }
        return userArguments + ["--port", openCodePort]
    }
}
