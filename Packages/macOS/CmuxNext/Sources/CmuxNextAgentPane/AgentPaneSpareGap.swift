import Foundation

/// Why an open that asked the New Tab spare pool for a connected page got none, counted in every build
/// (``AgentPageSourceCounts/emptyWhy``, ``AgentPageSourceCounts/unreadyWhy``; `agent.chat.perf page_source` reports
/// them as `empty_why` and `unready_why`). The bare counts could not tell a pool that was only one open behind from
/// one that was not allowed to make a page at all (memory pressure, a slow host), nor a page that still connects
/// from a Mac that takes no spare for a chat (Low Power Mode, a hot Mac).
public nonisolated enum AgentPaneSpareGap: String, Sendable, Equatable, CaseIterable {
    // No page parked.
    /// The app's memory pressure level is not normal: the pool dropped its pages and makes none.
    case memoryPressure = "memory_pressure"
    /// The chat renderer recycle holds the pool empty while the old renderer exits.
    case rendererRecycle = "renderer_recycle"
    /// WebKit's setup has not answered on this host, or a page's make held the main thread over a second: no page
    /// until the setup is asked again (``WebKitSetupGate``).
    case webKitSetup = "webkit_setup"
    /// Nothing holds the pool: its next page was not made yet (the open that took the last one has not drawn, or
    /// that page's replacement waits behind input or another chat's load).
    case notMadeYet = "not_made_yet"

    // A page parked, none ready.
    case noHandshake = "no_handshake"
    case notPainted = "not_painted"
    /// Loaded and drawn; its client still connects to acpmux.
    case clientConnecting = "client_connecting"
    case lowPower = "low_power"
    case thermal

    /// Why the pool has no page parked, the first that holds.
    public static func empty(pressured: Bool, held: Bool, webKitReady: Bool) -> AgentPaneSpareGap {
        pressured ? .memoryPressure : held ? .rendererRecycle : !webKitReady ? .webKitSetup : .notMadeYet
    }
}

extension AgentPaneSpareReadiness {
    /// What keeps this parked page from serving a chat (``servesChat``), the first that holds; nil when it serves.
    public nonisolated var gap: AgentPaneSpareGap? {
        !handshake ? .noHandshake : !painted ? .notPainted : !clientReady ? .clientConnecting
            : lowPower ? .lowPower : thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue ? .thermal : nil
    }
}
