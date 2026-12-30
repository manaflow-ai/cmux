import AppKit
import CmuxNextDesign

/// The upstream media indicator (C4b consent contract): one row per kind
/// that holds consent, in the theme accent, each with a Stop control that
/// revokes at once. Always visible while a kind is active (never hover-only).
final class RemoteUpstreamIndicator: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct UpdateKey: Equatable {
        let kinds: [RemoteUpstreamKind]
        let separator: ColorKey
        let accent: ColorKey
        let textPrimary: ColorKey
        let hoverFill: ColorKey
    }

    var onStop: ((RemoteUpstreamKind) -> Void)?

    let surface = Glass.makeOverlayPanel(cornerRadius: Metrics.capsuleRadius(CGSize(width: RemoteUpstreamIndicator.height, height: RemoteUpstreamIndicator.height)), tone: .neutralGlass(.transient))
    private let row = RemoteChrome.row([], spacing: 8, insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 4))
    private var appliedUpdateKey: UpdateKey?
    var onUpdateRebuild: (@MainActor () -> Void)?

    static let height: CGFloat = 30

    override init(frame: NSRect) {
        super.init(frame: frame)
        surface.contentView.addSubview(row)
        surface.translatesAutoresizingMaskIntoConstraints = true
        surface.autoresizingMask = [.width, .height]
        addSubview(surface)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: surface.contentView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: surface.contentView.trailingAnchor),
            row.centerYAnchor.constraint(equalTo: surface.contentView.centerYAnchor),
        ])
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var fittingWidth: CGFloat { row.fittingSize.width }

    override func layout() {
        super.layout()
        if surface.frame != bounds { surface.frame = bounds }
    }

    func update(kinds: [RemoteUpstreamKind], colors: RemotePaneColors) {
        let nextHidden = kinds.isEmpty
        if isHidden != nextHidden { isHidden = nextHidden }
        let key: UpdateKey?
        if let sepKey = ColorKey(colors.separator),
           let accentKey = ColorKey(colors.accent),
           let primaryKey = ColorKey(colors.textPrimary),
           let hoverKey = ColorKey(colors.hoverFill) {
            key = UpdateKey(kinds: kinds, separator: sepKey, accent: accentKey, textPrimary: primaryKey, hoverFill: hoverKey)
        } else {
            key = nil
        }
        if let key, appliedUpdateKey == key { return }
        appliedUpdateKey = key
        for view in row.arrangedSubviews {
            row.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for (index, kind) in kinds.enumerated() {
            if index > 0 {
                let divider = RemoteChrome.divider()
                divider.layer?.backgroundColor = colors.separator.cgColor
                row.addArrangedSubview(divider)
            }
            let icon = RemoteChrome.symbol(RemoteUpstreamIndicator.symbol(kind), size: 12)
            icon.contentTintColor = colors.accent
            let label = RemoteChrome.label(RemoteViewStrings.sharing(kind), size: 12, weight: .medium)
            label.textColor = colors.textPrimary
            let stop = RemoteChromeButton(title: RemoteViewStrings.stop, height: 22)
            stop.apply(text: colors.accent, hover: colors.hoverFill)
            stop.setAccessibilityLabel(RemoteViewStrings.stopSharing(kind))
            stop.onPress = { [weak self] in self?.onStop?(kind) }
            row.addArrangedSubview(icon)
            row.addArrangedSubview(label)
            row.addArrangedSubview(stop)
            row.setCustomSpacing(5, after: icon)
        }
        setAccessibilityLabel(kinds.map(RemoteViewStrings.sharing).joined(separator: ", "))
        onUpdateRebuild?()
        needsLayout = true
    }

    /// The SF Symbol of a kind (toolbar buttons and indicator).
    static func symbol(_ kind: RemoteUpstreamKind) -> String {
        switch kind {
        case .microphone: "mic.fill"
        case .camera: "video.fill"
        case .screen: "rectangle.on.rectangle"
        }
    }
}
