@testable import CmuxNextCloudUI
import CmuxNextDaemonService
import CmuxNextWakeups
import Foundation
import Testing

/// What one Classic machine asks of its account, with the account's answers faked.
@MainActor @Suite struct ClassicCloudSessionTests {
    private actor Account {
        private(set) var calls: [[String: String]] = []
        private var failures: Int
        init(failures: Int = 0) { self.failures = failures }

        func answer(_ args: [String: String]) throws -> Data {
            calls.append(args)
            if failures > 0 {
                failures -= 1
                throw URLError(.timedOut)
            }
            return switch args["verb"] {
            case "list": Data(#"{"machines":[{"id":"a","name":"box","status":"paused","stage":"paused"}]}"#.utf8)
            case "displays": Data(#"{"displays":[1,2]}"#.utf8)
            case "new_display": Data(#"{"created":2,"displays":[1,2]}"#.utf8)
            default: Data("{}".utf8)
            }
        }
    }

    private func session(_ account: Account) -> ClassicCloudMachineSession {
        let vms = CloudClassicVMs { args, _ in try await account.answer(args.mapValues { "\($0)" }) }
        return ClassicCloudMachineSession(vm: .init(id: "a", name: "box", status: "running", stage: "ready"), vms: vms, binary: URL(filePath: "/usr/bin/false"),
                                          pathsRoot: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                          daemon: DaemonService(machineID: "a", mainWork: MainWorkScheduler(budget: MainFrameBudget())),
                                          deviceFingerprint: { "device" }, deviceName: "Mac")
    }

    /// Looking at the pane connects a machine that runs. One that went to sleep since the last list stays asleep: only a
    /// person's press wakes (and bills) it.
    @Test func lookingAtAMachineNeverWakesIt() async {
        let account = Account(), session = session(account)
        await session.connectIfRunning()
        #expect(session.state == .paused)
        #expect(await account.calls.map { $0["verb"] } == ["list"])
        await session.connectIfRunning()
        #expect(await account.calls.count == 1)
    }

    @Test func displaysAreTheHelpersOwnList() async {
        let account = Account(failures: 1), inspection = session(account).inspection
        await inspection.readDisplays()
        #expect(inspection.displaysPhase == .failed && inspection.displays.isEmpty)
        await inspection.readDisplays()
        #expect(inspection.displaysPhase == .read && inspection.displays == [1, 2])
        #expect(ClassicCloudMachineInspection.port(ofDisplay: 2) == 6902)
    }

    /// A press of New Display that got no answer is asked again under the same id, so the machine never starts two.
    @Test func aDisplayAskedAgainKeepsItsRequest() async throws {
        let account = Account(failures: 1), inspection = session(account).inspection
        await #expect(throws: URLError.self) { try await inspection.startDisplay() }
        let made = try await inspection.startDisplay()
        #expect(made == 2 && inspection.displays == [2] && !inspection.isStartingDisplay)
        _ = try await inspection.startDisplay()
        let requests = await account.calls.compactMap { $0["request_id"] }
        #expect(requests.count == 3 && requests[0] == requests[1] && requests[1] != requests[2])
    }
}
