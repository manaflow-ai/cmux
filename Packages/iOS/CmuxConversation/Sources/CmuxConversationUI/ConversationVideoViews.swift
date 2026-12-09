#if canImport(UIKit)
import AVKit
import CmuxConversationCore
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

/// What a video's tile in the transcript draws over its poster: Messages' centered play disc (a
/// translucent blur with a white triangle) and the length at the bottom leading corner.
final class ConversationVideoOverlay: UIView {
    private let disc = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let play = UIImageView(image: UIImage(systemName: "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)))
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let badge = ComposerVideoBadge()

    /// A received video is being read before it plays: the disc spins instead of the triangle.
    var isLoading = false {
        didSet {
            play.isHidden = isLoading
            if isLoading { spinner.startAnimating() } else { spinner.stopAnimating() }
        }
    }

    var clock: String? {
        didSet {
            badge.clock = clock ?? ""
            badge.isHidden = clock == nil
            setNeedsLayout()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        disc.clipsToBounds = true
        play.tintColor = .white
        play.contentMode = .center
        disc.contentView.addSubview(play)
        spinner.color = .white
        spinner.hidesWhenStopped = true
        disc.contentView.addSubview(spinner)
        addSubview(disc)
        addSubview(badge)
        accessibilityIdentifier = "conversation.video.overlay"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let diameter: CGFloat = 48
        disc.frame = CGRect(x: bounds.midX - diameter / 2, y: bounds.midY - diameter / 2, width: diameter, height: diameter)
        disc.layer.cornerRadius = diameter / 2
        // The triangle sits a little right of center, as the eye expects.
        play.frame = disc.bounds.offsetBy(dx: 2, dy: 0)
        spinner.center = CGPoint(x: disc.bounds.midX, y: disc.bounds.midY)
        let size = badge.sizeThatFits(bounds.size)
        badge.frame = CGRect(x: 12, y: bounds.height - 10 - size.height, width: size.width, height: size.height)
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

    /// Plays a video full screen (AVKit's player, its own controls and Picture in Picture).
    func presentVideoPlayer(url: URL) {
        let player = AVPlayerViewController()
        player.player = AVPlayer(url: url)
        player.view.accessibilityIdentifier = "conversation.video.player"
        present(player, animated: true) { player.player?.play() }
    }
}
#endif
