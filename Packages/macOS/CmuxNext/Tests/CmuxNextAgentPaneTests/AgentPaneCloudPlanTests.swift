import CmuxNextCloud
import CmuxNextDaemon
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Cloud plans and machine sizes on the page: the plan the page reads before Send (only the server's "no plan" gates),
/// the start's plan and size refusals, the pricing card's Subscribe (Pro or Max only, on a click) and a GitHub
/// repository's size from the repos list.
@MainActor
struct AgentPaneCloudPlanTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    @Test func thePlanIsUnknownUnlessTheServerAnswered() async throws {
        typealias Plan = AgentPaneCloudMachines.Plan
        #expect(Plan(planGet: nil) == .unknown)
        // An older server: no plan_state, never gates.
        #expect(Plan(planGet: .object(["plan_id": .string("none"), "max_size": .null])) == .unknown)
        #expect(Plan(planGet: .object(["plan_state": .string("none"), "plan_id": .null, "max_size": .null])) == .init(state: .noPlan))
        #expect(Plan(planGet: .object(["plan_state": .string("unknown"), "plan_id": .string("x")])) == .unknown)
        let pro = Plan(planGet: .object(["plan_state": .string("active"), "plan_id": .string("pro"), "max_size": .string("lg")]))
        #expect(pro == .init(state: .active, id: "pro", maxSize: .lg))
        #expect(Plan(planGet: .object(["plan_state": .string("active"), "plan_id": .string("max"), "max_size": .string("2xl")])).maxSize == .xxl)

        // Read at most once per age for one account; a failed read is unknown and not kept; another account reads again.
        var reads = 0
        let get = { () async throws -> JSONValue in reads += 1; return .object(["plan_state": .string("active"), "plan_id": .string("pro"), "max_size": .string("lg")]) }
        let start = ContinuousClock.now, me: [String?] = ["u-plan", nil], planReads = AgentPaneCloudPlanReads()
        #expect(await planReads.read(account: nil, now: start, get) == .unknown && reads == 0)
        #expect(await planReads.read(account: me, now: start) { throw CancellationError() } == .unknown)
        #expect(await planReads.read(account: me, now: start, get) == pro && reads == 1)
        #expect(await planReads.read(account: me, now: start + .seconds(30), get) == pro && reads == 1)
        #expect(await planReads.read(account: me, now: start + .seconds(61), get) == pro && reads == 2)
        #expect(await planReads.read(account: ["someone-else", nil], now: start + .seconds(62), get) == pro && reads == 3)
        // Past its age a re-read that fails answers the account's kept active plan, never unknown (the size menu's locks
        // came and went with it, cmux issue 76080); another account's failed read is still unknown.
        #expect(await planReads.read(account: ["someone-else", nil], now: start + .seconds(200)) { throw CancellationError() } == pro)
        #expect(await planReads.read(account: me, now: start + .seconds(201)) { throw CancellationError() } == .unknown)

        // A gating answer is never kept: a `none` is read again on the next call, so a plan bought a moment ago shows at once.
        var noneReads = 0
        let none = { () async throws -> JSONValue in noneReads += 1; return .object(["plan_state": .string("none")]) }
        let noPlan = AgentPaneCloudPlanReads(), them: [String?] = ["u-none", nil]
        #expect(await noPlan.read(account: them, now: start, none) == .init(state: .noPlan) && noneReads == 1)
        #expect(await noPlan.read(account: them, now: start + .seconds(1), none) == .init(state: .noPlan) && noneReads == 2)
        // Bought in the meantime: the next read sees it, then keeps it.
        #expect(await noPlan.read(account: them, now: start + .seconds(2), get) == pro && reads == 4)
        #expect(await noPlan.read(account: them, now: start + .seconds(3), none) == pro && noneReads == 2)
        // forget() drops the kept active plan (Subscribe, or a fresh list): Pro to Max is seen at once.
        noPlan.forget()
        #expect(await noPlan.read(account: them, now: start + .seconds(4), none) == .init(state: .noPlan) && noneReads == 3)
        // A read that was asked before a forget (a plain list still running when the fresh one starts) answers but is
        // never kept: the next read asks again rather than reuse a plan from before the purchase.
        let racing = AgentPaneCloudPlanReads()
        #expect(await racing.read(account: them, now: start) { racing.forget(); return try await get() } == pro && reads == 5)
        #expect(await racing.read(account: them, now: start + .seconds(1), get) == pro && reads == 6)

        // A cold start's kept list carries the kept active plan (no read), so Runs On shows; none kept: still unknown.
        let shown = AgentPaneCloudMachines.Inventory(signedIn: true, loaded: true, machines: [])
        #expect(racing.carrying(shown, account: them).plan == pro && reads == 6)
        #expect(racing.carrying(shown, account: ["nobody", nil]).plan == .unknown)
        #expect(AgentPaneCloudPlanReads().carrying(shown, account: them).plan == .unknown)

        let machines = AgentPaneCloudMachines()
        machines.list = { .init(signedIn: true, loaded: true, machines: [], plan: pro) }
        let value = try #require(await AgentPaneCloudMachineRequest.list.reply(machines, gestures: AgentPaneUserGestures())["value"] as? [String: Any])
        let plan = try #require(value["plan"] as? [String: Any])
        #expect(plan["state"] as? String == "active" && plan["id"] as? String == "pro" && plan["max_size"] as? String == "lg")
        // `fresh: true` drops the kept read before the list reads the plan; a plain list keeps it.
        #expect(AgentPaneRequest(body: ["method": "cloudMachine.list", "params": ["fresh": true]]) == .cloudMachine(.freshList))
        #expect(AgentPaneRequest(body: ["method": "cloudMachine.list", "params": ["fresh": false]]) == .cloudMachine(.list))
        #expect(AgentPaneRequest(body: ["method": "cloudMachine.list", "params": ["fresh": "yes"]]) == .unsupported("cloudMachine.list"))
        #expect(AgentPaneRequest(body: ["method": "cloudMachine.list", "params": ["fresh": true, "x": 1]]) == .unsupported("cloudMachine.list"))
        #expect(AgentPaneRequest(body: ["method": "cloudMachine.recoveryList", "params": ["fresh": true]]) == .unsupported("cloudMachine.recoveryList"))
        let kept = machines.planReads
        machines.list = { .init(signedIn: true, loaded: true, machines: [], plan: await kept.read(account: me, get)) }
        let before = reads
        _ = await AgentPaneCloudMachineRequest.list.reply(machines, gestures: AgentPaneUserGestures())
        _ = await AgentPaneCloudMachineRequest.list.reply(machines, gestures: AgentPaneUserGestures())
        #expect(reads == before + 1)
        _ = await AgentPaneCloudMachineRequest.freshList.reply(machines, gestures: AgentPaneUserGestures())
        #expect(reads == before + 2)
        // Signed out: unknown, whatever was cached.
        machines.list = { .init(signedIn: false, loaded: false, machines: [], plan: .init(state: .noPlan)) }
        let out = try #require(await AgentPaneCloudMachineRequest.list.reply(machines, gestures: AgentPaneUserGestures())["value"] as? [String: Any])
        let unknown = try #require(out["plan"] as? [String: Any])
        #expect(unknown["state"] as? String == "unknown" && unknown["id"] is NSNull && unknown["max_size"] is NSNull)
    }

    @Test func theRefusalsCarryWhatTheCardOffers() throws {
        let required = AgentPaneCloudMachines.Plan.requiredDetails(["teams": [[String: String]](), "canSwitch": false])
        #expect(required["plans"] as? [String] == ["next_plus", "next_pro", "next_max"] && required["canSwitch"] as? Bool == false)

        let reply = CloudSizeLocked(upgradePlan: "max", upgradeNamed: true, needed: .xl, folderBytes: 123).reply(planMax: nil)
        let error = try #require(reply["error"] as? [String: Any])
        #expect(error["code"] as? String == "cloud_size_locked" && error["retryable"] as? Bool == true)
        let details = try #require(error["details"] as? [String: Any])
        #expect(details["needed"] as? String == "xl" && details["allowed"] as? String == "lg")
        #expect(details["upgrade_plan"] as? String == "max" && details["folder_bytes"] as? Int64 == 123)
        let top = try #require(CloudSizeLocked(upgradeNamed: true, needed: .xl).reply(planMax: .xl)["error"] as? [String: Any])
        #expect((top["details"] as? [String: Any])?["upgrade_plan"] is NSNull)
    }

    @Test func subscribeTakesProOrMaxOnAClick() async {
        // cmux NEXT's own plans, and the classic ones a server may still name.
        for plan in ["next_plus", "next_pro", "next_max", "pro", "max"] {
            #expect(AgentPaneRequest(body: ["method": "cloud.plan.subscribe", "params": ["plan": plan]]) == .cloudPlanSubscribe(plan: plan))
        }
        for refused: [String: Any] in [["plan": "team"], ["plan": "Pro"], ["plan": 1], [:]] {
            #expect(AgentPaneRequest(body: ["method": "cloud.plan.subscribe", "params": refused]) == .unsupported("cloud.plan.subscribe"))
        }
        #expect(AgentPageOps.methods["cloud.plan.subscribe"] == "cloud.plan.subscribe")

        let model = AgentPaneModel(host: NoHost())
        var ran: [(String, [String: String])] = []
        model.onRunAction = { id, arguments in ran.append((id, arguments)); return .ran }
        #expect(await model.respond(to: .cloudPlanSubscribe(plan: "pro"))["ok"] as? Bool != true)
        #expect(ran.isEmpty, "no click, no checkout")
        model.transport.gestures.record()
        let opened = await model.respond(to: .cloudPlanSubscribe(plan: "max"))
        #expect((opened["value"] as? [String: Any])?["opened"] as? Bool == true)
        #expect(ran.map(\.0) == ["palette.pro.upgrade"] && ran.first?.1 == ["source": "cloudRefusal", "plan": "max"])

        // Subscribe drops the kept plan read: the plan read back from checkout is the server's, not a minute old.
        let machines = AgentPaneCloudMachines()
        model.cloudMachines = machines
        var reads = 0
        let get = { () async throws -> JSONValue in reads += 1; return .object(["plan_state": .string("active"), "plan_id": .string("pro")]) }
        _ = await machines.planReads.read(account: ["u-sub", nil], get)
        _ = await machines.planReads.read(account: ["u-sub", nil], get)
        #expect(reads == 1)
        model.transport.gestures.record()
        _ = await model.respond(to: .cloudPlanSubscribe(plan: "max"))
        _ = await machines.planReads.read(account: ["u-sub", nil], get)
        #expect(reads == 2)
    }

    /// The page's plan (`planMax`) picks the size asked for a folder or a repository (``CloudChatSize/planned(bytes:planMax:)``)
    /// and the disk grown past it (``AgentPaneCloudStart/grownDiskMb``); with no plan known, the size and disk as before.
    @Test func aStartPastThePlansLargestSizeAsksItGrown() throws {
        let gib: Int64 = 1_073_741_824
        var start = try #require(AgentPaneCloudStart(params: ["task": "t", "key": UUID().uuidString, "planMax": "lg"]))
        #expect(start.planMax == .lg)
        #expect(AgentPaneCloudStart(params: ["task": "t", "key": UUID().uuidString, "planMax": "huge"])?.planMax == nil)
        // cmux NEXT Pro, 48 GiB: `lg`, its disk grown to 72 GiB; 60 GiB: `lg` grown to 92.
        let pro = try start.sized(.passed(bytes: 48 * gib, size: .lg), local: "/tmp/p")
        #expect(pro.size == .lg && pro.grownDiskMb == 72 * 1_024)
        #expect(try start.sized(.passed(bytes: 60 * gib, size: .xl), local: "/tmp/p").grownDiskMb == 92 * 1_024)
        // 100 GiB: `lg` grown to Pro's 128 GiB at most.
        let capped = try start.sized(.passed(bytes: 100 * gib, size: .xl), local: "/tmp/p")
        #expect(capped.size == .lg && capped.grownDiskMb == 128 * 1_024)
        // 120 GiB: past Pro's disk, the size the plan refuses with its upgrade.
        #expect(try start.sized(.passed(bytes: 120 * gib, size: nil), local: "/tmp/p").size == .xxl)
        // cmux NEXT Max, 90 GiB: `xl` grown to 136 GiB, never `2xl`; 200 GiB: `2xl` grown to 256.
        start.planMax = .xxl
        let onMax = try start.sized(.passed(bytes: 90 * gib, size: .xl), local: "/tmp/p")
        #expect(onMax.size == .xl && onMax.grownDiskMb == 136 * 1_024)
        let largest = try start.sized(.passed(bytes: 200 * gib, size: nil), local: "/tmp/p")
        #expect(largest.size == .xxl && largest.grownDiskMb == 256 * 1_024)
        #expect(throws: CloudMoveCLI.StartChatPreflightRefusal.self) { try start.sized(.passed(bytes: 245 * gib, size: nil), local: "/tmp/p") }
        // No plan known: 48 GiB `lg` and 100 GiB `xl`, their own disks, as before; past `xl` too big.
        start.planMax = nil
        let unknown = try start.sized(.passed(bytes: 48 * gib, size: .lg), local: "/tmp/p")
        #expect(unknown.size == .lg && unknown.grownDiskMb == nil)
        let unknownXl = try start.sized(.passed(bytes: 100 * gib, size: .xl), local: "/tmp/p")
        #expect(unknownXl.size == .xl && unknownXl.grownDiskMb == nil)
        #expect(throws: CloudMoveCLI.StartChatPreflightRefusal.self) { try start.sized(.passed(bytes: 117 * gib, size: nil), local: "/tmp/p") }
        let sizes = AgentPaneGitHubRepoSizes()
        sizes.note([.init(fullName: "acme/big", isPrivate: true, defaultBranch: nil, sizeKb: 60 * 1_048_576)])
        start.repository = "acme/big"
        let natural = try start.sizedForRepository(sizes)
        #expect(natural.size == .xl && natural.grownDiskMb == nil)
        start.planMax = .lg
        let repository = try start.sizedForRepository(sizes)
        #expect(repository.size == .lg && repository.grownDiskMb == 92 * 1_024)
    }

    /// A projected folder's footprint (its whole listing and reads, not the first pass that sizes its disk) raises the
    /// size within the plan, `md` at most when the plan is not known; an ordinary folder keeps `sm` (the warm spare), and
    /// a size the person picked (the Cloud options, or a `cloud.defaultMachineSize` other than Auto) is left as is.
    @Test func aProjectedFoldersFootprintRaisesTheSizeWithinThePlan() throws {
        var start = try #require(AgentPaneCloudStart(params: ["task": "t", "key": UUID().uuidString, "planMax": "lg"]))
        let small = try start.sized(.passed(bytes: 1_000, size: .sm), local: "/tmp/p")
        #expect(small.size == .sm && small.footprint == nil)
        let big = try start.sized(.passed(bytes: 256 << 20, size: .sm, footprint: .lg), local: "/tmp/p")
        #expect(big.size == .lg && big.footprint == .lg)
        #expect(try start.sized(.passed(bytes: 256 << 20, size: .sm, footprint: .md), local: "/tmp/p").size == .md)
        // The folder's own disk past the footprint keeps its size.
        #expect(try start.sized(.passed(bytes: 60 << 30, size: .xl, footprint: .md), local: "/tmp/p").size == .lg)
        // A plan whose largest is `md`, and no plan known: `md` at most.
        start.planMax = .md
        #expect(try start.sized(.passed(bytes: 256 << 20, size: .sm, footprint: .lg), local: "/tmp/p").size == .md)
        start.planMax = nil
        #expect(try start.sized(.passed(bytes: 256 << 20, size: .sm, footprint: .lg), local: "/tmp/p").size == .md)
        start.planMax = .sm
        #expect(try start.sized(.passed(bytes: 256 << 20, size: .sm, footprint: .lg), local: "/tmp/p").footprint == nil)
        // The person's own size wins: a `cloud.defaultMachineSize`, or the Cloud options' pick.
        start.planMax = .lg
        let defaulted = try start.sized(.passed(bytes: 256 << 20, size: .sm, footprint: .lg), local: "/tmp/p", footprintAllowed: false)
        #expect(defaulted.size == .sm && defaulted.footprint == nil)
        start.requestedSize = .md
        let picked = try start.sized(.passed(bytes: 256 << 20, size: .sm, footprint: .lg), local: "/tmp/p")
        #expect(picked.size == .md && picked.footprint == nil)
    }

    @Test func aRepositoryStartIsSizedFromTheReposList() throws {
        let sizes = AgentPaneGitHubRepoSizes()
        sizes.note([.init(fullName: "acme/Big", isPrivate: true, defaultBranch: nil, sizeKb: 10 * 1_048_576),
                    .init(fullName: "acme/small", isPrivate: true, defaultBranch: nil)])
        var start = AgentPaneCloudStart(task: "t", cwd: nil, key: UUID().uuidString)
        start.repository = "acme/big"
        let big = try start.sizedForRepository(sizes)
        #expect(big.size == .md && big.folderBytes == 10 * 1_073_741_824)
        start.repository = "acme/small"
        #expect(try start.sizedForRepository(sizes).size == .sm)
        start.repository = nil
        #expect(try start.sizedForRepository(sizes) == start)
    }
}
