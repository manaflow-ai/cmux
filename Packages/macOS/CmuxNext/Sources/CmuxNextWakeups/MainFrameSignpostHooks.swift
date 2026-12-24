/// Optional signpost hooks for ``MainFrameBudget`` so `CmuxNextWakeups` does not depend on `CmuxNextSignposts`.
@MainActor
public struct MainFrameSignpostHooks {
    public var beginTask: @MainActor (_ taskClass: String, _ owner: String) -> (@MainActor () -> Void)?
    public var overBudget: @MainActor (_ message: String) -> Void

    public init(beginTask: @escaping @MainActor (_ taskClass: String, _ owner: String) -> (@MainActor () -> Void)?,
                overBudget: @escaping @MainActor (_ message: String) -> Void) {
        self.beginTask = beginTask
        self.overBudget = overBudget
    }
}
