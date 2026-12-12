import Foundation
import StackAuth
import Testing
@testable import CmuxAuthRuntime

@Suite struct StackRefreshRejectionLogTests {
    @Test func rejectionLineNamesCauseStatusAndReason() {
        let line = StackRefreshRejectionLog.rejectedLine(
            StackAuthRefreshRejection(statusCode: 400, reason: "invalid_grant")
        )
        #expect(line == "auth.session.clear cause=refresh_rejected status=400 reason=invalid_grant")
    }

    @Test func rejectionLineSurvivesRedactionIntact() {
        let line = StackRefreshRejectionLog.rejectedLine(
            StackAuthRefreshRejection(statusCode: 401, reason: "REFRESH_TOKEN_NOT_FOUND_OR_EXPIRED")
        )
        #expect(AuthDebugLog.redacted(line) == line)
    }

    @Test func nonJSONRejectionLineSaysTheSessionWasKept() {
        #expect(StackRefreshRejectionLog.keptLine(statusCode: 400)
            == "auth.session.kept cause=refresh_non_json_rejection status=400")
    }
}
