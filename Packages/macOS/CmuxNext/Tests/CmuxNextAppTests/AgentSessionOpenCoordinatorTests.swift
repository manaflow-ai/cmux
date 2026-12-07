import CmuxNextActions
@testable import CmuxNextApp
import Testing

@MainActor @Suite(.serialized)
struct AgentSessionOpenCoordinatorTests {
    @Test func duplicateSessionSharesAttachedWork() async {
        let coordinator = AgentSessionOpenCoordinator()
        let first: AgentSessionOpenCoordinator.Reservation
        switch coordinator.admit(session: "session", host: "host") {
        case .reserved(let reservation): first = reservation
        default: Issue.record("the first open should be admitted")
            return
        }
        let work: ActionResultWork = Task { .success([:]) }
        coordinator.attach(work, to: first)

        switch coordinator.admit(session: "session", host: "host") {
        case .existing(let shared):
            let result = await shared.value
            if case .failure = result { Issue.record("the shared open failed") }
        default: Issue.record("a duplicate open should share the first result")
        }
    }

    @Test func unrelatedOpensHaveBoundedAdmission() {
        let coordinator = AgentSessionOpenCoordinator()
        var reservations: [AgentSessionOpenCoordinator.Reservation] = []
        for index in 0..<AgentSessionOpenCoordinator.maxInFlight {
            switch coordinator.admit(session: "session-\(index)", host: "host") {
            case .reserved(let reservation): reservations.append(reservation)
            default: Issue.record("open \(index) should be admitted")
            }
        }
        if case .refused = coordinator.admit(session: "session-over-cap", host: "host") {
            // expected
        } else {
            Issue.record("the admission cap should refuse the next unrelated open")
        }
        coordinator.cancel(reservations[0])
        if case .reserved = coordinator.admit(session: "session-after-cancel", host: "host") {
            // expected
        } else {
            Issue.record("cancelling an open should release its slot")
        }
    }
}
