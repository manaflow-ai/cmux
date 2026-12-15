@testable import CmuxNextApp
@testable import CmuxNextCloud
import Foundation
import Testing

/// `cloud machine-status` answers a Worker machine's record state: the status carries the state alone, with
/// no usage numbers the record does not hold.
@Suite
struct CloudMachineRecordReadTests {
    @Test func aWorkerMachineStatusCarriesItsRecordState() {
        #expect(CloudMachineStats(state: "running").state == "running")
        #expect(CloudMachineStats(state: "running").cpus == nil)
    }
}
