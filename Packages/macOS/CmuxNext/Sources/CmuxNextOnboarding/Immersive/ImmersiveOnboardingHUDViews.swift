import AppKit
import CmuxNextDesign
import QuartzCore

extension NSShadow {
    /// A tour pill's shadow, given to the view (`NSView.shadow`): AppKit owns a backing layer's shadow and zeroes a
    /// `shadowOpacity` written to the layer when the view enters its superview, so the pills drew without one.
    fileprivate static func onboardingPill(radius: CGFloat, drop: CGFloat) -> NSShadow {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
        shadow.shadowBlurRadius = radius
        shadow.shadowOffset = NSSize(width: 0, height: -drop)
        return shadow
    }
}

/// Screen Studio / Keycastr-style transient white keystroke HUD (pure AppKit).
@MainActor
final class KeystrokeHUDNSView: NSView {
    private struct PillLayoutKey: Equatable {
        let boundsSize: NSSize
        let keysSize: NSSize
        let descSize: NSSize
        let hasLabel: Bool
    }

    private struct StateKey: Equatable {
        let visible: Bool
        let popped: Bool
        let pillBounds: NSRect
    }

    let pill = NSView()
    private var pillShadowCache = ShadowPathCache()
    private let keysLabel = NSTextField(labelWithString: "")
    private let divider = NSView()
    private let descLabel = NSTextField(labelWithString: "")
    private(set) var cachedContent: (keys: String, label: String)?
    private var appliedPillLayoutKey: PillLayoutKey?
    private var appliedStateKey: StateKey?
    var pillLayoutCount = 0
    var stateApplyCount = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        pill.wantsLayer = true
        pill.layer?.cornerRadius = 15
        pill.layer?.cornerCurve = .continuous
        pill.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.88).cgColor // colour-allow: approved immersive onboarding studio palette
        pill.layer?.borderWidth = 0.85
        pill.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        pill.shadow = .onboardingPill(radius: 20, drop: 8)
        pill.layer?.opacity = 0
        addSubview(pill)

        let baseFont = NSFont.systemFont(ofSize: TypeScale.Base.heading, weight: .semibold)
        let roundedDesc = baseFont.fontDescriptor.withDesign(.rounded) ?? baseFont.fontDescriptor
        keysLabel.font = NSFont(descriptor: roundedDesc, size: TypeScale.Base.heading) ?? baseFont
        keysLabel.textColor = .white
        pill.addSubview(keysLabel)

        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.20).cgColor
        pill.addSubview(divider)

        descLabel.font = .systemFont(ofSize: TypeScale.Base.field, weight: .regular)
        descLabel.textColor = NSColor.white.withAlphaComponent(0.72)
        pill.addSubview(descLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        layoutPill()
    }

    func setContent(keys: String, label: String) {
        if cachedContent?.keys == keys, cachedContent?.label == label { return }
        cachedContent = (keys, label)
        let attr = NSAttributedString(
            string: keys,
            attributes: [.font: keysLabel.font as Any, .foregroundColor: NSColor.white, .kern: 1.2]
        )
        keysLabel.attributedStringValue = attr
        keysLabel.sizeToFit()
        descLabel.stringValue = label
        let hasLabel = !label.isEmpty
        if hasLabel { descLabel.sizeToFit() }
        if divider.isHidden != !hasLabel { divider.isHidden = !hasLabel }
        if descLabel.isHidden != !hasLabel { descLabel.isHidden = !hasLabel }
        layoutPill()
    }

    private func place(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    private func layoutPill() {
        let hasLabel = !descLabel.isHidden
        let key = PillLayoutKey(
            boundsSize: bounds.size,
            keysSize: keysLabel.frame.size,
            descSize: hasLabel ? descLabel.frame.size : .zero,
            hasLabel: hasLabel
        )
        guard appliedPillLayoutKey != key else { return }
        appliedPillLayoutKey = key
        pillLayoutCount += 1

        let padX: CGFloat = 20, padY: CGFloat = 12, spacing: CGFloat = 13
        let contentW = keysLabel.frame.width + (hasLabel ? spacing + 1 + spacing + descLabel.frame.width : 0)
        let contentH = max(keysLabel.frame.height, hasLabel ? descLabel.frame.height : 0)
        let pillW = contentW + padX * 2, pillH = contentH + padY * 2
        place(pill, NSRect(x: (bounds.width - pillW) * 0.5, y: (bounds.height - pillH) * 0.5, width: pillW, height: pillH))
        if let pillLayer = pill.layer { pillShadowCache.update(layer: pillLayer, active: true, rect: pill.bounds, cornerRadius: 15) }

        var x = padX
        place(keysLabel, NSRect(x: x, y: (pillH - keysLabel.frame.height) * 0.5, width: keysLabel.frame.width, height: keysLabel.frame.height))
        x += keysLabel.frame.width
        if hasLabel {
            x += spacing
            place(divider, NSRect(x: x, y: (pillH - 18) * 0.5, width: 1, height: 18))
            x += 1 + spacing
            place(descLabel, NSRect(x: x, y: (pillH - descLabel.frame.height) * 0.5, width: descLabel.frame.width, height: descLabel.frame.height))
        }
    }

    func setState(visible: Bool, popped: Bool, duration: CFTimeInterval) {
        guard let layer = pill.layer else { return }
        let key = StateKey(visible: visible, popped: popped, pillBounds: pill.bounds)
        guard appliedStateKey != key else { return }
        appliedStateKey = key
        stateApplyCount += 1

        let scale: CGFloat = visible ? (popped ? 1.055 : 1.0) : 0.93
        let yOff: CGFloat = visible ? 0 : -7
        let targetOp: Float = visible ? 1 : 0
        let cx = pill.bounds.midX
        let cy = pill.bounds.midY
        var t = CATransform3DTranslate(CATransform3DIdentity, cx, cy + yOff, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.borderColor = NSColor.white.withAlphaComponent(popped ? 0.36 : 0.18).cgColor
        if duration > 0.001 {
            let opA = CABasicAnimation(keyPath: "opacity") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            opA.fromValue = layer.presentation()?.opacity ?? layer.opacity
            opA.toValue = targetOp
            opA.duration = duration
            opA.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            layer.add(opA, forKey: "hud.opacity")

            let trA = CABasicAnimation(keyPath: "transform") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            trA.fromValue = layer.presentation()?.transform ?? layer.transform
            trA.toValue = t
            trA.duration = duration
            trA.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            layer.add(trA, forKey: "hud.transform")
        }
        layer.opacity = targetOp
        layer.transform = t
        CATransaction.commit()
    }
}

/// Pure AppKit Beat 4 sidebar row highlight + bouncing monochrome pointer pill.
@MainActor
final class SidebarClickPointerNSView: NSView {
    private struct LayoutKey: Equatable {
        let boundsSize: NSSize
        let sidebarWidth: CGFloat
        let rowHeight: CGFloat
    }

    private struct AppearanceKey: Equatable {
        let isNudged: Bool
        let shakeHighlight: Bool
    }

    private let ringView = NSView()
    let pillView = NSView()
    private var pillShadowCache = ShadowPathCache()
    private let arrowView = NSImageView()
    private let textLabel = NSTextField(labelWithString: "")
    private let keycapView = NSView()
    private let keycapLabel = NSTextField(labelWithString: "⇧ ⌘ U")

    private var sidebarWidth: CGFloat = 222
    private var rowHeight: CGFloat = 32
    private var isActive = false
    private var isNudged = false
    private var shakeHighlight = false
    private var shakeTask: Task<Void, Never>?
    private var appliedLayoutKey: LayoutKey?
    private var appliedAppearanceKey: AppearanceKey?
    var layoutApplyCount = 0
    var appearanceApplyCount = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        ringView.wantsLayer = true
        ringView.layer?.cornerRadius = 8
        ringView.layer?.cornerCurve = .continuous
        addSubview(ringView)

        pillView.wantsLayer = true
        pillView.layer?.backgroundColor = NSColor(white: 0.11, alpha: 0.95).cgColor // colour-allow: approved immersive onboarding studio palette
        pillView.shadow = .onboardingPill(radius: 14, drop: 5)
        addSubview(pillView)

        if let img = NSImage(systemSymbolName: "arrow.left", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: TypeScale.Base.caption, weight: .semibold)) {
            arrowView.image = img
            arrowView.contentTintColor = NSColor.white.withAlphaComponent(0.86)
        }
        pillView.addSubview(arrowView)

        let bodyFont = NSFont.systemFont(ofSize: TypeScale.Base.detail, weight: .regular)
        let boldFont = NSFont.systemFont(ofSize: TypeScale.Base.detail, weight: .semibold)
        let attr = NSMutableAttributedString(string: "Click ", attributes: [.font: bodyFont, .foregroundColor: NSColor.white.withAlphaComponent(0.84)])
        attr.append(NSAttributedString(string: "checkout-api", attributes: [.font: boldFont, .foregroundColor: NSColor.white.withAlphaComponent(0.98)]))
        attr.append(NSAttributedString(string: " to open its notification", attributes: [.font: bodyFont, .foregroundColor: NSColor.white.withAlphaComponent(0.84)]))
        textLabel.attributedStringValue = attr
        textLabel.sizeToFit()
        pillView.addSubview(textLabel)

        keycapView.wantsLayer = true
        keycapView.layer?.cornerRadius = 6
        keycapView.layer?.cornerCurve = .continuous
        keycapView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
        keycapView.layer?.borderWidth = 0.75
        keycapView.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        let capBase = NSFont.systemFont(ofSize: TypeScale.Base.caption, weight: .semibold)
        let capDesc = capBase.fontDescriptor.withDesign(.rounded) ?? capBase.fontDescriptor
        keycapLabel.font = NSFont(descriptor: capDesc, size: TypeScale.Base.caption) ?? capBase
        keycapLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        keycapLabel.sizeToFit()
        keycapView.addSubview(keycapLabel)
        pillView.addSubview(keycapView)

        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func place(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    override func layout() {
        super.layout()
        let key = LayoutKey(boundsSize: bounds.size, sidebarWidth: sidebarWidth, rowHeight: rowHeight)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        layoutApplyCount += 1

        let ringW = max(80, sidebarWidth - 16)
        place(ringView, NSRect(x: 8, y: (bounds.height - rowHeight) * 0.5, width: ringW, height: rowHeight))

        let capW = keycapLabel.frame.width + 14, capH = keycapLabel.frame.height + 6
        let arrowSide: CGFloat = 14, padX: CGFloat = 13, padY: CGFloat = 7, gap: CGFloat = 8
        let pillW = padX + arrowSide + gap + textLabel.frame.width + gap + capW + padX
        let pillH = max(textLabel.frame.height, capH) + padY * 2
        let pillX = 8 + ringW + 12
        place(pillView, NSRect(x: pillX, y: (bounds.height - pillH) * 0.5, width: pillW, height: pillH))
        let pillRadius = pillH * 0.5
        if pillView.layer?.cornerRadius != pillRadius { pillView.layer?.cornerRadius = pillRadius }
        if let pillLayer = pillView.layer { pillShadowCache.update(layer: pillLayer, active: true, rect: pillView.bounds, cornerRadius: pillRadius) }

        var x = padX
        place(arrowView, NSRect(x: x, y: (pillH - arrowSide) * 0.5, width: arrowSide, height: arrowSide))
        x += arrowSide + gap
        place(textLabel, NSRect(x: x, y: (pillH - textLabel.frame.height) * 0.5, width: textLabel.frame.width, height: textLabel.frame.height))
        x += textLabel.frame.width + gap
        place(keycapView, NSRect(x: x, y: (pillH - capH) * 0.5, width: capW, height: capH))
        place(keycapLabel, NSRect(x: 7, y: 3, width: keycapLabel.frame.width, height: keycapLabel.frame.height))
    }

    func setMetrics(sidebarWidth: CGFloat, rowHeight: CGFloat) {
        guard self.sidebarWidth != sidebarWidth || self.rowHeight != rowHeight else { return }
        self.sidebarWidth = sidebarWidth
        self.rowHeight = rowHeight
        needsLayout = true
    }

    func setStyle(isActive: Bool, isNudged: Bool) {
        guard self.isActive != isActive || self.isNudged != isNudged else { return }
        let activeChanged = (self.isActive != isActive)
        self.isActive = isActive
        self.isNudged = isNudged
        applyAppearance()
        if activeChanged {
            updateBounceAnimation()
        }
    }

    func triggerShake() {
        shakeTask?.cancel()
        shakeTask = Task { [weak self] in
            guard let self else { return }
            self.shakeHighlight = true
            self.applyAppearance()
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = self.ringView.layer {
                let anim = CAKeyframeAnimation(keyPath: "transform") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                let offsets: [CGFloat] = [0, -6, 6, -4.5, 4.5, -2.5, 2, 0]
                anim.values = offsets.map { NSValue(caTransform3D: CATransform3DMakeTranslation($0, 0, 0)) }
                anim.duration = 0.34 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                layer.add(anim, forKey: "sidebarRing.shake")
                await OnboardingClock.pause(milliseconds: 460)
            } else {
                await OnboardingClock.pause(milliseconds: 360)
            }
            guard !Task.isCancelled else { return }
            self.shakeHighlight = false
            self.applyAppearance()
        }
    }

    private func applyAppearance() {
        let key = AppearanceKey(isNudged: isNudged, shakeHighlight: shakeHighlight)
        guard appliedAppearanceKey != key else { return }
        appliedAppearanceKey = key
        appearanceApplyCount += 1

        let emphasized = isNudged || shakeHighlight
        ringView.layer?.borderColor = NSColor.white.withAlphaComponent(shakeHighlight ? 0.85 : (emphasized ? 0.68 : 0.28)).cgColor
        ringView.layer?.borderWidth = shakeHighlight ? 1.6 : (emphasized ? 1.5 : 1.0)
        ringView.layer?.backgroundColor = NSColor.white.withAlphaComponent(shakeHighlight ? 0.12 : (emphasized ? 0.09 : 0.04)).cgColor
        pillView.layer?.borderColor = NSColor.white.withAlphaComponent(emphasized ? 0.65 : 0.24).cgColor
        pillView.layer?.borderWidth = emphasized ? 1.25 : 0.8
    }

    private func updateBounceAnimation() {
        pillView.layer?.removeAnimation(forKey: "sidebarPill.bounce")
        guard isActive, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = pillView.layer else { return }
        let anim = CABasicAnimation(keyPath: "transform") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        anim.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        anim.toValue = NSValue(caTransform3D: CATransform3DMakeTranslation(7, 0, 0))
        anim.duration = 0.78 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        layer.add(anim, forKey: "sidebarPill.bounce")
    }
}
