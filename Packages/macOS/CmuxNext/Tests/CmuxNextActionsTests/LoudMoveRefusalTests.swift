@testable import CmuxNextActions
import Testing

/// A refused sidebar drop or shortcut of a chat move says why in the window's notice, not a silent
/// snap back (Leo 2026-12-03: "Make sure we have the proper entry routes and they're all blazingly
/// fast and reliable"). Only actions in `loudRefusals` do; every other disabled action's run stays
/// silent (`DisabledActionRunIsSilentTests`).
@MainActor
struct LoudMoveRefusalTests {
    static let reason = "This chat cannot move yet."
    static let id: ActionID = "minimizeWindow"

    private static func registry(loud: Bool) -> (ActionRegistry, () -> [(String, Bool)]) {
        let registry = ActionRegistry.standard()
        registry.loudRefusals = loud ? [id] : []
        var refusals: [(String, Bool)] = []
        registry.refusalObserver = { refusals.append(($0, $1)) }
        return (registry, { refusals })
    }

    @Test func aTargetReasonRefusesAloud() {
        let (registry, refusals) = Self.registry(loud: true)
        var runs = 0
        registry.bind(Self.id, invoke: { _ in runs += 1 })
        ActionTargetReasons.set(Self.id, in: registry) { _ in Self.reason }
        #expect(!registry.perform(Self.id, invocation: ActionInvocation(origin: .user)))
        #expect(runs == 0)
        #expect(refusals().map(\.0) == [Self.reason])
        #expect(refusals().allSatisfy { !$0.1 }, "a refused move gesture was quiet: no notice says why")
    }

    @Test func aDisabledActionRefusesAloud() {
        let (registry, refusals) = Self.registry(loud: true)
        var ran = false
        registry.bind(Self.id, unavailable: { Self.reason }, invoke: { _ in ran = true })
        #expect(!registry.perform(Self.id, invocation: ActionInvocation(origin: .user)))
        #expect(!ran)
        #expect(refusals().map(\.0) == [Self.reason])
        #expect(refusals().allSatisfy { !$0.1 })
    }

    @Test func otherActionsStayQuiet() {
        let (registry, refusals) = Self.registry(loud: false)
        registry.bind(Self.id, unavailable: { Self.reason }, invoke: { _ in })
        #expect(!registry.perform(Self.id, invocation: ActionInvocation(origin: .user)))
        #expect(refusals().isEmpty)
    }

    @Test func theChatMovesRefuseAloud() {
        #expect(ActionRegistry.standard().loudRefusals == ["cloudMove", "cloudBringBack", "cloudMoveToMachine", "cloudTransferLocal"])
        #expect(!ActionRegistry.standard().refusesAloud(Self.id))
    }

    /// The palette (a reporting caller) shows the reason on its row: the App's notice stays down.
    @Test func aCallerGetsTheReasonOnce() {
        let (registry, refusals) = Self.registry(loud: true)
        registry.bind(Self.id, unavailable: { Self.reason }, invoke: { _ in })
        let reported = registry.reportingRefusal { _ = registry.perform(Self.id, invocation: ActionInvocation(origin: .user)) }
        #expect(reported == Self.reason)
        #expect(registry.refusalHasCaller == false)
        #expect(refusals().count == 1)
    }
}
