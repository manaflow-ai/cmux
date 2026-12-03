@testable import CmuxNextCloud
import Foundation
import Testing

/// ``CloudCarrierHub``: every ``CloudCarrierServe``'s supervisor is a session in one `carrier supervise-hub`
/// process (cmux-tui `carrier/supervise_hub.rs`, whose sessions and their tests are Rust's:
/// `carrier/supervise_hub_tests.rs`). A shell stand-in speaks the hub's lines: each connect to a session resumes
/// with that session's socket, and a close ends the session.
@Suite struct CloudCarrierHubTests {
    private static let script = #"""
    #!/bin/sh
    d=$(dirname "$0")
    echo "$*" >> "$d/launches"
    while IFS= read -r l; do
      printf '%s\n' "$l" >> "$d/stdin"
      case "$l" in
        *'"open"'*)
          s=$(printf '%s' "$l" | sed 's/.*"open":\([0-9]*\).*/\1/')
          printf '%s' "$l" | sed 's/.*"socket":"\([^"]*\)".*/\1/' | sed 's#\\/#/#g' > "$d/socket-$s" ;;
        *'"to"'*'connect'*|*'connect'*'"to"'*)
          s=$(printf '%s' "$l" | sed 's/.*"to":\([0-9]*\).*/\1/')
          c=$(printf '%s' "$l" | sed 's/.*connect\\":\([0-9]*\).*/\1/')
          printf '{"from":%s,"line":"{\\"resume\\":[%s],\\"socket\\":\\"%s\\"}"}\n' "$s" "$c" "$(cat "$d/socket-$s")" >&2 ;;
        *'"close"'*)
          s=$(printf '%s' "$l" | sed 's/.*"close":\([0-9]*\).*/\1/')
          printf '{"exited":%s,"code":0}\n' "$s" >&2 ;;
      esac
    done
    echo ended >> "$d/launches"
    """#

    private static func standIn() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cch-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cli = folder.appendingPathComponent("cmux-tui")
        try script.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        return cli
    }

    private static func launches(_ cli: URL) -> [String] {
        let text = (try? String(contentsOf: cli.deletingLastPathComponent().appendingPathComponent("launches"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    private static func serve(_ hub: CloudCarrierHub, _ cli: URL, machine: String, socket: String) throws -> CloudCarrierServe {
        let dial = try #require(CloudCarrierDial(machine: machine, service: .mux))
        let connector = CloudCarrierDial.Connector(cli: cli, dial: dial, hub: hub) { ["CMUX_CLOUD_ACCESS_TOKEN": "t"] }
        return CloudCarrierServe(connector: connector, socket: socket)
    }

    @Test func manyServesShareOneHubProcessAndEachGetsItsOwnSocket() async throws {
        let cli = try Self.standIn()
        let hub = CloudCarrierHub(cli: cli)
        defer { try? FileManager.default.removeItem(at: cli.deletingLastPathComponent()) }
        let count = 12
        let serves = try (0..<count).map { try Self.serve(hub, cli, machine: "vm_hub\($0)", socket: "/tmp/cmux-hub-\($0).sock") }
        for (n, serve) in serves.enumerated() {
            #expect(try await serve.socketPath() == "/tmp/cmux-hub-\(n).sock", "serve \(n) got another session's socket")
        }
        #expect(Self.launches(cli) == ["carrier supervise-hub"], "one hub process for every serve")
        for serve in serves { await serve.stop() }
        // The last session's end closes the hub's stdin: an app with no link runs no hub.
        let deadline = ContinuousClock.now + .seconds(5)
        while Self.launches(cli).last != "ended", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(Self.launches(cli) == ["carrier supervise-hub", "ended"])
        #expect(hub.processID == nil)
    }

    @Test func aServeAfterTheHubWentIdleStartsANewHub() async throws {
        let cli = try Self.standIn()
        let hub = CloudCarrierHub(cli: cli)
        defer { try? FileManager.default.removeItem(at: cli.deletingLastPathComponent()) }
        let first = try Self.serve(hub, cli, machine: "vm_hubfirst", socket: "/tmp/cmux-hub-first.sock")
        #expect(try await first.socketPath() == "/tmp/cmux-hub-first.sock")
        await first.stop()
        let deadline = ContinuousClock.now + .seconds(5)
        while Self.launches(cli).last != "ended", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let second = try Self.serve(hub, cli, machine: "vm_hubsecond", socket: "/tmp/cmux-hub-second.sock")
        #expect(try await second.socketPath() == "/tmp/cmux-hub-second.sock")
        #expect(Self.launches(cli).filter { $0 == "carrier supervise-hub" }.count == 2)
        await second.stop()
    }
}
