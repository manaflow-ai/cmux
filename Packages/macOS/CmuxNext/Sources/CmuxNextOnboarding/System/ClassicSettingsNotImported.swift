/// A run brought classic's workspaces and not its settings: the next run tries those again.
public nonisolated struct ClassicSettingsNotImported: Error, CustomStringConvertible {
    private let cause: any Error

    public init(_ cause: any Error) { self.cause = cause }

    public var description: String { "settings: \(cause)" }
}
