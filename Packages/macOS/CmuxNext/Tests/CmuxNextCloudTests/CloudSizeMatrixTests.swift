@testable import CmuxNextCloud
import Foundation
import Testing

/// Every create-time Cloud size through the app's own create (``CloudMachineRequest/atLeast(cpu:memoryMb:diskMb:)``),
/// under every plan's largest size: the ladder is cmux-platform domain/Sizes.ts MACHINE_SIZES (`lgx` is resize-only,
/// so no create names it). A size the person picked (``CloudMachineRequest/chatPick``) is the machine whatever the
/// default machine or the plan as known.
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

    /// With the plan not known (`cloud.plan.get` failed, or an older server), a size the person picked still gets its
    /// whole row: a pick of `lg` once booted 2 vCPU, 4 GB, 64 GB.
    @Test func aPickWithThePlanNotKnownGetsItsWholeRow() {
        for (size, cpu, memory, disk) in Self.ladder {
            let pick = CloudMachineRequest(startChatKey: "k", sizedFor: nil, team: nil, size: size, pick: size)
            let asked = pick.atLeast(cpu: start.cpu, memoryMb: start.memoryMb, diskMb: start.diskMb)
            #expect(asked == (cpu, memory, size == .sm ? start.diskMb : disk), "\(size)")
        }
    }

    /// `cloud.defaultMachineSize` is the create's default machine, not a floor under a pick: with the setting at `lg` a
    /// pick of `sm` boots `sm` at the warm spare's shape (once it booted `lg`), and every smaller pick is its own row.
    @Test func aPickSmallerThanTheSettingIsTheMachine() {
        let setting = (cpu: 32, memoryMb: 65_536, diskMb: 131_072)
        for (size, cpu, memory, disk) in Self.ladder {
            let pick = CloudMachineRequest(startChatKey: "k", sizedFor: nil, team: nil, size: size, planMax: .xxl, pick: size)
            let asked = pick.atLeast(cpu: setting.cpu, memoryMb: setting.memoryMb, diskMb: setting.diskMb)
            #expect(asked == (cpu, memory, size == .sm ? start.diskMb : disk), "\(size)")
        }
    }

    /// A pick whose folder needs more disk than the pick's own still gets the pick's vCPUs and memory, and the disk.
    @Test func aPickKeepsItsRowWithAGrownDisk() {
        let bytes = 40 * gib
        let grown = CloudChatSize.grownDiskMb(.md, bytes: bytes, planMax: .lg)
        let pick = CloudMachineRequest(startChatKey: "k", sizedFor: nil, team: nil, size: .md, diskMb: grown, planMax: .lg, bytes: bytes, pick: .md)
        let asked = pick.atLeast(cpu: start.cpu, memoryMb: start.memoryMb, diskMb: start.diskMb)
        #expect((asked.cpu, asked.memoryMb) == (4, 8_192))
        #expect(asked.diskMb >= max(grown ?? 0, CloudChatSize.md.diskMb))
    }

    /// No pick: the default machine stays the floor, as before (the setting's shape, and Auto's warm spare).
    @Test func noPickKeepsTheDefaultMachine() {
        let none = CloudMachineRequest(startChatKey: "k", sizedFor: nil, team: nil, size: .sm, planMax: .xxl)
        #expect(none.atLeast(cpu: 8, memoryMb: 16_384, diskMb: 65_536) == (8, 16_384, 65_536))
        #expect(none.atLeast(cpu: start.cpu, memoryMb: start.memoryMb, diskMb: start.diskMb) == (2, 4_096, 20_480))
    }
}
