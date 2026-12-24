/// Optional signpost hooks for ``MainFrameBudget`` so `CmuxNextWakeups` does not depend on `CmuxNextSignposts`.
public nonisolated struct MainFrameSignpostHooks: Sendable {
    public var beginTask: @Sendable (_ taskClass: String, _ owner: String) -> (@Sendable () -> Void)?
    public var overBudget: @Sendable (_ message: String) -> Void

    public init(beginTask: @escaping @Sendable (_ taskClass: String, _ owner: String) -> (@Sendable () -> Void)?,
                overBudget: @escaping @Sendable (_ message: String) -> Void) {
        self.beginTask = beginTask
        self.overBudget = overBudget
    }
}
