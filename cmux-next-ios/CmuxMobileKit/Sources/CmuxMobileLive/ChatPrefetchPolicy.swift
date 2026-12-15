import Foundation

/// Why the agent chat's older pages are not being read ahead right now (`AcpmuxHub+PagePrefetch.swift`).
/// Reading ahead is the link's lowest class: after keystrokes, the Workspaces list's full read
/// and the open chat's live records (Aziz, 2026-12-11). Each case is one thing that goes first.
public enum ChatPrefetchHold: String, Sendable, Equatable {
    /// Settings > Developer > Switches > Chat Pages Kept Ahead is off.
    case switchOff = "switch_off"
    /// The link to the Mac is down or coming back.
    case offline
    /// The Workspaces list is being read in full.
    case workspacesList = "workspaces_list"
    /// The Mac's chat list is still being read.
    case chatList = "chat_list"
    /// The reader asked for an older page that is not on this phone: theirs goes alone.
    case userRead = "user_read"
    /// The open chat's turn is running and its records are coming: they share the channel a page would fill.
    case streaming
    /// Low Power Mode.
    case lowPower = "low_power"
    /// Low Data Mode.
    case lowData = "low_data"
    /// The link is slow (its round trip, or the last page's rate).
    case slowLink = "slow_link"
    /// The open chat's pages reached their ceiling, or the phone is short of free space.
    case diskFull = "disk_full"
}

/// What the read-ahead looks at before each page. Plain values, so the order is tested without a link.
public struct ChatPrefetchConditions: Sendable, Equatable {
    public var switchOn = true
    public var ready = true
    public var workspacesListRead = false
    public var chatListRead = false
    public var userRead = false
    /// The open chat's turn runs and a record of it came within ``quietAfter``.
    public var streaming = false
    /// The open chat's turn runs (quiet or not): pages are then the smallest (``ChatPrefetchPace/minBytes``).
    public var turnRunning = false
    public var lowPower = false
    public var lowData = false
    /// The link's round trip now and its median (`LinkReading`), nil when it cannot say.
    public var rttMillis: UInt32?
    public var rttP50Millis: UInt32?

    public init() {}

    /// A running turn with no record for this long is quiet (a tool call, the agent thinking): a
    /// small page may go.
    public static let quietAfter: Duration = .seconds(3)
    /// A round trip past this holds the read-ahead: a page then costs the open chat seconds.
    public static let slowRTTMillis: UInt32 = 800

    /// The link is constrained (Low Data Mode, or a slow round trip): a chat that closes then
    /// gives up the page on its way instead of finishing it.
    public var constrained: Bool {
        if lowData { return true }
        if let rtt = rttP50Millis ?? rttMillis { return rtt > Self.slowRTTMillis }
        return false
    }

    /// The first thing that goes before a page, nil when one may be read.
    public var hold: ChatPrefetchHold? {
        if !switchOn { return .switchOff }
        if !ready { return .offline }
        if workspacesListRead { return .workspacesList }
        if chatListRead { return .chatList }
        if userRead { return .userRead }
        if streaming { return .streaming }
        if lowPower { return .lowPower }
        if lowData { return .lowData }
        if let rtt = rttP50Millis ?? rttMillis, rtt > Self.slowRTTMillis { return .slowLink }
        return nil
    }
}

/// How large the next page read ahead is, and how long the link rests after one.
///
/// The chat's channel is one ordered stream: while a page is on it, a live record waits behind
/// it. So a page is sized to about half a second of the link (it starts at ``startBytes``,
/// doubles after a page that landed fast, halves after a slow one), and the link then rests for
/// as long as the page took, so the read-ahead never takes more than half of it.
public struct ChatPrefetchPace: Sendable, Equatable {
    public static let minBytes = 32 * 1024
    public static let startBytes = 64 * 1024
    /// The older page's own cap (`AcpmuxSessionSource.olderBytes`).
    public static let maxBytes = 256 * 1024
    /// A page that landed inside this doubles the next; one past ``slow`` halves it.
    public static let fast: Duration = .milliseconds(300)
    public static let slow: Duration = .milliseconds(1200)
    /// Below this rate (bytes a second) the link is slow: the read-ahead rests ``slowRest``.
    public static let slowRate = 8 * 1024
    public static let slowRest: Duration = .seconds(30)
    public static let minRest: Duration = .milliseconds(50)
    public static let maxRest: Duration = .seconds(5)

    public private(set) var pageBytes = ChatPrefetchPace.startBytes
    /// How long the link rests before the next page.
    public private(set) var rest: Duration = ChatPrefetchPace.minRest
    /// The last page said the link is slow.
    public private(set) var slowLink = false

    public init() {}

    /// A page of `bytes` landed `took` after it was asked for.
    public mutating func landed(bytes: Int, took: Duration) {
        let seconds = max(Self.seconds(took), 0.001)
        if took < Self.fast {
            pageBytes = min(Self.maxBytes, pageBytes * 2)
        } else if took > Self.slow {
            pageBytes = max(Self.minBytes, pageBytes / 2)
        }
        // A page much smaller than asked (the chat's start, short turns) says nothing of the rate.
        slowLink = bytes >= Self.minBytes / 2 && Double(bytes) / seconds < Double(Self.slowRate)
        rest = slowLink ? Self.slowRest : min(Self.maxRest, max(Self.minRest, took))
    }

    /// A page failed (refused, timed out): the next is the smallest, after the longest rest.
    public mutating func failed() {
        pageBytes = Self.minBytes
        rest = Self.maxRest
    }

    static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
