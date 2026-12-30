import AppKit
import CmuxNextDesign

/// "View only: high latency" under the toolbar, with "Control Anyway". The
/// picture stays visible: view mode works on a slow path.
final class RemoteLatencyBanner: NSView {
    var onControlAnyway: (() -> Void)?

    let surface = Glass.makeOverlayPanel(cornerRadius: Metrics.buttonContainer(padding: 10).outerRadius, tone: .neutralGlass(.transient))
    private let icon = RemoteChrome.symbol("exclamationmark.triangle.fill", size: 15)
    private let title = RemoteChrome.label(RemoteViewStrings.latencyTitle, size: 12.5, weight: .semibold)
    private let detail = RemoteChrome.label("", size: 11.5)
    struct DetailKey: Equatable {
        let rtt: Int
        let path: RemotePath?
        let limit: Int
        let bundleID: ObjectIdentifier
    }

    struct PaintKey: Equatable {
        let primary: CGColor
        let secondary: CGColor
        let attention: CGColor
        let selection: CGColor
        let hover: CGColor
    }

    private let button = RemoteChromeButton(title: RemoteViewStrings.controlAnyway)
    private let row: NSStackView
    private(set) var appliedDetailKey: DetailKey?
    private(set) var appliedPaintKey: PaintKey?

    override init(frame: NSRect) {
        let text = NSStackView(views: [title, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        row = RemoteChrome.row([icon, text, button], spacing: 12, insets: NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 10))
        row.setCustomSpacing(18, after: text)
        super.init(frame: frame)
        surface.contentView.addSubview(row)
        surface.translatesAutoresizingMaskIntoConstraints = true
        surface.autoresizingMask = [.width, .height]
        addSubview(surface)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: surface.contentView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: surface.contentView.trailingAnchor),
            row.topAnchor.constraint(equalTo: surface.contentView.topAnchor),
            row.bottomAnchor.constraint(equalTo: surface.contentView.bottomAnchor),
        ])
        button.onPress = { [weak self] in self?.onControlAnyway?() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var fittingContentSize: NSSize { row.fittingSize }

    override func layout() {
        super.layout()
        if surface.frame != bounds { surface.frame = bounds }
        if surface.cornerRadius != Metrics.buttonContainer(padding: 10).outerRadius {
            surface.cornerRadius = Metrics.buttonContainer(padding: 10).outerRadius
        }
    }

    func update(state: RemotePaneState, colors: RemotePaneColors) {
        let rtt = state.status?.rttMs ?? 0
        let remotePath = state.status?.path
        let detailKey = DetailKey(rtt: rtt, path: remotePath, limit: state.interactiveMaxRttMs, bundleID: ObjectIdentifier(Bundle.localizedModule))
        if appliedDetailKey != detailKey {
            let path = remotePath.map { RemoteViewStrings.path($0) } ?? ""
            detail.stringValue = RemoteViewStrings.latencyDetail(rtt: rtt, path: path, limit: state.interactiveMaxRttMs)
            appliedDetailKey = detailKey
        }
        performWithTheme {
            let paintKey = PaintKey(
                primary: colors.textPrimary.cgColor,
                secondary: colors.textSecondary.cgColor,
                attention: colors.attention.cgColor,
                selection: colors.selectionFill.cgColor,
                hover: colors.hoverFill.cgColor
            )
            if appliedPaintKey != paintKey {
                title.textColor = colors.textPrimary
                detail.textColor = colors.textSecondary
                icon.contentTintColor = colors.attention
                button.apply(text: colors.textPrimary, hover: colors.selectionFill, fill: colors.hoverFill)
                appliedPaintKey = paintKey
            }
        }
    }
}
