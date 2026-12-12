import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// T45 review of #75803: a tab's chat started from the phone's first message goes to the Mac's
/// daemon (`agent-session-start`), which reads the folder's trust on its own acpmux. Trust Folder
/// went to the acpmux the phone's channel reaches (`acp.trust.set`), which is not always that one
/// (another app endpoint, or a workspace on another machine): the retried start was refused again.
/// When the daemon serves an app tab's trust (`agent-session-trust-app-tab-v1`), the answer and the
/// Don't Trust read go to it, for the tab the start used (hostd names the app tab, never the
/// phone). A Mac without it keeps the acpmux channel, as before.
@MainActor
@Suite struct AppTabTrustRouteTests {
    /// One folder trust record (folder to `trusted` or `untrusted`, the person's decision).
    final class Record: @unchecked Sendable {
        private let lock = NSLock()
        private var levels: [String: String] = [:]
        subscript(cwd: String) -> String? {
            get { lock.withLock { levels[cwd] } }
            set { lock.withLock { levels[cwd] = newValue } }
        }
    }

    /// The Mac: the record its daemon's start reads, the one the phone's acpmux channel reaches
    /// (the same one on a Mac where they are one acpmux), and what each was sent.
    final class Mac: @unchecked Sendable {
        let appTabTrust: Bool
        let daemonRecord: Record
        let channelRecord: Record
        /// The daemon refuses Trust Folder with this `error_code` (its home rule's, or another).
        let trustRefusal: String?
        /// What the daemon's `identify` answers.
        let identify: Identify
        let seen = NoFolderAgentStartTests.Seen()

        enum Identify {
            /// Its capabilities, as every current Mac's.
            case capabilities
            /// No capabilities list: an older daemon, which serves none of them.
            case noList
            /// A refusal: the line's setup answer can't be read, so what it serves isn't known.
            case refused
            /// An answer whose data is no object: nothing of what it serves can be read.
            case notAnObject
            /// A capabilities list that isn't one of names.
            case badList
        }

        init(appTabTrust: Bool, oneAcpmux: Bool, trustRefusal: String? = nil, identify: Identify = .capabilities) {
            self.appTabTrust = appTabTrust
            self.trustRefusal = trustRefusal
            self.identify = identify
            daemonRecord = Record()
            channelRecord = oneAcpmux ? daemonRecord : Record()
        }

        var daemonTrustLines: [[String: Any]] { seen.daemonLines.filter { $0["cmd"] as? String == "agent-session-trust" } }
        func acpmuxCalls(_ method: String) -> [[String: Any]] { seen.acpmuxCalls.filter { $0.0 == method }.map(\.1) }

        nonisolated func daemon() -> MockMacLink {
            MockMacLink { [self] _, data in
                data.split(separator: 0x0A).compactMap { request -> Data? in
                    guard let object = try? JSONSerialization.jsonObject(with: Data(request)) as? [String: Any],
                          let id = object["id"] as? String else { return nil }
                    seen.daemon(object)
                    func line(_ body: String) -> Data { Data(#"{"id":"\#(id)",\#(body)}"#.utf8) + Data([0x0A]) }
                    if let operation = object["operation"] as? String {
                        let refused = #"{"protocol":"cmux.protocol/2","type":"response","id":"\#(id)","ok":false,"error":{"code":"origin.forbidden","message":"\#(operation) is not available to a phone"}}"#
                        return Data(refused.utf8) + Data([0x0A])
                    }
                    let cwd = object["cwd"] as? String ?? ""
                    switch object["cmd"] as? String ?? "" {
                    case "identify" where identify == .refused:
                        return line(#""ok":false,"error":"identify failed","error_code":"internal""#)
                    case "identify" where identify == .notAnObject:
                        return line(#""ok":true,"data":"cmux-tui""#)
                    case "identify" where identify == .badList:
                        return line(#""ok":true,"data":{"app":"cmux-tui","protocol":12,"capabilities":"agent-session-trust-v1"}"#)
                    case "identify" where identify == .noList:
                        return line(#""ok":true,"data":{"app":"cmux-tui","protocol":12}"#)
                    case "identify":
                        // Every current Mac serves `agent-session-trust` for its own tabs; only one
                        // with the app tab's lists the second.
                        let appTab = appTabTrust ? #","agent-session-trust-app-tab-v1""# : ""
                        return line(#""ok":true,"data":{"app":"cmux-tui","protocol":12,"capabilities":["agent-session-start-v1","agent-session-start-app-tab-v1","agent-session-trust-v1"\#(appTab)]}"#)
                    case "list-workspaces":
                        return line(#""ok":true,"data":\#(NoFolderAgentStartTests.tree.replacingOccurrences(of: "\n", with: ""))"#)
                    case "list-agents":
                        return line(#""ok":true,"data":{"agents":[]}"#)
                    case "agent-session-start":
                        // The daemon's start reads its own acpmux's record.
                        if daemonRecord[cwd] == "trusted" { return line(#""ok":true,"data":{"session":"sess-new"}"#) }
                        return line(#""ok":false,"error":"the folder is not trusted","error_code":"agent_session.untrusted_folder","data":{"cwd":"\#(cwd)"}"#)
                    case "agent-session-trust":
                        // Without the app tab's trust, the phone's tab is not one of the daemon's own.
                        guard appTabTrust else {
                            return line(#""ok":false,"error":"not an agent tab with a session in this daemon","error_code":"agent_session.unknown_tab""#)
                        }
                        if object["level"] != nil, let trustRefusal {
                            return line(#""ok":false,"error":"agent_session: \#(trustRefusal) for \#(cwd) via acpmux","error_code":"\#(trustRefusal)""#)
                        }
                        if let level = object["level"] as? String {
                            daemonRecord[cwd] = level
                            return line(#""ok":true,"data":{"cwd":"\#(cwd)","level":"\#(level)"}"#)
                        }
                        let level = daemonRecord[cwd]
                        return line(#""ok":true,"data":{"cwd":"\#(cwd)","level":"\#(level ?? "unknown")","decided":\#(level != nil)}"#)
                    default:
                        return line(#""ok":true,"data":{}"#)
                    }
                }
            }
        }

        nonisolated func acpmux() -> MockMacLink {
            MockMacLink { [self] _, data in
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let method = object["method"] as? String else { return [] }
                let id = object["id"].map { "\($0)" } ?? "null"
                let params = object["params"] as? [String: Any] ?? [:]
                seen.acpmux(method, params)
                func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
                let cwd = params["cwd"] as? String ?? ""
                switch method {
                case "initialize": return [reply(#"{"protocolVersion":1}"#)]
                case "_acpmux/watch": return [reply(#"{"sessions":[]}"#)]
                case "acp.trust.set":
                    let level = params["level"] as? String ?? ""
                    channelRecord[cwd] = level
                    return [reply(#"{"cwd":"\#(cwd)","level":"\#(level)"}"#)]
                case "acp.trust.get":
                    let level = channelRecord[cwd]
                    return [reply(#"{"cwd":"\#(cwd)","level":"\#(level ?? "unknown")","decided":\#(level != nil)}"#)]
                default: return [reply("{}")]
                }
            }
        }
    }

    static let folder = "/Users/me/app"

    func connected(_ mac: Mac) async throws -> (LiveWorkspaceCreationBackend, AcpmuxHub) {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        await sync.bind(try await mac.daemon().openChannel(service: "daemon", args: [:]), macID: "m", owner: MockMacLink())
        let hub = AcpmuxHub()
        await hub.bind(try await mac.acpmux().openChannel(service: "acpmux", args: [:]))
        #expect(hub.isReady)
        return (LiveWorkspaceCreationBackend(sync: sync, link: controller, acpmux: hub), hub)
    }

    /// The daemon's start reads another acpmux than the phone's channel reaches: Trust Folder is
    /// recorded through that daemon, for the tab the start used, and the retried start goes on.
    /// Before, it was recorded on the channel's acpmux and the start was refused again.
    @Test(arguments: [false, true])
    func trustFolderIsRecordedWhereTheMacsStartReadsIt(homeConfirmed: Bool) async throws {
        let mac = Mac(appTabTrust: true, oneAcpmux: false)
        let (backend, hub) = try await connected(mac)
        defer { withExtendedLifetime(hub) {} }
        let folder = Self.folder
        #expect(try await backend.startAppTab(tabID: "s11", macID: "m", cwd: folder) == .untrusted(cwd: folder))
        try await backend.trustAppTabFolder(folder, tabID: "s11", macID: "m", homeConfirmed: homeConfirmed)
        #expect(try await backend.startAppTab(tabID: "s11", macID: "m", cwd: folder) == .bound(session: "sess-new"),
                "the retried start goes on")
        let trust = try #require(mac.daemonTrustLines.last, "recorded through the daemon")
        #expect(trust["surface"] as? Int == 11)
        #expect(trust["cwd"] as? String == folder)
        #expect(trust["level"] as? String == "trusted")
        #expect(trust["home_confirmed"] as? Bool == (homeConfirmed ? true : nil))
        #expect(trust["app_host"] == nil, "hostd names the app tab, never the phone")
        #expect(mac.acpmuxCalls("acp.trust.set").isEmpty)
    }

    /// Don't Trust is read where the start reads it: the receipt shows for the Mac's own decision.
    @Test func dontTrustIsReadWhereTheMacsStartReadsIt() async throws {
        let mac = Mac(appTabTrust: true, oneAcpmux: false)
        mac.daemonRecord[Self.folder] = "untrusted"
        let (backend, hub) = try await connected(mac)
        defer { withExtendedLifetime(hub) {} }
        #expect(await backend.appTabFolderMarkedUntrusted(Self.folder, tabID: "s11", macID: "m"))
        let read = try #require(mac.daemonTrustLines.last)
        #expect(read["surface"] as? Int == 11 && read["cwd"] as? String == Self.folder)
        #expect(read["level"] == nil, "a read sets nothing")
        #expect(mac.acpmuxCalls("acp.trust.get").isEmpty)
        #expect(!(await backend.appTabFolderMarkedUntrusted("/Users/me/web", tabID: "s11", macID: "m")), "an unanswered folder")
    }

    /// A Mac whose daemon doesn't serve an app tab's trust: Trust Folder and Don't Trust stay on
    /// the acpmux channel, as before, and the daemon is never asked.
    @Test func aMacWithoutTheAppTabsTrustKeepsTheAcpmuxChannel() async throws {
        let mac = Mac(appTabTrust: false, oneAcpmux: true)
        mac.channelRecord["/Users/me/web"] = "untrusted"
        let (backend, hub) = try await connected(mac)
        defer { withExtendedLifetime(hub) {} }
        let folder = Self.folder
        #expect(try await backend.startAppTab(tabID: "s11", macID: "m", cwd: folder) == .untrusted(cwd: folder))
        try await backend.trustAppTabFolder(folder, tabID: "s11", macID: "m")
        #expect(mac.acpmuxCalls("acp.trust.set").compactMap { $0["cwd"] as? String } == [folder])
        #expect(try await backend.startAppTab(tabID: "s11", macID: "m", cwd: folder) == .bound(session: "sess-new"))
        #expect(await backend.appTabFolderMarkedUntrusted("/Users/me/web", tabID: "s11", macID: "m"))
        // One read of the Don't Trust; the other is Trust Folder's, for the folder the Mac resolves.
        #expect(mac.acpmuxCalls("acp.trust.get").compactMap { $0["cwd"] as? String } == [folder, "/Users/me/web"])
        #expect(mac.daemonTrustLines.isEmpty)
    }

    /// Review of #75803 at fe8c383a: the daemon's refusal of Trust Folder showed in its own words
    /// (which name internal parts). Its home rule's refusals read as the acpmux channel's do, and
    /// any other as "<Mac> didn't record Trust Folder", each the person's to read.
    @Test(arguments: [
        ("agent_session.above_home", AgentStartCopy.aboveHome("/Users/me/app")),
        ("agent_session.home_unconfirmed", AgentStartCopy.homeTrustNotRecorded),
        ("agent_session.unknown_tab", AgentStartCopy.trustNotRecorded("Mac")),
        ("agent_session.invalid_level", AgentStartCopy.trustNotRecorded("Mac")),
    ])
    func theDaemonsRefusalIsInThePersonsWords(code: String, words: String) async throws {
        let mac = Mac(appTabTrust: true, oneAcpmux: false, trustRefusal: code)
        let (backend, hub) = try await connected(mac)
        defer { withExtendedLifetime(hub) {} }
        do {
            try await backend.trustAppTabFolder(Self.folder, tabID: "s11", macID: "m", homeConfirmed: true)
            Issue.record("\(code): Trust Folder went through")
        } catch let error as WorkspaceCreationError {
            #expect(error.isForPerson, "\(code)")
            #expect(error.message == words, "\(code)")
            #expect(UserFacingError.message(error) == words, "\(code)")
            #expect(!error.message.contains("agent_session") && !error.message.localizedCaseInsensitiveContains("acpmux"), "\(code)")
        } catch {
            Issue.record("\(code): not in the person's words: \(error)")
        }
        #expect(mac.daemonTrustLines.count == 1)
        #expect(mac.acpmuxCalls("acp.trust.set").isEmpty)
    }

    /// Review of #75803 at fe8c383a: while the line to the Mac is coming back, the daemon's
    /// capabilities are not known yet, and Trust Folder for a tab the daemon started went to the
    /// acpmux channel, which can be another acpmux than the one the start reads. It now waits for
    /// the line (offline), records nothing, and the Don't Trust read is the plain question.
    @Test func trustFolderWaitsForTheLineWhileItComesBack() async throws {
        let mac = Mac(appTabTrust: true, oneAcpmux: false)
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        // The daemon's line isn't bound (yet, or again): no setup answer, no capabilities.
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        let hub = AcpmuxHub()
        await hub.bind(try await mac.acpmux().openChannel(service: "acpmux", args: [:]))
        defer { withExtendedLifetime(hub) {} }
        #expect(hub.isReady)
        #expect(!sync.isBound && sync.daemonCapabilities == nil)
        let backend = LiveWorkspaceCreationBackend(sync: sync, link: controller, acpmux: hub)
        do {
            try await backend.trustAppTabFolder(Self.folder, tabID: "s11", macID: "m")
            Issue.record("Trust Folder went somewhere while the line was down")
        } catch let error as LinkError {
            #expect(error.code == "offline")
        }
        #expect(!(await backend.appTabFolderMarkedUntrusted(Self.folder, tabID: "s11", macID: "m")))
        #expect(mac.acpmuxCalls("acp.trust.set").isEmpty, "never the acpmux channel")
        #expect(mac.acpmuxCalls("acp.trust.get").isEmpty)
        #expect(mac.daemonTrustLines.isEmpty)
    }

    /// Reviews of #75803 at dd4592bd and e4e25d8b: a line bound with a setup answer that couldn't
    /// be read (refused, or an identify answer that isn't one) has no capabilities either, and
    /// Trust Folder went to the acpmux channel as for a daemon without the app tab's trust. What
    /// the daemon serves isn't known there, so Trust Folder waits for the line (offline) and
    /// records nothing, as while the line comes back.
    @Test(arguments: [Mac.Identify.refused, .notAnObject, .badList])
    func trustFolderWaitsWhileTheDaemonsSetupCantBeRead(identify: Mac.Identify) async throws {
        let mac = Mac(appTabTrust: true, oneAcpmux: false, identify: identify)
        let (backend, hub) = try await connected(mac)
        defer { withExtendedLifetime(hub) {} }
        #expect(backend.sync.isBound && backend.sync.daemonCapabilities == nil, "bound, nothing known of what it serves")
        do {
            try await backend.trustAppTabFolder(Self.folder, tabID: "s11", macID: "m")
            Issue.record("Trust Folder went somewhere while what the daemon serves wasn't known")
        } catch let error as LinkError {
            #expect(error.code == "offline")
        }
        #expect(!(await backend.appTabFolderMarkedUntrusted(Self.folder, tabID: "s11", macID: "m")))
        #expect(mac.acpmuxCalls("acp.trust.set").isEmpty, "never the acpmux channel")
        #expect(mac.acpmuxCalls("acp.trust.get").isEmpty)
        #expect(mac.daemonTrustLines.isEmpty)
    }

    /// An older daemon lists no capabilities: it answered, and serves none of them, so Trust Folder
    /// stays on the acpmux channel, as before (an empty list, not "not known yet").
    @Test func anOlderDaemonWithNoCapabilitiesKeepsTheAcpmuxChannel() async throws {
        let mac = Mac(appTabTrust: false, oneAcpmux: true, identify: .noList)
        let (backend, hub) = try await connected(mac)
        defer { withExtendedLifetime(hub) {} }
        #expect(backend.sync.daemonCapabilities == [])
        try await backend.trustAppTabFolder(Self.folder, tabID: "s11", macID: "m")
        #expect(mac.acpmuxCalls("acp.trust.set").compactMap { $0["cwd"] as? String } == [Self.folder])
        #expect(mac.daemonTrustLines.isEmpty)
    }
}
