import CmuxNextWindowRules
public import Foundation

/// Finder's rule for what a drop does: on the same volume it moves, onto
/// another it copies; holding Option copies, holding Command moves.
public struct DropPolicy: Sendable {
    private let volumeOf: @Sendable (URL) -> Int?

    /// Makes a policy.
    /// - Parameter volumeOf: The device id of a path (a seam for tests). Defaults to `stat`'s `st_dev`.
    public init(volumeOf: @escaping @Sendable (URL) -> Int? = { url in
        var info = stat()
        return stat(url.path, &info) == 0 ? Int(info.st_dev) : nil
    }) {
        self.volumeOf = volumeOf
    }

    /// The mode for dropping `sources` into `destination` (Rust's rule: cmux-layout-reducer
    /// `drop_rules::transfer_mode`, op `drop_transfer_mode`).
    /// - Parameters:
    ///   - option: Option is held (copy).
    ///   - command: Command is held (move).
    public func mode(for sources: [URL], into destination: URL, option: Bool, command: Bool) -> TransferMode {
        struct Request: Encodable { var sources: [Int?], destination: Int?, option: Bool, command: Bool }
        struct Reply: Decodable { var mode: String }
        // Only an unmodified drop needs the volumes.
        let volumes = option || command ? [] : sources.map(volumeOf)
        let request = Request(sources: volumes, destination: option || command ? nil : volumeOf(destination), option: option, command: command)
        let mode = WindowRules().call("drop_transfer_mode", request, as: Reply.self).flatMap { TransferMode(rawValue: $0.mode) }
        return mode ?? .copy
    }
}
