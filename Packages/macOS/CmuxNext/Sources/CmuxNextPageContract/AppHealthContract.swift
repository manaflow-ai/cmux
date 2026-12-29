/// Control-socket seam for app health diagnostics (`debug.health` and `debug.health.inject`)
/// so `CmuxNextControl` can serve health without owning `AppHealth` or depending on `CmuxNextAppHealth`.
public nonisolated protocol AppHealthControlling: AnyObject, Sendable {
    var snapshot: JSONValue { get }
    var isModelLinked: Bool { get }
    var isTimerArmed: Bool { get }
    var holdsReplace: Bool { get }
    func inject(id: String, fault: String) async -> Bool
}
