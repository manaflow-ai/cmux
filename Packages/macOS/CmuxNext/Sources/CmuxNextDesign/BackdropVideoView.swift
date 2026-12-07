public import AppKit
public import AVFoundation
import CmuxNextWakeups
public import CmuxNextDesignTokens

/// A video wallpaper behind a window's content (cx-14vdf): the file loops, muted, through
/// `AVPlayerLayer`, filling the window as the art does. It plays only while someone can see it
/// and the Mac can afford it, and holds its frame otherwise:
///
/// - the window is visible (not occluded, minimized or hidden with the app), the screens are
///   awake and the session is the active one, and other windows hide less than nearly all of it
///   (``BackdropCoverage``: AppKit calls a window visible while any pixel of it shows);
/// - not in Low Power Mode, the thermal state below serious, and Play Video Backgrounds allows it;
/// - looping motion is allowed (`Motion.animatesLoops`: Reduce Motion or animation speed "off"
///   holds the frame it is on; before the first frame the art view below shows the poster).
///
/// Every window showing one file shares one decoder (``BackdropVideoPlayers``), as idlesse found
/// one decoder per display doubled the video decoder's load; a 0.5 s forward buffer keeps 4K
/// frames out of memory, and the layer stays clear until its first frame is ready, so a new
/// window never flashes black. The first frame fades in over the poster, and a video no one has
/// been able to see for a minute gives its decoder back (``BackdropVideoPlayers/releaseAfter``).
public final class BackdropVideoView: NSView {
    /// The file shown, nil when the wallpaper is no video.
    public private(set) var url: URL?
    /// The layer the shared player draws into.
    public let playerLayer = AVPlayerLayer()
    /// Tests: pins Reduce Motion, Low Power Mode or visibility for this view instead of the system's.
    public var reduceMotionOverride: Bool? { didSet { update() } }
    public var lowPowerOverride: Bool? { didSet { update() } }
    public var visibleOverride: Bool? { didSet { update() } }
    /// Tests: the windows above this one, in place of the screen's.
    public var windowsAboveOverride: (() -> [BackdropCoverage.Window])?
    private let players: BackdropVideoPlayers
    private var readyObservation: NSKeyValueObservation?
    /// The window's and the app's events, watched while in a window (Low Power Mode included).
    private lazy var signals = BackdropPlaybackSignals { [weak self] signal in self?.signalled(signal) }
    /// The screens are asleep, or the login session is not the active one (watched while in a window).
    public var screensAsleep: Bool { signals.screensAsleep }
    public var sessionInactive: Bool { signals.sessionInactive }
    /// Told after each change this view watches (visibility, power, heat, motion settings, closing),
    /// so the living wallpaper in the same backdrop (``BackdropShaderView``) follows the same
    /// observers instead of registering its own.
    public var onSightChange: (@MainActor (_ closing: Bool) -> Void)?
    private var coverage = BackdropCoverage()
    private let coverageTimer = DemandTimer(owner: "backdrop-video-coverage")

    public init(frame frameRect: NSRect, players: BackdropVideoPlayers = .shared) {
        self.players = players
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.opacity = 0
        // Follows the view's size with no layout pass (sized only in layout(), it stayed bottom-left).
        playerLayer.frame = bounds
        playerLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(playerLayer)
        isHidden = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override public func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The person's placement of this wallpaper (`appearance.backgroundPlacement`,
    /// ``BackdropPlacement``); nil fills the view, centered. The video is laid out by its own size
    /// (``videoSize``) once its first frame is ready, by `posterSize` before that, and drawn with
    /// its aspect kept (`stretch` aside), so a poster of another shape never stretches it.
    public private(set) var placement: BackdropPlacement?
    private var posterSize: CGSize?

    /// Places the video (nil: fills the view) and lays it out again.
    public func place(_ placement: BackdropPlacement?, posterSize: CGSize?) {
        self.posterSize = posterSize
        if placement != self.placement {
            self.placement = placement
            playerLayer.videoGravity = switch placement?.mode {
            case nil: .resizeAspectFill
            case .stretch?: .resize
            default: .resizeAspect
            }
            playerLayer.autoresizingMask = placement == nil ? [.layerWidthSizable, .layerHeightSizable] : []
            layer?.masksToBounds = placement != nil
        }
        needsLayout = true
    }

    /// The playing video's own size; nil before its first frame.
    var videoSize: CGSize? {
        guard let size = playerLayer.player?.currentItem?.presentationSize, size.width > 0, size.height > 0 else { return nil }
        return size
    }

    /// Where the whole video is drawn in this view while it is placed; nil when it fills the view.
    public var placedFrame: CGRect? {
        guard let placement, let size = videoSize ?? posterSize else { return nil }
        return placement.drawnFrame(image: size, in: bounds)
    }

    override public func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = placedFrame ?? bounds
        CATransaction.commit()
    }

    /// Shows `url` looping (nil: no video). The same file keeps its player and position.
    public func show(_ url: URL?) {
        guard url != self.url else { return update() }
        detach()
        self.url = url
        isHidden = url == nil
        attach()
    }

    /// Holds the shared player only while in a window, so a closed window releases its decoder.
    private func attach() {
        guard let url, window != nil, playerLayer.player == nil else { return update() }
        playerLayer.opacity = 0
        playerLayer.player = players.attach(url, viewer: ObjectIdentifier(self))
        players.watch(self, showing: true)
        readyObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            let ready = layer.isReadyForDisplay
            // AVFoundation may report readiness from its own threads: inline on main, a hop otherwise.
            MainDelivery().run { self?.showFrames(ready) }
        }
        update()
    }

    private func detach() {
        readyObservation = nil
        stopCoverage()
        guard let url, playerLayer.player != nil else { return }
        players.watch(self, showing: false)
        players.detach(url, viewer: ObjectIdentifier(self))
        playerLayer.player = nil
        playerLayer.opacity = 0
    }

    /// Whether the shared player runs for this view now.
    public var isPlaying: Bool { (playerLayer.player?.rate ?? 0) > 0 }

    /// Whether this view asks its player to run: shown, seen, and allowed to move.
    public var wantsPlayback: Bool { seen && !coverage.resting }

    /// Whether someone could see the video now: on screen, uncovered, the screens awake. A video
    /// held for Low Power Mode, Reduce Motion or While Focused is still seen and keeps its frame
    /// and decoder; under Play Video Backgrounds Never it is not, so its decoder goes.
    public var canBeSeen: Bool { onScreen && !coverage.resting && players.playback != .paused }

    /// Everything ``wantsPlayback`` asks but coverage, which is sampled only while this holds.
    private var seen: Bool {
        let lowPower = lowPowerOverride ?? LowPowerMode.system.isEnabled
        let reduced = reduceMotionOverride ?? !Motion.panes.animatesLoops
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        return onScreen && !lowPower && !hot && !reduced && players.allows(in: window)
    }

    /// Shown in a window that is on screen, with the screens awake and the session active.
    private var onScreen: Bool {
        guard url != nil, !isHidden, let window else { return false }
        let visible = visibleOverride ?? (window.occlusionState.contains(.visible) && !window.isMiniaturized && !NSApp.isHidden)
        return visible && !signals.screensAsleep && !signals.sessionInactive
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        signals.watch(window)
        guard window != nil else { return detach() }
        attach()
    }

    override public var isHidden: Bool {
        didSet { if isHidden != oldValue { update() } }
    }

    /// The first frame fades in over the poster (as long as the motion policy's fade, shorter
    /// under Reduce Motion); frames that stop
    /// (a released decoder) hide at once, leaving the poster below.
    private func showFrames(_ ready: Bool) {
        // The first frame brings the video's own size: a placed video is laid out by it.
        if ready, placement != nil { needsLayout = true }
        if ready, playerLayer.opacity == 0, window != nil {
            Motion.panes.set(playerLayer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.removeAnimation(forKey: "opacity")
        playerLayer.opacity = ready ? 1 : 0
        CATransaction.commit()
    }

    /// The players' Play Video Backgrounds choice changed (``BackdropVideoPlayers/playback``).
    func playbackDidChange() { update() }

    private func update() {
        guard let url, playerLayer.player != nil else { return stopCoverage() }
        if seen {
            startCoverage()
        } else {
            stopCoverage()
        }
        players.setPlaying(wantsPlayback, seen: canBeSeen, url, viewer: ObjectIdentifier(self))
    }

    /// Samples how much of the window other windows hide, and rests or resumes the video on it.
    public func sampleCoverage() {
        guard let window else { return }
        let above = windowsAboveOverride?() ?? BackdropCoverage.windows(above: window.windowNumber)
        let resting = coverage.resting
        coverage.sample(BackdropCoverage.covered(Self.screenFrame(window.frame), by: above, ignoring: Self.descendants(of: window)))
        if coverage.resting != resting { update() }
    }

    /// The numbers of a window's child windows, theirs, and so on: its overlay panel and page windows.
    static func descendants(of window: NSWindow) -> Set<Int> {
        var numbers: Set<Int> = []
        var pending = window.childWindows ?? []
        while let child = pending.popLast() {
            // A child never put on screen has no number yet; 0 would hide every unnumbered window.
            if child.windowNumber > 0 { numbers.insert(child.windowNumber) }
            pending += child.childWindows ?? []
        }
        return numbers
    }

    /// A window frame in CGWindowList's space: origin at the top left of the main display.
    static func screenFrame(_ frame: NSRect) -> CGRect {
        let top = NSScreen.screens.first?.frame.maxY ?? frame.maxY
        return CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
    }

    private func startCoverage() {
        guard !coverageTimer.isScheduled else { return }
        scheduleCoverage()
    }

    private func scheduleCoverage() {
        coverageTimer.schedule(after: .seconds(BackdropCoverage.interval)) { @MainActor [weak self] in
            self?.coverageFired()
        }
    }

    /// One sample a deadline, then the next deadline while the video is still seen.
    private func coverageFired() {
        sampleCoverage()
        if seen, url != nil, playerLayer.player != nil { scheduleCoverage() }
    }

    /// Stops sampling; coverage seen before the window was hidden or closed is stale.
    private func stopCoverage() {
        coverageTimer.cancel()
        coverage.reset()
    }

    private func signalled(_ signal: BackdropPlaybackSignals.Signal) {
        switch signal {
        // A closed window keeps its views: hand the shared player back now, not when the view goes.
        case .closing:
            detach()
            return onSightChange?(true) ?? ()
        // A window brought to the front shows: play now; the next samples rest it again if needed.
        case .raised: coverage.reset()
        case .changed: break
        }
        update()
        onSightChange?(false)
    }
}
