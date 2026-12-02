@testable import CmuxMobileAgentChat
import Foundation
import Testing

@MainActor
@Suite struct ComposerMachineChipTests {
    @Test func rawMachineIDAndFriendlyFallback() {
        #expect(isRawMachineID("0195f1b2-3c4d-7e8f-9a0b-1c2d3e4f5a6b"))
        #expect(isRawMachineID("vm-a1b2c3d4e5f6"))
        #expect(isRawMachineID("abcdef0123456789"))
        #expect(!isRawMachineID("atlas-box"))
        #expect(!isRawMachineID("Leo's Studio"))

        #expect(shownMachineName("atlas-box") == "atlas-box")
        #expect(shownMachineName("0195f1b2-3c4d-7e8f-9a0b-1c2d3e4f5a6b") == nil)
        #expect(shownMachineName("  ") == nil)

        let rawCloudWithSpec = AgentChatMachineState(
            kind: .cloud,
            id: "0195f1b2-3c4d-7e8f-9a0b-1c2d3e4f5a6b",
            name: "vm-0195f1b2c3d4",
            cloudMachine: AgentCloudMachineInfo(
                id: "0195f1b2-3c4d-7e8f-9a0b-1c2d3e4f5a6b",
                name: "",
                status: .running,
                size: AgentCloudMachineSpec(cpu: 4, memoryMB: 16_384, diskMB: 65_536)
            )
        )
        #expect(rawCloudWithSpec.displayName == "Cloud · 4 vCPU")

        let rawCloudPlain = AgentChatMachineState(kind: .cloud, name: "0195f1b2-3c4d-7e8f-9a0b-1c2d3e4f5a6b")
        #expect(rawCloudPlain.displayName == "Cloud")

        let localFallback = AgentChatMachineState(kind: .local, name: "vm-0195f1b2c3d4", localName: nil)
        #expect(localFallback.displayName == "This Mac")
    }

    @Test func readyHasNoGreenDotAndNonReadyUsesSteadyTones() {
        #expect(MachineChipState.ready.dot == .none)
        #expect(MachineChipState.ready.stateWord == nil)

        for yellow in [
            MachineChipState.reconnecting, .starting, .syncing, .moving, .capturing, .restoring, .waking,
        ] {
            #expect(yellow.dot == .warning)
            #expect(yellow.stateWord != nil)
        }

        #expect(MachineChipState.paused.dot == .muted)
        #expect(MachineChipState.paused.stateWord == "Asleep")
        #expect(MachineChipState.deleting.dot == .muted)
        #expect(MachineChipState.deleting.stateWord == nil)

        for red in [MachineChipState.partial, .failed, .machineFailed] {
            #expect(red.dot == .danger)
            #expect(red.stateWord != nil)
        }
    }

    @Test func parsesAcpmuxHealthAndComputesBinaryGiBMeters() throws {
        let json: JSONValue = .object([
            "load": .array([.number(0.44), .number(0.3)]),
            "cpus": .number(4),
            "ram": .object(["freeBytes": .number(12_900_000_000)]),
            "disk": .object(["freeBytes": .number(60_130_000_000), "totalBytes": .number(68_720_000_000)]),
        ])
        let health = try #require(AgentMachineResources(healthJSON: json))
        #expect(health.load1 == 0.4)
        #expect(health.cores == 4)

        let unsupported = AgentMachineResources(healthJSON: .object(["unsupported": .bool(true), "cpus": .number(4)]))
        #expect(unsupported == nil)

        let card = CloudMachineCardModel.build(
            from: AgentChatMachineState(
                kind: .cloud,
                id: "vm-1",
                name: "atlas-box",
                connected: true,
                cloudMachine: AgentCloudMachineInfo(
                    id: "vm-1",
                    name: "atlas-box",
                    status: .running,
                    size: AgentCloudMachineSpec(cpu: 4, memoryMB: 16_384, diskMB: 65_536)
                ),
                resources: health
            )
        )
        #expect(card.status == .awake)
        #expect(card.specs?.formattedSpecs == "4 vCPU · 16 GB · 64 GB disk")
        #expect(!card.canWake)

        guard case .readings(let load, let memory, let disk) = card.usage else {
            Issue.record("Expected readings on awake Cloud machine")
            return
        }
        #expect(load?.load == 0.4)
        #expect(load?.cores == 4)
        #expect(load?.formattedValue == "0.4/4 cores busy")
        #expect(abs((load?.fraction ?? 0) - 0.1) < 0.001)

        // 12.9 decimal GB = 12.01 binary GiB -> 4 of 16 GB used (matching Mac #72473 / #72483)
        #expect(memory?.freeGB == 12)
        #expect(memory?.usedGB == 4)
        #expect(memory?.totalGB == 16)
        #expect(abs((memory?.fraction ?? 0) - 0.25) < 0.01)
        #expect(memory?.formattedValue == "4 of 16 GB")

        #expect(disk?.usedGB == 8)
        #expect(disk?.totalGB == 64)
        #expect(disk?.formattedValue == "8 of 64 GB")
    }

    @Test func omitsUnavailableReadingsAndUsesHostTotalsWithoutSpecs() {
        // Missing load1 + missing disk -> Load and Disk omitted cleanly, Memory without total shows "free" without bar.
        let memoryOnly = CloudMachineCardModel.build(
            from: AgentChatMachineState(
                kind: .cloud,
                id: "vm-2",
                name: "mini-box",
                connected: true,
                cloudMachine: AgentCloudMachineInfo(id: "vm-2", name: "mini-box", status: .running),
                resources: AgentMachineResources(ramFreeGB: 12.9, load1: nil, cores: 4)
            )
        )
        guard case .readings(let load, let memory, let disk) = memoryOnly.usage else {
            Issue.record("Expected memory-only readings")
            return
        }
        #expect(load == nil)
        #expect(disk == nil)
        #expect(memory?.totalGB == nil)
        #expect(memory?.fraction == nil)
        #expect(memory?.formattedValue == "12 GB free")

        // Uses host health totals when machine spec is absent (#72483).
        let hostTotals = CloudMachineCardModel.build(
            from: AgentChatMachineState(
                kind: .cloud,
                id: "vm-3",
                name: "box",
                connected: true,
                resources: AgentMachineResources(
                    ramFreeGB: 16.2,
                    ramTotalGB: 16.75,
                    diskFreeGB: 60.13,
                    diskTotalGB: 68.72,
                    load1: 0.4,
                    cores: 4
                )
            )
        )
        guard case .readings(_, let mem2, let disk2) = hostTotals.usage else {
            Issue.record("Expected readings from host totals")
            return
        }
        #expect(mem2?.usedGB == 0.5)
        #expect(mem2?.totalGB == 15.6)
        #expect(disk2?.usedGB == 8)
        #expect(disk2?.totalGB == 64)
    }

    @Test func asleepSuppressesStaleMetersAndUnreadShowsPlaceholder() {
        let staleReadings = AgentMachineResources(ramFreeGB: 12.9, diskFreeGB: 50, diskTotalGB: 64, load1: 1.0, cores: 4)
        let asleep = AgentChatMachineState(
            kind: .cloud,
            id: "vm-sleep",
            name: "sleepy",
            connected: false,
            chipState: .paused,
            cloudMachine: AgentCloudMachineInfo(id: "vm-sleep", name: "sleepy", status: .paused),
            resources: staleReadings
        ).cardModel()
        #expect(asleep.status == .asleep)
        #expect(asleep.usage == .asleep)
        #expect(asleep.canWake)

        let awakeUnread = AgentChatMachineState(
            kind: .cloud,
            id: "vm-awake",
            name: "fresh",
            connected: true,
            cloudMachine: AgentCloudMachineInfo(id: "vm-awake", name: "fresh", status: .running),
            resources: nil
        ).cardModel()
        #expect(awakeUnread.status == .awake)
        #expect(awakeUnread.usage == .unread)
        #expect(!awakeUnread.canWake)
    }

    @Test func storeHidesChipBeforeFirstTurnAndOptimisticallyWakes() async throws {
        let machine = AgentChatMachineState(
            kind: .cloud,
            id: "vm-wake",
            name: "atlas-box",
            connected: false,
            chipState: .paused,
            cloudMachine: AgentCloudMachineInfo(id: "vm-wake", name: "atlas-box", status: .paused)
        )
        let summary = AgentSessionSummary(
            id: "chat-1", name: "Chat", harness: "claude", agentName: "Claude",
            cwd: "~", workspaceTitle: "repo", macName: "atlas-box", status: .idle,
            machine: machine
        )
        let source = MockAgentSession(summary: summary, richFirstTurn: false, history: false)
        var wakeCalls = 0
        source.onWakeCloudMachine = { mock in
            wakeCalls += 1
            try await Task.sleep(for: .milliseconds(30))
            mock.setMachine(AgentChatMachineState(
                kind: .cloud,
                id: "vm-wake",
                name: "atlas-box",
                connected: true,
                cloudMachine: AgentCloudMachineInfo(id: "vm-wake", name: "atlas-box", status: .running)
            ))
        }
        let store = AgentChatStore(source: source)

        // New chat with 0 turns hides the chip.
        #expect(store.isNewChat)
        #expect(store.composerMachine == nil)

        // Adding a turn exposes the started chat's chip.
        store.send(prompt: "hi")
        for _ in 0..<100 where store.composerMachine == nil { await Task.yield() }
        let initialChip = try #require(store.composerMachine)
        #expect(initialChip.resolvedChipState() == .paused)

        // Waking enters optimistic Waking immediately and transitions cleanly to Awake (.ready).
        store.wakeCloudMachine()
        #expect(store.composerMachine?.resolvedChipState() == .waking)
        for _ in 0..<200 where store.composerMachine?.resolvedChipState() != .ready {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(wakeCalls == 1)
        #expect(store.composerMachine?.resolvedChipState() == .ready)
    }
}
