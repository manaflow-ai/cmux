#if os(iOS)
import CmuxEgress
import Darwin
import Foundation
import Network
import UIKit

/// PROTOTYPE (T14, setup's permissions page behind `devswitch.onboarding.permissions`): shows iOS's Local Network
/// alert on purpose, from a switch, instead of the moment the Rust link first dials a Mac's LAN address.
///
/// iOS has no API to ask for local network access or to read the answer (TN3179, "Understanding local network
/// privacy"): the alert shows the first time the app sends to a local address. So this sends one UDP datagram
/// to port 9 (discard) of an address on the phone's own Wi-Fi subnet (the first host that is not the phone,
/// usually the router), and reads the answer from the connection: `.ready` means allowed; still waiting on
/// `PolicyDenied` (or a path unsatisfied for `localNetworkDenied`) when the time is up means not allowed, or not
/// answered yet. No Bonjour browse: that needs NSBonjourServices in Info.plist, which the app does not declare.
/// The last outcome is kept in `UserDefaults`, since iOS never says it again. Kept to this file: nothing else in
/// the app calls it, and dropping the prototype removes it whole.
public enum LocalNetworkPrompt {
    public enum Outcome: String, Sendable {
        /// The datagram's connection became ready: iOS allows the local network.
        case allowed
        /// Still blocked by policy when the wait ended: the person said no (or has not answered yet).
        case notAllowed
        /// No private IPv4 Wi-Fi address to send to (no Wi-Fi, or a network with no room for another host).
        case unavailable

        public var answer: PermissionAnswer {
            switch self {
            case .allowed: .on
            case .notAllowed: .off
            case .unavailable: .unavailable
            }
        }
    }

    /// The last outcome, kept because iOS never reports it again.
    public static let outcomeKey = "cmuxMobile.onboarding.localNetworkPrompt"

    /// The last outcome on this iPhone; nil (not asked) reads as ``PermissionAnswer/notAsked``.
    public static func lastOutcome(defaults: UserDefaults = .standard) -> LastOutcome {
        LastOutcome(outcome: defaults.string(forKey: outcomeKey).flatMap(Outcome.init(rawValue:)))
    }

    public struct LastOutcome: Sendable {
        public let outcome: Outcome?
        public var answer: PermissionAnswer { outcome?.answer ?? .notAsked }
    }

    /// Sends the probe and waits for iOS's answer, at most `wait` (the alert stays up until the person answers).
    public static func ask(defaults: UserDefaults = .standard, wait: Duration = .seconds(30)) async -> Outcome {
        guard let target = probeTarget() else { return .unavailable }
        let probe = Probe(host: target)
        // iOS's alert makes the app inactive; back to active, the person answered: a denial need not wait out
        // the whole bound.
        let observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in probe.answered() }
        defer { NotificationCenter.default.removeObserver(observer) }
        let outcome = await probe.run(wait: wait)
        defaults.set(outcome.rawValue, forKey: outcomeKey)
        return outcome
    }

    /// The probe's address: from the Wi-Fi interface (`en0`)'s IPv4 address and netmask.
    static func probeTarget() -> IPv4Address? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let item = entry.pointee
            guard String(cString: item.ifa_name) == "en0", let address = item.ifa_addr, let mask = item.ifa_netmask,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let host = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            guard let target = probeHost(address: host, netmask: netmask) else { continue }
            let bytes = withUnsafeBytes(of: target.bigEndian) { Data($0) }
            return IPv4Address(bytes)
        }
        return nil
    }

    /// The address to probe on `address`'s subnet (host byte order): the subnet's first host, or its second when
    /// that is the phone. Nil when `address` is not a private-LAN address (10/8, 172.16/12, 192.168/16) or the
    /// subnet has no other host.
    nonisolated static func probeHost(address: UInt32, netmask: UInt32) -> UInt32? {
        let isPrivate = address >> 24 == 10 || address >> 20 == 0xAC1 || address >> 16 == 0xC0A8
        guard isPrivate, netmask != 0, ~netmask >= 3 else { return nil }  // a /31 or /32 has no other host
        let network = address & netmask
        let broadcast = network | ~netmask
        for candidate in [network &+ 1, network &+ 2] where candidate != address && candidate < broadcast {
            return candidate
        }
        return nil
    }

    /// One datagram's connection and its answer, resumed once.
    private final class Probe: @unchecked Sendable {
        private let connection: NWConnection
        private let queue = DispatchQueue(label: "dev.cmux.mobile.local-network-prompt")
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome, Never>?
        /// The connection said policy denied (the alert is up, or the person said no).
        private var denied = false

        init(host: IPv4Address) {
            // Through the egress gate (docs/privacy.md): an IPv4 literal on the phone's own subnet passes it.
            connection = CmuxEgress.connection(host: .ipv4(host), port: 9, using: .udp, site: "onboarding.localNetworkPrompt")
        }

        func run(wait: Duration) async -> Outcome {
            await withCheckedContinuation { continuation in
                lock.withLock { self.continuation = continuation }
                connection.stateUpdateHandler = { [self] state in
                    switch state {
                    case .ready:
                        // UDP can be ready before iOS has answered: the datagram's own send says.
                        send()
                    case .waiting(let error):
                        if Self.isPolicyDenied(error) { lock.withLock { denied = true } }
                    case .failed:
                        finish(lock.withLock { denied } ? .notAllowed : .unavailable)
                    default: break
                    }
                }
                connection.pathUpdateHandler = { [self] path in
                    if path.unsatisfiedReason == .localNetworkDenied { lock.withLock { denied = true } }
                }
                connection.start(queue: queue)
                // The answer may never come (the alert stays up): a bounded wait, then whatever was seen.
                let seconds = Double(wait.components.seconds) + Double(wait.components.attoseconds) / 1e18
                queue.asyncAfter(deadline: .now() + seconds) { [self] in
                    finish(.notAllowed)
                }
            }
        }

        /// The app is active again after iOS's alert: an Allow lets the next send through within a second; still
        /// refused two seconds on, the answer was Don't Allow.
        func answered() {
            queue.asyncAfter(deadline: .now() + 2) { [self] in
                if lock.withLock({ denied }) { finish(.notAllowed) }
            }
        }

        /// One datagram. Sent: allowed. Refused (policy, or no route while the alert is up): again in a second,
        /// until the wait ends, so an Allow tapped later still reads as allowed.
        private func send() {
            connection.send(content: Data([0]), completion: .contentProcessed { [self] error in
                guard let error else { return finish(.allowed) }
                if Self.isPolicyDenied(error) || error == .posix(.EHOSTUNREACH) || error == .posix(.ENETUNREACH) {
                    lock.withLock { denied = true }
                }
                queue.asyncAfter(deadline: .now() + 1) { [self] in
                    if lock.withLock({ continuation != nil }) { send() }
                }
            })
        }

        private func finish(_ outcome: Outcome) {
            let continuation: CheckedContinuation<Outcome, Never>? = lock.withLock {
                defer { self.continuation = nil }
                return self.continuation
            }
            guard let continuation else { return }
            // The handlers hold this probe: dropped with the connection, so neither outlives the answer.
            connection.stateUpdateHandler = nil
            connection.pathUpdateHandler = nil
            connection.cancel()
            continuation.resume(returning: outcome)
        }

        /// `kDNSServiceErr_PolicyDenied` (-65570): local network privacy blocked the connection.
        private static func isPolicyDenied(_ error: NWError) -> Bool {
            if case .dns(let code) = error { return code == -65570 }
            return false
        }
    }
}
#endif
