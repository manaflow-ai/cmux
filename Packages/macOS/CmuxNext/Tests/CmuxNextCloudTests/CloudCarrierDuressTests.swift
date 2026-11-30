@testable import CmuxNextCloud
import Darwin
import Foundation
import Testing

/// Duress number for carrier-per-machine-growth (Leo, 2026-11-29 10:18Z: these things "need to be fixed top to
/// bottom in the cmux app"): Leo's NIGHTLY on cosmic-gray ran 417 `cmux-tui carrier` processes for 209 Cloud
/// machines. This opens one Cloud session's supervisor for each of 200 machines through the app's own path
/// (``CloudCarrierDial/Connector/startSupervisor(socket:)``), with a stand-in `cmux-tui` that records its pid,
/// then counts the stand-ins still alive and the spawn time. Before: one `carrier supervise` per machine (no hub,
/// `CMUX_CARRIER_SUPERVISE_HUB=0`). After: the one `carrier supervise-hub`. The `DURESS` lines are the numbers.
@Suite(.serialized) struct CloudCarrierDuressTests {
    static let machines = 200

    @Test func twoHundredMachinesRunOneSupervisorProcessOnTheHub() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        let hub = CloudCarrierHub(cli: rig.cli, arguments: [])
        let (supervisors, ms, cpu) = try rig.open(hub: hub)
        let live = try await rig.settledLive(expect: 1)
        let childFDs = rig.livePIDs().map(Rig.openFiles).reduce(0, +)
        print("DURESS carrier hub machines=\(Self.machines) processes=\(live) spawn_ms=\(ms) cpu_ms=\(cpu) child_fds=\(childFDs) app_fds=\(Rig.ownFDs())")
        #expect(live == 1, "one supervise-hub for every machine, not one process per machine")
        for supervisor in supervisors { supervisor.closeInput() }
        if let pid = hub.processID { kill(pid, SIGTERM) }
    }

    @Test func twoHundredMachinesWithoutTheHubRunOneProcessEach() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        let (supervisors, ms, cpu) = try rig.open(hub: nil)
        let live = try await rig.settledLive(expect: Self.machines)
        let childFDs = rig.livePIDs().map(Rig.openFiles).reduce(0, +)
        print("DURESS carrier per-machine machines=\(Self.machines) processes=\(live) spawn_ms=\(ms) cpu_ms=\(cpu) child_fds=\(childFDs) app_fds=\(Rig.ownFDs())")
        #expect(live == Self.machines, "the old path: one carrier supervise per machine")
        for supervisor in supervisors { supervisor.closeInput() }
        _ = try await rig.settledLive(expect: 0)
    }

    /// A folder holding the stand-in `cmux-tui` (it writes its pid there and reads its stdin until it closes).
    struct Rig {
        let folder: URL
        let cli: URL

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("ccdur-\(UUID().uuidString.prefix(8))")
            let pids = folder.appendingPathComponent("pids")
            try FileManager.default.createDirectory(at: pids, withIntermediateDirectories: true)
            cli = folder.appendingPathComponent("cmux-tui")
            try "#!/bin/sh\necho $$ > '\(pids.path)/'$$\nexec cat >/dev/null\n".write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        }

        /// Opens a supervisor per machine; the wall time and this process's CPU time it took, in ms.
        func open(hub: CloudCarrierHub?) throws -> ([any CloudCarrierSupervisor], Int, Int) {
            let cpu0 = Self.cpuMs(), start = ContinuousClock.now
            var supervisors: [any CloudCarrierSupervisor] = []
            for index in 0..<CloudCarrierDuressTests.machines {
                let machine = String(format: "vm_duress%05d", index)
                let dial = try #require(CloudCarrierDial(machine: machine, service: .mux))
                let connector = CloudCarrierDial.Connector(cli: cli, dial: dial, hub: hub) { [:] }
                supervisors.append(try connector.startSupervisor(socket: folder.appendingPathComponent("\(index).sock").path))
            }
            let elapsed = ContinuousClock.now - start
            return (supervisors, Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000), Self.cpuMs() - cpu0)
        }

        /// The pids of the stand-ins alive now.
        func livePIDs() -> [Int32] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("pids").path)) ?? []
            return names.compactMap(Int32.init).filter { kill($0, 0) == 0 }
        }

        /// The open files and sockets of `pid` as `lsof -p` lists them (its header line left out).
        static func openFiles(_ pid: Int32) -> Int {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            process.arguments = ["-n", "-P", "-p", String(pid)]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return -1 }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return max(0, String(decoding: data, as: UTF8.self).split(separator: "\n").count - 1)
        }

        /// This process's open descriptors (the app side: a pipe trio per child it spawned).
        static func ownFDs() -> Int {
            ((try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []).count
        }

        /// The stand-ins alive once the count reached `expect` (or after 10 s).
        func settledLive(expect: Int) async throws -> Int {
            var live = -1
            for _ in 0..<100 {
                live = livePIDs().count
                if live == expect { return live }
                try await Task.sleep(for: .milliseconds(100))
            }
            return live
        }

        func remove() { try? FileManager.default.removeItem(at: folder) }

        static func cpuMs() -> Int {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return (Int(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000) + Int(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
        }
    }
}
