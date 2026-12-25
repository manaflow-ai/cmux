import CmuxNextControl
import CmuxNextSettings
import Darwin
import Foundation
import CmuxNextCompat

/// Records every request and answers with a fixed outcome.
final class RecordingExecutor: ControlActionExecutor {
    let requests = Mutex<[ControlActionRequest]>([])
    let outcome: ControlActionOutcome

    init(outcome: ControlActionOutcome = .ran) {
        self.outcome = outcome
    }

    @MainActor func performAction(_ request: ControlActionRequest) -> ControlActionOutcome {
        requests.withLock { $0.append(request) }
        return outcome
    }

    var last: ControlActionRequest? { requests.withLock { $0.last } }
}

/// A blocking line client, like the `cmux` CLI's socket client.
final class LineClient {
    let descriptor: Int32

    init(path: String) throws {
        // `descriptor` is set only once the connect works: a throw after every
        // stored property is set still runs `deinit`, whose close would hit
        // whatever descriptor reused the number (another test's listener).
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        // A server that closes first (isolation, limits tests) must not end
        // the test process with SIGPIPE on the next write.
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            close(descriptor)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        self.descriptor = descriptor
        var noSigPipe: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // No receive timeout: a read waits for its line or for EOF. The old
        // 5 s SO_RCVTIMEO was shorter than the 30 s `.loadTolerant` router
        // deadline, so in the full parallel run an `action.run` queued behind
        // a busy main actor (held past 6 s there) answered after the client
        // had given up, and the test read "" (ControlSocketServerTests
        // .servesV1AndV2Lines). A server that never answers is a hang that
        // scripts/cmux-next/swift-test-with-hang-sampler.sh names and samples.
    }

    deinit { close(descriptor) }

    /// Sends one line and reads one response line ("" on EOF).
    func send(_ line: String) -> String {
        let data = Array((line + "\n").utf8)
        _ = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        return readLine()
    }

    func readLine() -> String {
        var result: [UInt8] = []
        var byte: UInt8 = 0
        while true {
            let count = read(descriptor, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count == 1, byte != 0x0A else { break }
            result.append(byte)
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// Sends a v2 request and decodes the response object.
    func call(_ method: String, _ params: JSONValue = [:]) throws -> JSONValue {
        let request: JSONValue = ["id": "t1", "method": .string(method), "params": params]
        return try JSONValue.parse(Data(send(request.compactText).utf8))
    }
}

func temporarySocketPath() -> String {
    "/tmp/cnc-\(UUID().uuidString.prefix(8).lowercased()).sock"
}

func testIdentity() -> ControlIdentity {
    ControlIdentity(version: "1.0", build: "1", bundleID: "com.cmuxterm.app.debug.test", tag: "test", processID: getpid())
}

/// A small catalog for router tests.
func sampleCatalog(contextMask: UInt32 = 0) -> ControlCatalog {
    let color = ControlArgumentInfo(
        name: "color", title: "Color", kind: .enumeration, isRequired: false,
        choices: ["grey", "green"].map { ControlArgumentInfo.Choice(value: $0, title: $0.capitalized) }
    )
    return ControlCatalog(
        actions: [
            ControlActionInfo(
                id: "tabGroup.create", title: "New Tab Group", category: "tab", categoryTitle: "Tabs",
                cliName: "tab-group create", symbol: "plus", keywords: [], shortcut: nil, shortcutConfig: nil,
                arguments: [ControlArgumentInfo(name: "name", title: "Name", kind: .string, isRequired: false), color],
                targets: ["tab"], requiresMask: 0, requires: [], isBound: true, isDebugOnly: false, mainMenu: nil
            ),
            ControlActionInfo(
                id: "selectWorkspaceByNumber", title: "Select Workspace", category: "workspace", categoryTitle: "Workspace",
                cliName: "workspace select-number", symbol: "number", keywords: [], shortcut: "⌘1…9", shortcutConfig: "cmd+1",
                arguments: [ControlArgumentInfo(name: "index", title: "Number", kind: .int, isRequired: true, range: 1...9)],
                targets: [], requiresMask: 0, requires: [], isBound: true, isDebugOnly: false, mainMenu: nil
            ),
            ControlActionInfo(
                id: "workspaceGroup.collapse", title: "Collapse Group", category: "workspace", categoryTitle: "Workspace",
                cliName: "workspace-group collapse", symbol: "chevron.right", keywords: [], shortcut: nil, shortcutConfig: nil,
                arguments: [], targets: ["workspace-group"], requiresMask: 0, requires: [], isBound: true, isDebugOnly: false, mainMenu: nil
            ),
            ControlActionInfo(
                id: "browserReload", title: "Reload Page", category: "browser", categoryTitle: "Browser",
                cliName: "browser reload", symbol: "arrow.clockwise", keywords: [], shortcut: "⌘R", shortcutConfig: "cmd+r",
                arguments: [], targets: [], requiresMask: 2, requires: ["browserFocused"], isBound: true, isDebugOnly: false, mainMenu: nil
            ),
        ],
        contextMask: contextMask,
        aliases: ["tab.group.new": "tabGroup.create"],
        targetKinds: ["tab", "tab-group", "pane", "column", "screen", "workspace", "workspace-group", "window"],
        debugActionsAvailable: true
    )
}

extension ControlRouter.Configuration {
    /// For router tests that do not test a deadline. The full package run
    /// shares the main actor with thousands of tests, so a queued
    /// `action.run` can wait seconds before it starts; the production 2 s
    /// deadline would then answer `timeout` and the test would check the
    /// wrong thing. Deadline tests set their own short deadlines. An action
    /// that starts a terminal (splitRight, agent.openSessionWorkspace) runs
    /// under the terminal start deadline instead (6 s), which a loaded run
    /// also passed before the action started, so it is lifted too.
    ///
    /// Every limit, a method's own too (`browser.open_split`'s 20 s), counts only the time in which
    /// the main thread was free (``MainThreadQueue``): hundreds of tests wait for one main thread, and
    /// that wait grows with every new test. A method that never answers still times out, by name, and so
    /// does one that holds the main thread itself for too long.
    static let loadTolerant: ControlRouter.Configuration = {
        var configuration = ControlRouter.Configuration(requestDeadline: .seconds(30), terminalStartDeadline: .seconds(30))
        if getenv("CMUX_PROBE_NOFIX") == nil { configuration.uncountedMainThreadTime = MainThreadQueue.time }
        return configuration
    }()
}

/// The time the test process's main thread was busy with other work, as a caller off the main thread
/// sees it: from asking for a turn on the main actor until it comes.
enum MainThreadQueue {
    /// Counts from its first use to the process's end. The credit has no useful bound here: a main thread
    /// that never comes free is a hang, which the hang sampler names (scripts/cmux-next/swift-test-with-hang-sampler.sh).
    static let time: MainThreadEngineStart = {
        let time = MainThreadEngineStart(credit: .seconds(24 * 3600), exceptOwnWork: true)
        Task.detached(priority: .high) {
            while true {
                await time.counting { await MainActor.run {} }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        return time
    }()
}
