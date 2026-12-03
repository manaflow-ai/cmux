import Foundation
import Observation

/// A Mac of the account that runs cmux.
public struct Mac: Identifiable, Sendable, Equatable, Codable {
    public var id: String
    public var name: String
    public var link: MacLink
    public var lastSeen: Date?

    public init(id: String, name: String, link: MacLink, lastSeen: Date? = nil) {
        self.id = id
        self.name = name
        self.link = link
        self.lastSeen = lastSeen
    }
}

/// The phone's connection to one Mac.
public enum MacLink: Sendable, Equatable, Codable {
    /// cmux is not running on the Mac, or the Mac is not reachable.
    case offline
    /// The Mac is online and the phone is dialing it.
    case connecting
    /// The Mac has not allowed this phone yet; the person answers on the Mac.
    case waitingForApproval
    case connected
    /// The Mac is online but the link failed; the text says why in plain words.
    case trouble(String)

    public var isConnected: Bool { self == .connected }
    /// Whether cmux is running on the Mac, whatever the link's state.
    public var isOnline: Bool { self != .offline }
}

/// How far a one-shot read has got. A screen draws each case; it never shows "empty" while loading.
public enum LoadPhase: Sendable, Equatable {
    case loading
    case loaded
    case failed(UserFacingError)
}

/// The account's Macs and the phone's link to each.
@MainActor
public protocol MacDirectory: AnyObject, Observable {
    var macs: [Mac] { get }
    var phase: LoadPhase { get }
    func refresh() async
    /// Forgets a Mac: the phone stops dialing it and the Mac drops this phone.
    func remove(_ id: Mac.ID) async throws(UserFacingError)

    /// The Mac whose Chiefs the Chiefs list shows: the phone follows one Mac's Chiefs at a time.
    /// Nil: none yet. Default: nil.
    var focusedMacID: Mac.ID? { get }
    /// Whether the person can choose the focused Mac. False: the Chiefs bar shows no Mac button.
    /// Default: false.
    var offersFocus: Bool { get }
    /// Makes `id` the focused Mac when it is online: the phone links it and its Chiefs show. An
    /// offline Mac cannot be followed, and the focus stays where it is (the shell remembers the
    /// choice per team). Default: does nothing (never called while `offersFocus` is false).
    func focus(_ id: Mac.ID) async
}

extension MacDirectory {
    public var connected: [Mac] { macs.filter(\.link.isConnected) }
    public func mac(_ id: Mac.ID) -> Mac? { macs.first { $0.id == id } }

    public var focusedMacID: Mac.ID? { nil }
    public var offersFocus: Bool { false }
    public func focus(_ id: Mac.ID) async {}
}
