@testable import CmuxNextApp
import CmuxNextCloud
import CmuxNextDaemon
import Foundation
import Testing

/// A Cloud chat's picked machine size (the Cloud options' Machine size) is the size its create asks, on every row of
/// the menu: whether or not the plan's largest size is known, whether the Default Machine Size is larger or smaller,
/// and on a server that has no `cloud.machine.place`. A folder that needs more still raises it.
@MainActor @Suite(.serialized) struct CloudStartChatPickedSizeTests {
    @MainActor final class Calls {
        var ops: [(op: String, args: JSONValue)] = []
        var refusesPlace = false
    }

    private nonisolated static let machine: JSONValue = .object(["id": .string("vm_00000000000000000009"), "status": .string("provisioning")])

    private func flow(_ calls: Calls, defaultSize: (cpu: Int, memoryMb: Int, diskMb: Int)? = nil) -> CloudMachineCreateFlow {
        CloudMachineCreateFlow(
            run: { op, args, _, _ in
                await MainActor.run { calls.ops.append((op, args)) }
                if op == "cloud.machine.place", await MainActor.run(body: { calls.refusesPlace }) {
                    throw CloudAppOpFailure(code: "cmux.cloud.invalid_args", message: "unknown op cloud.machine.place")
                }
                return .object(["machine": Self.machine])
            },
            confirm: { _ in true },
            approve: { _, _, _ in nil },
            pause: { _ in },
            defaultSize: defaultSize)
    }

    private func request(picked: CloudChatSize?, size: CloudChatSize? = nil, planMax: CloudChatSize? = nil) -> CloudMachineRequest {
        CloudMachineRequest(startChatKey: UUID().uuidString, sizedFor: nil, team: "team_1", size: size ?? picked, planMax: planMax, picked: picked)
    }

    private func asked(_ calls: Calls) -> (cpu: Int?, memoryMb: Int?, diskMb: Int?) {
        let size = calls.ops.last?.args["size"]
        return (size?["cpu"]?.doubleValue.map(Int.init), size?["memory_mb"]?.doubleValue.map(Int.init), size?["disk_mb"]?.doubleValue.map(Int.init))
    }

    @Test(arguments: CloudChatSize.allCases)
    func everyPickedSizeIsTheSizeAskedWhenThePlanNamesNoLargest(_ picked: CloudChatSize) async throws {
        let calls = Calls()
        _ = try await flow(calls).create(name: nil, startedByPerson: true, request: request(picked: picked))
        // The size's own disk, never under the default machine's 20 GB (Settings' Default Machine Size table).
        let disks: [CloudChatSize: Int] = [.sm: 20480, .md: 32768, .lg: 65536, .xl: 131_072, .xxl: 131_072]
        #expect(asked(calls).cpu == picked.cpu)
        #expect(asked(calls).memoryMb == picked.memoryMb)
        #expect(asked(calls).diskMb == disks[picked])
    }

    @Test(arguments: CloudChatSize.allCases)
    func everyPickedSizeIsTheSizeAskedUnderAPlanThatGivesIt(_ picked: CloudChatSize) async throws {
        let calls = Calls()
        _ = try await flow(calls).create(name: nil, startedByPerson: true, request: request(picked: picked, planMax: .xxl))
        #expect(asked(calls).cpu == picked.cpu && asked(calls).memoryMb == picked.memoryMb)
    }

    @Test func aPickBelowTheDefaultMachineSizeIsNotRaisedToIt() async throws {
        let calls = Calls()
        let large = (cpu: 8, memoryMb: 16384, diskMb: 65536)
        _ = try await flow(calls, defaultSize: large).create(name: nil, startedByPerson: true, request: request(picked: .sm, planMax: .xl))
        #expect(asked(calls).cpu == 2 && asked(calls).memoryMb == 4096)
    }

    @Test func noPickKeepsTheDefaultMachineSize() async throws {
        let calls = Calls()
        let large = (cpu: 8, memoryMb: 16384, diskMb: 65536)
        _ = try await flow(calls, defaultSize: large).create(name: nil, startedByPerson: true, request: request(picked: nil))
        #expect(asked(calls).cpu == 8 && asked(calls).memoryMb == 16384 && asked(calls).diskMb == large.diskMb)
    }

    @Test func aFolderThatNeedsMoreStillRaisesThePick() async throws {
        let calls = Calls()
        _ = try await flow(calls).create(name: nil, startedByPerson: true, request: request(picked: .md, size: .lg, planMax: .xl))
        #expect(asked(calls).cpu == 8 && asked(calls).memoryMb == 16384 && asked(calls).diskMb == CloudChatSize.lg.diskMb)
    }

    @Test func aServerWithoutPlaceMakesThePickedSizeThroughCreate() async throws {
        let calls = Calls()
        calls.refusesPlace = true
        let made = try await flow(calls).create(name: nil, startedByPerson: true, request: request(picked: .lg))
        #expect(made == Self.machine)
        #expect(calls.ops.map(\.op) == ["cloud.machine.place", "cloud.machine.create"])
        #expect(calls.ops[0].args == calls.ops[1].args)
        #expect(asked(calls).cpu == 8 && asked(calls).memoryMb == 16384)
    }
}
