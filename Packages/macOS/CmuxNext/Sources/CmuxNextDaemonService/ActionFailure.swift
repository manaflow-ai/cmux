public import CmuxNextDaemon

public typealias ActionFailure = CmuxNextDaemon.ActionFailure

extension ActionFailure {
    /// The cmux-tui daemon does not serve `capability`.
    public static func needsDaemonCapability(_ capability: String) -> ActionFailure {
        ActionFailure(message: RefusalStrings.needsDaemonCapability(capability))
    }

    /// cmux-next has no implementation of `feature` yet.
    public static func needsAppCapability(_ feature: String) -> ActionFailure {
        ActionFailure(message: RefusalStrings.needsAppCapability(feature))
    }
}
