import CmuxNextAgentActivity
import Foundation
import Observation
import Testing

/// Leo, 2026-11-30: "i have multi second delays on inputs". Most busy main-thread samples were Observation reruns of
/// whole-map readers of `AgentLaneStore.lanes`, one per streamed step of every working agent. A step tells the
/// session's own cell at once and whole-map readers at most every `stepNoticeDelay`; a change of state, presence or
/// name still tells them at once.
@MainActor @Suite struct AgentLaneStepNoticeTests {
    static func lane(_ step: String, state: AgentActivityLane.State = .working) -> AgentActivityLane {
        AgentActivityLane(id: "s-1", name: "s-1", title: "Agent", peer: nil, parent: nil, state: state,
                          since: Date(timeIntervalSince1970: 1_000), error: nil, harness: "claude", step: step,
                          cwd: "/tmp/feature")
    }

    /// Counts the whole-map notices `lanes` gives, re-arming after each.
    @MainActor final class Notices {
        var count = 0
        func watch(_ store: AgentLaneStore) {
            withObservationTracking { _ = store.lanes } onChange: { [self] in
                MainActor.assumeIsolated {
                    count += 1
                    // onChange runs before the write lands; re-arm after it.
                    Task { @MainActor in self.watch(store) }
                }
            }
        }
    }

    @Test func aThousandStepsToldWholeMapReadersOnce() {
        let store = AgentLaneStore()
        store.set("s-1", Self.lane("start"))
        let notices = Notices()
        notices.watch(store)
        let cellTold = Notices()
        withObservationTracking { _ = store.lane("s-1") } onChange: { MainActor.assumeIsolated { cellTold.count += 1 } }
        for i in 0..<1_000 { store.set("s-1", Self.lane("step \(i)")) }
        #expect(notices.count == 0)
        #expect(cellTold.count == 1)
        #expect(store.lanes["s-1"]?.step == "step 999")
        #expect(store.lane("s-1")?.step == "step 999")
        store.noticeSteps()
        #expect(notices.count == 1)
    }

    @Test func aStateChangeTellsWholeMapReadersAtOnce() async throws {
        let store = AgentLaneStore()
        store.set("s-1", Self.lane("start"))
        let notices = Notices()
        notices.watch(store)
        store.set("s-1", Self.lane("asks", state: .input))
        #expect(notices.count == 1)
        try await Task.sleep(for: .milliseconds(20))
        store.set("s-1", nil)
        #expect(notices.count == 2)
    }

    @Test func aStepReachesWholeMapReadersAfterTheDelay() async throws {
        let store = AgentLaneStore()
        store.set("s-1", Self.lane("start"))
        let notices = Notices()
        notices.watch(store)
        store.set("s-1", Self.lane("next"))
        try await Task.sleep(for: AgentLaneStore.stepNoticeDelay * 4)
        #expect(notices.count == 1)
    }
}
