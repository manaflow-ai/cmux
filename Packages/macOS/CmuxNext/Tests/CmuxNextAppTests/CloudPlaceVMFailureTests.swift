import CmuxNextCloud
@testable import CmuxNextCloudPlace
@testable import CmuxNextCloudUI
import Foundation
import Testing

/// Move to Cloud creates machines through `CloudAppOpFailure` (and `URLError` when offline), not only
/// legacy `CloudAPIError`. Known app-server codes map to their actionable cause, and unmapped server
/// errors keep their message instead of collapsing to a bare "Its Cloud VM could not start.".
@Suite @MainActor struct CloudPlaceVMFailureTests {
    @Test func appOpFailuresAndURLErrorsMapToTheirCause() {
        #expect(
            CloudPlaceVMFailure.cause(of: CloudAppOpFailure(code: "cmux.cloud.vm_limit", message: "at VM limit"))
                == "planLimit"
        )
        #expect(
            CloudPlaceVMFailure.cause(of: CloudAppOpFailure(code: "cmux.cloud.provider_unavailable", message: "no hosts"))
                == "capacity"
        )
        #expect(CloudPlaceVMFailure.cause(of: URLError(.notConnectedToInternet)) == "offline")
        #expect(
            CloudPlaceVMFailure.cause(
                of: CloudAppOpFailure(code: "cmux.cloud.invalid_args", message: "unknown op cloud.machine.place")
            ) == nil
        )
    }

    @Test func unmappedFailureKeepsItsReasonDetail() {
        let base = CloudMoveStrings.vmCouldNotStart(cause: nil)
        #expect(
            CloudMoveStrings.vmCouldNotStart(cause: nil, detail: "unknown op cloud.machine.place")
                == "\(base) (unknown op cloud.machine.place)"
        )
        #expect(CloudMoveStrings.vmCouldNotStart(cause: nil, detail: "   ") == base)
        #expect(CloudMoveStrings.vmCouldNotStart(cause: nil, detail: base) == base)
        #expect(
            CloudMoveStrings.vmCouldNotStart(cause: "planLimit", detail: "ignored when classified")
                == CloudMoveStrings.vmCouldNotStart(cause: "planLimit")
        )
    }
}
