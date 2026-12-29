import AppKit
import CmuxNextCompat
import CmuxNextDesign
import Observation

/// Re-runs `render` whenever any observable property it read changes.
/// Changes made in one main-actor turn coalesce into one render.
final class ObservationLoop {
    private let render: () -> Void
    private var isActive = true
    private let site: ObservationSite
    /// The number of the last tracking this loop armed. One write can call a tracking's `onChange` twice: the tracking
    /// read two values, and the will-set of one changes the other (a `TokenMemo` drops on a setting and bumps its
    /// signal). Each call queues a re-arm, and only the first re-arm of that tracking runs, so the loop keeps one
    /// tracking armed. When every call armed one, the armed trackings doubled at each such write, and a few density
    /// changes kept the main thread busy for minutes.
    private var armedTracking = 0
    /// The armed registration: cancelled by ``cancel()``, a new arming and the loop's end. A loop cancelled on every
    /// rebind (a browser tab switch: the chrome's, toolbar's and page load loops) left it in every registrar its last
    /// render read, the old tab's state and the app's settings, until one of them changed.
    private var registration: CancellableTracking.Held?

    init(_ render: @escaping () -> Void, fileID: StaticString = #fileID, line: UInt = #line) {
        self.render = render
        site = ObservationSite(fileID: fileID, line: line)
        arm()
    }

    func cancel() {
        isActive = false
        registration = nil // its end cancels it
    }

    private func arm() {
        guard isActive else { return }
        armedTracking &+= 1
        let tracking = armedTracking, instance = ObjectIdentifier(self)
        registration = nil
        registration = site.tracking {
            CancellableTracking.track {
                render()
            } onChange: { [weak self, site] in
                site.woke()
                ObservationWakes.record(site: site, instance: instance)
                Task { @MainActor in self?.rearm(after: tracking) }
            }
        }.registration.held
    }

    private func rearm(after tracking: Int) {
        guard tracking == armedTracking else { return }
        arm()
    }
}

/// Backing for glass overlays that sit over web content. Glass alone picks
/// up the page's colors, which leaves text illegible on bright pages in dark
/// mode, so overlays add a neutral gray veil under their content. The
/// opaque Reduce Transparency fill needs no veil; it shows unchanged.
final class OverlayBackingView: NSView {
    private struct AppliedLayerKey: Equatable {
        let isOpaque: Bool
        let elevated: ThemeRGB
        let scale: CGFloat
    }

    private var appliedLayerKey: AppliedLayerKey?
    var onUpdateLayer: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let isOpaque = enclosingOverlayMaterial == .opaque
        let scale = window?.backingScaleFactor ?? 2
        let key = AppliedLayerKey(isOpaque: isOpaque, elevated: themeTokens.elevatedBackground, scale: scale)
        if appliedLayerKey == key { return }
        performWithTheme {
            layer?.backgroundColor = isOpaque
                ? NSColor.clear.cgColor
                : Palette.elevatedBackground.withAlphaComponent(0.64).cgColor
        }
        appliedLayerKey = key
        onUpdateLayer?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }
}
