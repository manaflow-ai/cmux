import AppKit
import CmuxNextDesign
import CmuxNextWakeups
import QuartzCore

/// The Now Playing card's scrubber: a full-width track with the played part filled, a subtle hover/drag
/// thumb, and compact tabular-nums elapsed and duration labels below. While playing, the fill glides
/// on the render server (or steps discretely under Reduce Motion) and a 1-second `DemandTimer` keeps
/// the elapsed clock crisp only while the card is playing and visible in a window. A drag or in-flight
/// seek never snaps back on stale heartbeats; track changes reset immediately.
final class SidebarNowPlayingScrubber: NSView {
    private static let trackHitHeight: CGFloat = 12
    private static let barHeight: CGFloat = 3
    private static let thumbSide: CGFloat = 7
    static let progressKey = "progress"
    static let seekWaitDelay: Duration = .seconds(2)

    static var height: CGFloat {
        trackHitHeight + ceil(Typography.cardBodyDigits.boundingRectForFont.height)
    }

    var onSeek: ((TimeInterval) -> Void)?
    private(set) var nowPlaying: SidebarNowPlaying?
    private let track = CALayer()
    let fill = CALayer()
    let thumb = CALayer()
    let elapsedLabel = ChromeLabel(labelWithString: "")
    let durationLabel = ChromeLabel(labelWithString: "")

    /// Active drag preview position while the pointer button is held down.
    private(set) var isDragging = false
    private var dragPosition: TimeInterval?
    /// Committed seek waiting for the source to confirm, so stale pre-seek heartbeats do not snap back.
    private var pendingSeek: (mediaKey: String, target: TimeInterval, startedAt: Date)?
    private let seekWait = DemandTimer(owner: "sidebar.now-playing.seek")
    private let clockTimer = DemandTimer(owner: "sidebar.now-playing.clock")
    /// Bumped by each press and release, so a wait that fires as a new drag starts leaves that drag.
    private var seekCount = 0
    private var isHovered = false
    private var hoverArea: NSTrackingArea?
    /// Pins Reduce Motion for this scrubber only (tests), instead of the process-wide override.
    var reduceMotionOverride: Bool?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let noColorAction: [String: any CAAction] = ["backgroundColor": NSNull()]
        for sub in [track, fill, thumb] { sub.actions = noColorAction }
        layer?.addSublayer(track)
        track.addSublayer(fill)
        layer?.addSublayer(thumb)
        fill.anchorPoint = .zero
        thumb.isHidden = true
        for label in [elapsedLabel, durationLabel] {
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byClipping
            label.setAccessibilityElement(false)
            addSubview(label)
        }
        elapsedLabel.alignment = .left
        durationLabel.alignment = .right
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(Strings.nowPlayingPosition)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }

    /// Formats a playback time in seconds as `M:SS` or `H:MM:SS`.
    nonisolated static func formatTime(_ seconds: TimeInterval) -> String {
        let clamped = seconds.isFinite ? max(0, Int(seconds.rounded(.down))) : 0
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// Position shown at `date`, clamped to `[0, duration]`, preferring active drag preview, then
    /// in-flight seek interpolation, then the source's reported playback position.
    func displayedPosition(at date: Date = Date()) -> TimeInterval {
        guard let nowPlaying, let duration = nowPlaying.duration, duration > 0 else { return 0 }
        if isDragging, let dragPosition {
            return min(max(0, dragPosition), duration)
        }
        if let pending = pendingSeek, pending.mediaKey == nowPlaying.mediaKey {
            let moved = nowPlaying.isPlaying && nowPlaying.rate > 0
                ? pending.target + max(0, date.timeIntervalSince(pending.startedAt)) * nowPlaying.rate
                : pending.target
            return min(max(0, moved), duration)
        }
        let reported = nowPlaying.position(at: date) ?? 0
        return min(max(0, reported), duration)
    }

    func show(_ nowPlaying: SidebarNowPlaying?) {
        let previous = self.nowPlaying
        let trackChanged = previous?.mediaKey != nowPlaying?.mediaKey
        self.nowPlaying = nowPlaying
        if nowPlaying == nil || trackChanged {
            isDragging = false
            dragPosition = nil
            pendingSeek = nil
            seekWait.cancel()
        } else if let nowPlaying, let pending = pendingSeek {
            let now = Date()
            let expected = displayedPosition(at: now)
            let reported = nowPlaying.position(at: now)
            let stateFlipped = previous?.isPlaying != nowPlaying.isPlaying
            let confirmed = reported.map { abs($0 - expected) <= 2.5 } == true
            if stateFlipped || confirmed {
                pendingSeek = nil
                seekWait.cancel()
            }
        }
        isHidden = nowPlaying?.canSeek != true
        update()
        syncClock()
    }

    func applyColors() {
        performWithTheme {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            track.backgroundColor = Palette.hoverFill.cgColor
            fill.backgroundColor = Palette.accentFill.cgColor
            thumb.backgroundColor = Palette.accentFill.cgColor
            CATransaction.commit()
            elapsedLabel.textColor = Palette.textSecondary
            durationLabel.textColor = Palette.textSecondary
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&hoverArea, options: [.mouseEnteredAndExited, .activeInActiveApp])
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        updateThumbVisibility()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        updateThumbVisibility()
    }

    override func layout() {
        super.layout()
        update()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
        update()
        syncClock()
    }

    override func viewDidHide() {
        super.viewDidHide()
        clockTimer.cancel()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.removeAnimation(forKey: Self.progressKey)
        CATransaction.commit()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        update()
        syncClock()
    }

    private func updateThumbVisibility() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumb.isHidden = !(isHovered || isDragging) || nowPlaying?.canSeek != true
        CATransaction.commit()
    }

    private func refreshTimeLabels(at date: Date = Date()) {
        guard let nowPlaying, let duration = nowPlaying.duration, duration > 0 else {
            elapsedLabel.stringValue = ""
            durationLabel.stringValue = ""
            return
        }
        elapsedLabel.stringValue = Self.formatTime(displayedPosition(at: date))
        durationLabel.stringValue = Self.formatTime(duration)
    }

    /// Runs a 1-second clock only while actively playing and visible in a window.
    private func syncClock() {
        let shouldTick = window != nil && !isHiddenOrHasHiddenAncestor && !isDragging
            && nowPlaying?.canSeek == true && nowPlaying?.isPlaying == true && (nowPlaying?.rate ?? 0) > 0
        guard shouldTick else {
            clockTimer.cancel()
            return
        }
        scheduleNextClockTick()
    }

    private func scheduleNextClockTick() {
        clockTimer.schedule(after: .seconds(1)) { @MainActor [weak self] in
            guard let self, self.window != nil, !self.isHiddenOrHasHiddenAncestor, !self.isDragging,
                  let nowPlaying = self.nowPlaying, nowPlaying.canSeek, nowPlaying.isPlaying, nowPlaying.rate > 0 else { return }
            let now = Date()
            self.refreshTimeLabels(at: now)
            // Keep the thumb synced when hovering while playing.
            if self.isHovered, let duration = nowPlaying.duration, duration > 0 {
                let width = self.bounds.width
                let position = self.displayedPosition(at: now)
                let fillWidth = width * position / duration
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.positionThumb(at: fillWidth, trackWidth: width)
                CATransaction.commit()
            }
            self.scheduleNextClockTick()
        }
    }

    private func positionThumb(at fillWidth: CGFloat, trackWidth: CGFloat) {
        let side = Self.thumbSide
        let half = side / 2
        let centerX = min(max(half, fillWidth), max(half, trackWidth - half))
        let centerY = Self.trackHitHeight / 2
        thumb.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        thumb.cornerRadius = half // radius-allow: a circular scrubber thumb, not a button
        thumb.position = CGPoint(x: centerX, y: centerY)
    }

    /// Draws the played part for now and, when motion is allowed and it plays, lets it run to the end.
    private func update() {
        let now = Date()
        elapsedLabel.font = Typography.cardBodyDigits
        durationLabel.font = Typography.cardBodyDigits
        let labelHeight = ceil(Typography.cardBodyDigits.boundingRectForFont.height)
        let labelY = Self.trackHitHeight
        let halfWidth = max(0, bounds.width / 2)
        elapsedLabel.frame = NSRect(x: 0, y: labelY, width: halfWidth, height: labelHeight)
        durationLabel.frame = NSRect(x: halfWidth, y: labelY, width: max(0, bounds.width - halfWidth), height: labelHeight)
        refreshTimeLabels(at: now)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        fill.removeAnimation(forKey: Self.progressKey)
        let bar = Self.barHeight, width = bounds.width
        track.frame = NSRect(x: 0, y: (Self.trackHitHeight - bar) / 2, width: width, height: bar)
        track.cornerRadius = bar / 2
        fill.cornerRadius = bar / 2
        guard let nowPlaying, let duration = nowPlaying.duration, duration > 0 else {
            fill.bounds = .zero
            thumb.isHidden = true
            return
        }
        let position = displayedPosition(at: now)
        let fillWidth = width * position / duration
        fill.position = .zero
        fill.bounds = CGRect(x: 0, y: 0, width: fillWidth, height: bar)
        positionThumb(at: fillWidth, trackWidth: width)
        thumb.isHidden = !(isHovered || isDragging)
        guard !isDragging, nowPlaying.isPlaying, nowPlaying.rate > 0, window != nil, !isHiddenOrHasHiddenAncestor,
              width > 0, position < duration else { return }
        let remaining = (duration - position) / nowPlaying.rate
        let glides = reduceMotionOverride.map { !$0 } ?? Motion.overlays.animatesMovement(in: window)
        fill.add(Self.progress(from: fillWidth, to: width, over: remaining, glides: glides), forKey: Self.progressKey)
    }

    /// The fill running to the end of the track: a linear glide, or (Reduce Motion) discrete steps.
    static func progress(from start: CGFloat, to end: CGFloat, over seconds: TimeInterval, glides: Bool) -> CAAnimation {
        // motion-allow: playback progress runs on the track's clock, not a UI motion token.
        let run = CAKeyframeAnimation(keyPath: "bounds.size.width")
        if glides {
            run.values = [start, end]
            run.timingFunction = CAMediaTimingFunction(name: .linear) // motion-allow: the track plays at a constant rate.
        } else {
            let steps = max(1, min(720, Int((seconds / 5).rounded(.up))))
            run.values = (0...steps).map { start + (end - start) * CGFloat($0) / CGFloat(steps) }
            run.calculationMode = .discrete
        }
        run.duration = seconds
        run.fillMode = .forwards
        run.isRemovedOnCompletion = false
        return run
    }

    override func accessibilityValue() -> Any? {
        guard let nowPlaying, let duration = nowPlaying.duration, duration > 0 else { return nil }
        return "\(Self.formatTime(displayedPosition())) / \(Self.formatTime(duration))"
    }

    private func seconds(at event: NSEvent) -> TimeInterval? {
        guard let duration = nowPlaying?.duration, duration > 0, bounds.width > 0 else { return nil }
        let x = convert(event.locationInWindow, from: nil).x
        return duration * min(max(0, x / bounds.width), 1)
    }

    override func mouseDown(with event: NSEvent) {
        guard let seconds = seconds(at: event) else { return }
        seekWait.cancel()
        clockTimer.cancel()
        seekCount &+= 1
        isDragging = true
        dragPosition = seconds
        pendingSeek = nil
        update()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging, let seconds = seconds(at: event) else { return }
        dragPosition = seconds
        update()
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging, let seconds = seconds(at: event) ?? dragPosition else { return }
        let now = Date()
        isDragging = false
        dragPosition = nil
        if let nowPlaying {
            let expected = nowPlaying.position(at: now)
            if expected.map({ abs($0 - seconds) < 1.5 }) == true {
                pendingSeek = nil
            } else {
                pendingSeek = (mediaKey: nowPlaying.mediaKey, target: seconds, startedAt: now)
            }
        }
        update()
        syncClock()
        seekCount &+= 1
        if pendingSeek != nil {
            let seek = seekCount
            seekWait.schedule(after: Self.seekWaitDelay) { @MainActor [weak self] in
                guard let self, self.seekCount == seek else { return }
                self.pendingSeek = nil
                self.update()
                self.syncClock()
            }
        }
        onSeek?(seconds)
    }

    override func accessibilityPerformIncrement() -> Bool { step(by: 10) }
    override func accessibilityPerformDecrement() -> Bool { step(by: -10) }

    private func step(by seconds: TimeInterval) -> Bool {
        guard let nowPlaying, let duration = nowPlaying.duration, duration > 0 else { return false }
        onSeek?(min(max(0, displayedPosition() + seconds), duration))
        return true
    }
}
