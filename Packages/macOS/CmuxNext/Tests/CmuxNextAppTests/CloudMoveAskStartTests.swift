import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import Foundation
import Testing

/// The person's Move on an agent's ask (`CloudMoveAsks.start`): the move runs to the machine the
/// agent named (`cmux vm move VM_ID`), and its failure is the answer, never a silent `ran: true`
/// with nothing moved (Leo 2026-12-04: "Make sure move to cloud and back is good").
@MainActor @Suite(.serialized)
struct CloudMoveAskStartTests {
    /// A services whose Move to Cloud records its invocation and reports `failure` from its work.
    static func services(failing failure: String?) -> (AppServices, () -> ActionInvocation?) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        var seen: ActionInvocation?
        let registry = services.registry
        registry.register(Action(id: CloudMove.action, title: "Move to Cloud", invoke: { invocation in
            seen = invocation
            registry.track(Task { failure.map { ActionWorkFailure($0) } })
        }, handler: {}))
        return (services, { seen })
    }

    @Test func movesToTheNamedMachine() async {
        let (services, seen) = Self.services(failing: nil)
        let asks = CloudMoveAsks()
        asks.asks["tab-1"] = .init(folder: "/tmp/repo", always: true, scope: nil, machine: .string("vm-7"))
        let (refused, work) = asks.start("tab-1", services: services)
        #expect(refused == nil)
        #expect(seen()?["machine"] == .string("vm-7"))
        #expect(seen()?.target == ActionTargetRef(kind: .tab, id: "tab-1"))
        #expect(work.count == 1)
        for task in work { #expect(await task.value == nil) }
    }

    @Test func aFailedMoveIsTheAnswer() async {
        let (services, _) = Self.services(failing: "the Cloud machine is unreachable")
        let asks = CloudMoveAsks()
        asks.asks["tab-1"] = .init(folder: "/tmp/repo", always: true, scope: nil, machine: nil)
        let (_, work) = asks.start("tab-1", services: services)
        #expect(work.count == 1, "the move's work is returned, not dropped")
        var failures: [String] = []
        for task in work { if let failure = await task.value { failures.append(failure.message) } }
        #expect(failures == ["the Cloud machine is unreachable"])
    }
}
