import Foundation

/// Starting cmux on a Mac from this phone (PROTOCOL.md and SECURITY.md "Starting cmux from a phone"):
/// which offline Macs can be started (their standby helper is connected, `standby: true` in the Mac
/// lists and presence) and where each start this phone asked for stands. The Mac decides every start;
/// this only says what the phone shows.
public struct MacStarts: Equatable, Sendable {
    /// What the offline empty state shows for one Mac.
    public enum Phase: Equatable, Sendable {
        /// The Mac cannot be started from here (its setting is off, or it is asleep or off).
        case unavailable
        /// The Mac's helper is connected: Start cmux.
        case available
        /// This phone asked; the Mac is opening cmux (or was asked and has not come online yet).
        case starting
        /// The last start did not bring cmux up.
        case failed(Failure)
    }

    /// Why a start did not bring cmux up.
    public enum Failure: Equatable, Sendable {
        /// The Mac's helper refused it (`reason` as the Mac said: `not_paired`, `stale`, …).
        case refused(String?)
        /// The Mac's helper is gone (asleep, off or signed out since the list said otherwise).
        case unavailable
        /// The service or network did not answer.
        case unreachable
        /// The Mac said it was starting cmux, but cmux did not come online in time.
        case timedOut
    }

    /// How long a start waits for the Mac to come online before it says it did not start.
    public static let patience: Duration = .seconds(90)

    private var standby: Set<String> = []
    private var starts: [String: Start] = [:]

    private enum Start: Equatable, Sendable {
        case starting(id: UInt64)
        case failed(Failure)
    }

    private var nextID: UInt64 = 0

    public init() {}

    /// What the empty state shows for `macID`.
    public func phase(_ macID: String) -> Phase {
        switch starts[macID] {
        case .starting?: return .starting
        case .failed(let failure)?: return .failed(failure)
        case nil: return standby.contains(macID) ? .available : .unavailable
        }
    }

    /// A Mac list or presence frame said whether each Mac's helper is connected. A Mac that came online
    /// is no longer starting: its start is done.
    public mutating func listed(_ macID: String, standby inStandby: Bool, online: Bool) {
        if inStandby { standby.insert(macID) } else { standby.remove(macID) }
        if online { starts[macID] = nil }
    }

    /// This phone asks `macID` to start cmux; returns the start's id (a later answer for an older start
    /// changes nothing).
    public mutating func begin(_ macID: String) -> UInt64 {
        nextID &+= 1
        starts[macID] = .starting(id: nextID)
        return nextID
    }

    /// The Mac's answer to start `id`: `starting`, `running` and `sent` keep it starting until the Mac
    /// comes online (or ``patience`` passes); anything else ends it.
    public mutating func answered(_ macID: String, start id: UInt64, failure: Failure?) {
        guard starts[macID] == .starting(id: id), let failure else { return }
        starts[macID] = .failed(failure)
        if failure == .unavailable { standby.remove(macID) }
    }

    /// ``patience`` passed for start `id` and the Mac is still not online.
    public mutating func timedOut(_ macID: String, start id: UInt64) {
        guard starts[macID] == .starting(id: id) else { return }
        starts[macID] = .failed(.timedOut)
    }

    /// The Mac's account removed it, or the team changed: nothing about it stays.
    public mutating func forget(_ macID: String) {
        standby.remove(macID)
        starts[macID] = nil
    }
}

/// The words for starting cmux on an offline Mac, on top of ``MacOfflineCopy``.
public struct MacStartCopy: Equatable, Sendable {
    public let title: String
    public let message: String?
    /// The button: nil while it is starting.
    public let action: String?

    public init?(macName: String, phase: MacStarts.Phase) {
        switch phase {
        case .unavailable:
            return nil
        case .available:
            title = String(localized: "cmux isn't open on \(macName)")
            message = String(localized: "Start it from here. It opens in the background on your Mac.")
            action = String(localized: "Start cmux")
        case .starting:
            title = String(localized: "Starting cmux on \(macName)…")
            message = String(localized: "This can take a few seconds.")
            action = nil
        case .failed(let failure):
            title = String(localized: "cmux didn't start on \(macName)")
            message = switch failure {
            case .refused(let reason) where reason == "not_paired":
                String(localized: "\(macName) doesn't allow this phone to start cmux. Open cmux on the Mac and pair again.")
            case .refused(let reason) where reason == "app_missing":
                String(localized: "cmux isn't installed where it was on \(macName).")
            case .refused:
                String(localized: "\(macName) refused the request. Open cmux on the Mac.")
            case .unavailable:
                String(localized: "\(macName) can't be reached. It may be asleep or off.")
            case .unreachable:
                String(localized: "Check your connection and try again.")
            case .timedOut:
                String(localized: "It may still be starting. Try again, or open cmux on the Mac.")
            }
            action = String(localized: "Try Again")
        }
    }
}
