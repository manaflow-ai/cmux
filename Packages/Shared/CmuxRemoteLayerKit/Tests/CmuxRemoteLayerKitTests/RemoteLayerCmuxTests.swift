import CmuxRemoteLayerWire
import Foundation
import Testing
@testable import CmuxRemoteLayerKit

/// A helper's use of cmux (``RemoteLayerCmux``): no access unless cmux said so, calls that reach cmux's control socket
/// and command line only at a level cmux gave, and cmux's refusals as ``CmuxError`` codes. cmux is a fake here: a Unix
/// listener serving canned lines and a shell script (``FakeControlSocket``, ``FakeCLI``). These need no window server.
@MainActor @Suite("Using cmux from a helper", .serialized)
struct RemoteLayerCmuxTests {
    typealias Facts = RemoteLayerMessage.CmuxAccess
    typealias Change = RemoteLayerMessage.Access
    /// Spelled out: beside `==`, a bare `.none` could read as an optional's.
    static let noAccess = RemoteLayerMessage.AccessLevel.none

    /// The ``CmuxError`` `body` throws; nil (and a recorded issue) when it throws anything else or nothing.
    static func failure(_ body: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) async -> CmuxError? {
        do {
            try await body()
            Issue.record("nothing was thrown", sourceLocation: sourceLocation)
        } catch let error as CmuxError {
            return error
        } catch {
            Issue.record("threw \(error), not a CmuxError", sourceLocation: sourceLocation)
        }
        return nil
    }

    /// A `RemoteLayerCmux` whose own environment names no cmux, whatever the test process's does.
    static func make() -> RemoteLayerCmux {
        let cmux = RemoteLayerCmux()
        cmux.environment = ["PATH": "/usr/bin:/bin"]
        return cmux
    }

    // MARK: No access by default

    @Test("before cmux says anything, and with an older cmux, every call is unavailable")
    func unavailableWithoutFacts() async throws {
        let cmux = Self.make()
        #expect(cmux.access == Self.noAccess)
        #expect(cmux.blocked == nil)
        #expect(!cmux.isAvailable)
        let failure1 = await Self.failure { _ = try await cmux.call("snapshot.get") }
        #expect(failure1?.code == "unavailable")
        let failure2 = await Self.failure { _ = try await cmux.run("workspace", "list") }
        #expect(failure2?.code == "unavailable")
        // An older cmux's hello has no `cmux`.
        cmux.apply(nil as Facts?)
        #expect(!cmux.isAvailable)
        let failure3 = await Self.failure { _ = try await cmux.call("snapshot.get") }
        #expect(failure3?.code == "unavailable")
    }

    @Test("a helper without access is refused before anything is sent, even when it knows where cmux is")
    func noAccessNeverConnects() async throws {
        let socket = try FakeControlSocket { _ in [#"{"id":1,"ok":true,"result":"reached"}"#] }
        defer { socket.close() }
        let cli = try FakeCLI("echo reached")
        defer { cli.remove() }
        let cmux = Self.make()
        // A helper that learned the paths some other way (its environment) still has no access.
        cmux.environment["CMUX_SOCKET_PATH"] = socket.path
        cmux.environment["CMUX_HELPER_CLI"] = cli.path
        cmux.apply(Facts(access: .none))
        #expect(cmux.isAvailable)
        #expect(cmux.access == Self.noAccess)
        let call = await Self.failure { _ = try await cmux.call("snapshot.get") }
        #expect(call?.code == "helper_access")
        #expect(call?.message.contains("requestAccess") == true)
        let failure4 = await Self.failure { _ = try await cmux.run("workspace", "list") }
        #expect(failure4?.code == "helper_access")
        #expect(socket.connections == 0)
        // Blocked: a granted level that is not in effect is no access, and the message says why.
        cmux.apply(Change(access: .none, blocked: "preview", socket: socket.path, cli: cli.path))
        #expect(cmux.blocked == "preview")
        let blocked = await Self.failure { _ = try await cmux.call("snapshot.get") }
        #expect(blocked?.code == "helper_access")
        #expect(blocked?.message.contains("preview") == true)
        #expect(socket.connections == 0)
    }

    // MARK: call

    @Test("call writes one JSON line and returns the reply's result")
    func callReturnsTheResult() async throws {
        let socket = try FakeControlSocket { _ in [#"{"id":1,"ok":true,"result":{"workspaces":[{"title":"one"},{"title":"two"}],"count":2}}"#] }
        defer { socket.close() }
        let cmux = Self.make()
        cmux.apply(Facts(access: .see, socket: socket.path))
        let result = try await cmux.call("workspace.list", ["window": "w1", "limit": 5, "all": false])
        #expect(result["workspaces"][1]["title"].stringValue == "two")
        #expect(result["count"].intValue == 2)
        #expect(result["missing"].isNull)
        #expect(socket.connections == 1)
        let requestLine = try #require(socket.requests.first)
        let request = try #require(CmuxJSON(json: Data(requestLine.utf8)))
        #expect(request["method"].stringValue == "workspace.list")
        #expect(request["id"].intValue == 1)
        let params: CmuxJSON = ["window": "w1", "limit": 5, "all": false]
        #expect(request["params"] == params)
        // Whole numbers go out as integers, as cmux's own callers send them.
        #expect(socket.requests.first?.contains(#""limit":5,"#) == true)
    }

    @Test("an ok:false reply is a CmuxError with cmux's code and message", arguments: ["person_only", "helper_access", "not_found"])
    func refusalsKeepTheirCode(code: String) async throws {
        let socket = try FakeControlSocket { _ in
            [#"{"id":1,"ok":false,"error":{"code":"\#(code)","message":"needs control","data":{"level":"control"}}}"#]
        }
        defer { socket.close() }
        let cmux = Self.make()
        cmux.apply(Facts(access: .see, socket: socket.path))
        let error = await Self.failure { _ = try await cmux.call("workspace.create") }
        #expect(error == CmuxError(code: code, message: "needs control"))
        #expect(socket.connections == 1)
    }

    @Test("the socket's plain refusal line is helper_access")
    func plainRefusalIsHelperAccess() async throws {
        let line = "ERROR: Access denied - only processes started inside cmux can connect"
        let socket = try FakeControlSocket { _ in [line] }
        defer { socket.close() }
        let cmux = Self.make()
        cmux.apply(Facts(access: .control, socket: socket.path))
        let failure5 = await Self.failure { _ = try await cmux.call("snapshot.get") }
        #expect(failure5 == CmuxError(code: "helper_access", message: line))
    }

    @Test("a cmux that cannot be reached, or hangs up without answering, is unavailable")
    func unreachableIsUnavailable() async throws {
        let cmux = Self.make()
        cmux.apply(Facts(access: .see, socket: "/tmp/rlc-nobody-\(UUID().uuidString.prefix(8)).sock"))
        let failure6 = await Self.failure { _ = try await cmux.call("snapshot.get") }
        #expect(failure6?.code == "unavailable")
        let silent = try FakeControlSocket { _ in [] }
        defer { silent.close() }
        cmux.apply(Change(access: .see, socket: silent.path))
        let failure7 = await Self.failure { _ = try await cmux.call("snapshot.get") }
        #expect(failure7?.code == "unavailable")
        #expect(silent.connections == 1)
        // A level without a path, and none in the environment either.
        cmux.apply(Change(access: .see))
        let failure8 = await Self.failure { _ = try await cmux.call("snapshot.get") }
        #expect(failure8?.code == "unavailable")
    }

    @Test("revoking takes effect on the next call: it fails without reaching cmux")
    func revocationIsImmediate() async throws {
        let socket = try FakeControlSocket { _ in [#"{"id":1,"ok":true,"result":true}"#] }
        defer { socket.close() }
        let cmux = Self.make()
        var seen: [RemoteLayerCmux.Access] = []
        cmux.onAccess = { seen.append($0) }
        cmux.apply(Facts(access: .control, socket: socket.path))
        let reached = try await cmux.call("snapshot.get")
        #expect(reached == CmuxJSON.bool(true))
        #expect(socket.connections == 1)
        cmux.apply(Change(access: .none))
        #expect(cmux.access == Self.noAccess)
        let failure9 = await Self.failure { _ = try await cmux.call("snapshot.get") }
        #expect(failure9?.code == "helper_access")
        #expect(socket.connections == 1)
        // Narrowed, then the pane closes: each is told once, and a message that changes nothing is not.
        cmux.apply(Change(access: .see, socket: socket.path))
        cmux.apply(Change(access: .see, socket: socket.path))
        cmux.disconnected()
        let expected: [RemoteLayerCmux.Access] = [.control, Self.noAccess, .see, Self.noAccess]
        #expect(seen == expected)
        #expect(!cmux.isAvailable)
        let failure10 = await Self.failure { _ = try await cmux.call("snapshot.get") }
        #expect(failure10?.code == "unavailable")
        #expect(socket.connections == 1)
    }

    @Test("with a level but no path from cmux, the paths cmux started the helper with are used")
    func environmentPathsAreTheFallback() async throws {
        let socket = try FakeControlSocket { _ in [#"{"id":1,"ok":true,"result":"by environment"}"#] }
        defer { socket.close() }
        let cli = try FakeCLI("echo by environment")
        defer { cli.remove() }
        let cmux = Self.make()
        cmux.environment["CMUX_SOCKET_PATH"] = socket.path
        cmux.environment["CMUX_HELPER_CLI"] = cli.path
        cmux.apply(Facts(access: .see))
        let called = try await cmux.call("snapshot.get")
        #expect(called == CmuxJSON.string("by environment"))
        let ran = try await cmux.run("workspace", "list")
        #expect(ran == "by environment\n")
    }

    // MARK: run

    @Test("run returns the command's output and gives it cmux's variables over the helper's own")
    func runReturnsOutput() async throws {
        let cli = try FakeCLI(#"echo "$CMUX_SOCKET_PATH|$CMUX_HELPER_ID|$OWN|$1 $2|$#""#)
        defer { cli.remove() }
        let cmux = Self.make()
        cmux.environment["CMUX_SOCKET_PATH"] = "/the/helpers/own"
        cmux.environment["OWN"] = "kept"
        cmux.apply(Facts(access: .see, socket: "/unused", cli: cli.path, env: ["CMUX_SOCKET_PATH": "/from/cmux", "CMUX_HELPER_ID": "h7"]))
        let two = try await cmux.run("workspace", "list")
        #expect(two == "/from/cmux|h7|kept|workspace list|2\n")
        let three = try await cmux.run(["workspace", "list", "--json"])
        #expect(three == "/from/cmux|h7|kept|workspace list|3\n")
    }

    @Test("a command that exits non-zero is a CmuxError: the code it printed, else failed, with what it wrote")
    func runMapsFailures() async throws {
        let cmux = Self.make()
        let coded = try FakeCLI(#"echo '{"ok":false,"error":{"code":"person_only","message":"only you may add a helper"}}' >&2; exit 1"#)
        defer { coded.remove() }
        cmux.apply(Facts(access: .control, cli: coded.path))
        let first = await Self.failure { _ = try await cmux.run("helper", "add", "/x") }
        #expect(first?.code == "person_only")
        #expect(first?.message.contains("only you may add a helper") == true)
        let named = try FakeCLI("echo 'error: helper_access: this needs control' >&2; exit 3")
        defer { named.remove() }
        cmux.apply(Change(access: .see, cli: named.path))
        let failure11 = await Self.failure { _ = try await cmux.run("workspace", "create") }
        #expect(failure11 == CmuxError(code: "helper_access", message: "error: helper_access: this needs control"))
        let plain = try FakeCLI("echo partial; echo '  no such workspace  ' >&2; exit 2")
        defer { plain.remove() }
        cmux.apply(Change(access: .see, cli: plain.path))
        let failure12 = await Self.failure { _ = try await cmux.run("workspace", "show", "w9") }
        #expect(failure12 == CmuxError(code: "failed", message: "no such workspace"))
        let quiet = try FakeCLI("echo only on stdout; exit 2")
        defer { quiet.remove() }
        cmux.apply(Change(access: .see, cli: quiet.path))
        let failure13 = await Self.failure { _ = try await cmux.run("x") }
        #expect(failure13 == CmuxError(code: "failed", message: "only on stdout"))
        cmux.apply(Change(access: .see, cli: "/nonexistent/rlc/cmux"))
        let failure14 = await Self.failure { _ = try await cmux.run("x") }
        #expect(failure14?.code == "unavailable")
        cmux.apply(Change(access: .see))
        let failure15 = await Self.failure { _ = try await cmux.run("x") }
        #expect(failure15?.code == "unavailable")
    }

    @Test("a command that writes much to both pipes is read whole")
    func runReadsLargeOutput() async throws {
        // More than a pipe holds (64 KiB) on each: reading one after the other would wait forever.
        let cli = try FakeCLI("i=0; while [ $i -lt 4000 ]; do echo 'a line of output that is fifty characters long ....'; echo 'an error line that is fifty characters long ......' >&2; i=$((i+1)); done")
        defer { cli.remove() }
        let cmux = Self.make()
        cmux.apply(Facts(access: .see, cli: cli.path))
        let output = try await cmux.run("dump")
        #expect(output.split(separator: "\n").count == 4000)
    }

    @Test("cancelling the task ends the command")
    func cancellingEndsTheCommand() async throws {
        let cli = try FakeCLI("echo started; exec sleep 600")
        defer { cli.remove() }
        let cmux = Self.make()
        cmux.apply(Facts(access: .see, cli: cli.path))
        let started = ContinuousClock.now
        let task = Task { @MainActor in try await cmux.run("wait") }
        task.cancel()
        switch await task.result {
        case .success(let output): Issue.record("the command ran to its end: \(output)")
        case .failure(let error): #expect(error is CancellationError)
        }
        #expect(ContinuousClock.now - started < .seconds(60))
    }

    // MARK: Values

    @Test("CmuxJSON reads and writes JSON, with literals, subscripts and accessors")
    func jsonValues() throws {
        let value: CmuxJSON = ["name": "one", "count": 3, "ratio": 0.5, "on": true, "none": nil, "list": [1, "two", [3]]]
        #expect(value["name"].stringValue == "one")
        #expect(value["count"].intValue == 3)
        #expect(value["count"].doubleValue == 3)
        #expect(value["ratio"].intValue == nil)
        #expect(value["on"].boolValue == true)
        #expect(value["none"].isNull)
        #expect(value["list"][1].stringValue == "two")
        #expect(value["list"][2][0].intValue == 3)
        #expect(value["list"][9].isNull)
        #expect(value["name"]["deeper"].isNull)
        #expect(value["list"].arrayValue?.count == 3)
        #expect(value.objectValue?.count == 6)
        #expect(value.jsonText == #"{"count":3,"list":[1,"two",[3]],"name":"one","none":null,"on":true,"ratio":0.5}"#)
        let again = CmuxJSON(json: Data(value.jsonText.utf8))
        #expect(again == value)
        // Not `== nil`: a CmuxJSON can be written `nil` too.
        if case .some(let parsedRefusal) = CmuxJSON(json: Data("ERROR: Access denied".utf8)) {
            Issue.record("a plain line parsed as \(parsedRefusal)")
        }
        // true and 1 stay apart.
        let mixed: CmuxJSON = [true, 1, "1", nil]
        let parsed = CmuxJSON(json: Data("[true,1,\"1\",null]".utf8))
        #expect(parsed == mixed)
    }

    @Test("the error code a command printed is found in JSON, on a line of its own, or as a known word")
    func codesInOutput() {
        #expect(RemoteLayerCmuxTransport.code(in: #"{"code":"not_found","message":"x"}"#) == "not_found")
        #expect(RemoteLayerCmuxTransport.code(in: "warning: slow\n{\"ok\":false,\"error\":{\"code\":\"person_only\"}}") == "person_only")
        #expect(RemoteLayerCmuxTransport.code(in: "ERROR: Access denied - only processes started inside cmux can connect") == "helper_access")
        #expect(RemoteLayerCmuxTransport.code(in: "cmux is unavailable") == "unavailable")
        #expect(RemoteLayerCmuxTransport.code(in: "no such workspace") == nil)
        #expect(RemoteLayerCmuxTransport.code(in: "") == nil)
    }
}
