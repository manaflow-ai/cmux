import AppKit
import CmuxNextDesign

/// "● direct · 4 ms": the path and its live RTT, in a capsule.
final class RemotePathBadgeView: NSView {
    private struct ColorKey: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            r = srgb.redComponent
            g = srgb.greenComponent
            b = srgb.blueComponent
            a = srgb.alphaComponent
        }
    }

    private struct UpdateKey: Equatable {
        let text: String
        let textColor: ColorKey
        let backgroundColor: ColorKey
        let dotColor: ColorKey
    }

    private let dot = CALayer()
    private let label = RemoteChrome.label("", size: 11.5, weight: .medium, mono: true)
    static let height: CGFloat = 22
    private var appliedUpdateKey: UpdateKey?
    private var appliedDotFrame: CGRect?
    var updateApplyCount = 0
    var dotLayoutCount = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = Metrics.capsuleRadius(CGSize(width: Self.height, height: Self.height))
        dot.cornerRadius = Metrics.capsuleRadius(CGSize(width: 7, height: 7))
        layer?.addSublayer(dot)
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The path a session last reported live, drawn again while a connect is under its quiet time.
    private var lastPathText: String?

    /// `connectionQuiet`: a connect or reconnect is still under its quiet time (``RemotePaneState/quietConnecting``,
    /// held for `QuietHold.comingUpDelay` or `QuietHold.connectionDelay`): the badge keeps the last path it showed, or shows no word, instead of "connecting".
    func update(status: RemoteViewStatus?, ended: Bool, connectionQuiet: Bool = false, colors: RemotePaneColors) {
        let text: String
        if ended {
            text = RemoteViewStrings.statusEnded
        } else if let status, status.state != .connecting {
            let path = RemoteViewStrings.path(status.path)
            text = status.rttMs.map { "\(path) · \(RemoteViewStrings.milliseconds($0))" } ?? path
            lastPathText = path
        } else if connectionQuiet {
            text = lastPathText ?? ""
        } else {
            text = RemoteViewStrings.statusConnecting
        }
        let dotColor = ended ? colors.textTertiary : colors.dot(for: status?.path)
        let key = UpdateKey(
            text: text,
            textColor: ColorKey(colors.textSecondary),
            backgroundColor: ColorKey(colors.hoverFill),
            dotColor: ColorKey(dotColor)
        )
        guard appliedUpdateKey != key else { return }
        let textChanged = appliedUpdateKey?.text != text
        appliedUpdateKey = key
        updateApplyCount += 1

        if label.stringValue != text { label.stringValue = text }
        label.textColor = colors.textSecondary
        layer?.backgroundColor = colors.hoverFill.cgColor
        dot.backgroundColor = dotColor.cgColor
        if textChanged {
            setAccessibilityLabel(text)
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        let nextFrame = CGRect(x: 8, y: (bounds.height - 7) / 2, width: 7, height: 7)
        guard appliedDotFrame != nextFrame else { return }
        appliedDotFrame = nextFrame
        dotLayoutCount += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.frame = nextFrame
        CATransaction.commit()
    }
}
