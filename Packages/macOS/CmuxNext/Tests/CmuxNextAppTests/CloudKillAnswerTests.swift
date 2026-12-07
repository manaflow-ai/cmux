import CmuxNextActions
@testable import CmuxNextApp
import Testing

/// Lifecycle R4: `cmux vm rm` tells a delete that returned from one still running past its wait.
@MainActor
struct CloudKillAnswerTests {
    @Test func aFinishedKillReportsDeleted() {
        let fields = CloudHandlers.deleted("vm-delete")
        #expect(fields["status"] == .string("deleted"))
        #expect(fields["deleted"] == .bool(true))
        #expect(fields["pending"] == nil)
        #expect(fields["machine_id"] == .string("vm-delete"))
    }
}
