@testable import CmuxNextCloud
import Foundation
import Testing

/// Every create-time Cloud size through the app's own create (``CloudMachineRequest/atLeast(cpu:memoryMb:diskMb:)``),
/// under every plan's largest size: the ladder is cmux-platform domain/Sizes.ts MACHINE_SIZES (`lgx` is resize-only,
/// so no create names it). Two known issues are pinned with `withKnownIssue`: a pick that does not reach the machine.
@Suite struct CloudSizeMatrixTests {
    let gib: Int64 = 1_073_741_824

    /// The platform's ladder: vCPUs, memory MiB, disk MiB.
    static let ladder: [(CloudChatSize, Int, Int, Int)] = [
        (.sm, 2, 4_096, 16_384), (.md, 4, 8_192, 32_768), (.lg, 8, 16_384, 65_536),
        (.xl, 16, 32_768, 131_072), (.xxl, 32, 65_536, 131_072),
    ]

    /// The default machine a create starts from with `cloud.defaultMachineSize` on `auto` (the warm spare's shape).
    let start = (cpu: 2, memoryMb: 4_096, diskMb: 20_480)

    @Test func everySizeHasThePlatformsShapeInLadderOrder() {
        #expect(CloudChatSize.allCases.map(\.rawValue) == ["sm", "md", "lg", "xl", "2xl"])
        for (size, cpu, memory, disk) in Self.ladder {
            #expect((size.cpu, size.memoryMb, size.diskMb) == (cpu, memory, disk), "\(size)")
        }
        #expect(CloudChatSize.allCases == CloudChatSize.allCases.sorted())
    }

    /// Under every plan that admits it, each size reaches the create whole: its vCPUs, memory and at least its disk.
    @Test(arguments: CloudChatSize.allCases)
    func everyAdmittedSizeReachesTheCreateWhole(planMax: CloudChatSize) {
        for (size, cpu, memory, disk) in Self.ladder where size <= planMax {
            let request = CloudMachineRequest(startChatKey: "k", sizedFor: nil, team: nil, size: size, planMax: planMax)
            let asked = request.atLeast(cpu: start.cpu, memoryMb: start.memoryMb, diskMb: start.diskMb)
            #expect(asked == (cpu, memory, max(disk, start.diskMb)), "\(size) under \(planMax)")
        }
    }

    /// A grown disk (the folder needs more than the size's own) is asked for every size, never less than the size's disk.
    @Test(arguments: CloudChatSize.allCases)
    func aGrownDiskIsAskedForEverySize(size: CloudChatSize) {
        let bytes = Int64(size.diskMb) * 1_048_576
        let grown = CloudChatSize.grownDiskMb(size, bytes: bytes, planMax: .xxl)
        let request = CloudMachineRequest(startChatKey: "k", sizedFor: nil, team: nil, size: size, diskMb: grown, planMax: .xxl, bytes: bytes)
        let asked = request.atLeast(cpu: start.cpu, memoryMb: start.memoryMb, diskMb: start.diskMb)
        #expect(asked.diskMb >= size.diskMb)
        if let grown { #expect(asked.diskMb == max(grown, start.diskMb)) }
        #expect(Int64(asked.diskMb) * 1_048_576 <= CloudChatSize.largestDiskBytes(planMax: .xxl))
    }

    /// Known issue: with the plan not known (`cloud.plan.get` failed or an older server), a size the person picked keeps
    /// the default's vCPUs and memory: `atLeastForFolder` cannot tell a pick from a size picked for the folder's disk,
    /// and raises vCPUs and memory only as far as `chatPlanMax`. A pick of `lg` boots 2 vCPU, 4 GB, 64 GB.
    @Test func aPickWithThePlanNotKnownGetsItsWholeRow() {
        withKnownIssue("CloudMachineRequest.atLeastForFolder: no planMax keeps the default's cpu and memory") {
            let lg = CloudMachineRequest(startChatKey: "k", sizedFor: nil, team: nil, size: .lg)
            #expect(lg.atLeast(cpu: start.cpu, memoryMb: start.memoryMb, diskMb: start.diskMb) == (8, 16_384, 65_536))
        }
    }

    /// Known issue: `cloud.defaultMachineSize` is the create's base machine (CloudMachineCreateFlow.create) and the pick
    /// only raises it, so with the setting at `lg` a pick of `sm` boots `lg` and misses the warm spare.
    @Test func aPickSmallerThanTheSettingIsTheMachine() {
        withKnownIssue("CloudMachineCreateFlow: the setting's shape is a floor under the person's pick") {
            let sm = CloudMachineRequest(startChatKey: "k", sizedFor: nil, team: nil, size: .sm, planMax: .xxl)
            #expect(sm.atLeast(cpu: 8, memoryMb: 16_384, diskMb: 65_536) == (2, 4_096, 20_480))
        }
    }
}
