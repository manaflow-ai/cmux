public import AppKit
public import CmuxNextDevices
public import Observation

/// What the pane's chrome shows, beyond `MacScreenSession`'s own state.
@Observable
public final class MacScreenPaneModel {
    public enum Gate: Equatable {
        /// A device's screen (its own cards say where it stands).
        case open
        /// An old pairing-link record: link pairing is no longer supported.
        case unsupported
    }

    public let session: MacScreenSession?
    public internal(set) var name: String
    /// The run a screen link named (`name=`), shown beside the device's name.
    public internal(set) var runName: String?
    /// The device's platform, when the hub lists it: a Linux desktop's cards say how to reach a Linux machine.
    public internal(set) var platform: DevicePlatform?
    public var gate: Gate
    /// The streamed Mac's displays (pixel sizes) and the one shown.
    public internal(set) var displays: [CGSize] = []
    public internal(set) var currentDisplay = 0
    /// A picture arrived in this connection.
    public internal(set) var hasFrame = false
    /// This tab has shown the Mac at least once (its connecting card then says Reconnecting).
    public internal(set) var everConnected = false
    /// The screen has the keyboard (control mode).
    public internal(set) var capturesKeyboard = false
    /// DEV builds: the stream uses the TURN relay only (checks the relay path).
    public internal(set) var relayOnly = false
    /// Send System Shortcuts to the Remote Mac (the toolbar's Send Keys menu).
    public internal(set) var systemShortcuts: MacScreenSystemShortcuts?
    /// Set up cmux and Start cmux (the offline card's Start cmux on NAME).
    public internal(set) var deviceSetup: MacScreenDeviceSetup?
    /// The device hub tab's session: its request, approval and ticket; nil for an unsupported record.
    public let hub: MacScreenHubViewer?
    /// While the pane retries a failure on its own: what shows in place of it (``card``); nil otherwise.
    var retryCover: MacScreenRetryCover?
    /// The agent that started this tab's view without a person's click; nil for a person's.
    public internal(set) var startedBy: MacScreenStarter?
    /// Holds the card's in-between states back (``MacScreenCardQuiet``); tests give it a manual clock.
    @ObservationIgnored var quiet = MacScreenCardQuiet()
    /// A look fixed for this pane (the gallery and tests draw one look); nil follows Debug Settings `macScreen.viewerLook`.
    var viewerLookOverride: MacScreenViewerLook?
    /// How the viewer is drawn: the fixed look, else the setting, read live. Reading it tracks the setting (an Observation
    /// dependency on its key), so the pane, toolbar, card and strip of an open viewer follow a change at once.
    var viewerLook: MacScreenViewerLook {
        get { viewerLookOverride ?? MacScreenTunables.viewerLook.value }
        set { viewerLookOverride = newValue }
    }
    /// A readout fixed for this pane (the gallery draws each); nil follows Debug Settings `macScreen.qualityReadout`.
    var qualityReadoutOverride: MacScreenQualityReadout?
    /// Where the stream's rate and quality show, read live like ``viewerLook``.
    var qualityReadout: MacScreenQualityReadout { qualityReadoutOverride ?? MacScreenTunables.qualityReadout.value }
    /// The gallery's bar variant; nil reads Debug Settings.
    var toolbarBarOverride: MacScreenToolbarBar?
    /// How the floating bar arranges its controls, read live like ``viewerLook``.
    var toolbarBar: MacScreenToolbarBar { toolbarBarOverride ?? MacScreenTunables.toolbarBar.value }
    /// The gallery's reveal variant; nil reads Debug Settings.
    var topBarRevealOverride: MacScreenTopBarReveal?
    /// How look A's bar comes back once it fades, read live like ``viewerLook``.
    var topBarReveal: MacScreenTopBarReveal { topBarRevealOverride ?? MacScreenTunables.topBarReveal.value }
    /// The person chose More › Keep Toolbar Shown: the bar stays while live (this tab only).
    var keepsToolbarShown = false
    /// The toolbar's Record button: this stream copied into an MP4 as it arrives.
    public let recording = MacScreenRecording()

    init(session: MacScreenSession?, name: String, platform: DevicePlatform? = nil, gate: Gate, hub: MacScreenHubViewer? = nil) {
        self.session = session
        self.name = name
        self.platform = platform
        self.gate = gate
        self.hub = hub
    }

    /// A View Only device hub session: the picture streams, no input is sent.
    public var viewOnly: Bool { hub?.phase.streamingScope == .view }

    /// Open Terminal and Run Command on this machine show only in a Full Control device hub session: the
    /// person already holds the machine's keyboard there (View Only never gets them). The machine itself
    /// still decides (`MacScreenTabEvents/openTerminal`): this only keeps the items out of a session that
    /// could not use them.
    public var offersTerminal: Bool { hub?.phase.streamingScope == .full }
}

/// What the pane asks of its owner.
public struct MacScreenPaneHandlers {
    /// Close Tab pressed on an ended session.
    public var closeTab: () -> Void = {}
    /// Open the Mac Screen home page in this tab.
    public var openHome: () -> Void = {}
    /// Sign In pressed on a card that says this Mac is not signed in to cmux.
    public var signIn: () -> Void = {}
    /// What that Sign In signs in to ("Signs in to cmux.com"), the line under the card's buttons.
    public var signInBackend: String?
    /// cmux shortcut matcher: true keeps the chord in this app.
    public var isLocalShortcut: (NSEvent) -> Bool = { _ in false }
    /// Whether this screen holds the keyboard may have changed (focus, the
    /// release chord, the session's phase): the system shortcut tap follows.
    public var keyboardChanged: () -> Void = {}
    /// More › Open Terminal on NAME (nil command) or Run Command on NAME… (the line typed): the owner
    /// opens a terminal on the machine this tab shows (``MacScreenTabEvents/openTerminal``).
    public var openTerminal: (_ command: String?) -> Void = { _ in }

    public init() {}
}
