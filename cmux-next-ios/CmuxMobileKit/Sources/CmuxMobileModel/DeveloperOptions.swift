import Foundation

/// Developer toggles for DEBUG and Demo builds, set in Settings → Developer
/// and read at launch, so a demo on a phone needs no launch arguments.
/// Non-DEBUG builds (Release, Production) never read them, and Production
/// removes any stored value at launch (``removeStoredValues(from:)``).
public enum DeveloperOptions {
    /// `UserDefaults` key: sign in as the local mock user with sample data.
    public static let mockDataKey = "cmuxMobile.dev.mockData"
    /// `UserDefaults` key: a scripted demo to run once at the next launch.
    public static let launchDemoKey = "cmuxMobile.dev.launchDemo"
    /// `UserDefaults` key: relay only, to simulate a distant network. Links
    /// skip every direct path (WebRTC and WireGuard over TURN).
    /// Applies live: changing it redials.
    public static let relayOnlyKey = "cmuxMobile.dev.relayOnly"
    /// `UserDefaults` key: block UDP, to simulate a network that passes only
    /// TCP: WireGuard sends no plain UDP and rides TURN over TLS on 443.
    /// Applies live: changing it redials.
    public static let blockUDPKey = "cmuxMobile.dev.blockUDP"
    /// `UserDefaults` key: proxy only, to simulate a company network whose only
    /// way out is its HTTP proxy: no UDP, and TURN over TLS leaves only through
    /// the system's proxy (Settings → Wi-Fi → Configure Proxy, or an MDM
    /// profile). Applies at the next dial (PROTOCOL.md "Corporate networks").
    public static let proxyOnlyKey = "cmuxMobile.dev.proxyOnly"
    /// `UserDefaults` key: drop WireGuard, to simulate a firewall whose packet
    /// inspection blocks WireGuard: STUN and TURN answer, every WireGuard
    /// datagram over UDP is dropped, so the link falls through to TURN over
    /// TLS. Applies at the next dial (PROTOCOL.md "Corporate networks").
    public static let dropWireGuardKey = "cmuxMobile.dev.dropWireGuard"
    /// `UserDefaults` key: ride cmux's WebSocket relay only (PROTOCOL.md
    /// "WebSocket relay"): WireGuard sends no plain UDP, takes no TURN
    /// allocation and joins the relay at once. Applies at the next dial.
    public static let forceRelayKey = "cmuxMobile.dev.forceRelay"
    /// `UserDefaults` key: streamed browser tabs keep their video on the
    /// reliable `browser` channel even over WebRTC (no media lane), the
    /// baseline of verify/browser-video-track.md. Applies at the next dial.
    public static let browserVideoOnChannelKey = "cmuxMobile.dev.browserVideoOnChannel"
    /// `UserDefaults` key: mock approvals wait 2 s so the sending state
    /// can be seen and captured (`-cmuxMobile.dev.slowApproval YES`). DEBUG mock content only.
    public static let slowApprovalKey = "cmuxMobile.dev.slowApproval"
    /// `UserDefaults` key: the agent chat's send motion (`ChatSendMotion`: A, B, C or off),
    /// to compare them (`-cmuxMobile.dev.sendMotion B`). DEBUG only.
    public static let sendMotionKey = "cmuxMobile.dev.sendMotion"
    /// `UserDefaults` key: the mock agent echoes a prompt after this many milliseconds, as a Mac
    /// does after a round trip (`-cmuxMobile.dev.mockEchoMs 300`). DEBUG mock content only.
    public static let mockEchoDelayKey = "cmuxMobile.dev.mockEchoMs"
    /// The key of builds that called it slow mock Face ID; removed with the others.
    static let retiredSlowFaceIDKey = "cmuxMobile.dev.slowFaceID"
    /// `UserDefaults` key: the terminal shows Mac redraw to iPhone paint, live, with p50/p95
    /// and the clock error (`-cmuxMobile.dev.paintLatencyOverlay YES`). The same string as
    /// `TerminalPaintOverlay.key`; read when a terminal opens.
    public static let paintLatencyOverlayKey = "cmuxMobile.dev.paintLatencyOverlay"
    /// `UserDefaults` key: wake on intent (hidden, default off). The app becoming active with a
    /// Cloud machine's chat in front forwards `unlock`, so a paused machine starts waking before
    /// the first key; the rules are Rust's (cmux-mobile-link-ffi `cloud_wake.rs`). No Settings row:
    /// set it with `-cmuxMobile.dev.wakeOnIntent YES`.
    public static let wakeOnIntentKey = "cmuxMobile.dev.wakeOnIntent"
    /// `UserDefaults` key: the terminal demo's phases (`-CmuxMobileTerminalDemoPhases`).
    public static let terminalDemoPhasesKey = "CmuxMobileTerminalDemoPhases"

    /// Every stored developer setting. A build without the Developer page
    /// removes them so a value set by an earlier Debug or Demo install in the
    /// same container can never apply.
    public static let storedKeys = [
        mockDataKey, launchDemoKey, relayOnlyKey, blockUDPKey, forceRelayKey, proxyOnlyKey, dropWireGuardKey,
        browserVideoOnChannelKey, terminalDemoPhasesKey,
        slowApprovalKey, retiredSlowFaceIDKey, paintLatencyOverlayKey, sendMotionKey, mockEchoDelayKey, wakeOnIntentKey, CloudBackendOverride.storedKey,
    ]

    /// Removes every stored developer setting (Production launch).
    public static func removeStoredValues(from defaults: UserDefaults = .standard) {
        for key in storedKeys { defaults.removeObject(forKey: key) }
    }

    /// Whether mock sign-in with sample data is on (takes effect at launch).
    /// Always off in non-DEBUG builds, whatever is stored.
    public static var mockData: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: mockDataKey)
        #else
        false
        #endif
    }

    /// How long a mock approval waits (2 s with the developer switch).
    /// Always zero outside DEBUG builds.
    public static var mockApprovalDelay: Duration {
        #if DEBUG
        UserDefaults.standard.bool(forKey: slowApprovalKey) ? .seconds(2) : .zero
        #else
        .zero
        #endif
    }

    /// How long the mock agent waits before it echoes a prompt (zero unless set). Always
    /// zero outside DEBUG builds.
    public static var mockEchoDelay: Duration {
        #if DEBUG
        .milliseconds(max(0, UserDefaults.standard.integer(forKey: mockEchoDelayKey)))
        #else
        .zero
        #endif
    }

    /// Whether relay-only links are on. Always off in Release builds.
    public static var relayOnly: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: relayOnlyKey)
        #else
        false
        #endif
    }

    /// Whether WireGuard acts as on a network that blocks UDP. Always off in
    /// Release builds.
    public static var blockUDP: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: blockUDPKey)
        #else
        false
        #endif
    }

    /// Whether WireGuard acts as on a network whose only way out is its
    /// proxy. Always off in Release builds.
    public static var proxyOnly: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: proxyOnlyKey)
        #else
        false
        #endif
    }

    /// Whether WireGuard acts as behind a firewall that drops WireGuard over
    /// UDP. Always off in Release builds.
    public static var dropWireGuard: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: dropWireGuardKey)
        #else
        false
        #endif
    }

    /// Whether WireGuard rides cmux's WebSocket relay only. Always off in
    /// Release builds.
    public static var forceRelay: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: forceRelayKey)
        #else
        false
        #endif
    }

    /// Whether browser video stays on its channel (no WebRTC video track).
    /// Always off in Release builds.
    public static var browserVideoOnChannel: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: browserVideoOnChannelKey)
        #else
        false
        #endif
    }

    /// Whether wake on intent is on (the rules' `enabled` fact). Always off in Release builds.
    public static var wakeOnIntent: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: wakeOnIntentKey)
        #else
        false
        #endif
    }

    /// Keys a launch argument starts, never holds: the app writes them itself
    /// (setup's last page sets `cmuxMobile.setupComplete`).
    public static let launchSeededKeys = ["cmuxMobile.setupComplete"]

    /// Moves `launchSeededKeys` out of the argument domain into the app's own
    /// defaults. A launch argument (`-cmuxMobile.setupComplete NO`, how UI
    /// tests open first-run setup) sits in the argument domain, which every
    /// read sees ahead of the app's writes, so setup's Continue saved
    /// "complete" and kept reading NO: the space choice never left the
    /// screen (App Review gate, 2026-11-11). Called once at launch, before
    /// anything reads the keys.
    public static func seedLaunchArguments(into defaults: UserDefaults = .standard, keys seeded: [String] = launchSeededKeys) {
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        let keys = seeded.filter { arguments[$0] != nil }
        guard !keys.isEmpty else { return }
        // `bool(forKey:)` reads the argument's "YES"/"NO" string as a Bool.
        let values = keys.map { (key: $0, value: defaults.bool(forKey: $0)) }
        for key in keys { arguments.removeValue(forKey: key) }
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        for (key, value) in values { defaults.set(value, forKey: key) }
    }

    #if DEBUG
    /// Mock content (sample Feed, mock agent chats, mock Chief, mock
    /// terminals) is allowed only when the developer asked for it: Mock data
    /// in Settings → Developer or `CMUX_MOBILE_MOCK_AUTH=1`, the same switches that
    /// sign in the local mock user. A live signed-in session never has it.
    public static var mockContentEnabled: Bool {
        mockContentEnabled(mockData: mockData, environment: ProcessInfo.processInfo.environment)
    }

    static func mockContentEnabled(mockData: Bool, environment: [String: String]) -> Bool {
        mockData || environment["CMUX_MOBILE_MOCK_AUTH"] == "1"
    }

    /// Settings → Developer's "Mock (layout only)" switch: on whenever mock
    /// data is in use (the stored switch or `CMUX_MOBILE_MOCK_AUTH=1`), and `forced`
    /// (locked on) when the launch environment sets it.
    public static func mockSwitch(stored: Bool, environment: [String: String] = ProcessInfo.processInfo.environment)
        -> (on: Bool, forced: Bool) {
        let forced = environment["CMUX_MOBILE_MOCK_AUTH"] == "1"
        return (stored || forced, forced)
    }

    /// The web tab's page-history style (CmuxTabsKit's `TabsKitHistoryStyle`, same key and
    /// names; Thumb Dock ships), live: the toolbar redraws when it changes.
    public static let tabHistoryStyleKey = "tabs-history-style"
    public static let tabHistoryStyles: [(id: String, title: String, detail: String)] = [
        ("dock", "Thumb Dock", "Floating ‹ › at the bottom left"),
        ("today", "Today", "Back walks the page, then leaves"),
        ("split", "Split Back", "Exit circle, ← → capsule beside it"),
        ("address", "Address Pill", "‹ › inside the address field"),
        ("hold", "Hold Back", "Hold Back for the page's history"),
    ]

    /// Scripted demos a developer can pick for the next launch.
    public static let demos: [(id: String, title: String)] = [
        ("live", "Live tour"),
        ("workspaces", "Workspaces"),
        ("chief", "Chief"),
        ("chat-feed", "Feed and agent chat"),
        ("terminal", "Terminal"),
        ("drawer", "Team sidebar"),
    ]

    /// The demo picked for this launch, read and cleared once per process.
    public static let launchDemo: String? = {
        let defaults = UserDefaults.standard
        guard let name = defaults.string(forKey: launchDemoKey), !name.isEmpty else { return nil }
        defaults.removeObject(forKey: launchDemoKey)
        return name
    }()
    #else
    /// Non-DEBUG builds have no mock content to enable.
    public static var mockContentEnabled: Bool { false }
    #endif
}
