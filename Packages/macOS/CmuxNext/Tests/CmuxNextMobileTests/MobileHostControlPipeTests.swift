import Foundation
import Testing
@testable import CmuxNextMobile

@Suite struct MobileHostControlPipeTests {
    /// A complete burst fits in the OS pipe, but exceeds the old 256-line stream.
    /// Wait for the writer to exit before consuming the burst.
    @Test(.timeLimit(.minutes(1))) func allThousandQueuedControlLinesArrive() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try Self.script(in: directory, body: """
        echo ready
        read start
        i=0
        while [ "$i" -lt 1000 ]; do
          echo "$i"
          i=$((i + 1))
        done
        """)
        let child = MobileHostProcess()
        try child.start(MobileHostTests.launch(executable: script), environment: [:], log: nil)
        defer { child.stop() }
        var lines = child.lines.makeAsyncIterator()
        #expect(await lines.next() == "ready")
        #expect(child.send(Data("start\n".utf8)))
        #expect(await child.waitForExit() == 0)
        var received: [String] = []
        while let line = await lines.next() { received.append(line) }
        #expect(received == (0..<1000).map(String.init))
    }

    /// `send` queues the line on the feed and returns: a hostd that is not reading (here for a second)
    /// never holds the caller, which is the supervisor on the main actor. The line still arrives whole.
    @Test(.timeLimit(.minutes(1))) func sendNeverWaitsForHostdToRead() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try Self.script(in: directory, body: """
        echo ready
        sleep 1
        head -c 1048577 | wc -c
        """)
        let child = MobileHostProcess()
        try child.start(MobileHostTests.launch(executable: script), environment: [:], log: nil)
        defer { child.stop() }
        var lines = child.lines.makeAsyncIterator()
        #expect(await lines.next() == "ready")
        let clock = ContinuousClock()
        let start = clock.now
        #expect(child.send(Data(repeating: 0x61, count: 1_024 * 1_024) + Data("\n".utf8)))
        #expect(clock.now - start < .milliseconds(250))
        #expect(await lines.next()?.trimmingCharacters(in: .whitespaces) == "1048577")
    }

    /// The first token is held while hostd asks for it again and sends a pairing
    /// request. The request must arrive without a second token lookup or a wait.
    @Test(.timeLimit(.minutes(1))) func startupTokenRequestDoesNotRaceOrHoldPairing() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try Self.script(in: directory, body: """
        echo '{"type":"need_token"}'
        echo '{"type":"unpaired","phone_device_id":"test-phone"}'
        while read line; do case "$line" in *'"type":"token"'*) break ;; esac; done
        echo '{"type":"online","device_id":"d","team_id":"personal-u"}'
        while read line; do :; done
        """)
        let gate = TokenGate()
        let supervisor = MobileHostSupervisor()
        await supervisor.start(.init(launch: MobileHostTests.launch(executable: script), accessToken: { _ in
            await gate.fetch()
        }, acpmux: { nil }, log: nil))
        var pairing = supervisor.pairing.makeAsyncIterator()
        #expect(await pairing.next() == .unpaired(phoneDeviceID: "test-phone"))
        await gate.waitForFetch()
        #expect(await gate.calls == 1)
        await gate.release()
        for await state in supervisor.states where state.phase == .online { break }
        await supervisor.stop()
    }

    /// A cold Mac: hostd asks for acpmux while the app is still starting it (seconds on a cold launch),
    /// then a phone asks to pair. The pairing request must reach the app while acpmux still starts: the
    /// answer to `need_acpmux` used to be awaited inside the line pump, so every later line (a pairing
    /// request, a browser tab, a token) waited for acpmux (T16, the cold Mac app).
    @Test(.timeLimit(.minutes(1))) func aColdAcpmuxStartDoesNotHoldLaterLines() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try Self.script(in: directory, body: """
        echo '{"type":"need_acpmux"}'
        echo '{"type":"unpaired","phone_device_id":"test-phone"}'
        while read line; do
          case "$line" in *'"acpmux"'*) echo '{"type":"online","device_id":"d","team_id":"personal-u"}' ;; esac
        done
        """)
        let gate = AcpmuxGate()
        let supervisor = MobileHostSupervisor()
        await supervisor.start(.init(launch: MobileHostTests.launch(executable: script), accessToken: { _ in "h.e.s" },
                                     acpmux: { await gate.endpoint() }, log: nil))
        var pairing = supervisor.pairing.makeAsyncIterator()
        // acpmux is still starting (the gate holds every answer): the phone's request arrives anyway.
        #expect(await pairing.next() == .unpaired(phoneDeviceID: "test-phone"))
        #expect(await gate.released == false)
        await gate.release()
        // Once acpmux is up, hostd gets its endpoint.
        for await state in supervisor.states where state.phase == .online { break }
        await supervisor.stop()
    }

    /// A cold Mac (T16): the app's daemon state is the first line a new hostd reads, so a phone's first channel
    /// already waits for the daemon; and an older read of that state that reaches the supervisor late never
    /// replaces a newer one (a stale `starting` after `ready` would hold every phone's channel).
    @Test(.timeLimit(.minutes(1))) func theDaemonsStateGoesFirstAndAnOlderReadNeverWins() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = try Self.script(in: directory, body: """
        read first
        case "$first" in
          *'"state":"starting"'*) echo '{"type":"unpaired","phone_device_id":"starting-first"}' ;;
          *) echo '{"type":"unpaired","phone_device_id":"something-else-first"}' ;;
        esac
        while read line; do
          case "$line" in
            *'"state":"restoring"'*) echo '{"type":"unpaired","phone_device_id":"restoring"}' ;;
            *'"state":"ready"'*) echo '{"type":"unpaired","phone_device_id":"ready"}' ;;
          esac
        done
        """)
        let supervisor = MobileHostSupervisor()
        await supervisor.setDaemonReadiness(.starting, serial: 2)
        // Read before the one above, arriving after it: ignored.
        await supervisor.setDaemonReadiness(.ready, serial: 1)
        await supervisor.start(.init(launch: MobileHostTests.launch(executable: script), accessToken: { _ in "h.e.s" },
                                     acpmux: { nil }, log: nil))
        var pairing = supervisor.pairing.makeAsyncIterator()
        #expect(await pairing.next() == .unpaired(phoneDeviceID: "starting-first"))
        await supervisor.setDaemonReadiness(.restoring(waitedMs: 5_000), serial: 3)
        #expect(await pairing.next() == .unpaired(phoneDeviceID: "restoring"))
        await supervisor.setDaemonReadiness(.starting, serial: 2)
        await supervisor.setDaemonReadiness(.ready, serial: 4)
        #expect(await pairing.next() == .unpaired(phoneDeviceID: "ready"))
        await supervisor.stop()
    }

    /// A hostd started before the app connected to its Chief owner hears where the owner listens once the app
    /// does (pair run V9, 2026-12-14: hostd kept a socket it had worked out and refused every Chief channel).
    /// A new hostd hears the app's latest word first; an older read never replaces a newer one.
    @Test(.timeLimit(.minutes(1))) func hostdHearsWhereTheChiefOwnerListensAfterItStarted() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // A control line's keys are sorted (`MobileHostLaunch.anyLine`): `socket` comes before `type`.
        let script = try Self.script(in: directory, body: """
        while read line; do
          case "$line" in
            *'"socket":null'*) echo '{"type":"unpaired","phone_device_id":"chief-not-connected"}' ;;
            *owner.sock*'"type":"chief"'*) echo '{"type":"unpaired","phone_device_id":"chief-at-owner"}' ;;
            *moved.sock*'"type":"chief"'*) echo '{"type":"unpaired","phone_device_id":"chief-moved"}' ;;
          esac
        done
        """)
        let supervisor = MobileHostSupervisor()
        // Before hostd starts: the app is not connected to the owner yet.
        await supervisor.setChiefSocket(nil, serial: 1)
        await supervisor.start(.init(launch: MobileHostTests.launch(executable: script), accessToken: { _ in "h.e.s" },
                                     acpmux: { nil }, log: nil))
        var pairing = supervisor.pairing.makeAsyncIterator()
        #expect(await pairing.next() == .unpaired(phoneDeviceID: "chief-not-connected"))
        // The owner connected after hostd started.
        await supervisor.setChiefSocket("/t/cmux-tui-501-7283c66c/owner.sock", serial: 3)
        #expect(await pairing.next() == .unpaired(phoneDeviceID: "chief-at-owner"))
        // Read before the one above, arriving after it: ignored. The same socket again: not sent twice.
        await supervisor.setChiefSocket(nil, serial: 2)
        await supervisor.setChiefSocket("/t/cmux-tui-501-7283c66c/owner.sock", serial: 4)
        await supervisor.setChiefSocket("/t/cmux-tui-501-7283c66c/moved.sock", serial: 5)
        #expect(await pairing.next() == .unpaired(phoneDeviceID: "chief-moved"))
        await supervisor.stop()
    }

    @Test func theChiefLineNamesTheSocketOrNull() throws {
        let known = try #require(JSONSerialization.jsonObject(with: MobileHostLaunch.chiefLine(socket: "/t/owner.sock")) as? [String: Any])
        #expect(known["type"] as? String == "chief")
        #expect(known["socket"] as? String == "/t/owner.sock")
        let pending = try #require(JSONSerialization.jsonObject(with: MobileHostLaunch.chiefLine(socket: nil)) as? [String: Any])
        #expect(pending["socket"] is NSNull)
    }

    private static func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-control-pipe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func script(in directory: URL, body: String) throws -> URL {
        let script = directory.appendingPathComponent("host")
        try ("#!/bin/sh\n" + body + "\n").write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }
}

/// The app's acpmux on a cold launch: every endpoint read waits until `release()` (acpmux up).
private actor AcpmuxGate {
    private(set) var released = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func endpoint() async -> (url: URL, token: String)? {
        if !released { await withCheckedContinuation { waiting.append($0) } }
        return (URL(string: "ws://127.0.0.1:4100/")!, "t")
    }

    func release() {
        released = true
        for continuation in waiting { continuation.resume() }
        waiting.removeAll()
    }
}

private actor TokenGate {
    private(set) var calls = 0
    private var waiting: [CheckedContinuation<String, Never>] = []
    private var started: CheckedContinuation<Void, Never>?

    func fetch() async -> String {
        calls += 1
        started?.resume()
        started = nil
        return await withCheckedContinuation { waiting.append($0) }
    }

    func waitForFetch() async {
        if calls > 0 { return }
        await withCheckedContinuation { started = $0 }
    }

    func release() {
        for continuation in waiting { continuation.resume(returning: "h.e.s") }
        waiting.removeAll()
    }
}
