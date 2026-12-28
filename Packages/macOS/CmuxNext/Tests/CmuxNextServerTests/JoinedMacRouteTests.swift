@testable import CmuxNextServer
import Testing

/// How the app finds a way in to one of the person's Macs, at every connection. That Mac's person decides:
/// an ask it has not allowed shows there, so nothing but a person's Open or Reconnect may ask twice.
@MainActor struct JoinedMacRouteTests {
    @MainActor final class Line: JoinedDialLine {
        var routes: [[String: Any]] = [["daemonId": "peer-1", "socket": "/tmp/route-1.sock"]]
        var refusal: String?
        var probes: [String] = []
        var closed = 0
        var lastErrorReason: String? { refusal }

        func call(_ method: String, _ params: [String: Any]) async -> [String: Any]? {
            if method == "_acpmux/machine_routes" { return ["machines": routes] }
            probes.append(params["daemonId"] as? String ?? "")
            return refusal == nil ? [:] : nil
        }

        func close() { closed += 1 }
    }

    private func refusal(_ route: JoinedMacRoute) async -> JoinedDialAnswer? {
        do throws(JoinedRouteRefused) {
            _ = try await route.socket()
            return nil
        } catch { return error.answer }
    }

    @Test func eachConnectionAsksForItsWayIn() async throws {
        let line = Line(), route = JoinedMacRoute(peer: "peer-1") { line }
        #expect(try await route.socket() == "/tmp/route-1.sock")
        line.routes = [["daemonId": "peer-1", "socket": "/tmp/route-2.sock"]]
        #expect(try await route.socket() == "/tmp/route-2.sock", "a reconnect must not reuse the old way in")
        #expect(line.probes == ["peer-1", "peer-1"] && line.closed == 2)
        #expect(route.refusal == nil)
    }

    @Test(arguments: ["consent_required", "consent_declined"])
    func aRetryNeverAsksThatMacsPersonAgain(reason: String) async throws {
        let line = Line(), route = JoinedMacRoute(peer: "peer-1") { line }
        line.refusal = reason
        let first = await refusal(route)
        #expect(first?.waitsForPerson == true)
        #expect(await refusal(route) == first)
        #expect(line.probes.count == 1, "a retry put a second ask on the other Mac's screen")
        #expect(first?.reason(name: "Studio")?.contains("Studio") == true)

        route.personAsked()
        line.refusal = nil
        #expect(try await route.socket() == "/tmp/route-1.sock")
        #expect(line.probes.count == 2 && route.refusal == nil)
    }

    @Test func aMacThatIsOffIsAskedForAgainOnEveryRetry() async throws {
        let line = Line(), route = JoinedMacRoute(peer: "peer-1") { line }
        let listed = line.routes
        line.routes = []
        let answer = await refusal(route)
        #expect(answer?.waitsForPerson == false && route.refusal == answer)
        line.routes = listed
        #expect(try await route.socket() == "/tmp/route-1.sock")
        #expect(route.refusal == nil)
    }

    @Test func theWayInAnOpenJustGotServesOneConnection() async throws {
        let line = Line(), route = JoinedMacRoute(peer: "peer-1") { line }
        route.prime("/tmp/opened.sock")
        #expect(try await route.socket() == "/tmp/opened.sock")
        #expect(line.probes.isEmpty, "Open probed already")
        #expect(try await route.socket() == "/tmp/route-1.sock")
        #expect(line.probes.count == 1)
    }

    @Test func anotherMacsRouteIsNeverTaken() async {
        let line = Line(), route = JoinedMacRoute(peer: "peer-2") { line }
        #expect(await refusal(route) == .unavailable("machine.unlisted"))
        #expect(line.probes.isEmpty)
    }
}

/// Open on one of the person's Macs: its session comes here, and nothing is made on it.
@MainActor struct OpenMacTests {
    private typealias Opener = MachineFileOpener<String>
    private static let studio = JoinedMachine(id: "machine_s1", name: "Studio", state: .online, platform: "macos", hostname: "studio.local")

    private func opener(connected: [String] = [], opened: @escaping @MainActor () -> [String: String], dial: @escaping @MainActor () -> JoinedDialAnswer,
                        isLive: @escaping @MainActor (String) -> Bool = { _ in true }, mayDial: @escaping @MainActor () -> Bool = { true }) -> Opener {
        Opener(connected: { connected.map { (id: $0, name: nil) } }, joined: { ([Self.studio], opened()) }, refreshJoined: {}, dial: { _ in dial() },
               shownPane: { _ in Issue.record("Open looks for no pane"); return nil },
               newWorkspace: { _ in Issue.record("Open makes no workspace"); return false }, isLive: isLive,
               mayDial: { _ in mayDial() })
    }

    @Test func openConnectsAndMakesNothing() async {
        var byMachine: [String: String] = [:]
        let open = opener(opened: { byMachine }, dial: { byMachine["mac-7"] = "machine_s1"; return .opened })
        #expect(await open.open(machine: "studio") == .success("mac-7"))
    }

    @Test func anOpenMacWhoseLinkIsDownIsDialedAgain() async {
        var dials = 0
        let byMachine = ["mac-7": "machine_s1"]
        let down = opener(connected: ["mac-7"], opened: { byMachine }, dial: { dials += 1; return .consentRequired }, isLive: { _ in false })
        #expect(await down.open(machine: "joined:machine_s1") == .failure(.consent("Studio")))
        #expect(dials == 1)
        let live = opener(connected: ["mac-7"], opened: { byMachine }, dial: { dials += 1; return .opened })
        #expect(await live.open(machine: "joined:machine_s1") == .success("mac-7"))
        #expect(dials == 1, "a live session needs no dial")
    }

    /// A dial can put a question on that Mac's screen: nothing is dialed before the person here agrees.
    @Test func aProgramsOpenDialsOnlyOnceThePersonAgrees() async {
        var dials = 0, agreed = false, byMachine: [String: String] = [:]
        let open = opener(opened: { byMachine }, dial: { dials += 1; byMachine["mac-7"] = "machine_s1"; return .opened }, mayDial: { agreed })
        #expect(await open.open(machine: "studio") == .failure(.personOnly))
        #expect(dials == 0, "a program put a question on the other Mac's screen")
        agreed = true
        #expect(await open.open(machine: "studio") == .success("mac-7"))
    }

    @Test func openTakesOnlyAMac() async {
        let box = JoinedMachine(id: "m_box", name: "Box", state: .online, platform: "linux")
        let open = Opener(connected: { [(id: "ssh-1", name: "builder"), (id: "server-box", name: "Box")] }, joined: { ([box], ["server-box": "m_box"]) },
                          refreshJoined: {}, dial: { _ in Issue.record("dialed a machine that is no Mac"); return .opened }, shownPane: { _ in nil },
                          newWorkspace: { _ in false }, mayDial: { _ in true })
        for name in ["builder", "ssh-1", "Box", "m_box"] {
            #expect(await open.open(machine: name, macsOnly: true) == .failure(.noMachine(name)), "\(name)")
        }
        #expect(await open.open(machine: "builder") == .success("ssh-1"))
    }

    @Test func thePickerListsThePersonsOnlineMacsThatAreNotOpen() {
        let machines = [Self.studio, JoinedMachine(id: "m_off", name: "Off", state: .offline, platform: "macos"),
                        JoinedMachine(id: "m_box", name: "Box", state: .online, platform: "linux"),
                        JoinedMachine(id: "m_gone", name: "Gone", state: .revoked, platform: "macos")]
        let store = JoinedMachineStore(service: { nil })
        store.finishRead(machines, ticket: store.beginRead())
        #expect(store.openOptions(opened: []).map(\.id) == ["joined:machine_s1"])
        #expect(store.openOptions(opened: []).first?.title.contains("Studio") == true)
        #expect(store.openOptions(opened: ["machine_s1"]).isEmpty)
        #expect(store.openable("joined:machine_s1") == Self.studio && store.openable("m_box") == nil && store.openable("m_gone") == nil)
    }

    /// Two Macs of one name are two rows a person can tell apart.
    @Test func thePickerTellsMacsOfOneNameApart() {
        let store = JoinedMachineStore(service: { nil })
        store.finishRead(["m_aaaa1111", "m_bbbb2222"].map {
            JoinedMachine(id: $0, name: "studio", state: .online, platform: "macos", hostname: "studio.local")
        } + [Self.studio], ticket: store.beginRead())
        let options = store.openOptions(opened: [])
        #expect(Set(options.map { "\($0.title) \($0.subtitle ?? "")" }).count == 3, "\(options)")
    }

    /// This Mac is its joined id, never its host name: two Macs can have one name ("MacBook-Pro"). A row of this Mac's
    /// name, another Mac's or another cmux on this one, says the end of its id.
    @Test func thePickerLeavesOutThisMacByItsIdNotByItsName() {
        let store = JoinedMachineStore(service: { nil })
        store.finishRead([("m_now", "laptop"), ("m_other1", "desk")].map {
            JoinedMachine(id: $0.0, name: $0.1, state: .online, platform: "macos", hostname: "MacBook-Pro.local")
        } + [Self.studio], ticket: store.beginRead())
        let options = store.openOptions(opened: [], status: JoinStatus(credentialPresent: true, machineId: "m_now"), hostName: "macbook-pro.lan")
        #expect(options.map(\.id).sorted() == ["joined:m_other1", "joined:machine_s1"])
        #expect(options.first { $0.id == "joined:m_other1" }?.subtitle?.contains("other1") == true, "it says which one it is")
        #expect(options.first { $0.id == "joined:machine_s1" }?.subtitle?.contains("studio.local") == true)
        // While this Mac's own id is not read, its host name stands in, so it never offers itself.
        #expect(store.openOptions(opened: [], hostName: "macbook-pro").map(\.id) == ["joined:machine_s1"])
    }
}
