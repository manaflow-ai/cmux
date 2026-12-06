import CmuxEgress
import Foundation
import Network
import os

/// Where a Screen Sharing card connects and whether the machine answers there.
///
/// The person's machines already have names they set up: an SSH alias (`Host cmux-lawrence-2` with
/// `HostName cmuxs-macbook-pro-2`), a tailnet name, a Bonjour name. ``host(machine:address:)`` reads the
/// SSH alias through `ssh -G` (it only reads the config: no connection), so Open goes where the person's
/// own Screen Sharing connection goes; ``answers(_:)`` checks the Screen Sharing port with a short TCP
/// connect, never a login.
struct HomeScreenReach: Sendable {
    /// Screen Sharing's port.
    static let port: UInt16 = 5900
    /// How long a check waits for the machine.
    var timeout: Duration = .seconds(3)
    /// Runs `ssh -G NAME` and returns its output (tests pass a fake).
    var sshConfig: @Sendable (String) async -> String? = HomeScreenReach.readSSHConfig

    /// The host Screen Sharing opens for `machine`: `address` when the card gives one, else the SSH alias's
    /// `HostName`, else the name itself.
    func host(machine: String, address: String?) async -> String {
        if let address { return address }
        guard let config = await sshConfig(machine) else { return machine }
        for line in config.split(separator: "\n") where line.hasPrefix("hostname ") {
            let name = line.dropFirst("hostname ".count).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || ".-:".contains($0) }) { return name }
        }
        return machine
    }

    /// Whether `host` takes a TCP connection on the Screen Sharing port within ``timeout``.
    func answers(_ host: String) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: Self.port) else { return false }
        let connection = CmuxEgress.connection(host: NWEndpoint.Host(host), port: port, using: .tcp, site: "MessagesLabHome.HomeScreenReach")
        // Lock carve-out: the connection's state handler and the timeout race to resume one continuation once.
        let resumed = OSAllocatedUnfairLock(initialState: false)
        let timeout = self.timeout
        return await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            @Sendable func finish(_ ok: Bool) {
                guard resumed.withLock({ claimed in defer { claimed = true }; return !claimed }) else { return }
                connection.cancel()
                done.resume(returning: ok)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled: finish(false)
                case .waiting: finish(false)
                default: break
                }
            }
            connection.start(queue: .global(qos: .utility))
            // A bounded check deadline (the carve-out's intended delay), cancelled by the first answer.
            Task.detached {
                try? await Task.sleep(for: timeout)
                finish(false)
            }
        }
    }

    /// `ssh -G name`'s output, or nil when ssh is missing or refuses the name.
    @Sendable static func readSSHConfig(_ name: String) async -> String? {
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) }), !name.hasPrefix("-") else { return nil }
        return await Task.detached(priority: .utility) { () -> String? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = ["-G", "--", name]
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
        }.value
    }
}
