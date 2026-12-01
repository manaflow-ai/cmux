@testable import CmuxNextApp
import CmuxNextAccount
import CmuxNextServer
import Testing

/// The right sidebar's Cloud rows read their machine's server record and stage (cloud dogfood: three
/// paused machines spun forever next to their names while the Cloud page listed them as Paused).
@Suite struct MachineSectionServerStateTests {
    @Test func aPausedMachineReadsPausedAndAResumeKeepsASpinner() {
        #expect(Self.state(.paused, stage: .paused(idle: true)) == .paused)
        #expect(Self.state(.paused, stage: .paused(idle: false)) == .paused)
        // An attach or a click resuming it: the link is starting or up.
        #expect(Self.state(.paused, stage: .booting) == .resuming)
        #expect(Self.state(.paused, stage: .connecting) == .resuming)
        #expect(Self.state(.paused, stage: .failed("resume refused")) == .failed)
    }

}
