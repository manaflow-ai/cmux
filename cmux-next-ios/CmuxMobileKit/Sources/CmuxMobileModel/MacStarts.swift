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
        /// The Mac's helper refused it (`reason` as the Mac said: `not_paired`, `stale`, …), or the service
        /// did (`rate_limited`).
        case refused(String?)
        /// The Mac's helper is gone (asleep, off or signed out since the list said otherwise).
        case unavailable
        /// The service or network did not answer, after the automatic retries (``retryDelay(after:jitter:)``).
        case unreachable
        /// The Mac said it was starting cmux, but cmux did not come online in time.
        case timedOut

        /// Whether asking again can help, so the failure offers Start cmux. A start opens cmux on the Mac and
        /// counts against its rate limit, so asking again is the person's choice, never automatic; a refusal
        /// that a new request gets too (not paired, cmux missing) or a Mac whose helper is gone offers nothing.
        public var canStartAgain: Bool {
            switch self {
            case .refused(let reason): reason == "rate_limited"
            case .unavailable: false
            case .unreachable, .timedOut: true
            }
        }
    }

    /// How long a start waits for the Mac to come online before it says it did not start.
    public static let patience: Duration = .seconds(90)

    /// The wait before automatic retry `attempt` (1, 2) of a request that did not get through (``Failure/unreachable``:
    /// no answer from the service, so the Mac started nothing), about 1 s then 3 s, scaled by `jitter` (0.5 to 1.5);
    /// nil once the retries are spent, when the start says it did not get through.
    public static func retryDelay(after attempt: Int, jitter: Double) -> Duration? {
        let base: [Double] = [1, 3]
        guard attempt >= 1, attempt <= base.count else { return nil }
        return .milliseconds(Int((base[attempt - 1] * min(max(jitter, 0.5), 1.5) * 1000).rounded()))
    }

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
    /// is no longer starting: its start is done. A helper that connected again ends a failure that said it was
    /// gone, so Start cmux shows again.
    public mutating func listed(_ macID: String, standby inStandby: Bool, online: Bool) {
        if inStandby, standby.insert(macID).inserted, starts[macID] == .failed(.unavailable) { starts[macID] = nil }
        if !inStandby { standby.remove(macID) }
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

    /// Whether start `id` is still the one `macID` waits on (a later tap or an answer has not replaced it).
    public func isCurrent(_ macID: String, start id: UInt64) -> Bool {
        starts[macID] == .starting(id: id)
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
    /// The button: Start cmux, or nil while it is starting and when asking again cannot help
    /// (``MacStarts/Failure/canStartAgain``).
    public let action: String?

    public init?(macName: String, phase: MacStarts.Phase) {
        switch phase {
        case .unavailable:
            return nil
        case .available:
            title = String(localized: "cmux isn't open on \(macName)", bundle: .module)
            message = String(localized: "Start it from here. It opens in the background on your Mac.", bundle: .module)
            action = String(localized: "Start cmux", bundle: .module)
        case .starting:
            title = String(localized: "Starting cmux on \(macName)…", bundle: .module)
            message = String(localized: "This can take a few seconds.", bundle: .module)
            action = nil
        case .failed(let failure):
            title = String(localized: "cmux didn't start on \(macName)", bundle: .module)
            message = switch failure {
            case .refused(let reason) where reason == "not_paired":
                String(localized: "\(macName) doesn't allow this phone to start cmux. Open cmux on the Mac and pair again.", bundle: .module)
            case .refused(let reason) where reason == "app_missing":
                String(localized: "cmux isn't installed where it was on \(macName).", bundle: .module)
            case .refused(let reason) where reason == "launch_failed":
                String(localized: "\(macName) couldn't open cmux. Open it on the Mac.", bundle: .module)
            case .refused(let reason) where reason == "rate_limited":
                String(localized: "\(macName) was asked to start cmux too often. Wait a minute before you start it again.", bundle: .module)
            case .refused:
                String(localized: "\(macName) refused the request. Open cmux on the Mac.", bundle: .module)
            case .unavailable:
                String(localized: "\(macName) can't be reached. It may be asleep or off.", bundle: .module)
            case .unreachable:
                String(localized: "The request didn't get through. Check your connection.", bundle: .module)
            case .timedOut:
                String(localized: "It may still be starting. If it doesn't open, open cmux on the Mac.", bundle: .module)
            }
            action = failure.canStartAgain ? String(localized: "Start cmux", bundle: .module) : nil
        }
    }
}
