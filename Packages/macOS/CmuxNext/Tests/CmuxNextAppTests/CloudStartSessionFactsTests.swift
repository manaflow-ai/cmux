@testable import CmuxNextApp
import CmuxNextCloudUI
import Foundation
import Testing

/// A failed Cloud start reads the facts of the machine it made before it deletes it (``CloudStartSession/releasing(made:name:id:account:facts:delete:_:)``).
@MainActor @Suite(.serialized)
struct CloudStartSessionFactsTests {
    /// Production 2026-11-29 13:31Z (cmuxterm-hq run 46263726369): a new machine refused for its model route was deleted
    /// before anything read it. Its facts are read first, ride the failure's details, and the delete still runs after.
    @Test func aFailedStartReadsItsMachinesFactsBeforeTheDelete() async throws {
        let services = CloudStartSessionTests.fixture().services
        let start = CloudStartSession(services: services)
        var order: [String] = []
        func run(made: Bool, delete: @escaping @MainActor () async throws -> Void = {}) async -> ActionFailure? {
            do {
                _ = try await start.releasing(made: made, name: "chat-1", id: "vm-chat-1", account: services.cloud.account,
                                              facts: { order.append("facts"); return ["machine_image_stamp": "vm-ee9fd501"] },
                                              delete: { order.append("delete"); try await delete() }) { () async throws -> Int in throw ActionFailure(message: "route refused") }
                return nil
            } catch { return error as? ActionFailure }
        }
        let refused = await run(made: true)
        #expect(order == ["facts", "delete"], "\(order)")
        #expect(refused?.details["machine_image_stamp"] == "vm-ee9fd501" && refused?.message == "route refused", "\(String(describing: refused))")
        order = []
        let kept = await run(made: true) { throw ActionFailure(message: "delete refused") }
        // A refused delete is tried again (CloudStartRelease.standard, #71818): the facts are read once, first.
        let deletes = Array(repeating: "delete", count: CloudStartRelease.standard.tries + 1)
        #expect(order == ["facts"] + deletes && kept?.details["machine_image_stamp"] == "vm-ee9fd501", "\(order)")
        order = []
        _ = await run(made: false)
        #expect(order.isEmpty, "a machine the start found is neither read nor deleted: \(order)")
    }
}
