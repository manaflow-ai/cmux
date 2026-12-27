@testable import CmuxNextCloudUI
import Foundation
import Testing

/// What Cloud v1 offers, checked against classic cmux: sizes, limits, network rules, ports, order and creates.
@MainActor @Suite struct ClassicCloudParityTests {
    private func limits(_ json: String) throws -> ClassicCloudLimits { try JSONDecoder().decode(ClassicCloudLimits.self, from: Data(json.utf8)) }

    @Test func aListedMachineCarriesItsDetailsAndThePlansLimits() throws {
        let listing = try JSONDecoder().decode(CloudClassicVMs.Listing.self, from: Data(#"""
        {"machines":[{"id":"a","name":"box","status":"running","stage":"ready","kind":"desktop","address":{"ipv4":"10.40.0.10"},"agentUpdates":"image",
          "capabilities":{"fork":true,"sizing":true},"resources":{"vcpus":4,"memoryMb":8192}},
          {"id":"b","name":"odd","status":"running","stage":"ready","address":"not an object"}],
         "limits":{"savedVmCount":2,"savedVmLimit":10,"poolVcpus":20,"poolMemoryMb":40960,"usedVcpus":4,"usedMemoryMb":8192}}
        """#.utf8))
        let box = try #require(listing.machines.first?.details)
        #expect(box.isDesktop && box.privateAddress == "10.40.0.10" && box.capabilities?.fork == true && box.size?.vcpus == 4)
        #expect(listing.machines.last?.details == .init())
        #expect(listing.limits?.countText == "2/10")
        #expect(listing.limits?.machinesText == ClassicCloudStrings.machinesInUse(2, of: 10))
        #expect(listing.limits?.poolFits(vcpus: 16, memoryMb: 32768) == true)
        #expect(listing.limits?.poolFits(vcpus: 17, memoryMb: 0) == false)
    }

    @Test func machineQuotaFallsBackToListedCountWithoutInventingAnAllowance() throws {
        let capped = try self.limits(#"{"savedVmLimit":5}"#)
        #expect(capped.withMachineCount(0).machineMeterText == "0/5")
        let limits = try self.limits(#"{"planId":"pro"}"#)
        #expect(limits.withMachineCount(0).countText == "0")
        #expect(limits.withMachineCount(1).machineMeterText == ClassicCloudStrings.machinesInUse(1))
    }

    /// Classic's rule for a server that does not name a verb, and for a fork made from a snapshot.
    @Test func aVerbNobodyNamedIsOfferedExceptRestart() {
        let old = ClassicCloudMachineDetails()
        #expect(old.canCheckpoint && old.canResize && old.canFork && !old.canRestart)
        #expect(ClassicCloudMachineDetails(capabilities: .init(snapshot: true, restore: true, fork: false)).canFork)
        #expect(!ClassicCloudMachineDetails(capabilities: .init(snapshot: true, restore: false, fork: false)).canFork)
    }

    @Test func theFormOffersThePlansSizesAndNamesThePlanOfLockedOnes() throws {
        let plan = try limits(#"{"memoryOptionsMb":[4096,8192],"lockedMemoryOptionsMb":[32768],"memoryUpgradePlansByMb":{"32768":"max"}}"#)
        var form = ClassicCloudMachineForm(name: " box ", limits: plan, machines: [.init(id: "a", name: "old")])
        #expect(form.sizes == [4096, 8192] && form.lockedSizes == [32768] && form.memoryMb == 8192)
        // `#expect` takes no mutating call, so each one's answer is read first.
        let pickedLocked = form.pick(memoryMb: 32768)
        #expect(!pickedLocked && form.memoryMb == 8192 && form.upgradePlan == "max")
        #expect(form.title(memoryMb: 32768).contains("Max"))
        let picked = form.pick(memoryMb: 4096)
        #expect(picked)
        #expect(form.request == .init(name: "box", memoryMb: 4096, keepsAgentsUpdated: true))
        // A fork keeps its source's size, network and agents, so it asks for none.
        form.source = form.machines.first
        #expect(form.request == .init(name: "box", source: .init(id: "a", name: "old")))
        form.update(limits: plan, machines: [])
        #expect(!form.isFork)
        let none = ClassicCloudMachineForm(limits: try limits(#"{"memoryOptionsMb":[],"lockedMemoryOptionsMb":[8192]}"#), machines: [])
        #expect(none.hasNoSize && !none.canCreate)
    }

    @Test func aMachineOnlyGrowsWithinThePlan() throws {
        let plan = try limits(#"{"maxVcpus":16,"poolVcpus":20,"poolMemoryMb":40960,"usedVcpus":12,"usedMemoryMb":8192}"#)
        let size = ClassicCloudMachineDetails.Shape(vcpus: 4, memoryMb: 8192, diskMb: 32768)
        func allowed(_ steps: [ClassicCloudResize], running: Bool) -> [Int] { steps.filter { $0.isAllowed(from: size, limits: plan, isRunning: running) }.map(\.argument.value) }
        #expect(allowed(ClassicCloudResize.cpus, running: true) == [8, 12])
        #expect(allowed(ClassicCloudResize.cpus, running: false) == [8, 12, 16])
        #expect(allowed(ClassicCloudResize.memories, running: true) == [16384, 24576, 32768])
        #expect(allowed(ClassicCloudResize.disks, running: true) == [65536, 131_072, 262_144])
    }

    @Test func networkRulesTakeOnlyExactNamesAndRealRanges() {
        var policy = ClassicCloudNetworkPolicy()
        let taken = policy.add(domain: "https://API.example.com/v1")
        #expect(taken == nil && policy.domains == ["api.example.com"])
        for refused in ["api.example.com", "*.example.com", "local"] {
            let refusal = policy.add(domain: refused)
            #expect(refusal != nil, "\(refused)")
        }
        for (range, port, isTaken) in [("203.0.113.0/24", "443", true), ("2001:db8::/32", "", true), ("203.0.113.0/33", "", false), ("10.0.0.1", "70000", false)] {
            let refusal = policy.add(range: range, port: port, transport: "tcp")
            #expect((refusal == nil) == isTaken, "\(range)")
        }
        #expect(policy.ranges.map(\.title) == ["203.0.113.0/24 · TCP 443", "2001:db8::/32"])
    }

    @Test func aPolicyThatHidesTheAgentsHostsWarns() {
        let catalog = ClassicCloudNetworkCatalog(presets: [.init(id: "npm", label: "npm", domains: ["registry.npmjs.org"])], requiredDomains: ["cmux.com"],
                                                 agentUpdateDomains: ["registry.npmjs.org"])
        var policy = ClassicCloudNetworkPolicy()
        #expect(!catalog.blocksAgentUpdates(policy))
        policy.mode = .allowlist
        #expect(catalog.blocksAgentUpdates(policy))
        policy.presets = ["npm"]
        #expect(!catalog.blocksAgentUpdates(policy))
        policy.mode = .none
        #expect(catalog.blocksAgentUpdates(policy))
    }

    @Test func portsAreWhatAForwardReaches() {
        let table = """
        LISTEN 0 511 0.0.0.0:3000 0.0.0.0:*
        LISTEN 0 511 [::]:5173 [::]:*
        LISTEN 0 128 127.0.0.1:5432 0.0.0.0:*
        LISTEN 0 128 127.0.0.53%lo:53 0.0.0.0:*
        LISTEN 0 128 0.0.0.0:22 0.0.0.0:*
        LISTEN 0 511 *:3000 *:*
        """
        #expect(ClassicCloudMachineInspection.ports(in: table) == [3000, 5173, 5432])
    }

    /// A service that listens on `::1` alone is forwarded there: 127.0.0.1 would reach nothing.
    @Test func aPortIsForwardedToTheAddressItListensOn() {
        let table = """
        LISTEN 0 511 [::1]:5173 [::]:*
        LISTEN 0 511 [::1]:3000 [::]:*
        LISTEN 0 511 127.0.0.1:3000 0.0.0.0:*
        LISTEN 0 511 [::]:8000 [::]:*
        """
        #expect(ClassicCloudMachineInspection.hosts(in: table) == [5173: "::1", 3000: "127.0.0.1", 8000: "127.0.0.1"])
    }

    /// The container runtime picks a new port each boot, so its owner hides it and never its number.
    @Test func theContainerRuntimesPortIsNotAPersonsPort() {
        let table = """
        LISTEN 0 4096 127.0.0.1:37071 0.0.0.0:* users:(("containerd",pid=1353,fd=14))
        tcp 0 0 127.0.0.1:37072 0.0.0.0:* LISTEN 1353/dockerd
        LISTEN 0 511 *:3000 *:* users:(("node",pid=20,fd=9),("containerd",pid=1353,fd=14))
        LISTEN 0 511 *:4000 *:* users:(("python3",pid=21,fd=3))
        LISTEN 0 511 *:5000 *:*
        """
        #expect(ClassicCloudMachineInspection.ports(in: table) == [3000, 4000, 5000])
    }

    @Test func pinnedMachinesComeFirstAndMovesStayAmongTheirKind() {
        var order = ClassicCloudMachineOrder()
        #expect(order.sorted(["a", "b", "c"]) == ["a", "b", "c"])
        order.pinned = ["c"]
        #expect(order.sorted(["a", "b", "c"]) == ["c", "a", "b"])
        #expect(!order.canMove("a", by: -1, in: ["c", "a", "b"]) && !order.canMove("b", by: 1, in: ["c", "a", "b"]))
        order.move("b", by: -1, in: ["c", "a", "b"])
        #expect(order.sorted(["a", "b", "c", "new"]) == ["c", "b", "a", "new"])
    }

    /// The desktop's page keeps its path and query, and names this Mac's end of the forward.
    @Test func theDesktopOpensThroughTheForward() throws {
        let local = try #require(URL(string: "http://127.0.0.1:52000/"))
        let page = URL(string: "http://10.40.0.10:6901/vnc.html?autoconnect=1&host=10.40.0.10&port=6901")
        #expect(ClassicCloudController.desktop(page: page, through: local).absoluteString == "http://127.0.0.1:52000/vnc.html?host=127.0.0.1&port=52000&autoconnect=1&resize=remote&reconnect=1&reconnect_delay=2000")
        #expect(ClassicCloudController.desktop(page: nil, through: local) == local)
    }

    @Test func gaugesFallBackToTheMachinesSize() {
        let size = ClassicCloudMachineDetails.Shape(vcpus: 4, memoryMb: 8192, diskMb: nil)
        #expect(ClassicCloudController.gauges(nil, size: size).map(\.value) == [ClassicCloudStrings.vcpus(4), ClassicCloudStrings.gigabytes("8")])
        #expect(ClassicCloudController.gauges(nil, size: nil).isEmpty)
    }

    /// A create and a fork send only what their route takes.
    @Test func createAndForkSendTheirOwnArguments() async throws {
        let sent = Sent()
        let vms = CloudClassicVMs { args, _ in
            await sent.add(args.mapValues { "\($0)" })
            return Data(#"{"id":"n","name":"box","status":"creating","stage":"starting"}"#.utf8)
        }
        _ = try await vms.make(.init(name: "box", memoryMb: 4096, keepsAgentsUpdated: true), key: "k1")
        _ = try await vms.make(.init(source: .init(id: "a", name: "old")), key: "k2")
        #expect(await sent.calls == [["verb": "create", "idempotency_key": "k1", "name": "box", "memory_mb": "4096", "agent_updates": "latest"],
                                     ["verb": "fork", "idempotency_key": "k2", "id": "a"]])
    }

    private actor Sent {
        var calls: [[String: String]] = []
        func add(_ call: [String: String]) { calls.append(call) }
    }
}
