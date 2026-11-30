/// A typed reason a workspace/window/settings handler could not act. Thrown
/// from handlers bound with `bind(_:run:)`, it reaches the control socket
/// as `unavailable: <message>` through `ActionRegistry.refuse`.
public struct ActionFailure: Error, Hashable, CustomStringConvertible {
    public let message: String
    /// An explicit target names nothing: the control socket answers `not_found`.
    public var isNotFound = false
    /// A navigation or focus move with no target (R136): no notice for a
    /// keyboard or menu run; callers still get the message.
    public var isQuiet = false
    /// More for a capturing caller, beside the message: the control error's `data` (a failed Cloud start's facts of the
    /// machine it deleted, `machine_route_report`). Never shown to a person; empty for most refusals.
    public var details: [String: String] = [:]

    public init(message: String, isNotFound: Bool = false, isQuiet: Bool = false, details: [String: String] = [:]) {
        self.message = message
        self.isNotFound = isNotFound
        self.isQuiet = isQuiet
        self.details = details
    }

    /// ERROR as a failure carrying `details` too (a failed Cloud start's facts of the machine it deletes): an
    /// ActionFailure keeps its own words and flags, any other error `text(error)`.
    public static func of(_ error: Error, adding details: [String: String], text: (Error) -> String) -> ActionFailure {
        guard let failure = error as? ActionFailure else { return ActionFailure(message: text(error), details: details) }
        return failure.with(message: failure.message, details: failure.details.merging(details) { kept, _ in kept })
    }

    /// The same failure in other words (and `details`, unchanged when nil).
    public func with(message: String, details: [String: String]? = nil) -> ActionFailure {
        ActionFailure(message: message, isNotFound: isNotFound, isQuiet: isQuiet, details: details ?? self.details)
    }

    /// The cmux-tui daemon does not serve `capability`.
    public static func needsDaemonCapability(_ capability: String) -> ActionFailure {
        ActionFailure(message: RefusalStrings.needsDaemonCapability(capability))
    }

    /// cmux-next has no implementation of `feature` yet.
    public static func needsAppCapability(_ feature: String) -> ActionFailure {
        ActionFailure(message: RefusalStrings.needsAppCapability(feature))
    }

    public static func invalidTarget(_ message: String) -> ActionFailure {
        ActionFailure(message: message)
    }

    public static func noTarget(_ message: String) -> ActionFailure {
        ActionFailure(message: message, isQuiet: true)
    }

    public static func notFound(_ message: String) -> ActionFailure {
        ActionFailure(message: message, isNotFound: true)
    }

    public var description: String { message }
}
