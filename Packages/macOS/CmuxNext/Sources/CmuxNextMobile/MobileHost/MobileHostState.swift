public import Foundation

/// What Settings shows for the iPhone host: the phase and the connected
/// phones. A pure value: ``apply(_:at:)`` folds hostd's events in, the
/// supervisor sets the process phases.
public struct MobileHostState: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        /// Not running: the toggle is off or nobody is signed in.
        case off
        /// This build has no `cmux-mobile-host`, or no service for it.
        case unavailable(String)
        /// The process is starting or registering the Mac.
        case connecting
        /// Registered with the service; phones can connect.
        case online
        /// The connection failed; hostd or the supervisor retries.
        case waiting(String)
        /// The owner removed this Mac from the account's devices: hostd stopped and stays
        /// stopped until the person allows iPhone connections again.
        case removed
        /// The service refused this Mac's device id: another account registered it (`403 not_owner`).
        /// hostd stopped; the iPhone host forgets that id for this account and starts with a new one.
        case deviceIDTaken
    }

    public var phase: Phase = .off
    /// The hostd that stopped for good (``Phase/deviceIDTaken``, ``Phase/removed``): its account and
    /// device id. It may be an older account's hostd still running after a switch, so only that exact
    /// id of that account may be forgotten.
    public var stoppedDevice: MobileHostStoppedDevice?
    /// Connected phones, oldest first.
    public var phones: [MobileHostPhoneLink] = []
    /// The team the Mac registered in, once online.
    public var teamID: String?
    /// This Mac's mobile device id, once online.
    public var deviceID: String?
    /// Rust-owned Remote Control policy, replayed with every Settings state update so a late app
    /// observer cannot miss the initial or an acknowledgement state event.
    public var sessionExposureConfigured = false
    public var exposedSessionIDs: Set<String> = []
    public var blockedSessionIDs: Set<String> = []
    public var sessionExposureAvailable = false
    public var sessionExposureKnown = false
    /// The approved phones that would show a passkey request now (device ids).
    public var passkeyPhones: [String] = []
    /// Starting cmux from a phone, as hostd last reported it (nil until it does). The login item and its
    /// files outlive hostd, so a stop keeps it.
    public var standby: MobileHostStandby?

    public init(phase: Phase = .off) {
        self.phase = phase
    }

    /// Folds one hostd event in. Links survive a signaling reconnect (they do not
    /// use the signaling socket once up), so only ``reset(to:)`` drops them.
    public mutating func apply(_ event: MobileHostEvent, at now: Date) {
        switch event {
        case .connecting:
            phase = .connecting
        case .online(let device, let team):
            phase = .online
            deviceID = device
            teamID = team
        case .waiting(let reason, _):
            phase = .waiting(reason)
        case .removed:
            phase = .removed
            phones = []
            sessionExposureAvailable = false
            sessionExposureKnown = false
        case .deviceIDTaken:
            phase = .deviceIDTaken
            phones = []
        case .needToken, .needAcpmux, .needCloudLinks, .needSiteData, .pairRequest, .unpaired, .needBrowser, .browserStop, .needSurface, .surfaceStop, .wentOffline, .passkeyEnded:
            break
        case let .sessionExposureState(available, configured, sessions, blockedSessions):
            sessionExposureAvailable = available
            sessionExposureConfigured = configured
            exposedSessionIDs = Set(sessions)
            blockedSessionIDs = Set(blockedSessions)
            sessionExposureKnown = true
        case .sessionExposureError:
            // Rust has failed closed; stale allow/block sets must not keep the UI lit.
            sessionExposureAvailable = false
            sessionExposureKnown = true
        case .phoneUp(var link):
            link.since = now
            phones.removeAll { $0.sessionID == link.sessionID }
            phones.append(link)
        case .phonePath(let session, let path):
            phones = phones.map { link in
                guard link.sessionID == session else { return link }
                var moved = link
                moved.path = path
                return moved
            }
        case .phoneMedia(let session, let media):
            phones = phones.map { link in
                guard link.sessionID == session else { return link }
                var moved = link
                moved.mediaPath = media
                return moved
            }
        case .phoneDown(let session, _):
            phones.removeAll { $0.sessionID == session }
        case .passkeyPhones(let ids):
            passkeyPhones = ids
        case .standbyState(let standby):
            self.standby = standby
        }
    }

    /// A new phase with no phones (the process stopped or exited).
    public mutating func reset(to phase: Phase) {
        if phase != .deviceIDTaken, phase != .removed { stoppedDevice = nil }
        self.phase = phase
        phones = []
        passkeyPhones = []
        sessionExposureAvailable = false
        sessionExposureKnown = false
    }
}

/// Which hostd stopped for good: its account and the device id it registered.
public struct MobileHostStoppedDevice: Sendable, Equatable {
    public var owner: String
    public var deviceID: String

    public init(owner: String, deviceID: String) {
        self.owner = owner
        self.deviceID = deviceID
    }
}
