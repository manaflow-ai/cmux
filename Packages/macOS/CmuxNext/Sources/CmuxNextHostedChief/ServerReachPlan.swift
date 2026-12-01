public import CmuxNextRemote
public import Foundation
import CmuxNextHomeEngine

/// One host of `team.hosts.list`, the fields the server reach reads.
public nonisolated struct PairedServer: Sendable, Equatable, Codable {
    public var host: String
    public var name: String
    /// `server`, `device`, or nil from an older backend.
    public var kind: String?

    public init(host: String, name: String, kind: String? = nil) {
        self.host = host
        self.name = name
        self.kind = kind
    }
}

/// Which paired servers the app shows (pure; `ServerReachService` applies
/// it): every server a chief of the signed-in user is placed on
/// (`brain_place`), while the server is still in the team directory. A
/// revoked server (`server.revoke` deletes its host) drops out, so its
/// session leaves the registry. A server with no usable route is left out
/// and logged.
public nonisolated struct ServerReachPlan: Sendable, Equatable {
    /// The reaches to show, one per paired host.
    public var desired: [ServerReach]
    /// Placed hosts left out for want of a route (their names, for the log).
    public var unroutable: [String]

    public init(desired: [ServerReach], unroutable: [String]) {
        self.desired = desired
        self.unroutable = unroutable
    }

    /// This Mac, when it may itself be the placed server: its short host name
    /// (pairing sends `hostname -s` as the server's default name) and the
    /// brain's daemon socket when one exists here.
    public nonisolated struct LocalServer: Sendable, Equatable, Codable {
        /// Every name this Mac answers to: gethostname, the LocalHostName
        /// and the computer name (pairing sends `hostname -s`, which can be
        /// either, and a DHCP lease can change the first).
        public var hostNames: [String]
        public var brainSocket: String

        public init(hostNames: [String], brainSocket: String) {
            self.hostNames = hostNames
            self.brainSocket = brainSocket
        }
    }

    /// This Mac's `cmux link` (`cmux link show`, `cmux link peer list`):
    /// its socket while it runs and the installs it has paired peers for.
    public nonisolated struct LinkPeers: Sendable, Equatable, Codable {
        /// The live link's socket; nil while the link is not running.
        public var socket: String?
        public var installs: Set<String>
        /// The link's pairing file (`cmux link show` `peers_file`), watched
        /// so a peer change re-resolves routes; nil from an older CLI.
        public var peersFile: String?
        /// This Mac's own install id (`cmux link show` `install`). On a
        /// server it is the server's install, the one `brain_place` names.
        public var install: String?

        public init(socket: String? = nil, installs: Set<String>, peersFile: String? = nil, install: String? = nil) {
            self.socket = socket
            self.installs = installs
            self.peersFile = peersFile
            self.install = install
        }

        /// The link's registration (`link.json` in the parent of the link
        /// state directory): written when the link starts, removed when it
        /// stops, so watching it notices a link that starts after a read.
        public var registrationFile: String? {
            guard let peersFile else { return nil }
            let reply: FileReply? = try? ChiefHomeRules.rule("hosted_chief.registrationFile", PeersFileRequest(peersFile: peersFile))
            return reply?.file
        }

        /// The files whose change re-reads the link.
        public var watchedFiles: [String] { [peersFile, registrationFile].compactMap { $0 } }
    }

    public static func make(chiefs: [CloudChief], hosts: [PairedServer], local: LocalServer?, link: LinkPeers? = nil) -> ServerReachPlan {
        let byID = Dictionary(hosts.map { ($0.host, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        var desired: [ServerReach] = []
        var unroutable: [String] = []
        for chief in chiefs {
            guard let place = chief.brainPlace, let host = byID[place.host], host.kind != "device", seen.insert(place.host).inserted else { continue }
            guard let route = route(for: host, install: place.install, local: local, link: link),
                  let reach = try? ServerReach(hostID: host.host, installID: place.install, name: host.name, route: route)
            else {
                unroutable.append(host.name)
                continue
            }
            desired.append(reach)
        }
        return ServerReachPlan(desired: desired, unroutable: unroutable)
    }

    /// This Mac's brain socket when the server is this Mac; else the overlay
    /// when this Mac's link has the server's install as a paired peer; else
    /// SSH to the server's host name (dev-only). Rust (`reach_route`) picks the route; the SSH
    /// one is built here, by ``ServerReach/brainRoute(serverName:)`` and its SSH checks.
    public static func route(for host: PairedServer, install: String? = nil, local: LocalServer?, link: LinkPeers? = nil) -> ServerReach.Route? {
        let request = ChiefRules.RouteRequest(host: host, install: install, local: local, link: link)
        let route = ChiefRules.rule(.reachRoute, request, else: ChiefRules.RouteReply()).route
        switch route?.kind {
        case "unix": if let socket = route?.socket { return .unix(socket) }
        case "overlay": if let socket = route?.linkSocket { return .overlay(linkSocket: socket) }
        default: break
        }
        return ServerReach.brainRoute(serverName: host.name)
    }

    /// Whether the placed server is this Mac: by install id when this Mac's
    /// link names one (a server paired under another name still matches,
    /// and another Mac with the same name never does); by host name only
    /// when this Mac has no link install (bead cx-ill).
    public static func isThisMac(_ host: PairedServer, install: String?, local: LocalServer, link: LinkPeers?) -> Bool {
        let request = ChiefRules.ThisMacRequest(host: host, install: install, local: local, link: link)
        return ChiefRules.rule(.reachIsThisMac, request, else: ChiefRules.ThisMac()).thisMac
    }

    /// `cmux link show` and `cmux link peer list` JSON: the link, running or
    /// not (a stopped link still names its pairing file and install), or nil
    /// when `show` is not an object.
    public static func linkPeers(show: Data, peers: Data?) -> LinkPeers? {
        let request = LinkPeersRequest(show: String(decoding: show, as: UTF8.self), peers: peers.map { String(decoding: $0, as: UTF8.self) })
        let reply: LinkPeersReply? = try? ChiefHomeRules.rule("hosted_chief.linkPeers", request)
        return reply?.peers.map {
            LinkPeers(socket: $0.socket, installs: Set($0.installs), peersFile: $0.peersFile, install: $0.install)
        }
    }

    public static func defaultLinkSetupFile(environment: [String: String], home: String) -> String {
        let request = SetupRequest(stateDir: environment["CMUX_TUI_STATE_DIR"], home: home)
        let reply: FileReply? = try? ChiefHomeRules.rule("hosted_chief.defaultLinkSetupFile", request)
        return reply?.file ?? ""
    }

    public static func parseLinkShow(_ data: Data) -> String? {
        let reply: SocketReply? = try? ChiefHomeRules.rule("hosted_chief.linkShow", TextRequest(text: String(decoding: data, as: UTF8.self)))
        return reply?.socket
    }

    public static func parsePeerList(_ data: Data) -> Set<String> {
        let reply: InstallsReply? = try? ChiefHomeRules.rule("hosted_chief.peerList", TextRequest(text: String(decoding: data, as: UTF8.self)))
        return Set(reply?.installs ?? [])
    }

    public static func diff(shown: [ServerReach], desired: [ServerReach]) -> (add: [ServerReach], remove: [String], reroute: [ServerReach]) {
        var routes: [ServerReach.Route] = []
        func token(_ route: ServerReach.Route) -> ChiefRules.Route {
            let index = routes.firstIndex(of: route) ?? { routes.append(route); return routes.count - 1 }()
            return ChiefRules.Route(kind: "unix", socket: "r\(index)")
        }
        func reaches(_ list: [ServerReach], _ prefix: String) -> [ChiefRules.DiffRequest.Reach] {
            list.indices.map { .init(hostID: list[$0].hostID, installID: list[$0].installID, name: "\(prefix)\($0)", route: token(list[$0].route)) }
        }
        let request = ChiefRules.DiffRequest(shown: reaches(shown, "s"), desired: reaches(desired, "d"))
        let diff = ChiefRules.rule(.reachDiff, request, else: ChiefRules.Diff())
        func back(_ named: [ChiefRules.Diff.Reach]) -> [ServerReach] {
            named.compactMap { Int($0.name.dropFirst()).flatMap { desired.indices.contains($0) ? desired[$0] : nil } }
        }
        return (back(diff.add), diff.remove, back(diff.reroute))
    }

    /// `cmux link show` JSON: the link's pairing file, when the CLI names it.
    public static func parseLinkPeersFile(_ data: Data) -> String? {
        let reply: PeersFileReply? = try? ChiefHomeRules.rule("hosted_chief.peersFile", TextRequest(text: String(decoding: data, as: UTF8.self)))
        return reply?.peersFile
    }

    public nonisolated enum ReadError: Error, Equatable {
        /// A reply without the expected shape: never read as "no servers".
        case malformed(String)
        case tooManyHosts
    }

    /// The chiefs of a `chief.list` value; throws on a reply without `chiefs`.
    public static func parseChiefs(_ value: Any?) throws -> [CloudChief] {
        guard let value = value as? [String: Any], let chiefs = value["chiefs"] as? [Any] else { throw ReadError.malformed("chief.list") }
        return chiefs.compactMap(CloudChief.parse)
    }

    /// The hosts of one `team.hosts.list` page and its next cursor; throws
    /// on a reply without `hosts`.
    public static func parseHosts(_ value: Any?) throws -> (hosts: [PairedServer], next: String?) {
        guard let value, JSONSerialization.isValidJSONObject(["value": value]),
              let body = try? JSONSerialization.data(withJSONObject: ["value": value]),
              let reply: PageReply = try? ChiefHomeRules.rule("hosted_chief.hostsPage", json: String(decoding: body, as: UTF8.self)),
              let page = reply.page
        else { throw ReadError.malformed("team.hosts.list") }
        return (page.hosts, page.next)
    }
}

// MARK: Rust's `hosted_chief.*` wire

extension ServerReachPlan {
    nonisolated struct TextRequest: Encodable { var text: String }
    nonisolated struct PeersFileRequest: Encodable { var peersFile: String }
    nonisolated struct SetupRequest: Encodable {
        var stateDir: String?
        var home: String
    }
    nonisolated struct LinkPeersRequest: Encodable {
        var show: String
        var peers: String?
    }
    nonisolated struct FileReply: Decodable { var file: String }
    nonisolated struct SocketReply: Decodable { var socket: String? }
    nonisolated struct InstallsReply: Decodable { var installs: [String] }
    nonisolated struct PeersFileReply: Decodable { var peersFile: String? }
    nonisolated struct LinkPeersReply: Decodable {
        nonisolated struct Peers: Decodable {
            var socket: String?
            var installs: [String]
            var peersFile: String?
            var install: String?
        }
        var peers: Peers?
    }
    nonisolated struct PageReply: Decodable {
        nonisolated struct Page: Decodable {
            var hosts: [PairedServer]
            var next: String?
        }
        var page: Page?
    }
}
