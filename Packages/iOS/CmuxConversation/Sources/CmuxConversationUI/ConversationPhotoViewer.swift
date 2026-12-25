#if canImport(UIKit)
import AVFoundation
import CmuxConversationGeometry
import CmuxStreamingVideo
import UIKit

/// Messages' full-screen photo viewer.
///
/// iOS 26 (Quick Look, measured in the 26.5 simulator): the photo opens
/// aspect-fit on black with the chrome and status bar hidden; a tap shows a
/// "Photo" title with a glass close button at the trailing edge, Reply
/// (bottom leading) and Share (bottom trailing) on the system background.
/// Messages puts Tapback beside Reply there; this viewer leaves it out
/// (Aziz, 2026-12-14: "the bottom left quoted + button is unnecessary"), and a
/// long press on the message still offers it. Dragging down shrinks the photo and fades the black
/// veil; letting go flies it back into its bubble.
///
/// iOS 27 (a real iPhone): the chrome is a close button and Share at the ends
/// of the top bar. The photo flies and drags on iOS 26's springs, alone and
/// opaque: UIKit's zoom transition carried the whole viewer page out of the
/// bubble and back, and on the way back the page showed as a gray rounded
/// rectangle around the photo, over the messages beside it (Aziz, 2026-12-15,
/// from a recording of an iPhone: "there's a gray rect background when the
/// video / image returns to position briefly"). The picture itself stayed
/// visible all the way in that zoom, and it still does.
/// Pinch and double-tap zoom on both.
///
/// A video opens the same way, out of its bubble's poster, and plays as it
/// lands (Messages on iOS 26, from a recording of an iPhone): black behind
/// it, the chrome hidden; a tap shows a "Video" title, the close button, a
/// large play/pause button on the video between skip back and skip forward
/// 10 seconds, a scrubber capsule with the elapsed and remaining time, and
/// the same Reply and Share. Its backdrop stays black.
final class ConversationPhotoViewerController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private let image: UIImage
    /// A video's file: the viewer plays it over `image`, its poster.
    private let videoURL: URL?
    private var player: AVPlayer?
    private let videoSurface = ConversationVideoSurface()
    private let playButton = UIButton(type: .system)
    private let backButton = UIButton(type: .system)
    private let forwardButton = UIButton(type: .system)
    private let scrubberBar = UIView()
    private let scrubber = UISlider()
    /// The scrubber's track: the part that has arrived drawn lighter (a streamed video's bytes as they come).
    private let bufferedTrack = ConversationBufferedTrack()
    private var statusObservation: NSKeyValueObservation?
    /// The "Can't Play Video" alert shows once, from whichever says so first.
    private var reportedFailure = false
    /// The scrubber's and skip buttons' seeks, one at a time to the newest target.
    private lazy var seekChaser = SeekChaser { [weak self] seconds, exact, done in
        guard let player = self?.player else { return done() }
        let tolerance: CMTime = exact ? .zero : .positiveInfinity
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance) { _ in
            Task { @MainActor in done() }
        }
    }
    #if DEBUG
    private var hud: StreamingVideoHUD?
    #endif
    private let elapsedLabel = UILabel()
    private let remainingLabel = UILabel()
    private var timeObserver: Any?
    private var isScrubbing = false
    private var showsPause = false
    private var hasAutoplayed = false
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let backdrop = UIView()
    private let titleLabel = UILabel()
    private let closeButton = UIButton(type: .system)
    private let shareButton = UIButton(type: .system)
    private let replyButton = UIButton(type: .system)
    let style: ConversationPhotoViewerLayout.Style
    private var chromeHidden: Bool
    private var dragStart: CGPoint?
    /// When a drag let go to close, so the flight back starts from the lift.
    private(set) var dragReleaseTime: CFTimeInterval?
    /// The finger's velocity at that lift: the flight back keeps it.
    private(set) var dragReleaseVelocity = CGPoint.zero
    /// Hides (true) or shows the photo's bubble while the photo is dragged
    /// away from it, so the photo never shows twice.
    var hidesSource: ((Bool) -> Void)?
    /// Reply acts on the photo's message once the viewer closes.
    var onReply: (() -> Void)?

    init(image: UIImage, video: URL? = nil) {
        self.image = image
        videoURL = video
        if #available(iOS 27.0, *), !Self.forcesQuickLook26 {
            style = .topBar27
        } else {
            style = .quickLook26
        }
        // A video opens clean and playing on both styles; a tap brings its controls.
        chromeHidden = video != nil || ConversationPhotoViewerLayout.opensWithChromeHidden(style)
        super.init(nibName: nil, bundle: nil)
        modalPresentationCapturesStatusBarAppearance = true
        // A video's viewer is black with light controls in both appearances.
        if video != nil { overrideUserInterfaceStyle = .dark }
    }

    /// `-cmux-conversation-photo-viewer-26 YES` in a DEBUG build: iOS 26's viewer (its title, and
    /// Reply and Share at the bottom) on a newer system, so a simulator run on the newest runtime
    /// shows and tests the chrome an iOS 26 phone gets.
    private static var forcesQuickLook26: Bool {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "cmux-conversation-photo-viewer-26")
        #else
        return false
        #endif
    }

    /// The viewer shows a video (it plays over its poster).
    var isVideo: Bool { videoURL != nil }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { chromeHidden || isVideo ? .lightContent : .default }
    /// Quick Look brings the status bar back as soon as a drag starts (26.5,
    /// 60 fps: the second frame of the drag), not when the photo is let go.
    override var prefersStatusBarHidden: Bool { style == .quickLook26 && chromeHidden && dragStart == nil }

    /// The photo's on-screen view, the zoom flight's end point.
    var photoView: UIImageView { imageView }

    /// The video's own surface, lent to an opaque flight back: the frame on
    /// screen flies and gives way to the bubble's poster, it does not jump to it.
    func lendVideoSurface() -> UIView? {
        guard isVideo else { return nil }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // As the poster under it: filling the flight's frame.
        videoSurface.playerLayer?.videoGravity = .resizeAspectFill
        CATransaction.commit()
        videoSurface.autoresizingMask = []
        return videoSurface
    }

    func takeBackVideoSurface() {
        guard isVideo else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoSurface.playerLayer?.videoGravity = .resizeAspect
        CATransaction.commit()
        videoSurface.alpha = 1
        videoSurface.frame = imageView.bounds
        videoSurface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.addSubview(videoSurface)
    }

    /// 0...1: how much of the viewer (background and chrome) shows, for the
    /// zoom flight and the drag to dismiss.
    var presentationProgress: CGFloat = 1 {
        didSet {
            backdrop.alpha = presentationProgress
            let chrome = chromeHidden ? 0 : presentationProgress
            for view in chromeViews { view.alpha = chrome }
        }
    }

    private var chromeViews: [UIView] {
        [titleLabel, closeButton, shareButton, replyButton] + (isVideo ? [playButton, backButton, forwardButton, scrubberBar] : [])
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "conversation.photoViewer"
        backdrop.backgroundColor = chromeHidden ? .black : .systemBackground
        view.addSubview(backdrop)
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 4
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(scrollView)
        imageView.image = image
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.isAccessibilityElement = !isVideo
        imageView.accessibilityLabel = String(localized: "conversation.quote.photo", defaultValue: "Photo", bundle: .module)
        scrollView.addSubview(imageView)

        titleLabel.text = isVideo ? ConversationVideoStrings.videoQuote : String(localized: "conversation.quote.photo", defaultValue: "Photo", bundle: .module)
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textAlignment = .center
        titleLabel.textColor = .label
        view.addSubview(titleLabel)

        let symbols = UIImage.SymbolConfiguration(pointSize: 19, weight: .medium)
        configure(closeButton, symbol: "xmark", symbols: symbols, label: String(localized: "conversation.photoViewer.close", defaultValue: "Close", bundle: .module), id: "conversation.photoViewer.close")
        closeButton.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        configure(shareButton, symbol: "square.and.arrow.up", symbols: symbols, label: String(localized: "conversation.photoViewer.share", defaultValue: "Share", bundle: .module), id: "conversation.photoViewer.share")
        shareButton.addAction(UIAction { [weak self] _ in self?.share() }, for: .touchUpInside)

        // Reply alone, bottom leading: the same glass button as Share across from it.
        configure(replyButton, symbol: "arrowshape.turn.up.left", symbols: symbols, label: String(localized: "conversation.photoViewer.reply", defaultValue: "Reply", bundle: .module), id: "conversation.photoViewer.reply")
        replyButton.addAction(UIAction { [weak self] _ in self?.closeThen(self?.onReply) }, for: .touchUpInside)
        if isVideo { setUpVideo() }

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(tap)
        let drag = TouchUpPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.delegate = self
        drag.name = "conversation.photoViewer.dismissDrag"
        view.addGestureRecognizer(drag)
        titleLabel.isHidden = !ConversationPhotoViewerLayout.showsTitle(style)
        let chrome: CGFloat = chromeHidden ? 0 : 1
        for view in chromeViews { view.alpha = chrome }
    }

    private func configure(_ button: UIButton, symbol: String, symbols: UIImage.SymbolConfiguration, label: String, id: String) {
        button.setImage(UIImage(systemName: symbol, withConfiguration: symbols), for: .normal)
        button.tintColor = .label
        button.accessibilityLabel = label
        button.accessibilityIdentifier = id
        if #available(iOS 26.0, *) {
            var configuration = UIButton.Configuration.glass()
            configuration.image = button.image(for: .normal)
            configuration.baseForegroundColor = .label
            configuration.cornerStyle = .capsule
            button.configuration = configuration
        }
        view.addSubview(button)
    }

    // MARK: Video

    private func setUpVideo() {
        guard let videoURL else { return }
        let player = StreamingVideo.player(for: videoURL)
        player.actionAtItemEnd = .pause
        // A stream that cannot go on (the Mac went away past the wait, the file changed) says so.
        statusObservation = player.currentItem?.observe(\.status, options: [.new]) { @Sendable [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in self?.videoFailed() }
        }
        self.player = player
        // The video draws over its poster, inside the photo's view: it flies, drags and shrinks with it.
        videoSurface.playerLayer?.player = player
        videoSurface.playerLayer?.videoGravity = .resizeAspect
        videoSurface.isUserInteractionEnabled = false
        videoSurface.frame = imageView.bounds
        videoSurface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        videoSurface.isAccessibilityElement = true
        videoSurface.accessibilityLabel = ConversationVideoStrings.videoQuote
        videoSurface.accessibilityIdentifier = "conversation.video.player"
        imageView.addSubview(videoSurface)
        scrollView.maximumZoomScale = 1

        let large = UIImage.SymbolConfiguration(pointSize: 36, weight: .semibold)
        let medium = UIImage.SymbolConfiguration(pointSize: 28, weight: .medium)
        configure(playButton, symbol: "play.fill", symbols: large, label: ConversationVideoStrings.play, id: "conversation.video.playPause")
        configure(backButton, symbol: "gobackward.10", symbols: medium, label: ConversationVideoStrings.skipBack, id: "conversation.video.skipBack")
        configure(forwardButton, symbol: "goforward.10", symbols: medium, label: ConversationVideoStrings.skipForward, id: "conversation.video.skipForward")
        playButton.addAction(UIAction { [weak self] _ in self?.togglePlayback() }, for: .touchUpInside)
        backButton.addAction(UIAction { [weak self] _ in self?.skip(by: -ConversationVideoViewerLayout.skipSeconds) }, for: .touchUpInside)
        forwardButton.addAction(UIAction { [weak self] _ in self?.skip(by: ConversationVideoViewerLayout.skipSeconds) }, for: .touchUpInside)

        if #available(iOS 26.0, *) {
            let glass = UIVisualEffectView(effect: UIGlassEffect())
            glass.isUserInteractionEnabled = false
            scrubberBar.addSubview(glass)
        } else {
            scrubberBar.backgroundColor = .secondarySystemBackground
        }
        scrubberBar.clipsToBounds = true
        scrubberBar.accessibilityIdentifier = "conversation.video.scrubber"
        for label in [elapsedLabel, remainingLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
            label.textColor = .secondaryLabel
            label.adjustsFontForContentSizeCategory = false
            scrubberBar.addSubview(label)
        }
        elapsedLabel.textAlignment = .left
        remainingLabel.textAlignment = .right
        scrubber.minimumTrackTintColor = .white
        // The track behind is drawn by `bufferedTrack`, the arrived part lighter.
        scrubber.maximumTrackTintColor = .clear
        bufferedTrack.isUserInteractionEnabled = false
        bufferedTrack.accessibilityIdentifier = "conversation.video.buffered"
        #if DEBUG
        // A plain view is not in the UI test's tree; the streaming runs read the arrived spans.
        // VoiceOver keeps AVKit's behaviour (no buffered element) everywhere else.
        bufferedTrack.isAccessibilityElement = StreamingVideoHUD.isEnabled
        #endif
        scrubberBar.addSubview(bufferedTrack)
        scrubber.setThumbImage(UIImage(), for: .normal)
        scrubber.accessibilityLabel = ConversationVideoStrings.position
        scrubber.addAction(UIAction { [weak self] _ in self?.isScrubbing = true }, for: .touchDown)
        scrubber.addAction(UIAction { [weak self] _ in self?.scrubbed() }, for: .valueChanged)
        scrubber.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.isScrubbing = false
            // The drag's last value, now exactly (the drag's seeks stopped at keyframes).
            self.scrubbed()
        }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
        scrubberBar.addSubview(scrubber)
        view.addSubview(scrubberBar)
        NotificationCenter.default.addObserver(self, selector: #selector(playedToEnd), name: .AVPlayerItemDidPlayToEndTime, object: player.currentItem)
        // A stream's failed read may only stall the item, never fail it: the stream says so itself.
        NotificationCenter.default.addObserver(self, selector: #selector(streamFailed(_:)), name: StreamingVideo.didFail, object: nil)
        #if DEBUG
        if StreamingVideoHUD.isEnabled {
            let hud = StreamingVideoHUD()
            hud.attach(player, url: videoURL)
            view.addSubview(hud)
            self.hud = hud
        }
        #endif
        refreshTransport()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard let player, timeObserver == nil else { return }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTransport() }
        }
    }

    /// The video plays as it lands, as in Messages.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard let player, !hasAutoplayed else { return }
        hasAutoplayed = true
        player.play()
        refreshTransport()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        player?.pause()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
    }

    private var videoDuration: Double {
        let seconds = player?.currentItem?.duration.seconds ?? 0
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private var videoTime: Double {
        let seconds = player?.currentTime().seconds ?? 0
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private func refreshTransport() {
        guard let player else { return }
        let duration = videoDuration
        let time = min(videoTime, duration > 0 ? duration : .greatestFiniteMagnitude)
        elapsedLabel.text = ConversationVideoViewerLayout.clock(time)
        // U+2212, the minus Messages draws before the time left.
        remainingLabel.text = "\u{2212}" + ConversationVideoViewerLayout.clock(max(0, duration - time))
        if !isScrubbing { scrubber.value = duration > 0 ? Float(time / duration) : 0 }
        bufferedTrack.spans = StreamingVideoBuffer.fractions(of: player.currentItem)
        let playing = player.rate > 0
        guard playing != showsPause else { return }
        showsPause = playing
        let symbol = UIImage(systemName: playing ? "pause.fill" : "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 36, weight: .semibold))
        if playButton.configuration != nil {
            playButton.configuration?.image = symbol
        } else {
            playButton.setImage(symbol, for: .normal)
        }
        playButton.accessibilityLabel = playing ? ConversationVideoStrings.pause : ConversationVideoStrings.play
    }

    private func togglePlayback() {
        guard let player else { return }
        if player.rate > 0 {
            player.pause()
        } else {
            // At the end, Play starts over.
            if videoDuration > 0, videoTime >= videoDuration - 0.05 { player.seek(to: .zero) }
            player.play()
        }
        refreshTransport()
    }

    private func skip(by seconds: Double) {
        let target = ConversationVideoViewerLayout.skipTarget(from: videoTime, by: seconds, duration: videoDuration)
        chase(to: CMTime(seconds: target, preferredTimescale: 600), exact: true)
        refreshTransport()
    }

    private func scrubbed() {
        let target = Double(scrubber.value) * videoDuration
        // While the finger moves, the nearest keyframe (no decode from it); on release, the frame.
        chase(to: CMTime(seconds: target, preferredTimescale: 600), exact: !isScrubbing)
        elapsedLabel.text = ConversationVideoViewerLayout.clock(target)
        remainingLabel.text = "\u{2212}" + ConversationVideoViewerLayout.clock(max(0, videoDuration - target))
    }

    private func chase(to time: CMTime, exact: Bool) {
        seekChaser.chase(to: time.seconds, exact: exact)
    }

    @objc private func playedToEnd() {
        refreshTransport()
    }

    private func layoutVideo(controlsTop: CGFloat, sides: ConversationSideInsets) {
        videoSurface.frame = imageView.bounds
        let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        let width = view.bounds.width
        playButton.frame = ConversationVideoViewerLayout.playFrame(center: center)
        backButton.frame = ConversationVideoViewerLayout.skipFrame(center: center, direction: -1, width: width, sides: sides)
        forwardButton.frame = ConversationVideoViewerLayout.skipFrame(center: center, direction: 1, width: width, sides: sides)
        scrubberBar.frame = ConversationVideoViewerLayout.scrubberFrame(width: width, controlsTop: controlsTop, sides: sides)
        scrubberBar.layer.cornerRadius = scrubberBar.bounds.height / 2
        scrubberBar.subviews.first { $0 is UIVisualEffectView }?.frame = scrubberBar.bounds
        let bar = scrubberBar.bounds
        elapsedLabel.frame = CGRect(x: 16, y: 0, width: 52, height: bar.height)
        remainingLabel.frame = CGRect(x: bar.width - 16 - 58, y: 0, width: 58, height: bar.height)
        scrubber.frame = CGRect(x: elapsedLabel.frame.maxX + 6, y: 0, width: max(0, remainingLabel.frame.minX - 6 - elapsedLabel.frame.maxX - 6), height: bar.height)
        bufferedTrack.frame = scrubber.convert(scrubber.trackRect(forBounds: scrubber.bounds), to: scrubberBar)
        #if DEBUG
        if let hud {
            let size = hud.sizeThatFits(CGSize(width: view.bounds.width - 32, height: 80))
            hud.frame = CGRect(x: 16, y: scrubberBar.frame.minY - size.height - 12, width: min(size.width, view.bounds.width - 32), height: size.height)
        }
        #endif
    }

    /// Posted from the stream's read task, off the main thread.
    @objc nonisolated private func streamFailed(_ note: Notification) {
        guard let failed = StreamingVideo.failedStream(note) else { return }
        Task { @MainActor [weak self] in
            guard let self, let videoURL = self.videoURL, StreamingVideo.stream(failed, isBehind: videoURL) else { return }
            self.videoFailed()
        }
    }

    private func videoFailed() {
        guard !reportedFailure else { return }
        reportedFailure = true
        player?.pause()
        refreshTransport()
        presentVideoAlert(title: ConversationVideoStrings.unplayableTitle, message: ConversationVideoStrings.unplayableMessage)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        backdrop.frame = view.bounds
        scrollView.frame = view.bounds
        if scrollView.zoomScale == 1, dragStart == nil {
            imageView.frame = fittedFrame(in: view.bounds)
            scrollView.contentSize = view.bounds.size
        }
        let safe = view.safeAreaInsets
        let width = view.bounds.width
        // Measured in Messages (402 x 874 pt): on iOS 26 a 44 pt close button
        // 16 pt in from the trailing edge at the safe-area top, the title
        // centered on it, and 48 pt bottom controls whose centers sit 52 pt
        // above the bottom edge, 28 pt in (Reply leading, Share trailing).
        // See ConversationPhotoViewerLayout for iOS 27.
        // The chrome stays inside each side's own safe-area inset (a Duo's
        // vertical system bar); the photo and backdrop stay full screen.
        let sides = ConversationSideInsets(left: safe.left, right: safe.right)
        titleLabel.frame = ConversationPhotoViewerLayout.titleFrame(width: width, safeTop: safe.top, sides: sides)
        closeButton.frame = ConversationPhotoViewerLayout.closeFrame(style, width: width, safeTop: safe.top, sides: sides)
        shareButton.frame = ConversationPhotoViewerLayout.shareFrame(style, width: width, safeTop: safe.top, bottom: view.bounds.height, sides: sides)
        replyButton.frame = ConversationPhotoViewerLayout.replyFrame(bottom: view.bounds.height, sides: sides)
        replyButton.isHidden = !ConversationPhotoViewerLayout.showsReply(style) || onReply == nil
        if isVideo {
            // Above the bottom controls on iOS 26; on iOS 27 (controls in the top bar) 12 pt above the safe area.
            let controlsTop = style == .quickLook26
                ? replyButton.frame.minY
                : view.bounds.height - safe.bottom - 12 + ConversationVideoViewerLayout.scrubberGap
            layoutVideo(controlsTop: controlsTop, sides: sides)
        }
    }

    private func fittedFrame(in bounds: CGRect) -> CGRect {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return bounds }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: (bounds.width - fitted.width) / 2, y: (bounds.height - fitted.height) / 2, width: fitted.width, height: fitted.height)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        // Keep a zoomed-out photo centered.
        let content = imageView.frame.size
        let insetX = max(0, (scrollView.bounds.width - content.width) / 2)
        let insetY = max(0, (scrollView.bounds.height - content.height) / 2)
        imageView.frame.origin = CGPoint(x: insetX, y: insetY)
        scrollView.contentSize = CGSize(width: max(content.width, scrollView.bounds.width), height: max(content.height, scrollView.bounds.height))
    }

    private var isZoomed: Bool { scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 }

    @objc private func tapped() {
        chromeHidden.toggle()
        // motion: allow crossfade, the Reduce Motion form
        UIView.animate(withDuration: 0.25) {
            self.backdrop.backgroundColor = self.chromeHidden ? .black : .systemBackground
            for view in self.chromeViews { view.alpha = self.chromeHidden ? 0 : 1 }
            self.setNeedsStatusBarAppearanceUpdate()
        }
    }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        guard !isVideo else { return }
        if isZoomed {
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: !UIView.reducesMotion)
        } else {
            let point = tap.location(in: imageView)
            let size = CGSize(width: scrollView.bounds.width / 2.5, height: scrollView.bounds.height / 2.5)
            scrollView.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: !UIView.reducesMotion)
        }
    }

    // MARK: Drag to dismiss

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, pan.name == "conversation.photoViewer.dismissDrag" else { return true }
        guard !isZoomed else { return false }
        let velocity = pan.velocity(in: view)
        return abs(velocity.y) > abs(velocity.x)
    }

    @objc private func dragged(_ pan: UIPanGestureRecognizer) {
        let translation = pan.translation(in: view)
        switch pan.state {
        case .began:
            dragStart = imageView.center
            setNeedsStatusBarAppearanceUpdate()
            // Messages leaves the bubble empty while its photo is away.
            hidesSource?(true)
        case .changed:
            guard let start = dragStart else { return }
            // The photo follows the finger and shrinks with the downward
            // drag; the veil and chrome fade with it.
            let scale = ConversationPhotoFlight.dragScale(translation: translation.y)
            imageView.center = CGPoint(x: start.x + translation.x, y: start.y + translation.y)
            imageView.transform = CGAffineTransform(scaleX: scale, y: scale)
            presentationProgress = ConversationPhotoFlight.dragPresentation(translation: translation.y)
        case .ended, .cancelled, .failed:
            let velocity = pan.velocity(in: view).y
            if pan.state == .ended, translation.y > 80 || velocity > 600 {
                // The finger's own lift, not this later callback (a frame
                // can pass between them): Quick Look's spring runs from it.
                dragReleaseTime = (pan as? TouchUpPanGestureRecognizer)?.touchUpTime ?? CACurrentMediaTime()
                dragReleaseVelocity = pan.velocity(in: view)
                dismiss(animated: true)
            } else {
                springBack(velocity: pan.velocity(in: view))
            }
        default:
            break
        }
    }

    /// A drag let go too early: the media springs back to full screen on the
    /// close's spring with the finger's velocity, as in Messages; the shrink
    /// and the veil come back with it. Reduce Motion: it is back at once.
    private func springBack(velocity: CGPoint) {
        guard let start = dragStart else { return }
        let offset = CGPoint(x: imageView.center.x - start.x, y: imageView.center.y - start.y)
        let shrink = 1 - imageView.transform.a
        let faded = 1 - presentationProgress
        let land = { [weak self] in
            guard let self else { return }
            self.imageView.center = start
            self.imageView.transform = .identity
            self.presentationProgress = 1
            self.dragStart = nil
            self.setNeedsStatusBarAppearanceUpdate()
            self.hidesSource?(false)
        }
        guard !UIView.reducesMotion else { return land() }
        view.isUserInteractionEnabled = false
        let driver = ConversationPhotoFlightDriver(duration: ConversationPhotoFlight.cancelSettleTime, step: { [weak self] t in
            guard let self else { return }
            let left = ConversationPhotoFlight.cancelOffset(offset, velocity: velocity, at: t)
            let share = ConversationPhotoFlight.cancelRemaining(at: t)
            self.imageView.center = CGPoint(x: start.x + left.x, y: start.y + left.y)
            let scale = 1 - shrink * share
            self.imageView.transform = CGAffineTransform(scaleX: scale, y: scale)
            self.presentationProgress = 1 - faded * share
        }, completion: { [weak self] in
            self?.view.isUserInteractionEnabled = true
            land()
        })
        driver.start()
    }

    private func closeThen(_ action: (() -> Void)?) {
        dismiss(animated: true) { action?() }
    }

    private func share() {
        let item: Any = videoURL ?? image
        let activity = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        activity.popoverPresentationController?.sourceView = shareButton
        present(activity, animated: true)
    }
}

/// The viewer scrubber's track: white at 30% where nothing has arrived, at 55% where it has
/// (AVKit's buffered bar), under the slider's white played part.
final class ConversationBufferedTrack: UIView {
    var spans: [ClosedRange<Double>] = [] {
        didSet {
            guard spans != oldValue else { return }
            setNeedsDisplay()
            accessibilityValue = spans.map { "\(Int(($0.lowerBound * 100).rounded()))-\(Int(($0.upperBound * 100).rounded()))" }.joined(separator: ",")
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        let track = bounds
        let radius = track.height / 2
        UIColor.white.withAlphaComponent(0.3).setFill()
        UIBezierPath(roundedRect: track, cornerRadius: radius).fill()
        UIColor.white.withAlphaComponent(0.55).setFill()
        for span in spans {
            let x = track.minX + track.width * span.lowerBound
            let width = track.width * (span.upperBound - span.lowerBound)
            UIBezierPath(roundedRect: CGRect(x: x, y: track.minY, width: width, height: track.height), cornerRadius: radius).fill()
        }
    }
}

/// Where a video draws in the viewer: an `AVPlayerLayer` the size of its view.
final class ConversationVideoSurface: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }
}

/// Where a photo flies from and back to: its bubble view and outline.
struct ConversationPhotoSource {
    weak var view: UIView?
    var side: BubbleShape.Side
    /// The last photo of a run carries the tail, below the full-height photo.
    var tailed: Bool
    /// The bubble is a video's: its play button flies back with its poster.
    var isVideo = false
}

/// The zoom between a photo or video bubble and the viewer, as Messages
/// draws it (``ConversationPhotoFlight``): opening, the bubble's content
/// leaves at once and the full-screen picture fades in while it grows on a
/// critically damped spring; closing, the bubble's own content (a video's
/// poster under its play button) fades in with the transcript while its
/// center springs back with the finger's velocity and its size lands with a
/// little bounce. Its outline morphs continuously between the bubble
/// (continuous corners and tail) and the square full-screen picture.
///
/// That fading is iOS 26's. On iOS 27 the picture is opaque both ways, on
/// the same springs: a video's play button fades out as it leaves and in as
/// it returns, and the frame that was playing flies back and gives way to
/// the poster.
@MainActor
final class ConversationPhotoZoomTransition: NSObject, UIViewControllerTransitioningDelegate, UIViewControllerAnimatedTransitioning {
    let source: ConversationPhotoSource
    private var presenting = true

    init(source: ConversationPhotoSource) {
        self.source = source
    }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController, source: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        self.presenting = true
        return self
    }

    func animationController(forDismissed dismissed: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        self.presenting = false
        return self
    }

    /// The bubble's own alpha, restored when the photo lands back in it.
    private var sourceRestingAlpha: CGFloat = 1

    private var omega: Double { presenting ? ConversationPhotoFlight.openOmega : ConversationPhotoFlight.closeOmega }

    /// Reduce Motion: no flight; the viewer crossfades in or out over the transcript.
    private static let reducedMotionDuration: TimeInterval = 0.25

    private var flightDuration: Double {
        presenting ? ConversationPhotoFlight.settleTime(omega: ConversationPhotoFlight.openOmega) : ConversationPhotoFlight.closeSettleTime
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        UIView.reducesMotion ? Self.reducedMotionDuration : flightDuration
    }

    func animateTransition(using context: any UIViewControllerContextTransitioning) {
        let container = context.containerView
        let key: UITransitionContextViewControllerKey = presenting ? .to : .from
        if presenting, let to = context.view(forKey: .to), let toController = context.viewController(forKey: .to) {
            to.frame = context.finalFrame(for: toController)
            container.addSubview(to)
            to.layoutIfNeeded()
        }
        guard let viewer = context.viewController(forKey: key) as? ConversationPhotoViewerController,
              let sourceView = source.view, sourceView.window != nil else {
            context.completeTransition(!context.transitionWasCancelled)
            return
        }
        if UIView.reducesMotion {
            crossfade(viewer, sourceView: sourceView, context: context)
            return
        }
        let bubbleFrame = sourceView.convert(sourceView.bounds, to: container)
        let photoFrame = viewer.photoView.convert(viewer.photoView.bounds, to: container)
        let presenting = presenting
        let style = viewer.style
        let fades = ConversationPhotoViewerLayout.flightFades(style)
        // A video flies back as its bubble shows it: the poster under its play button.
        // An opaque flight carries the play button out too, and the playing frame back.
        let flight = ConversationPhotoFlightView(
            image: viewer.photoView.image, side: source.side, tailed: source.tailed,
            playButtonWidth: (!presenting || !fades) && source.isVideo ? bubbleFrame.width : nil,
            live: !presenting && !fades ? viewer.lendVideoSurface() : nil)
        container.addSubview(flight)
        let startProgress = presenting ? 0 : viewer.presentationProgress
        // Alpha, not isHidden: a row reconfigured mid-flight (a new message
        // arriving) unhides its image views, which showed a second photo.
        if presenting { sourceRestingAlpha = sourceView.alpha }
        let sourceAlpha = sourceRestingAlpha
        sourceView.alpha = 0
        viewer.photoView.isHidden = true
        let radius = ConversationTheme.bubbleCornerRadius
        let velocity = presenting ? CGPoint.zero : viewer.dragReleaseVelocity
        let omega = omega
        let apply: (Double) -> Void = { [weak sourceView] t in
            // The bubble's live frame: the transcript can scroll under the
            // viewer (new messages), and the photo lands where the bubble is.
            let bubble = sourceView.map { $0.convert($0.bounds, to: container) } ?? bubbleFrame
            let p = ConversationPhotoFlight.progress(at: t, omega: omega)
            if presenting {
                flight.place(frame: ConversationPhotoFlight.interpolate(bubble, photoFrame, p), radius: radius * (1 - p))
                flight.alpha = ConversationPhotoFlight.openOpacity(progress: p, style: style)
                viewer.presentationProgress = p
            } else {
                let veil = startProgress * (1 - p)
                flight.place(frame: ConversationPhotoFlight.closeFrame(from: photoFrame, to: bubble, velocity: velocity, at: t), radius: radius * p)
                flight.alpha = ConversationPhotoFlight.closeOpacity(veil: veil, style: style)
                viewer.presentationProgress = veil
            }
            if !fades { flight.bubbleContent = ConversationPhotoFlight.bubbleContentOpacity(progress: p, opening: presenting) }
            sourceView?.alpha = 0
        }
        // A released drag is already on its way back in the first frame
        // drawn, as in Quick Look; the close button starts from rest.
        let lift = presenting ? nil : viewer.dragReleaseTime
        let fps = viewer.view.window?.windowScene?.screen.maximumFramesPerSecond ?? 60
        let firstFrame = CACurrentMediaTime() + 1 / Double(max(fps, 1))
        let start = ConversationPhotoFlight.closeStart(lift: lift, firstFrame: firstFrame)
        apply(lift == nil ? 0 : firstFrame - start)
        let driver = ConversationPhotoFlightDriver(duration: flightDuration, lift: lift, step: apply) { [weak sourceView] in
            sourceView?.alpha = sourceAlpha
            viewer.photoView.isHidden = false
            if flight.carriesLiveVideo { viewer.takeBackVideoSurface() }
            flight.removeFromSuperview()
            context.completeTransition(!context.transitionWasCancelled)
        }
        driver.start()
    }

    /// The Reduce Motion form of the zoom: the photo stays in its bubble and
    /// the viewer fades in or out over the transcript. A photo dragged out
    /// of its bubble before closing gets its bubble back as the fade ends.
    private func crossfade(_ viewer: ConversationPhotoViewerController, sourceView: UIView, context: any UIViewControllerContextTransitioning) {
        let presenting = presenting
        if presenting { sourceRestingAlpha = sourceView.alpha }
        let sourceAlpha = sourceRestingAlpha
        let faded = context.view(forKey: presenting ? .to : .from) ?? viewer.view
        if presenting { faded?.alpha = 0 }
        // motion: allow crossfade, the Reduce Motion form
        UIView.animate(withDuration: Self.reducedMotionDuration, delay: 0, options: [.curveEaseInOut]) {
            faded?.alpha = presenting ? 1 : 0
        } completion: { [weak sourceView] _ in
            let cancelled = context.transitionWasCancelled
            if !presenting {
                if cancelled { faded?.alpha = 1 } else { sourceView?.alpha = sourceAlpha }
            }
            context.completeTransition(!cancelled)
        }
    }
}

/// The flying photo: aspect-fills its frame, clipped to a bubble outline
/// whose corner radius (and tail) follows `radius` every frame. A video on
/// its way back carries its bubble's play button, sized with the flight.
final class ConversationPhotoFlightView: UIView {
    private let imageView = UIImageView()
    /// A video's own surface over its poster (an opaque flight back).
    private let live: UIView?
    var carriesLiveVideo: Bool { live != nil }
    /// 0...1: how much of the bubble's own content shows, the play button and
    /// the poster over the live frame. 1 unless an opaque flight sets it.
    var bubbleContent: CGFloat = 1 {
        didSet {
            playButton?.alpha = bubbleContent
            live?.alpha = 1 - bubbleContent
        }
    }
    private let outline = CAShapeLayer()
    private let side: ConversationBubbleGeometry.Side
    private let tailed: Bool
    private let playButton: ConversationVideoOverlay?
    /// The bubble's width, where the play button has its own size.
    private let playButtonWidth: CGFloat

    init(image: UIImage?, side: BubbleShape.Side, tailed: Bool, playButtonWidth: CGFloat? = nil, live: UIView? = nil) {
        self.side = side == .leading ? .leading : .trailing
        self.tailed = tailed
        self.playButtonWidth = max(1, playButtonWidth ?? 1)
        self.live = live
        playButton = playButtonWidth == nil ? nil : ConversationVideoOverlay()
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        imageView.image = image
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        addSubview(imageView)
        if let live {
            live.alpha = 0
            addSubview(live)
        }
        if let playButton {
            playButton.poster = image
            addSubview(playButton)
        }
        layer.mask = outline
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func place(frame: CGRect, radius: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.frame = frame
        imageView.frame = bounds
        live?.frame = bounds
        outline.frame = bounds
        outline.path = ConversationPhotoFlight.outline(in: bounds, radius: radius, side: side, tailed: tailed)
        if let playButton {
            // Centered on the bubble above its tail, as the tile's own.
            let scale = bounds.width / playButtonWidth
            let tail = tailed ? ConversationBubbleGeometry.iOSTailDrop(radius: radius) : 0
            playButton.scale = scale
            playButton.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - tail))
            playButton.layoutIfNeeded()
        }
        CATransaction.commit()
    }
}

/// Steps the flight once per display frame with the time since it started,
/// until `duration`.
@MainActor
final class ConversationPhotoFlightDriver: NSObject {
    private let duration: Double
    private let lift: CFTimeInterval?
    private let step: (Double) -> Void
    private let completion: () -> Void
    private var link: CADisplayLink?
    private var startTime: CFTimeInterval?
    private var retainSelf: ConversationPhotoFlightDriver?

    init(duration: Double, lift: CFTimeInterval? = nil, step: @escaping (Double) -> Void, completion: @escaping () -> Void) {
        self.duration = duration
        self.lift = lift
        self.step = step
        self.completion = completion
    }

    func start() {
        retainSelf = self
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        if startTime == nil { startTime = ConversationPhotoFlight.closeStart(lift: lift, firstFrame: link.timestamp) }
        let t = link.targetTimestamp - (startTime ?? link.timestamp)
        if t >= duration {
            step(duration)
            link.invalidate()
            self.link = nil
            completion()
            retainSelf = nil
        } else {
            step(t)
        }
    }
}
/// A pan that remembers when its last finger lifted (the touch event's
/// time, on the media clock).
final class TouchUpPanGestureRecognizer: UIPanGestureRecognizer {
    private(set) var touchUpTime: CFTimeInterval?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        touchUpTime = nil
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        touchUpTime = event.timestamp
        super.touchesEnded(touches, with: event)
    }
}
#endif
