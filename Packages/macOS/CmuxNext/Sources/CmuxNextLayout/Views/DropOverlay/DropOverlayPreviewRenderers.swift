import AppKit
import CmuxNextDesign

/// `splitPreview`: the panes the drop creates, at their final sizes. The
/// incoming pane is glass with the label; the existing pane keeps an
/// outline, so the user sees both halves and the gap between them. A
/// center or column drop shows the incoming pane only.
final class SplitPreviewRenderer: DropOverlayRenderer {
    private struct AppliedFrameKey: Equatable {
        let incomingRect: CGRect
        let existingRect: CGRect?
        let cornerRadius: CGFloat
        let existingOpacity: Float
    }

    private struct AppliedThemeKey: Equatable {
        let tokens: ThemeTokens
        let tunableColor: TunableColor
        let dashSpace: CGFloat
        let appearanceName: NSAppearance.Name
        let increaseContrast: Bool
    }

    let style = DropOverlayStyle.splitPreview
    let view = DropOverlayRenderers.container()
    let existing = DropOverlayRenderers.shape()
    private let incoming: OverlaySurfaceView
    private let label = DropOverlayLabel()
    private var appliedFrameKey: AppliedFrameKey?
    private var appliedThemeKey: AppliedThemeKey?
    private(set) var frameApplyCount = 0
    private(set) var themeApplyCount = 0

    init(material: OverlayMaterial?) {
        incoming = OverlaySurfaceView(material: material)
        view.layer?.addSublayer(existing)
        view.addSubview(incoming)
        view.addSubview(label.field)
    }

    var material: OverlayMaterial? { incoming.material }
    func pinMaterial(_ material: OverlayMaterial?) { incoming.materialOverride = material }

    func update(_ frame: DropOverlayFrame) {
        let split = DropOverlayGeometry.splitPreview(region: frame.region, zone: frame.zone,
                                                     gap: CGFloat(DropOverlayTunables.splitGap.value))
        // A floating target (no pane chrome, column gap) keeps its own rect.
        let incomingRect = frame.zone.splits ? split.incoming : frame.target
        let existingOpacity = Float(DropOverlayTunables.splitExistingOpacity.value)
        let frameKey = AppliedFrameKey(
            incomingRect: incomingRect,
            existingRect: split.existing,
            cornerRadius: frame.cornerRadius,
            existingOpacity: existingOpacity
        )
        let hasExistingLayerState = split.existing == nil || existing.path != nil
        if appliedFrameKey != frameKey || !hasExistingLayerState {
            if incoming.frame != incomingRect { incoming.frame = incomingRect }
            if incoming.cornerRadius != frame.cornerRadius { incoming.cornerRadius = frame.cornerRadius }
            Motion.panes.transaction(nil) {
                if let rect = split.existing {
                    existing.path = DropOverlayGeometry.roundedRect(rect.insetBy(dx: 0.5, dy: 0.5), frame.cornerRadius)
                    existing.opacity = existingOpacity
                } else {
                    existing.opacity = 0
                }
            }
            appliedFrameKey = frameKey
            frameApplyCount += 1
        }
        label.place(in: incomingRect, frame: frame)
    }

    func applyTheme() {
        let tunableColor = DropOverlayTunables.color.value
        let dashSpace = Metrics.space2
        let themeKey = AppliedThemeKey(
            tokens: view.themeTokens,
            tunableColor: tunableColor,
            dashSpace: dashSpace,
            appearanceName: view.effectiveAppearance.name,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        )
        if appliedThemeKey != themeKey || existing.strokeColor == nil || existing.fillColor == nil {
            view.performWithTheme {
                let line = Palette.tunable(tunableColor)
                existing.strokeColor = line.cgColor
                existing.fillColor = line.withAlphaComponent(line.alphaComponent * 0.08).cgColor
                existing.lineWidth = 1
                let dash = NSNumber(value: Double(dashSpace))
                existing.lineDashPattern = [dash, dash]
                label.applyTheme(Palette.textPrimary)
            }
            appliedThemeKey = themeKey
            themeApplyCount += 1
        }
        incoming.applyTheme()
    }
}

/// `tabGhost`: a glass tab pill where the tab will sit in the destination
/// pane's strip, over a faint tint of the target.
final class TabGhostRenderer: DropOverlayRenderer {
    private struct AppliedFrameKey: Equatable {
        let target: CGRect
        let cornerRadius: CGFloat
        let ghostOpacity: Float
        let pillRect: CGRect
        let pillRadius: CGFloat
    }

    private struct AppliedThemeKey: Equatable {
        let tokens: ThemeTokens
        let tunableColor: TunableColor
        let appearanceName: NSAppearance.Name
        let increaseContrast: Bool
    }

    let style = DropOverlayStyle.tabGhost
    let view = DropOverlayRenderers.container()
    let tint = DropOverlayRenderers.shape()
    private let pill: OverlaySurfaceView
    private let icon = NSImageView()
    private let label = ChromeLabel(labelWithString: "")
    private var appliedFrameKey: AppliedFrameKey?
    private var appliedThemeKey: AppliedThemeKey?
    private(set) var frameApplyCount = 0
    private(set) var themeApplyCount = 0

    init(material: OverlayMaterial?) {
        pill = OverlaySurfaceView(material: material)
        view.layer?.addSublayer(tint)
        icon.image = DropOverlayGlyph.image(.workspaceNew)
        label.font = Typography.bodyEmphasized
        label.lineBreakMode = .byTruncatingTail
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.spacing = Metrics.space3
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = pill.contentView
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Metrics.tabContentLeadingInset),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -Metrics.space4),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        view.addSubview(pill)
    }

    var material: OverlayMaterial? { pill.material }
    func pinMaterial(_ material: OverlayMaterial?) { pill.materialOverride = material }

    func update(_ frame: DropOverlayFrame) {
        let inset = max(0, (Metrics.tabStripHeight - Metrics.tabHeight) / 2) + Metrics.tabBackgroundInset
        let rect = DropOverlayGeometry.tabPill(target: frame.target, width: CGFloat(DropOverlayTunables.ghostWidth.value),
                                               height: Metrics.tabHeight, inset: max(inset, Metrics.space1))
        let pillRadius = Metrics.itemCornerRadius
        let ghostOpacity = Float(DropOverlayTunables.ghostRegionOpacity.value)
        let frameKey = AppliedFrameKey(
            target: frame.target,
            cornerRadius: frame.cornerRadius,
            ghostOpacity: ghostOpacity,
            pillRect: rect,
            pillRadius: pillRadius
        )
        if appliedFrameKey != frameKey || tint.path == nil {
            Motion.panes.transaction(nil) {
                tint.path = DropOverlayGeometry.roundedRect(frame.target, frame.cornerRadius)
                tint.opacity = ghostOpacity
            }
            if pill.frame != rect { pill.frame = rect }
            if pill.cornerRadius != pillRadius { pill.cornerRadius = pillRadius }
            appliedFrameKey = frameKey
            frameApplyCount += 1
        }
        let bodyFont = Typography.bodyEmphasized
        if label.font != bodyFont { label.font = bodyFont }
        if label.stringValue != frame.label { label.stringValue = frame.label }
        let hidden = !frame.showsLabel || frame.label.isEmpty
        if label.isHidden != hidden { label.isHidden = hidden }
    }

    func applyTheme() {
        let tunableColor = DropOverlayTunables.color.value
        let themeKey = AppliedThemeKey(
            tokens: view.themeTokens,
            tunableColor: tunableColor,
            appearanceName: view.effectiveAppearance.name,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        )
        if appliedThemeKey != themeKey || tint.fillColor == nil {
            view.performWithTheme {
                tint.fillColor = Palette.tunable(tunableColor).cgColor
                label.textColor = Palette.textPrimary
                icon.contentTintColor = Palette.textSecondary
            }
            appliedThemeKey = themeKey
            themeApplyCount += 1
        }
        pill.applyTheme()
    }
}
