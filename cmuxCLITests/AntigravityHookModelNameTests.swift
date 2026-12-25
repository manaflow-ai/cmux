import Darwin
import Foundation
import Testing

/// The Antigravity hook model observation (#69923): Antigravity keeps its
/// selected model in one global setting, so cmux persists the hook-observed
/// `modelName` on the session record and re-applies it as `--model` on restore.
/// These tests drive the real CLI hook paths against a mock socket server and
/// read the hook state the CLI leaves on disk.
@Suite("Antigravity hook model name")
struct AntigravityHookModelNameTests {
    @Test func firstSessionStartModelObservationIsPersisted() throws {
        let context = try makeHookContext(name: "antigravity-first-model")
        defer { context.cleanup() }
        let launchEnvironment = agentLaunchEnvironment(context: context)
        startAgentHookMockServerAccepting(context: context, connectionLimit: 64)

        // The very first SessionStart carries `modelName`, and at that point
        // no session record exists yet — the observation must still survive to
        // the store the accepted session-start upsert creates.
        let sessionStart = runAgentHook(
            context: context,
            subcommand: "session-start",
            standardInput: #"{"session_id":"\#(context.sessionId)","cwd":"\#(context.root.path)","hook_event_name":"SessionStart","modelName":"gemini-3-pro"}"#,
            extraEnvironment: launchEnvironment
        )
        #expect(sessionStart.timedOut == false, Comment(rawValue: sessionStart.stderr))
        #expect(sessionStart.status == 0, Comment(rawValue: sessionStart.stderr))

        #expect(
            try storedSessionRecord(context)["lastModelName"] as? String == "gemini-3-pro",
            "The first SessionStart observation must be saved with the created session record"
        )

        // A later hook that omits the model must keep the stored observation.
        let stop = runHookWithoutModel(context: context, extraEnvironment: launchEnvironment)
        #expect(stop.timedOut == false, Comment(rawValue: stop.stderr))
        #expect(stop.status == 0, Comment(rawValue: stop.stderr))
        #expect(
            try storedSessionRecord(context)["lastModelName"] as? String == "gemini-3-pro",
            "A model-less later hook must not drop the stored observation"
        )
    }

    @Test func hookPublishersCarryTheObservedModelIntoTheResumeBinding() throws {
        let context = try makeHookContext(name: "antigravity-binding-model")
        defer { context.cleanup() }
        let launchEnvironment = agentLaunchEnvironment(context: context)
        startAgentHookMockServerAccepting(context: context, connectionLimit: 64)

        // Session-start publishes the first observation into the binding.
        let sessionStart = runAgentHook(
            context: context,
            subcommand: "session-start",
            standardInput: #"""
            {"session_id":"\#(context.sessionId)","cwd":"\#(context.root.path)","hook_event_name":"SessionStart","modelName":"gemini-3-pro"}
            """#,
            extraEnvironment: launchEnvironment
        )
        #expect(sessionStart.timedOut == false, Comment(rawValue: sessionStart.stderr))
        #expect(sessionStart.status == 0, Comment(rawValue: sessionStart.stderr))
        let startBinding = try lastResumeBindingParams(context)
        #expect(
            startBinding["model_name"] as? String == "gemini-3-pro",
            "The session-start publisher must carry the observed model, saw \(startBinding)"
        )
        let startCommand = try #require(startBinding["command"] as? String)
        #expect(startCommand.contains("--model"), "The resume command must re-apply the model, saw \(startCommand)")
        #expect(startCommand.contains("gemini-3-pro"), "The resume command must re-apply the model, saw \(startCommand)")

        // Prompt-submit publishes the newest observation.
        let promptSubmit = runAgentHook(
            context: context,
            subcommand: "prompt-submit",
            standardInput: #"{"session_id":"\#(context.sessionId)","cwd":"\#(context.root.path)","hook_event_name":"PreInvocation","prompt":"continue","modelName":"gemini-3-flash"}"#,
            extraEnvironment: launchEnvironment
        )
        #expect(promptSubmit.timedOut == false, Comment(rawValue: promptSubmit.stderr))
        #expect(promptSubmit.status == 0, Comment(rawValue: promptSubmit.stderr))
        #expect(
            try lastResumeBindingParams(context)["model_name"] as? String == "gemini-3-flash",
            "The prompt-submit publisher must carry the newest observation"
        )

        // A stop that omits the model falls back to the stored observation.
        let stop = runHookWithoutModel(context: context, extraEnvironment: launchEnvironment)
        #expect(stop.timedOut == false, Comment(rawValue: stop.stderr))
        #expect(stop.status == 0, Comment(rawValue: stop.stderr))
        let stopBinding = try lastResumeBindingParams(context)
        #expect(
            stopBinding["model_name"] as? String == "gemini-3-flash",
            "A model-less stop must publish the session's stored observation, saw \(stopBinding)"
        )
    }

    // MARK: - Harness

    private struct ProcessRunResult {
        let status: Int32
        let stdout: String
        let stderr: String
        let timedOut: Bool
    }

    private final class MockSocketServerState: @unchecked Sendable {
        private let lock = NSLock()
        private var commands: [String] = []

        func append(_ command: String) {
            lock.lock()
            commands.append(command)
            lock.unlock()
        }

        func snapshot() -> [String] {
            lock.lock()
            let value = commands
            lock.unlock()
            return value
        }
    }

    private struct HookContext {
        let cliPath: String
        let socketPath: String
        let listenerFD: Int32
        let state: MockSocketServerState
        let root: URL
        let workspaceId: String
        let surfaceId: String
        let sessionId: String

        func cleanup() {
            Darwin.close(listenerFD)
            unlink(socketPath)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeHookContext(name: String) throws -> HookContext {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-\(name)-\(UUID().uuidString)", isDirectory: true)
        let socketPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-\(name.prefix(6))-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).sock")
            .path
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return HookContext(
            cliPath: try BundledCLITestSupport.bundledCLIPath(for: BundleProbe.self),
            socketPath: socketPath,
            listenerFD: try bindUnixSocket(at: socketPath),
            state: MockSocketServerState(),
            root: root,
            workspaceId: "77777777-7777-7777-7777-777777777777",
            surfaceId: "88888888-8888-8888-8888-888888888888",
            sessionId: "antigravity-model-session"
        )
    }

    private func storedSessionRecord(_ context: HookContext) throws -> [String: Any] {
        let stateURL = context.root.appendingPathComponent("antigravity-hook-sessions.json")
        let state = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? [String: Any]
        )
        let sessions = try #require(state["sessions"] as? [String: Any])
        return try #require(sessions[context.sessionId] as? [String: Any])
    }

    private func lastResumeBindingParams(_ context: HookContext) throws -> [String: Any] {
        let request = try #require(
            context.state.snapshot().compactMap(jsonObject).last {
                $0["method"] as? String == "surface.resume.set"
            },
            "The hook must publish a surface.resume.set binding"
        )
        return try #require(request["params"] as? [String: Any])
    }

    private func runHookWithoutModel(
        context: HookContext,
        extraEnvironment: [String: String]
    ) -> ProcessRunResult {
        runAgentHook(
            context: context,
            subcommand: "stop",
            standardInput: #"{"session_id":"\#(context.sessionId)","cwd":"\#(context.root.path)","hook_event_name":"Stop","fullyIdle":true}"#,
            extraEnvironment: extraEnvironment
        )
    }

    private func agentLaunchEnvironment(context: HookContext) -> [String: String] {
        [
            "CMUX_AGENT_LAUNCH_KIND": "antigravity",
            "CMUX_AGENT_LAUNCH_EXECUTABLE": "/usr/local/bin/agy",
            "CMUX_AGENT_LAUNCH_CWD": context.root.path,
            "CMUX_AGENT_LAUNCH_ARGV_B64": base64NULSeparated(["/usr/local/bin/agy"]),
        ]
    }

    private func runAgentHook(
        context: HookContext,
        subcommand: String,
        standardInput: String,
        extraEnvironment: [String: String] = [:]
    ) -> ProcessRunResult {
        var environment = [
            "HOME": context.root.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "PWD": context.root.path,
            "CMUX_SOCKET_PATH": context.socketPath,
            "CMUX_WORKSPACE_ID": context.workspaceId,
            "CMUX_SURFACE_ID": context.surfaceId,
            "CMUX_AGENT_HOOK_STATE_DIR": context.root.path,
            "CMUX_CLI_SENTRY_DISABLED": "1",
        ]
        environment.merge(extraEnvironment, uniquingKeysWith: { _, new in new })

        let result = CLIHookProcessRunner.run(
            executablePath: context.cliPath,
            arguments: ["hooks", "antigravity", subcommand],
            environment: environment,
            standardInput: standardInput,
            timeout: 5
        )
        return ProcessRunResult(
            status: result.status,
            stdout: result.stdout,
            stderr: result.stderr,
            timedOut: result.timedOut
        )
    }

    private func startAgentHookMockServerAccepting(
        context: HookContext,
        connectionLimit: Int
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            var accepted = 0
            while accepted < connectionLimit {
                var clientAddr = sockaddr_un()
                var clientAddrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                        Darwin.accept(context.listenerFD, sockaddrPtr, &clientAddrLen)
                    }
                }
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    return
                }
                accepted += 1

                serveAgentHookMockClient(context: context, clientFD: clientFD)
            }
        }
    }

    private func serveAgentHookMockClient(
        context: HookContext,
        clientFD: Int32
    ) {
        defer { Darwin.close(clientFD) }
        // A hook may exit before its response arrives. A closed client must
        // not terminate the host-free test runner.
        guard ignoreSIGPIPE(onAcceptedFixtureSocket: clientFD) else { return }
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(clientFD, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                return
            }
            if count == 0 { return }
            pending.append(buffer, count: count)
            while let newlineRange = pending.firstRange(of: Data([0x0A])) {
                let lineData = pending.subdata(in: 0..<newlineRange.lowerBound)
                pending.removeSubrange(0...newlineRange.lowerBound)
                guard let line = String(data: lineData, encoding: .utf8) else { continue }
                context.state.append(line)
                let response = agentHookMockResponse(line: line, context: context) + "\n"
                guard writeAllToFixtureSocket(response, fd: clientFD) else { return }
            }
        }
    }

    private func agentHookMockResponse(line: String, context: HookContext) -> String {
        guard let payload = jsonObject(line) else {
            return "OK"
        }
        guard let id = payload["id"] as? String, let method = payload["method"] as? String else {
            return malformedRequestResponse(id: payload["id"] as? String, raw: line)
        }
        switch method {
        case "surface.list":
            return v2Response(
                id: id,
                ok: true,
                result: ["surfaces": [["id": context.surfaceId, "ref": "surface:1", "focused": true]]]
            )
        case "feed.push":
            return v2Response(id: id, ok: true, result: [:])
        case "surface.resume.set":
            return v2Response(id: id, ok: true, result: ["resume_binding": [:]])
        case "surface.resume.clear":
            return v2Response(id: id, ok: true, result: ["cleared": true])
        default:
            return v2Response(id: id, ok: false, error: ["code": "unrecognized_method", "message": "unexpected method: \(method)"])
        }
    }

    private func bindUnixSocket(at path: String) throws -> Int32 {
        unlink(path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw posixError("socket")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLength = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(path.utf8)
        guard utf8.count < maxPathLength else {
            Darwin.close(fd)
            throw NSError(domain: "cmux.tests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "socket path is too long: \(path)",
            ])
        }
        _ = withUnsafeMutablePointer(to: &addr.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: maxPathLength) { buffer in
                for index in 0..<utf8.count {
                    buffer[index] = CChar(bitPattern: utf8[index])
                }
                buffer[utf8.count] = 0
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.bind(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw posixError("bind")
        }
        guard Darwin.listen(fd, 1) == 0 else {
            Darwin.close(fd)
            throw posixError("listen")
        }
        return fd
    }

    private func jsonObject(_ line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
    }

    private func base64NULSeparated(_ values: [String]) -> String {
        var data = Data()
        for value in values {
            data.append(contentsOf: value.utf8)
            data.append(0)
        }
        return data.base64EncodedString()
    }

    private func v2Response(
        id: String,
        ok: Bool,
        result: [String: Any]? = nil,
        error: [String: Any]? = nil
    ) -> String {
        var payload: [String: Any] = ["id": id, "ok": ok]
        if let result { payload["result"] = result }
        if let error { payload["error"] = error }
        let data = try? JSONSerialization.data(withJSONObject: payload, options: [])
        return String(data: data ?? Data("{}".utf8), encoding: .utf8) ?? "{}"
    }

    private func malformedRequestResponse(id: String? = nil, raw: String) -> String {
        v2Response(
            id: id ?? "unknown",
            ok: false,
            error: ["code": "malformed_request", "message": "invalid or non-JSON payload", "raw": raw]
        )
    }

    private func posixError(_ operation: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
            NSLocalizedDescriptionKey: "\(operation) failed with errno \(errno)",
        ])
    }

    private final class BundleProbe {}
}
