@testable import CmuxNextControl
import CmuxNextSettings
import Darwin
import Foundation
import os
import Testing

/// Helper apps on the control socket (plans/cmux-next/helper-access-DESIGN.md). In the socket tests this test process
/// stands for a helper the app started: its pid is listed as running, and `grant` is what the person let it use.
@Suite(.serialized) struct ControlHelperAccessTests {
    struct Call: Equatable { var pid: pid_t; var method: String; var refusal: String? }

    final class Helper: Sendable {
        let grant = OSAllocatedUnfairLock<ControlHelperPeer?>(initialState: nil)
        let calls = OSAllocatedUnfairLock<[Call]>(initialState: [])
        let changed = OSAllocatedUnfairLock<(@Sendable (pid_t) -> Void)?>(initialState: nil)

        var admission: ControlHelperAdmission {
            ControlHelperAdmission(running: { [getpid()] }, grant: { [grant] _ in grant.withLock { $0 } },
                                   record: { [calls] pid, method, refusal in calls.withLock { $0.append(Call(pid: pid, method: method, refusal: refusal)) } },
                                   onChange: { [changed] handler in changed.withLock { $0 = handler } })
        }

        func set(_ access: ControlHelperAccess?) {
            grant.withLock { $0 = access.map { ControlHelperPeer(id: "local:/tmp/Pilot.app", name: "Pilot", access: $0) } }
            changed.withLock { $0 }?(getpid())
        }
    }

    func makeServer(_ mode: ControlAccessMode, helper: Helper) throws -> ControlSocketServer {
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor(), configuration: .loadTolerant)
        router.updateCatalog(sampleCatalog())
        // The parent stands for the app: without the helper rule, `cmuxOnly` would admit this process as its child.
        let server = ControlSocketServer(configuration: .init(path: temporarySocketPath(), accessMode: mode, trustedAncestor: getppid(),
                                                              helpers: helper.admission), router: router)
        try server.start()
        return server
    }

    static func code(_ reply: JSONValue) -> String? { reply["error"]?["code"]?.stringValue }

    @Test func aHelperHasNoAccessUntilThePersonGivesIt() throws {
        for mode in [ControlAccessMode.automation, .cmuxOnly] {
            let server = try makeServer(mode, helper: Helper())
            defer { server.stop() }
            let client = try LineClient(path: server.configuration.path)
            let reply = client.send(#"{"id":1,"method":"system.ping"}"#)
            #expect(reply == ControlAuthorizer.helperDenied, "\(mode)")
            if reply == ControlAuthorizer.helperDenied { #expect(client.readLine() == "") }
        }
    }

    @Test func aHelperWithControlIsAdmittedInBothModes() throws {
        for mode in [ControlAccessMode.automation, .cmuxOnly] {
            let helper = Helper()
            helper.set(.control)
            let server = try makeServer(mode, helper: helper)
            defer { server.stop() }
            let client = try LineClient(path: server.configuration.path)
            #expect(client.send("ping") == "PONG", "\(mode)")
            #expect(try client.call("system.identify")["ok"] == true, "\(mode)")
            let run = try client.call("action.run", ["action": "tab-group create", "args": ["name": "X", "color": "green"], "wait": false])
            #expect(run["ok"] == true, "\(mode)")
        }
    }

    @Test func seeReadsTheLayoutAndChangesNothing() throws {
        let helper = Helper()
        helper.set(.see)
        let server = try makeServer(.cmuxOnly, helper: helper)
        defer { server.stop() }
        let client = try LineClient(path: server.configuration.path)
        #expect(try client.call("system.identify")["ok"] == true)
        #expect(try client.call("system.capabilities")["ok"] == true)
        let run = try client.call("action.run", ["action": "tab-group create", "args": ["name": "X", "color": "green"], "wait": false])
        #expect(Self.code(run) == "helper_access")
        #expect(run["error"]?["data"]?["needs"] == "control")
        #expect(Self.code(try client.call("browser.page.eval", ["script": "1"])) == "helper_access")
        // A refused request leaves the connection open: the next one is answered.
        #expect(try client.call("system.ping")["ok"] == true)
    }

    @Test func whatOnlyAPersonMayDoIsRefusedAtEveryLevel() throws {
        let never = ["browser.page.cookies.get", "browser.page.cookies.set", "browser.page.passkey", "auth.token", "keys.request",
                     "vm.agent_key.create", "session.transfer.pull", "device.join_line", "machine.open", "feed.permission.reply", "remote.confirm",
                     "permissions.request", "updates.switch_build", "updates.web.apply", "remoteLayer.shot", "remoteLayer.tree",
                     "browser.import_offer", "debug.remote_layer", "debug.anything"]
        for access in ControlHelperAccess.allCases {
            let helper = Helper()
            helper.set(access)
            let server = try makeServer(.automation, helper: helper)
            defer { server.stop() }
            let client = try LineClient(path: server.configuration.path)
            for method in never {
                #expect(Self.code(try client.call(method)) == "person_only", "\(method) at \(access)")
            }
        }
        // The same of an action a run names, alone or in a batch.
        for action in ["agentPane.deliverSecrets", "agentPane.permission.allowOnce", "browser.importCookies", "password.importCSV",
                       "server.pairAnotherMachine", "cloud.secret.remove", "cloudAPIKeyRevoke", "palette.switchAppChannel",
                       "updates.installEarlierBuild", "app.install", "palette.cloud.handoff", "computerUse.approval.set",
                       // By the command name too, which the router takes as it takes the id.
                       "settings switch-update-channel", "settings install-earlier-nightly", "settings rollback-update",
                       "updates.rollback", "device.add", "device add", "app install"] {
            let run = ControlRequest(method: "action.run", params: ["action": .string(action)])
            #expect(ControlHelperPolicy.refusal(run, access: .control)?.code == "person_only", "\(action)")
            let batch = ControlRequest(method: "action.batch", params: ["ops": .array([.object(["action": .string("newTab")]), .object(["action": .string(action)])])])
            #expect(ControlHelperPolicy.refusal(batch, access: .control)?.code == "person_only", "\(action) in a batch")
        }
        // A palette row names its action by scope and item, so a helper runs no palette row at all.
        let row = ControlRequest(method: "palette.run", params: ["scope": "root", "item": "row-1"])
        #expect(ControlHelperPolicy.refusal(row, access: .control)?.code == "person_only")
        #expect(ControlHelperPolicy.refusal(ControlRequest(method: "action.run", params: ["action": "newTab"]), access: .control) == nil)
    }

    @Test func aMethodWithNoClassIsRefused() {
        for access in ControlHelperAccess.allCases {
            let refusal = ControlHelperPolicy.refusal(ControlRequest(method: "brand.new_method"), access: access)
            #expect(refusal?.code == "helper_access")
            #expect(refusal?.data?["unclassified"] == true)
        }
        #expect(ControlHelperPolicy.refusal(textVerb: "ping") == nil)
        #expect(ControlHelperPolicy.refusal(textVerb: "auth") == nil)
        #expect(ControlHelperPolicy.refusal(textVerb: "send_key")?.code == "helper_access")
    }

    /// Nothing a request says raises its helper's level: the level is the app's, asked by the kernel's pid.
    @Test func aRequestCannotRaiseItsOwnLevel() throws {
        let helper = Helper()
        helper.set(.see)
        let server = try makeServer(.automation, helper: helper)
        defer { server.stop() }
        let client = try LineClient(path: server.configuration.path)
        let claimed: JSONValue = ["action": "tab-group create", "args": ["name": "X", "color": "green"], "wait": false, "origin": "user",
                                  "access": "control", "helper": ["id": "local:/tmp/Pilot.app", "access": "control"]]
        #expect(Self.code(try client.call("action.run", claimed)) == "helper_access")
        #expect(client.send("_cmux_capability_v1 control " + #"{"id":1,"method":"action.run","params":{"action":"newTab"}}"#).contains("helper_access"))
        #expect(helper.grant.withLock { $0?.access } == .see)
    }

    @Test func aLevelTakenAwayIsGoneOnTheNextRequest() throws {
        let helper = Helper()
        helper.set(.control)
        let server = try makeServer(.cmuxOnly, helper: helper)
        defer { server.stop() }
        let client = try LineClient(path: server.configuration.path)
        let run: JSONValue = ["action": "tab-group create", "args": ["name": "X", "color": "green"], "wait": false]
        #expect(try client.call("action.run", run)["ok"] == true)
        helper.set(.see)
        #expect(Self.code(try client.call("action.run", run)) == "helper_access")
        #expect(try client.call("system.ping")["ok"] == true)
        helper.set(nil)
        #expect(client.send(#"{"id":2,"method":"system.ping"}"#) == ControlAuthorizer.helperDenied)
        #expect(client.readLine() == "")
    }

    @Test func eachRequestIsCountedUnderItsHelper() throws {
        let helper = Helper()
        helper.set(.see)
        let server = try makeServer(.automation, helper: helper)
        defer { server.stop() }
        let client = try LineClient(path: server.configuration.path)
        _ = try client.call("system.ping")
        _ = try client.call("action.run", ["action": "newTab"])
        _ = try client.call("auth.token")
        #expect(helper.calls.withLock { $0 } == [
            Call(pid: getpid(), method: "system.ping", refusal: nil),
            Call(pid: getpid(), method: "action.run", refusal: "helper_access"),
            Call(pid: getpid(), method: "auth.token", refusal: "person_only"),
        ])
    }

    @Test func anEventStreamEndsWhenItsHelpersLevelChanges() throws {
        let helper = Helper()
        helper.set(.see)
        let server = try makeServer(.automation, helper: helper)
        defer { server.stop() }
        let stream = #"{"id":1,"method":"events.stream","params":{"include_heartbeats":false}}"#
        // `see` has no stream: refused as a request, and the connection stays a request connection.
        let refused = try LineClient(path: server.configuration.path)
        #expect(refused.send(stream).contains("helper_access"))
        #expect(try refused.call("system.ping")["ok"] == true)
        helper.set(.control)
        let client = try LineClient(path: server.configuration.path)
        #expect(!client.send(stream).isEmpty)
        helper.set(.see)
        // The stream's connection closes: every read from now ends.
        var lines = 0
        while !client.readLine().isEmpty, lines < 64 { lines += 1 }
        #expect(lines < 64)
    }

    /// The process tree of `ControlPeerAncestryTests`: helper 50, its children 51 and (through the CLI) 53.
    @Test func aPeerIsItsNearestRunningHelper() {
        let ancestry = ControlPeerAncestryTests.ancestry
        #expect(ancestry.root(of: 50, among: [50]) == 50)
        #expect(ancestry.root(of: 53, among: [50]) == 50)
        #expect(ancestry.root(of: 53, among: [50, 52]) == 52)
        #expect(ancestry.root(of: 61, among: [50]) == nil)
        #expect(ancestry.root(of: 53, among: []) == nil)
    }

    /// Every method the app registers has a class: a new one is a decision, not a default. The names are read from
    /// the sources (`RegisteredMethods`), as the App is what registers them.
    @Test func everyRegisteredMethodHasAClass() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources", isDirectory: true)
        var texts: [String] = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let file = files?.nextObject() as? URL {
            guard file.pathExtension == "swift", let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            texts.append(text)
        }
        let registered = try RegisteredMethods(sources: texts), names = registered.names
        #expect(registered.unread.isEmpty, "no source gives these constants a name: \(registered.unread)")
        #expect(names.count > 100, "the scan found the app's methods")
        let unclassified = names.filter { ControlHelperPolicy.classification($0) == nil }.sorted()
        #expect(unclassified.isEmpty, "give each a class in ControlHelperPolicy.methods (see, control or never): \(unclassified)")
        // And the table names no method that is gone, so it stays a list of what exists.
        let stale = ControlHelperPolicy.methods.keys.filter { !names.contains($0) && $0 != "auth.login" && $0 != "events.stream" }.sorted()
        #expect(stale.isEmpty, "remove from ControlHelperPolicy.methods: \(stale)")
    }

    /// A method registered through a constant counts under the constant's value, wherever its type declares it.
    @Test func aMethodRegisteredThroughAConstantIsRead() throws {
        let registered = try RegisteredMethods(sources: [
            #"router.register([.async("a.one") { _ in }, .mainActor(Feedback.methodName) { _ in }, .snapshot(Lost.methodName) { _ in }])"#,
            #"struct Feedback { static let methodName = "a.two" }"#,
            #"extension Hangs { static func method() -> ControlMethod { .async(Self.name) { _ in } } }"#,
            #"enum Hangs { static let name: String = "a.three" }"#,
            #"enum Other { static let name = "a.four" }"#,
        ])
        #expect(registered.names == ["a.one", "a.two", "a.three"])
        #expect(registered.unread == ["Lost.methodName"])
    }
}

/// The control methods the sources register: `.async("name")`, `.mainActor("name")`, `.snapshot("name")`, and the same
/// through a constant (`.async(Self.methodName)`, `.mainActor(Feedback.methodName)`), read from its `static let`.
/// A name passed in as a parameter is not a constant and is not read here.
private struct RegisteredMethods {
    private(set) var names: Set<String> = []
    /// Constants of a type whose value no source gives.
    private(set) var unread: [String] = []

    private static let declares = #"(?:struct|enum|class|actor|extension) "#

    init(sources: [String]) throws {
        for text in sources {
            for match in try Self.matches(#"\.(?:async|mainActor|snapshot)\("([A-Za-z_][A-Za-z0-9_.]*)""#, in: text) { names.insert(match[0]) }
            for match in try Self.matches(#"\.(?:async|mainActor|snapshot)\(((?:[A-Z]\w*\.)?)([a-z]\w*)\)\s*\{"#, in: text) {
                let owner = String(match[0].dropLast()), own = owner.isEmpty || owner == "Self"
                var values = own ? try Self.values(of: match[1], in: text) : []
                if values.isEmpty {
                    let types = own ? try Self.matches(Self.declares + #"(\w+)"#, in: text).map { $0[0] } : [owner]
                    for type in Set(types) {
                        for other in sources {
                            guard try !Self.matches(Self.declares + "(\(type))\\b", in: other).isEmpty else { continue }
                            values += try Self.values(of: match[1], in: other)
                        }
                    }
                }
                names.formUnion(values)
                if values.isEmpty, !owner.isEmpty { unread.append(match[0] + match[1]) }
            }
        }
    }

    private static func values(of constant: String, in text: String) throws -> [String] {
        try matches(#"static (?:let|var) "# + constant + #"(?:: String)? (?:=|\{) "([A-Za-z_][A-Za-z0-9_.]*)""#, in: text).map { $0[0] }
    }

    /// The capture groups of each match of `pattern` in `text`.
    private static func matches(_ pattern: String, in text: String) throws -> [[String]] {
        try NSRegularExpression(pattern: pattern).matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (1 ..< match.numberOfRanges).map { group in Range(match.range(at: group), in: text).map { String(text[$0]) } ?? "" }
        }
    }
}
