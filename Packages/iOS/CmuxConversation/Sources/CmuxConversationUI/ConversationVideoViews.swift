#if canImport(UIKit)
import AVKit
import CmuxConversationCore
import CmuxConversationGeometry
import CmuxStreamingVideo
import UIKit

enum ConversationVideoStrings {
    static var preparing: String {
        String(localized: "conversation.video.preparing", defaultValue: "Preparing video", bundle: .module)
    }

    static func video(clock: String) -> String {
        String(format: String(localized: "conversation.video.length", defaultValue: "Video, %@", bundle: .module), clock)
    }

    /// A quoted message that is a video and no text (a reply's quote).
    static var videoQuote: String { String(localized: "conversation.quote.video", defaultValue: "Video", bundle: .module) }

    /// VoiceOver's action on a message with a video.
    static var playAction: String { String(localized: "conversation.video.playAction", defaultValue: "Play Video", bundle: .module) }

    static var tooLargeTitle: String {
        String(localized: "conversation.video.tooLarge.title", defaultValue: "Video Too Large", bundle: .module)
    }

    /// Names the limit (``ConversationVideoPolicy/maxBytes``: 100 MB, lower in a test run).
    static var tooLargeMessage: String {
        String(format: String(localized: "conversation.video.tooLarge.message",
                              defaultValue: "This video is over %@ even at a smaller size. Trim it in Photos, then attach it again.",
                              bundle: .module),
               ByteCountFormatter.string(fromByteCount: ConversationVideoPolicy.maxBytes, countStyle: .file))
    }

    static var unreadableTitle: String {
        String(localized: "conversation.video.unreadable.title", defaultValue: "Can’t Attach Video", bundle: .module)
    }

    static var unreadableMessage: String {
        String(localized: "conversation.video.unreadable.message",
               defaultValue: "This video couldn’t be read or downloaded from iCloud.", bundle: .module)
    }

    static var unplayableTitle: String {
        String(localized: "conversation.video.unplayable.title", defaultValue: "Can’t Play Video", bundle: .module)
    }

    static var unplayableMessage: String {
        String(localized: "conversation.video.unplayable.message",
               defaultValue: "The video couldn’t be loaded.", bundle: .module)
    }

    static var ok: String { String(localized: "conversation.video.ok", defaultValue: "OK", bundle: .module) }

    // The viewer's video controls (VoiceOver's names for them).
    static var play: String { String(localized: "conversation.video.play", defaultValue: "Play", bundle: .module) }
    static var pause: String { String(localized: "conversation.video.pause", defaultValue: "Pause", bundle: .module) }
    static var skipBack: String { String(localized: "conversation.video.skipBack", defaultValue: "Skip Back 10 Seconds", bundle: .module) }
    static var skipForward: String { String(localized: "conversation.video.skipForward", defaultValue: "Skip Forward 10 Seconds", bundle: .module) }
    static var position: String { String(localized: "conversation.video.position", defaultValue: "Playback Position", bundle: .module) }
}

/// A video's length on its card and in the drawer, as Photos marks a video: white semibold digits
/// with a soft shadow at the bottom leading corner, after a small video glyph.
final class ComposerVideoBadge: UIView {
    private let glyph = UIImageView(image: UIImage(systemName: "video.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)))
    private let label = UILabel()

    var clock: String = "" {
        didSet {
            label.text = clock
            setNeedsLayout()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        glyph.tintColor = .white
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        for view in [glyph, label] as [UIView] {
            view.layer.shadowColor = UIColor.black.cgColor
            view.layer.shadowOpacity = 0.55
            view.layer.shadowRadius = 2
            view.layer.shadowOffset = .zero
            addSubview(view)
        }
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let text = label.sizeThatFits(CGSize(width: 200, height: 20))
        return CGSize(width: 14 + 4 + ceil(text.width), height: max(14, ceil(text.height)))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glyph.frame = CGRect(x: 0, y: (bounds.height - 12) / 2, width: 14, height: 12)
        glyph.contentMode = .scaleAspectFit
        label.frame = CGRect(x: 18, y: 0, width: bounds.width - 18, height: bounds.height)
    }
}

/// A preparing video's card: the poster dimmed under a progress ring (indeterminate until the first
/// fraction arrives), as Messages shows a video it is still getting ready.
final class ComposerVideoProgress: UIView {
    private let track = CAShapeLayer()
    private let ring = CAShapeLayer()
    // system-spinner-ok: Messages video preparation uses the native spinner (Aziz, #81228)
    private let spinner = UIActivityIndicatorView(style: .medium)

    /// 0...1; negative while unknown (the spinner shows).
    var fraction: Double = -1 {
        didSet { update() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = UIColor.black.withAlphaComponent(0.35)
        for layer in [track, ring] {
            layer.fillColor = UIColor.clear.cgColor
            layer.lineWidth = 3
            layer.lineCap = .round
            self.layer.addSublayer(layer)
        }
        track.strokeColor = UIColor.white.withAlphaComponent(0.35).cgColor
        ring.strokeColor = UIColor.white.cgColor
        spinner.color = .white
        addSubview(spinner)
        accessibilityIdentifier = "conversation.composer.videoProgress"
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let diameter: CGFloat = 30
        let box = CGRect(x: bounds.midX - diameter / 2, y: bounds.midY - diameter / 2, width: diameter, height: diameter)
        let path = UIBezierPath(arcCenter: CGPoint(x: box.midX, y: box.midY), radius: diameter / 2, startAngle: -.pi / 2,
                                endAngle: 1.5 * .pi, clockwise: true).cgPath
        track.path = path
        ring.path = path
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    private func update() {
        let known = fraction >= 0
        track.isHidden = !known
        ring.isHidden = !known
        if known {
            spinner.stopAnimating()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ring.strokeEnd = min(1, max(0, fraction))
            CATransaction.commit()
        } else {
            spinner.startAnimating()
        }
        spinner.isHidden = known
    }
}

/// What a video's tile in the transcript draws over its poster: Messages' centered play button, a
/// 34 pt disc, flat inside (the poster under it blurred away, a quarter white over that), with a
/// near-black rounded triangle (``ConversationVideoPreview``; measured from Messages, which draws no
/// length in the bubble: VoiceOver still reads it).
final class ConversationVideoOverlay: UIView {
    private let disc = UIView()
    /// The poster under the disc, blurred: a few pixels of it scaled up. (A blur effect view
    /// draws nothing inside the bubble's mask or a fading flight; this does.)
    private let backdrop = CALayer()
    private let tint = CALayer()
    private let play = CAShapeLayer()
    // system-spinner-ok: Messages video playback loading uses the native spinner (Aziz, #81228)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var backdropKey: BackdropKey?

    private struct BackdropKey: Equatable {
        var poster: ObjectIdentifier
        var rect: CGRect
    }

    /// The tile's picture, for the disc's blur.
    var poster: UIImage? {
        didSet { if poster !== oldValue { setNeedsLayout() } }
    }

    /// The disc's size against the measured 34 pt: the flight back into the bubble draws it larger.
    var scale: CGFloat = 1 {
        didSet { if scale != oldValue { setNeedsLayout() } }
    }

    /// A received video is being read before it plays: the disc spins instead of the triangle.
    var isLoading = false {
        didSet {
            play.isHidden = isLoading
            if isLoading { spinner.startAnimating() } else { spinner.stopAnimating() }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        disc.clipsToBounds = true
        disc.backgroundColor = UIColor(white: 0.35, alpha: 1)
        backdrop.contentsGravity = .resize
        backdrop.magnificationFilter = .linear
        tint.backgroundColor = UIColor.white.withAlphaComponent(ConversationVideoPreview.discTint).cgColor
        play.fillColor = UIColor.black.withAlphaComponent(ConversationVideoPreview.glyphOpacity).cgColor
        for layer in [backdrop, tint, play] { disc.layer.addSublayer(layer) }
        spinner.color = .black
        spinner.hidesWhenStopped = true
        disc.addSubview(spinner)
        addSubview(disc)
        accessibilityIdentifier = "conversation.video.overlay"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        disc.frame = ConversationVideoPreview.discFrame(in: bounds.size, scale: scale)
        disc.layer.cornerRadius = disc.bounds.width / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [backdrop, tint, play] { layer.frame = disc.bounds }
        play.path = ConversationVideoPreview.glyphPath(in: ConversationVideoPreview.glyphFrame(inDisc: disc.bounds.width))
        updateBackdrop()
        CATransaction.commit()
        spinner.center = CGPoint(x: disc.bounds.midX, y: disc.bounds.midY)
        spinner.transform = CGAffineTransform(scaleX: 0.8 * scale, y: 0.8 * scale)
    }

    /// Draws the poster's part under the disc into a few pixels; the layer scales them up smooth.
    private func updateBackdrop() {
        guard let poster, poster.size.width > 0, poster.size.height > 0, bounds.width > 0, bounds.height > 0 else {
            backdrop.contents = nil
            backdropKey = nil
            return
        }
        let unit = ConversationVideoPreview.backdropUnitRect(tile: bounds.size, imageSize: poster.size, scale: scale)
        // The same part of the same poster (a flight changes the size, not the part): keep it.
        let rounded = CGRect(x: (unit.minX * 50).rounded() / 50, y: (unit.minY * 50).rounded() / 50,
                             width: (unit.width * 50).rounded() / 50, height: (unit.height * 50).rounded() / 50)
        let key = BackdropKey(poster: ObjectIdentifier(poster), rect: rounded)
        guard key != backdropKey, unit.width > 0, unit.height > 0 else { return }
        backdropKey = key
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let side: CGFloat = 6
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            context.cgContext.interpolationQuality = .medium
            let width = side / unit.width
            let height = side / unit.height
            poster.draw(in: CGRect(x: -unit.minX * width, y: -unit.minY * height, width: width, height: height))
        }
        backdrop.contents = image.cgImage
    }
}

extension UIViewController {
    /// The topmost controller this one presents (the Photos drawer, a sheet), to present over it.
    var topPresented: UIViewController {
        var top: UIViewController = self
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    /// A picked video that could not be attached: why, in an alert over whatever is up.
    func presentVideoRefused(_ error: ConversationVideoImport.Failure) {
        presentVideoAlert(title: error.title, message: error.message)
    }

    func presentVideoAlert(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: ConversationVideoStrings.ok, style: .default))
        topPresented.present(alert, animated: true)
    }

    /// Plays a video full screen in AVKit's player: the way in for a video that has no poster to
    /// fly out of its bubble (one with a poster opens in the viewer, as a photo does).
    func presentVideoPlayer(url: URL) {
        let player = AVPlayerViewController()
        player.player = StreamingVideo.player(for: url)
        player.view.accessibilityIdentifier = "conversation.video.player"
        #if DEBUG
        if StreamingVideoHUD.isEnabled, let overlay = player.contentOverlayView, let playing = player.player {
            let hud = StreamingVideoHUD()
            hud.attach(playing, url: url)
            hud.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(hud)
            NSLayoutConstraint.activate([
                hud.leadingAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.leadingAnchor, constant: 16),
                hud.trailingAnchor.constraint(lessThanOrEqualTo: overlay.safeAreaLayoutGuide.trailingAnchor, constant: -16),
                hud.topAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.topAnchor, constant: 56),
            ])
        }
        #endif
        present(player, animated: true) { player.player?.play() }
    }
}
#endif
