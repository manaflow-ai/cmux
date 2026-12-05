#if os(iOS)
import Combine
import SwiftUI
import UIKit

extension EnvironmentValues {
    /// The view is being drawn into a frozen still (`TabsKitStill`): a picture that is never on
    /// screen. Draw what the page shows, and start nothing an on-screen card starts (requests,
    /// counts of cards shown, focus).
    @Entry public var tabsKitStill: Bool = false
}

/// A tab's frozen still, drawn the way the screen draws its page (Aziz, 2026-12-04: "many elements
/// get hidden with a stop sign ... Previews need to always be frozen but accurately depicted
/// snapshots of those tabs").
///
/// Every still of a tab (the dock's frozen previews, a dragged card, an app's card pictures) used to
/// be drawn by SwiftUI's `ImageRenderer`. That renderer draws only what SwiftUI draws by itself,
/// outside any window and with an environment of its own:
/// - a view UIKit draws for SwiftUI (a `Menu`'s button, a representable) came out as its
///   placeholder, a yellow square with a red prohibited sign;
/// - a horizontal `ScrollView` (a chat's markdown table) came out empty;
/// - a `containerRelativeFrame` found no container: a prompt's bubble got no width and stacked its
///   letters one per line down the card's right edge, a tall gray bar like a scroll knob;
/// - none of the app's environment reached it: a `ShareLink` drew its glyph in the system blue.
///
/// Here the content is hosted as a page is, in a `UIHostingController` in a window of its own (off
/// every screen, shown only while it draws, never key, never touched), laid out at the page's size,
/// and its layers are drawn into the still. Whatever the page can draw, the still draws; nothing is
/// drawn by a second renderer with its own rules.
@MainActor
public struct TabsKitStill {
    public init() {}
    /// `content` laid out at `layout` (points, the page's size), drawn `output.width / layout.width`
    /// times its size into an image `output` points large (top aligned, the rest clipped), at
    /// `scale` pixels per output point. `style` is the appearance it is drawn in (`.unspecified`:
    /// the app's). A still that must follow its content watches it with `TabsKitStillWatch`.
    public static func image(_ content: some View, layout: CGSize, output: CGSize? = nil, scale: CGFloat,
                             opaque: Bool = true, style: UIUserInterfaceStyle = .unspecified) -> UIImage? {
        StillStage.shared.draw(AnyView(content), layout: layout, output: output ?? layout, scale: scale,
                               opaque: opaque, style: style)
    }

    /// Stills drawn since launch (tests and traces).
    public static var draws: Int { StillStage.shared.draws }
}

/// The one window stills are drawn in, and its hosting controller. Reused: a still's content is
/// set, laid out, drawn and let go again (its layers' memory goes with it).
@MainActor
private final class StillStage {
    static let shared = StillStage()

    private var window: StillWindow?
    private let host: UIHostingController<AnyView>
    private(set) var draws = 0

    private init() {
        host = UIHostingController(rootView: AnyView(EmptyView()))
        // Laid out as the page's content is, edge to edge: the window's safe area (the status bar
        // and the home indicator of the screen it belongs to) must not move the content.
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
    }

    func draw(_ content: AnyView, layout: CGSize, output: CGSize, scale: CGFloat, opaque: Bool,
              style: UIUserInterfaceStyle) -> UIImage? {
        guard layout.width >= 1, layout.height >= 1, output.width >= 1, output.height >= 1, scale > 0 else { return nil }
        let window = stage()
        // The app's appearance when none is asked for (it sets its own on its windows, not the scene).
        window.overrideUserInterfaceStyle = style != .unspecified ? style
            : window.windowScene?.windows.first(where: \.isKeyWindow)?.traitCollection.userInterfaceStyle ?? .unspecified
        // Drawn at the still's own density (pixels per page point, whole, at least 1), not the
        // screen's: a page drawn at 3x and scaled into a card a third its width drew nine times the
        // pixels the still keeps.
        host.traitOverrides.displayScale = max(1, (scale * output.width / layout.width - 0.01).rounded(.up))
        // Its own size is the page's (a `containerRelativeFrame` measures against it), off every screen.
        window.frame = CGRect(x: -4 * max(layout.width, 1000), y: 0, width: layout.width, height: layout.height)
        // Shown only while a still is drawn (SwiftUI lays out and draws a hosting view in a window
        // that shows), so no query of the app's windows (UI tests', accessibility's) ever finds it.
        window.isHidden = false
        defer { window.isHidden = true }
        host.rootView = AnyView(content
            .frame(width: layout.width, height: layout.height, alignment: .top)
            .environment(\.tabsKitStill, true))
        host.view.frame = CGRect(origin: .zero, size: layout)
        // Twice: what the first pass changes (a size read with `onGeometryChange`, a preference)
        // is laid out by the second, as the next frame would on screen.
        for _ in 0 ..< 2 {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
        }
        // Layers drawn now, as the next screen update would: a still is taken before it.
        Self.display(host.view.layer)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = opaque
        let ratio = output.width / layout.width
        let image = UIGraphicsImageRenderer(size: output, format: format).image { context in
            context.cgContext.scaleBy(x: ratio, y: ratio)
            host.traitCollection.performAsCurrent { host.view.layer.render(in: context.cgContext) }
        }
        // Let the content go: nothing of it stays laid out, focused or holding memory between stills.
        host.rootView = AnyView(EmptyView())
        host.view.layoutIfNeeded()
        window.endEditing(true)
        draws += 1
        return image
    }

    /// Draws every layer that waits for a draw, depth first.
    private static func display(_ layer: CALayer) {
        layer.displayIfNeeded()
        for sublayer in layer.sublayers ?? [] { display(sublayer) }
    }

    /// The window, in the app's foreground scene (its text size and screen), made once per scene.
    private func stage() -> StillWindow {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        if let window, window.windowScene === scene { return window }
        window?.rootViewController = nil
        window?.isHidden = true
        // No scene yet (a test process): a window of its own still lays out and draws.
        let made = scene.map { StillWindow(windowScene: $0) } ?? StillWindow(frame: .zero)
        // Under every window the app shows, and off every screen (`draw` sets its frame).
        made.windowLevel = UIWindow.Level(rawValue: -10_000)
        made.isUserInteractionEnabled = false
        made.accessibilityElementsHidden = true
        made.backgroundColor = .clear
        made.rootViewController = host
        made.isHidden = true
        window = made
        return made
    }
}

/// What a still's content shows, watched: `changed` runs (once) when a value its views read changes,
/// so the still is drawn again; `arm()` watches again after each draw.
///
/// SwiftUI tracks what a view's body reads in its own scope, which an outer
/// `withObservationTracking` around a hosting view's layout never sees. A SwiftUI graph of the
/// content is laid out here, at the page's size and with the still's environment, and its
/// `objectWillChange` is the signal; it never draws (its pictures are the ones `TabsKitStill`
/// replaces), so it costs a layout per draw and the graph's memory while the still is kept.
@MainActor
public final class TabsKitStillWatch {
    private let renderer: ImageRenderer<AnyView>
    private var sink: AnyCancellable?
    private var arming = false

    public init(_ content: some View, layout: CGSize, changed: @escaping @MainActor () -> Void) {
        // still-renderer-allow: a change watcher only: it lays the card out and never draws it
        renderer = ImageRenderer(content: AnyView(content
            .frame(width: layout.width, height: layout.height, alignment: .top)
            .environment(\.tabsKitStill, true)))
        renderer.proposedSize = ProposedViewSize(layout)
        sink = renderer.objectWillChange.sink { [weak self] _ in
            // main-proof: ImageRenderer is main-actor bound and publishes from the main actor's
            // graph updates; heard at once, so a change during `arm()`'s own layout is ignored.
            MainActor.assumeIsolated {
                guard let self, !self.arming else { return }
                changed()
            }
        }
    }

    /// Lays the content out again (nothing is drawn), so a later change is heard.
    public func arm() {
        arming = true
        renderer.render { _, _ in }
        arming = false
    }
}

/// The stills' window: never the key window (a text field drawn in a still never takes the
/// keyboard), and never hit by a touch.
private final class StillWindow: UIWindow {
    override var canBecomeKey: Bool { false }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}
#endif
