import AppKit
import CmuxNextDesign
import CmuxNextCompat

/// View-owned render cache for ``UpdatedCardView``: persistent rim-mask ``CAShapeLayer``s,
/// reusable note TextKit stack, and value-typed cache keys.
@MainActor
final class UpdatedCardRenderCache {
    struct MeasureKey: Equatable {
        var width: CGFloat
        var headline: String
        var copied: Bool
        var area: String?
        var line: String
        var loading: Bool
        var uiScale: CGFloat
        var titleSize: CGFloat
        var noteSize: CGFloat
        var closeSide: CGFloat
        var gap: CGFloat
    }

    struct RimMaskKey: Equatable {
        let bounds: NSRect
        let radius: CGFloat
        let hair: CGFloat
    }

    struct DrawKey: Equatable {
        let headline: String
        let copiedText: String
        let copied: Bool
        let area: String?
        let line: String
        let loading: Bool
        let titleSize: CGFloat
        let noteSize: CGFloat
        let noteWidth: CGFloat
        let inkR: CGFloat
        let inkG: CGFloat
        let inkB: CGFloat
        let inkA: CGFloat

        init?(text: UpdatedCardText, copied: Bool, loading: Bool, titleSize: CGFloat, noteSize: CGFloat, noteWidth: CGFloat) {
            guard let resolved = Palette.textPrimary.usingColorSpace(.extendedSRGB) else { return nil }
            headline = text.headline
            copiedText = text.copied
            self.copied = copied
            area = text.area
            line = text.line
            self.loading = loading
            self.titleSize = titleSize
            self.noteSize = noteSize
            self.noteWidth = noteWidth
            inkR = resolved.redComponent
            inkG = resolved.greenComponent
            inkB = resolved.blueComponent
            inkA = resolved.alphaComponent
        }
    }

    private let noActions: [String: any CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "path": NSNull(),
        "backgroundColor": NSNull(), "hidden": NSNull(), "cornerRadius": NSNull(),
    ]
    private let rimTopMask = CAShapeLayer()
    private let rimBottomMask = CAShapeLayer()
    private var cachedRimMaskKey: RimMaskKey?
    let noteStorage = NSTextStorage()
    let noteManager = NSLayoutManager()
    let noteContainer = NSTextContainer(size: NSSize(width: CGFloat(1), height: CGFloat.greatestFiniteMagnitude))
    private(set) var cachedTitleDraw: (key: DrawKey, title: NSAttributedString)?

    init() {
        noteContainer.lineFragmentPadding = 0
        noteManager.addTextContainer(noteContainer)
        noteStorage.addLayoutManager(noteManager)
    }

    func attachRimMasks(top rimTop: CALayer, bottom rimBottom: CALayer, to host: CALayer?) {
        for (rim, mask) in [(rimTop, rimTopMask), (rimBottom, rimBottomMask)] {
            rim.cornerCurve = .continuous
            rim.actions = noActions
            mask.fillRule = .evenOdd
            mask.actions = noActions
            rim.mask = mask
            host?.addSublayer(rim)
        }
    }

    func invalidateDraw() { cachedTitleDraw = nil }
    func invalidateRimMasks() { cachedRimMaskKey = nil }

    func updateRimMasksIfNeeded(bounds: NSRect, radius: CGFloat, hair: CGFloat, visible: Bool) {
        let key = RimMaskKey(bounds: bounds, radius: radius, hair: hair)
        guard visible, cachedRimMaskKey != key else { return }
        cachedRimMaskKey = key
        updateMask(rimTopMask, bounds: bounds, radius: radius, hair: hair, top: true)
        updateMask(rimBottomMask, bounds: bounds, radius: radius, hair: hair, top: false)
    }

    private func updateMask(_ mask: CAShapeLayer, bounds: NSRect, radius: CGFloat, hair: CGFloat, top: Bool) {
        mask.frame = bounds
        guard bounds.width > 0, bounds.height > 0 else { mask.path = nil; return }
        let clamped = max(0, min(radius, min(bounds.width, bounds.height) / 2))
        let outer = CGPath(roundedRect: bounds, cornerWidth: clamped, cornerHeight: clamped, transform: nil)
        let inner = CGPath(roundedRect: bounds.offsetBy(dx: 0, dy: top ? hair : -hair), cornerWidth: clamped,
                           cornerHeight: clamped, transform: nil)
        let path = CGMutablePath()
        path.addPath(outer)
        path.addPath(inner)
        mask.path = path
    }

    func resolveTitleAndNote(key: DrawKey?, loading: Bool, noteWidth: CGFloat,
                             makeTitle: () -> NSAttributedString, makeNote: () -> NSAttributedString) -> (title: NSAttributedString, usesReusableNote: Bool) {
        if let key, let cachedTitleDraw, cachedTitleDraw.key == key {
            return (cachedTitleDraw.title, true)
        }
        let title = makeTitle()
        if let key {
            cachedTitleDraw = (key, title)
            noteContainer.size = NSSize(width: max(noteWidth, 1), height: CGFloat.greatestFiniteMagnitude)
            noteStorage.setAttributedString(loading ? NSAttributedString() : makeNote())
            return (title, true)
        }
        return (title, false)
    }
}
