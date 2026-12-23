#if os(iOS)
import SwiftUI
import UIKit

/// The display the intro's screenshots are drawn for: the one this window is on, turned as it is now.
///
/// It is the display, not the window: an iPad stays an iPad in Split View, Slide Over and Stage
/// Manager. On iPhone Duo it is the cover display or the inner one, whichever shows the app.
struct IntroDisplay: Equatable, Sendable {
    /// In points, as the display is turned.
    let size: CGSize
    let isPad: Bool

    init(size: CGSize, isPad: Bool) {
        let short = min(size.width, size.height), long = max(size.width, size.height)
        self.isPad = isPad
        // The app stays upright on a phone's screen and on the cover display (`ScreenSharingOrientation`),
        // so its picture does too. Only an iPad and an unfolded iPhone turn.
        let turns = isPad || short >= Self.unfoldedShortSide
        self.size = turns ? size : CGSize(width: short, height: long)
    }

    /// The shorter side from which a phone's display is an unfolded one. The widest iPhone is 440 pt,
    /// iPhone Duo's cover 466 pt and its inner display 669 pt.
    static let unfoldedShortSide: CGFloat = 600

    /// Width over height: every preview's, exactly.
    var ratio: CGFloat { size.width / max(size.height, 1) }
}

/// One set of the intro's screenshots: cmux as it lays itself out on one kind of display. The pictures
/// are captures of the app on that display (`OnboardingTourShotsUITests`), never another device's.
struct IntroShotLayout: Equatable, Sendable {
    enum Family: Sendable { case phone, cover, inner, pad }

    /// The image sets' suffix (`OnboardingTourAgent` + `-pad-1032x1376`); empty for the iPhone's.
    let suffix: String
    let family: Family
    /// The display the pictures were captured on, in points.
    let size: CGSize

    var ratio: CGFloat { size.width / size.height }

    private init(_ family: Family, _ width: CGFloat, _ height: CGFloat, suffix: String? = nil) {
        self.family = family
        size = CGSize(width: width, height: height)
        self.suffix = suffix ?? "-\(family)-\(Int(width))x\(Int(height))"
    }

    static let all: [IntroShotLayout] = [
        IntroShotLayout(.phone, 402, 874, suffix: ""),
        IntroShotLayout(.phone, 375, 667),
        IntroShotLayout(.cover, 466, 678),
        IntroShotLayout(.inner, 669, 951), IntroShotLayout(.inner, 951, 669),
        IntroShotLayout(.pad, 744, 1133), IntroShotLayout(.pad, 1133, 744),
        IntroShotLayout(.pad, 820, 1180), IntroShotLayout(.pad, 1180, 820),
        IntroShotLayout(.pad, 1032, 1376), IntroShotLayout(.pad, 1376, 1032),
    ]

    /// The pictures for `display`: its own family's, of the closest shape. The preview's frame takes the
    /// display's exact ratio and the picture fills it, so what differs is at most a sliver of its edge.
    static func best(for display: IntroDisplay) -> IntroShotLayout {
        let family = family(of: display)
        let distance: (IntroShotLayout) -> CGFloat = { abs(log($0.ratio / display.ratio)) }
        return all.filter { $0.family == family }.min { distance($0) < distance($1) } ?? all[0]
    }

    static func family(of display: IntroDisplay) -> Family {
        if display.isPad { return .pad }
        let short = min(display.size.width, display.size.height)
        if short >= IntroDisplay.unfoldedShortSide { return .inner }
        // Every iPhone is narrower than 0.57 of its height; the cover display is 0.69.
        return display.ratio > 0.62 ? .cover : .phone
    }

    /// The preview's corners when it is `width` wide: 26 pt on an iPhone's, as its screen's; an iPad's
    /// and iPhone Duo's displays are rounded less for their size. An iPhone with a Home button has a
    /// square screen: its corners only soften the card, and leave the status bar whole.
    func cornerRadius(width: CGFloat, height: CGFloat) -> CGFloat {
        switch family {
        case .phone: ratio > 0.5 ? 6 : 26
        case .cover, .inner: min(width, height) * 0.07
        case .pad: min(width, height) * 0.035
        }
    }
}

/// Reports the display its window is on, at once and whenever the window moves to another one (a fold),
/// turns or is resized.
struct IntroDisplayReader: UIViewRepresentable {
    let changed: (IntroDisplay) -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.changed = changed
        return view
    }

    func updateUIView(_ view: Probe, context: Context) { view.changed = changed }

    final class Probe: UIView {
        var changed: (IntroDisplay) -> Void = { _ in }
        private var last: IntroDisplay?
        private var geometry: NSKeyValueObservation?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // A turn that leaves the window's size alone (Stage Manager) lays nothing out: the scene's
            // geometry still changes.
            geometry = window?.windowScene?.observe(\.effectiveGeometry) { [weak self] _, _ in
                Task { @MainActor in self?.read() }
            }
            read()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            read()
        }

        private func read() {
            guard let scene = window?.windowScene else { return }
            let display = IntroDisplay(size: scene.screen.bounds.size, isPad: traitCollection.userInterfaceIdiom == .pad)
            guard display.size.width > 0, display.size.height > 0, display != last else { return }
            last = display
            // Not inside UIKit's layout pass: the strip's own state changes.
            Task { @MainActor [changed] in changed(display) }
        }
    }
}
#endif
