// DEBUG only: mock mode's account on the real live path, with faults, for the in-action states report.
#if os(iOS) && DEBUG
import CmuxMobileChief
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileTransport
import Foundation

/// Mock mode with a live coordinator (`CMUX_MOBILE_FAULTS=live=on|fresh,...`).
///
/// Mock mode has no live link, so the connection layer (its banners, the Workspaces page's
/// connection and load states, pairing) never runs there. With `live` set, the mock account gets
/// the production `LiveCoordinator`; only the outside is faked: the cmux service answers from an
/// in-process URL protocol, and the Mac is an in-process link and daemon. The faults below make
/// that outside slow, silent or failing, so the real coordinator and screens say what they say.
///
/// - `live=on`: launch from a kept snapshot (the Mac Studio and its rows); `live=fresh`: a first launch.
/// - `link=failhang`: each Mac's first dial is refused and every redial hangs.
/// - `link=hang|fail|drop|flap|slow:N`: the dial never answers / is refused / connects then drops
///   and every redial hangs / connects, drops, fails for a while and comes back / takes N seconds.
/// - `svc=hang|fail|delete-fail`: the cmux service never answers / answers 503 (to everything, or to removals).
/// - `chief=fail`: the Mac's Chief answers the coordinator's probe, then Home's list channel does not open.
/// - `folders=garbage`: the Mac's folder answers are not its JSON.
/// - `macs=offline|asleep|quit|teammate|none|two`: the Mac Studio is offline (with that reason), is a
///   teammate's, the team has no Macs, or the MacBook Pro is online too.
/// - `daemon=mute|empty|starting|restoring`: the Mac's daemon answers nothing / lists no workspaces / is still starting.
/// - `link=unauthorized`: the service refuses the phone's token for the Mac (signed out).
/// - `pair=pending|reset|denied|timeout|busy|rate_limited|unavailable`: the Mac asks its person
///   (and the phone's keys were reset), refuses this iPhone, or fails the pairing with that code.
/// - `seed=mbp-empty`: the kept snapshot holds the MacBook Pro's list too, with no rows (`live=on`).
/// - `net=offline` (CmuxMobileTransport): the phone reports no usable network.
@MainActor
enum MockLive {
    nonisolated static let teamID = "team-manaflow"
    nonisolated static let studio = "mac-studio"
    nonisolated static let mbp = "mbp"
    nonisolated static let userID = "mock"
    nonisolated static let host = "mock-live.cmux.invalid"

    static var asked: Bool { MockFaults.mode("live") != nil }

    /// The coordinator for mock mode's account, or nil when no fault asked for it.
    static func coordinator(store: AppStore) -> LiveCoordinator? {
        guard let mode = MockFaults.mode("live") else { return nil }
        // The account's data comes from the live path alone, as a live account's does.
        store.teams = []
        // The Mac this phone picked: the Mac Studio, from the kept launch (each scene starts the same;
        // a filter in an earlier launch does not carry over); none on a first launch.
        if mode == "fresh" {
            UserDefaults.standard.removeObject(forKey: "cmuxMobile.live.mac.\(teamID)")
        } else {
            UserDefaults.standard.set(studio, forKey: "cmuxMobile.live.mac.\(teamID)")
        }
        store.activeTeamID = ""
        store.workspaces = []
        // `chief=fail`: Home's rows kept from an earlier read (its cache), so the failed read shows over them.
        if MockFaults.mode("chief") == "fail" { MacHomeFeed.shared.seedKeptRowsForDemo(count: 8, macID: studio) }
        let directory = FileManager.default.temporaryDirectory.appending(path: "mock-live-\(UUID().uuidString)")
        let snapshots = LiveSnapshotStore(directory: directory)
        if mode != "fresh" {
            let saved = Date().addingTimeInterval(-3_600)
            snapshots.save(LiveSnapshot(
                teamID: teamID, teamName: "Manaflow",
                macs: macs().map { MacDevice(id: $0.deviceId, name: $0.name, isOnline: true, ownerUserID: $0.ownerUserId) },
                linkedMacID: studio,
                workspaces: MockFaults.mode("seed") == "mbp-empty"
                    ? [studio: .init(workspaces: MockLiveDaemon.cached(), savedAt: saved), mbp: .init(workspaces: [], savedAt: saved)]
                    : [studio: .init(workspaces: MockLiveDaemon.cached(), savedAt: saved)]
            ), accountID: userID)
            snapshots.flush()
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockLiveService.self]
        let api = LiveAPI(baseURL: URL(string: "https://\(host)")!, session: URLSession(configuration: configuration)) { _ in "mock-token" }
        let pair = MockFaults.mode("pair")
        let keys = pair.map { PhoneKeys(userID: userID, service: "mock-live.phone-keys", store: MockLiveSecrets(damaged: $0 == "reset")) }
        let coordinator = LiveCoordinator(
            store: store, api: api,
            identity: DeviceIdentity(link: "mock-phone-link", presence: "mock-phone-presence"),
            userID: userID, deviceName: "iPhone", transport: .wireGuard,
            dialer: MockLiveDialer(),
            keys: keys, snapshots: snapshots,
            secrets: MockLiveSecrets(damaged: false),
            pins: MacPins(file: directory.appending(path: "mac-pins.json"))
        )
        // The account's team list (Stack's, in live mode) names one team.
        coordinator.applyAccountTeams([AppStore.AccountTeam(id: teamID, name: "Manaflow")], selectedID: teamID)
        return coordinator
    }

    /// The team's Macs as the service lists them.
    nonisolated static func macs() -> [LiveAPI.Mac] {
        let fault = MockFaults.mode("macs")
        if fault == "none" { return [] }
        let hourAgo = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-2 * 3_600))
        var studioMac = LiveAPI.Mac(deviceId: studio, name: "Mac Studio", online: true, lastSeenAt: nil,
                                    ownerUserId: fault == "teammate" ? "teammate" : userID, teamId: teamID)
        switch fault {
        case "offline"?:
            studioMac.online = false
            studioMac.lastSeenAt = hourAgo
        case "asleep"?, "quit"?:
            studioMac.online = false
            studioMac.lastSeenAt = hourAgo
            studioMac.offlineReason = fault == "asleep" ? "sleep" : "quit"
            studioMac.offlineAt = hourAgo
        default: break
        }
        let laptop = LiveAPI.Mac(deviceId: mbp, name: "MacBook Pro", online: fault == "two", lastSeenAt: fault == "two" ? nil : hourAgo,
                                 ownerUserId: userID, teamId: teamID)
        return [studioMac, laptop]
    }
}

/// The cmux service, in process (`svc=hang|fail`).
final class MockLiveService: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let fault = MockFaults.mode("svc")
        if fault == "hang" { return }
        if fault == "fail" || (fault == "delete-fail" && request.httpMethod == "DELETE") {
            reply(503, #"{"error":{"code":"unavailable","message":"The service is unavailable"}}"#)
            return
        }
        let path = request.url?.path() ?? ""
        let method = request.httpMethod ?? "GET"
        let macs = (try? JSONEncoder().encode(MockLive.macs())).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        switch (method, path) {
        case ("POST", let p) where p.hasSuffix("/me/bootstrap"):
            reply(200, #"{"devices":[],"macs":{"macs":\#(macs)},"myMacs":{"macs":\#(macs)}}"#)
        case ("GET", let p) where p.hasSuffix("/macs"):
            reply(200, #"{"macs":\#(macs)}"#)
        case ("GET", let p) where p.hasSuffix("/me/devices"):
            reply(200, #"{"devices":[{"deviceId":"mac-studio","kind":"mac","name":"Mac Studio","teamId":"team-manaflow","online":true}]}"#)
        case ("GET", let p) where p.hasSuffix("/ice"):
            reply(200, #"{"turn":false}"#)
        default:
            reply(200, "{}")
        }
    }

    private func reply(_ status: Int, _ body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// An in-memory Keychain (`damaged`: the identity key reads back as bytes no key is made of, so
/// the phone makes new keys and the Mac asks about it again).
final class MockLiveSecrets: DeviceSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    init(damaged: Bool) {
        if damaged { items["identity.\(MockLive.userID)"] = Data([1, 2, 3]) }
    }

    func read(service: String, account: String) throws -> Data? { lock.withLock { items[account] } }
    func write(_ data: Data, service: String, account: String) throws { lock.withLock { items[account] = data } }
    func delete(service: String, account: String) { lock.withLock { items[account] = nil } }
}

/// Dials the in-process Mac (`link=...`).
final class MockLiveDialer: MacLinkDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var dials = 0
    private var dialsPerMac: [String: Int] = [:]
    private var droppedAt: Date?

    func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
        let n = lock.withLock { () -> Int in
            dials += 1
            return dials
        }
        let fault = MockFaults.mode("link") ?? ""
        let unreachable = LinkError(code: "unreachable", message: "no path to the Mac")
        switch fault {
        case "hang":
            try await Task.sleep(for: .seconds(3_600))
            throw unreachable
        case "unauthorized":
            try await Task.sleep(for: .milliseconds(300))
            throw LinkError(code: LinkError.unauthorized, message: "the service refused the access token")
        case "fail":
            try await Task.sleep(for: .milliseconds(400))
            throw unreachable
        case "failhang":
            // Each Mac's first dial is refused; every redial never answers.
            let first = lock.withLock { () -> Bool in
                dialsPerMac[endpoint.macDeviceID, default: 0] += 1
                return dialsPerMac[endpoint.macDeviceID] == 1
            }
            if first {
                try await Task.sleep(for: .milliseconds(400))
                throw unreachable
            }
            try await Task.sleep(for: .seconds(3_600))
            throw unreachable
        case "drop" where n > 1:
            try await Task.sleep(for: .seconds(3_600))
            throw unreachable
        case "flap" where n > 1:
            // Down for 9 s after the drop, then back.
            let since = lock.withLock { droppedAt }.map { Date().timeIntervalSince($0) } ?? 99
            if since < 9 {
                try await Task.sleep(for: .milliseconds(800))
                throw unreachable
            }
        case let slow where slow.hasPrefix("slow:"):
            try await Task.sleep(for: .seconds(Double(slow.dropFirst(5)) ?? 5))
        default: break
        }
        let link = MockLiveLink(transport: transport)
        if (fault == "drop" || fault == "flap"), n == 1 {
            Task { [weak self, weak link] in
                try? await Task.sleep(for: .seconds(6))
                self?.lock.withLock { self?.droppedAt = Date() }
                link?.drop()
            }
        }
        return link
    }
}

/// The in-process Mac's link: `daemon` answers as the Mac's daemon, `auth` as its pairing
/// (`pair=...`), every other service is silent.
final class MockLiveLink: MacLink, @unchecked Sendable {
    let transport: CmuxMobileTransport.TransportKind
    let states: AsyncStream<LinkState>
    private let continuation: AsyncStream<LinkState>.Continuation
    private let lock = NSLock()
    private var dead = false
    private var channels: [MockLiveChannel] = []
    private var nextID: UInt32 = 1
    private var chiefOpens = 0

    init(transport: CmuxMobileTransport.TransportKind) {
        self.transport = transport
        (states, continuation) = AsyncStream.makeStream()
        continuation.yield(.connected(transport, .direct, rttMillis: 12))
    }

    var connectedPath: LinkPathKind? { .direct }

    func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        let (id, isDead) = lock.withLock { () -> (UInt32, Bool) in
            defer { nextID += 2 }
            return (nextID, dead)
        }
        if isDead { throw LinkError(code: "closed", message: "the link is down") }
        let channel: MockLiveChannel
        switch service {
        case "daemon":
            channel = MockLiveChannel(id: id, respond: MockLiveDaemon.respond)
        case "auth":
            channel = MockLiveChannel(id: id) { _ in [] }
            MockLivePairing.run(on: channel)
        case "version":
            // The Mac's host: link protocol 2, and it serves folders.
            channel = MockLiveChannel(id: id) { _ in [] }
            channel.push(Data(#"{"link":2,"hostd":"0.9","capabilities":["folders-v1","folders-switch-v1"]}"#.utf8))
            channel.end(nil)
        case "folders" where MockFaults.mode("folders") == "garbage":
            // `folders=garbage`: the Mac answers a folder op with a frame that is not its JSON.
            channel = MockLiveChannel(id: id) { _ in [] }
            channel.push(Data("<<not json>>".utf8))
            channel.end(nil)
        case "chief" where MockFaults.mode("chief") == "fail":
            // The coordinator's probe (`conversation-list`) is answered; the next channel, Home's
            // list, does not open.
            let first = lock.withLock { () -> Bool in
                chiefOpens += 1
                return chiefOpens == 1
            }
            guard first else { throw LinkError(code: "closed", message: "The Mac closed the channel") }
            channel = MockLiveChannel(id: id, respond: MockLiveDaemon.respond)
        default:
            channel = MockLiveChannel(id: id) { _ in [] }
        }
        lock.withLock { channels.append(channel) }
        return channel
    }

    func ping() async throws -> UInt32 {
        if lock.withLock({ dead }) { throw LinkError(code: "timeout", message: "no pong") }
        return 12
    }

    func probe(timeout: Duration) async throws -> UInt32? {
        if lock.withLock({ dead }) {
            try await Task.sleep(for: timeout)
            throw LinkError(code: "timeout", message: "no pong")
        }
        return 12
    }

    /// The path to the Mac died: channels end, pings go unanswered, the link says so.
    func drop() {
        let open = lock.withLock { () -> [MockLiveChannel] in
            dead = true
            return channels
        }
        for channel in open { channel.end(nil) }
        continuation.yield(.disconnected(reason: "the path to the Mac failed"))
    }

    func close() async {
        continuation.yield(.disconnected(reason: "closed"))
        continuation.finish()
    }
}

final class MockLiveChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32
    private let respond: @Sendable (Data) -> [Data]
    private let inbox: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.AsyncIterator
    private let lock = NSLock()
    private var closer: LinkError?

    init(id: UInt32, respond: @escaping @Sendable (Data) -> [Data]) {
        self.id = id
        self.respond = respond
        (inbox, continuation) = AsyncStream.makeStream()
        iterator = inbox.makeAsyncIterator()
    }

    var closedBy: LinkError? { lock.withLock { closer } }

    func push(_ data: Data) { continuation.yield(data) }

    func end(_ error: LinkError?) {
        lock.withLock { closer = error }
        continuation.finish()
    }

    func send(_ data: Data) async throws {
        for reply in respond(data) { continuation.yield(reply) }
    }

    func receive() async throws -> Data? { await iterator.next() }

    func close(code: String, reason: String) async { continuation.finish() }
}

/// The Mac's side of pairing (`pair=...`).
enum MockLivePairing {
    static func run(on channel: MockLiveChannel) {
        let fault = MockFaults.mode("pair") ?? ""
        Task {
            // The Mac asks its person (Allow / Don't Allow).
            channel.push(Data(#"{"pending":true}"#.utf8))
            switch fault {
            case "pending", "reset":
                return
            default:
                try? await Task.sleep(for: .seconds(3))
                channel.end(LinkError(code: fault, message: fault == "rate_limited" ? "Wait a minute, then try again." : "the Mac refused"))
            }
        }
    }
}

/// The Mac's daemon: answers the workspace list (`daemon=mute|empty`) and every other request.
enum MockLiveDaemon {
    struct Row {
        var key: String
        var name: String
        var cwd: String
        var branch: String
    }

    static let rows = [
        Row(key: "ws-cmux", name: "cmux", cwd: "/Users/aziz/cmux", branch: "feat-cmux-next"),
        Row(key: "ws-web", name: "web", cwd: "/Users/aziz/cmux/web", branch: "main"),
        Row(key: "ws-docs", name: "docs", cwd: "/Users/aziz/docs", branch: "main"),
        Row(key: "ws-api", name: "api", cwd: "/Users/aziz/api", branch: "fix-retry"),
    ]

    /// The rows a snapshot kept (the daemon's ids, as the tree names them).
    static func cached() -> [Workspace] {
        rows.enumerated().map { index, row in
            Workspace(id: row.key, macID: MockLive.studio, title: row.name, directory: row.cwd.replacingOccurrences(of: "/Users/aziz", with: "~"),
                      branch: row.branch, tabs: [], lastActivityAt: Date().addingTimeInterval(-Double(index) * 600))
        }
    }

    static func list() -> String {
        if MockFaults.mode("daemon") == "empty" { return #"{"workspaces":[]}"# }
        let items = rows.enumerated().map { index, row in
            let surface = index + 1
            return #"{"id":\#(surface),"key":"\#(row.key)","name":"\#(row.name)","screens":[{"id":1,"active":true,"active_pane":1,"panes":[{"id":1,"active_tab":0,"tabs":[{"surface":\#(surface),"kind":"pty","title":"zsh","cwd":"\#(row.cwd)","git_branch":"\#(row.branch)"}]}]}]}"#
        }
        return #"{"workspaces":[\#(items.joined(separator: ","))]}"#
    }

    static let respond: @Sendable (Data) -> [Data] = { data in
        switch MockFaults.mode("daemon") {
        case "mute"?: return []
        // cmux on the Mac is still starting: its host says so and holds what was asked.
        case "starting"?: return [Data(#"{"event":"mac-starting","state":"starting","waited_ms":5000}"#.utf8) + Data([0x0A])]
        case "restoring"?: return [Data(#"{"event":"mac-starting","state":"restoring","waited_ms":5000}"#.utf8) + Data([0x0A])]
        default: break
        }
        return data.split(separator: 0x0A).compactMap { request -> Data? in
            guard let object = try? JSONSerialization.jsonObject(with: Data(request)) as? [String: Any],
                  let id = object["id"] as? String else { return nil }
            let line: String
            if object["operation"] != nil {
                line = #"{"id":"\#(id)","ok":true,"result":{}}"#
            } else if object["cmd"] as? String == "list-workspaces" {
                line = #"{"id":"\#(id)","ok":true,"data":\#(list())}"#
            } else if object["cmd"] as? String == "list-agents" {
                line = #"{"id":"\#(id)","ok":true,"data":{"agents":[]}}"#
            } else {
                line = #"{"id":"\#(id)","ok":true,"data":{}}"#
            }
            return Data(line.utf8) + Data([0x0A])
        }
    }
}
#endif
