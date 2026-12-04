#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// One terminal tab inside a workspace (CmuxTabsKit): the model and its
/// controller, kept alive while the tab exists so the Ghostty surface, the
/// scrollback and the input state survive tab switches and the grid.
@MainActor
public final class TerminalTabHost {
    public let model: TerminalModel
    private(set) lazy var controller: TerminalViewController = {
        let controller = TerminalViewController(model: self.model, chrome: .embedded)
        self.controllerMade = true
        if let place = self.handedPlace {
            self.handedPlace = nil
            controller.restoreScrollPlace(place)
        }
        return controller
    }()
    /// The page's controller exists (a host only ever shown as a grid card has none).
    private var controllerMade = false
    /// A place handed over before the controller was made.
    private var handedPlace: TerminalScrollPlace?

    public init(model: TerminalModel) {
        self.model = model
    }

    /// Where the reader is in the scrollback, kept by the tab when the warm
    /// set cools this host; nil while following the prompt or in a
    /// full-screen app.
    public func scrollPlace() -> TerminalScrollPlace? {
        controllerMade ? controller.scrollPlace() : handedPlace
    }

    /// The tab's previous host kept the reader's place: this host's first
    /// attach asks for the history above it and its replay puts the reader back.
    public func restoreScrollPlace(_ place: TerminalScrollPlace) {
        model.session.requestHistoryRows(place.rowsFromEnd)
        if controllerMade { controller.restoreScrollPlace(place) } else { handedPlace = place }
    }

    /// The tab grid is about to show this tab's card.
    /// Puts the page's views in (or out of) accessibility and hit-testing.
    /// SwiftUI's bridge reads a hosted view's `accessibilityElements`, so an
    /// empty list is set as well as the hidden flag.
    ///
    /// Turning a view's interaction off resigns a first responder inside it at
    /// once (`-[UIView setUserInteractionEnabled:]`), so a page that holds the
    /// keyboard keeps taking touches here: only the page's owner takes its
    /// keyboard down (`releaseKeyboard`, on the update it stops taking input).
    /// A page that never took input (a warm neighbour, a tab sliding in, a live
    /// host a takeover put in a page's place) never kills the keyboard its
    /// composer or terminal holds (keyboard P0, 008ef517: nothing opened it).
    static func expose(_ view: UIView, _ exposed: Bool) {
        if view.accessibilityElementsHidden == exposed { view.accessibilityElementsHidden = !exposed }
        if exposed {
            if view.accessibilityElements != nil { view.accessibilityElements = nil }
        } else if (view.accessibilityElements?.isEmpty ?? false) == false {
            view.accessibilityElements = []
        }
        let interactive = exposed || view.holdsFirstResponder
        if view.isUserInteractionEnabled != interactive { view.isUserInteractionEnabled = interactive }
    }

    /// The page stops taking input (a zoom to the grid, a swipe, the page
    /// menu): a keyboard its own composer or terminal holds goes, as in Safari.
    /// A keyboard another page or the address field holds stays.
    static func releaseKeyboard(_ view: UIView) {
        guard view.holdsFirstResponder else { return }
        view.endEditing(true)
    }

    public func prepareCard() {
        model.captureSnapshot()
        // The grid opens: the page becomes a picture in its card. TabsKit
        // does not lay the page out again until it zooms back in, so it is
        // taken out of accessibility and hit-testing here; the page's next
        // interactive update puts it back (V3-4, T-TABS-14).
        controller.viewIfLoaded.map {
            Self.releaseKeyboard($0)
            Self.expose($0, false)
        }
    }
}

/// The embedded terminal page (SPEC 10 inside a workspace). TabsKit owns the
/// chrome: no navigation bar, the title and tab switching live in TabsKit's
/// toolbar and grid, and the terminal's actions in the page menu. The key bar
/// and composer rest where TabsKit puts a tab accessory (8 pt above the
/// toolbar) and ride the keyboard; in TUI mode the grid's bottom is pinned to
/// the composer and its top is clipped under the status bar.
public struct TerminalTabPage: View {
    let host: TerminalTabHost
    /// Status bar (top) and toolbar (bottom) over the page.
    let insets: EdgeInsets
    /// The page is settled full screen (no zoom, swipe or open menu).
    let isInteractive: Bool
    /// The page a takeover replaced, drawn over its replacement until that one shows the Mac's
    /// screen: it takes no input and hands its keyboard to the new page's composer, never hides it.
    let heldOver: Bool

    public init(host: TerminalTabHost, insets: EdgeInsets, isInteractive: Bool, heldOver: Bool = false) {
        self.host = host
        self.insets = insets
        self.isInteractive = isInteractive
        self.heldOver = heldOver
    }

    public var body: some View {
        @Bindable var model = host.model
        EmbeddedTerminalControllerView(host: host, insets: insets, isInteractive: isInteractive, heldOver: heldOver)
            // A held page's content is named apart from the page under it (the frame probe reads
            // what changes under a held page as not seen, `FrameTraceReport`).
            .cmuxFrameProbeMarker(heldOver ? "terminal.held" : "terminal.surface")
            // Zoomed into the grid or mid-swipe, the page is a picture: its
            // composer and key bar are not controls then (R4-3).
            .accessibilityHidden(!isInteractive)
            // Only a page on screen, settled and taking input sizes the Mac's
            // terminal; the grid, a swipe away, another tab or leaving the
            // workspace release it (PROTOCOL.md, "Terminal size claims").
            .onAppear { host.model.setPageShown(isInteractive) }
            .onChange(of: isInteractive) { _, interactive in host.model.setPageShown(interactive) }
            .onDisappear { host.model.setPageShown(false) }
            .ignoresSafeArea()
            .background(Color.black)
            // Not attached: the page as last seen on this phone, as it was (a
            // warm surface keeps its own rows, live and scrollable, under
            // nothing). A skeleton only for a terminal never opened here. No
            // status over the content: the connection's line is by the
            // composer after 10 s (`TerminalModel.connectionLine`).
            .overlay {
                Group {
                    if model.connectionState.keepsWarmFrame {
                        TerminalConnectingView(topInset: insets.top, lastFrame: model.coldFrame, showsPlaceholder: false)
                            .ignoresSafeArea()
                            .padding(.bottom, insets.bottom)
                    } else if !model.connectionState.isAttached || model.coldFrame != nil {
                        // One view from connecting to live (R2-5): a tab back from
                        // the warm set or a cold restore shows its last frame at
                        // once; once attached the frame stays until the live rows
                        // are drawn, then goes in one frame: a cut, never a fade
                        // over live rows at other positions (R3-4).
                        TerminalConnectingView(topInset: insets.top, lastFrame: model.coldFrame)
                            .ignoresSafeArea()
                            .padding(.bottom, insets.bottom)
                            // A held frame goes in one frame; the skeleton, which stands for no
                            // rows, fades out on the app's 120 ms step as the live rows come (I24).
                            .transition(Self.coverFades(heldFrame: model.coldFrame != nil) ? .opacity : .identity)
                            .cmuxFrameProbeMarker(heldOver ? "terminal.heldcover" : "terminal.cover")
                    }
                }
                .animation(Self.coverFades(heldFrame: model.coldFrame != nil) ? .easeOut(duration: 0.12) : nil,
                           value: model.connectionState.isAttached)
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
            }
            // Presented by the controller (UIKit), not with `.sheet` here: a
            // SwiftUI sheet presented from inside the TabsKit page left the
            // controller's keyboard layout guide at 172 pt with no keyboard
            // (the stack jumped to the top) until the next keyboard change.
            .onChange(of: model.showArtifacts) { _, shown in
                if shown { host.controller.presentArtifacts() } else { host.controller.dismissArtifacts() }
            }
    }
}

extension TerminalTabPage {
    /// Whether the cover leaves with a fade: only the skeleton (no held frame). A held frame is
    /// the page as it was, and its rows sit where the live rows will not: it goes in one frame.
    static func coverFades(heldFrame: Bool) -> Bool { !heldFrame }
}

/// The tab's grid card: the last snapshot of the page (no second live
/// surface), or a quiet placeholder before the page has been on screen.
public struct TerminalTabCard: View {
    let model: TerminalModel
    let insets: EdgeInsets
    /// A frozen preview (the quick slide's dock): the page's own last frame wins over the Mac's
    /// screen as text, and text with no frame is drawn at the page's font size, so the preview is
    /// the page at its real scale (Aziz, 2026-12-03: a 120-column Mac screen fitted to the phone's
    /// width drew the terminal tiny in the card's corner).
    let prefersFrame: Bool

    public init(model: TerminalModel, insets: EdgeInsets, prefersFrame: Bool = false) {
        self.model = model
        self.insets = insets
        self.prefersFrame = prefersFrame
    }

    public var body: some View {
        // A picture of the page: TabsKit labels the card; nothing inside it
        // is a control (R4-3).
        cardContent.accessibilityHidden(true)
    }

    private var cardContent: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                // The page's ground (`pageBackground`, which the top bar's band paints too).
                Color(uiColor: model.pageBackground)
                let started = model.controller?.started == true
                let chosen = TerminalCardContent.choose(sessionStarted: started,
                                                        connecting: model.connectionState.cardShowsConnecting(sessionStarted: started),
                                                        hasSnapshot: model.snapshot != nil, screenText: model.cardScreenText,
                                                        screenTextIsNewer: model.cardScreenTextIsNewer)
                let content = prefersFrame ? chosen.preferringFrame(hasSnapshot: model.snapshot != nil, started: started) : chosen
                switch content {
                case .connecting:
                    TerminalConnectingView(topInset: insets.top, lastFrame: model.snapshot)
                case .screenText:
                    TerminalCardScreenText(text: model.cardScreenText ?? "", topInset: insets.top, width: geo.size.width,
                                           pageFont: prefersFrame, pageHeight: prefersFrame ? geo.size.height - insets.bottom : nil)
                case .snapshot, .savedFrame:
                    if let image = model.snapshot {
                    let scale = geo.size.width / max(1, image.size.width)
                    // A still holds the rows only (qa11): the card ends just under the
                    // last row, which rests on the dock's top (the key row) at rest.
                    let composer = TerminalDockMetrics().restingStackHeight(
                        lineHeight: UIFont.preferredFont(forTextStyle: .body).lineHeight,
                        visibility: TerminalDockVisibility(chromeHidden: model.chromeHidden, composerPresented: model.composerPresented))
                    let crop = TerminalCardCrop(width: geo.size.width, imageHeight: image.size.height * scale,
                                                bottomTrim: max(0, insets.bottom + composer - 6) * scale)
                    // The newest rows and the prompt at the card's bottom edge (V5-6). A frozen
                    // preview is the page as the page shows it: the frame's top on the card's top. Cut
                    // to the grid card's bottom, a fresh shell's prompt (on the page's first rows) went
                    // off the card's top and the dock showed an empty card (Aziz, 2026-12-03).
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.medium)
                        .frame(width: geo.size.width, height: crop.imageHeight)
                        .offset(y: TerminalCardCrop.top(crop, asPage: prefersFrame))
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                        .clipped()
                        // A frame from an earlier launch stands in, dimmed like a page
                        // that is not live, until the Mac's screen arrives (T-TABS-01).
                        // A frozen preview is the page as it was left, drawn as the page is.
                        .opacity(content.isCurrent || prefersFrame ? 1 : 0.55)
                    }
                case .placeholder:
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(model.programName) — \(model.title)")
                            .foregroundStyle(Color.white.opacity(0.45))
                        HStack(spacing: 0) {
                            Text("$ ")
                            Rectangle().fill(Color.white.opacity(0.85)).frame(width: 8, height: 15)
                        }
                    }
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.9))
                    .padding(.horizontal, 12)
                    .padding(.top, insets.top + 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
        }
        .environment(\.colorScheme, .dark)
    }
}

/// The Mac's screen as text in a grid card: the page's monospaced rows at the
/// page's column count, so it reads like the terminal it stands for.
struct TerminalCardScreenText: View {
    let text: String
    let topInset: CGFloat
    let width: CGFloat
    /// Draw the rows at the page's own terminal font size and clip what runs past the right
    /// edge, as the page shows them, instead of shrinking the font until the Mac's widest row fits.
    var pageFont = false
    /// The page's height above its composer (a frozen preview laid out as the page): the rows that
    /// fit there show, not the grid card's share of it.
    var pageHeight: CGFloat? = nil

    /// The font size the rows are drawn at: the page's (`pageFont`), else one that fits
    /// `columns` across `width` (a Menlo cell is about 0.6 em wide), between 5 and 13.
    static func fontSize(width: CGFloat, columns: Int, pageFont: Bool) -> CGFloat {
        if pageFont { return CGFloat(CmuxMobilePreferences.terminalFontSize()) }
        return min(13, max(5, (width - 12) / (CGFloat(max(40, columns)) * 0.6)))
    }

    var body: some View {
        let all = TerminalCardScreenLines.shown(text, capacity: .max)
        let size = Self.fontSize(width: width, columns: all.map(\.count).max() ?? 40, pageFont: pageFont)
        // Only the card's visible part counts: the last rows that fit, the prompt at the bottom (qa11).
        let lineHeight = UIFont.monospacedSystemFont(ofSize: size, weight: .regular).lineHeight
        let shown = TerminalCardScreenLines.shown(text, capacity: TerminalCardScreenLines.capacity(
            visibleHeight: pageHeight ?? width * TerminalCardCrop.cardAspect, topInset: topInset, lineHeight: lineHeight))
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
                Text(String(line).isEmpty ? " " : String(line))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .font(.system(size: size, design: .monospaced))
        .foregroundStyle(Color.white.opacity(0.88))
        .padding(.horizontal, 6)
        .padding(.top, topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }
}

struct EmbeddedTerminalControllerView: UIViewControllerRepresentable {
    let host: TerminalTabHost
    let insets: EdgeInsets
    let isInteractive: Bool
    var heldOver = false

    func makeUIViewController(context: Context) -> TerminalViewController {
        let controller = host.controller
        // The same controller comes back when the tab is shown again; a page
        // being replaced may still hold it for a moment.
        if controller.parent != nil {
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
        }
        return controller
    }

    func updateUIViewController(_ controller: TerminalViewController, context: Context) {
        // First, before the controller's view and composer are made: a composer made on a page that
        // takes no input does not take focus as it reaches the window (`pageTakesInput`).
        let wasInteractive = context.coordinator.wasInteractive
        context.coordinator.wasInteractive = isInteractive
        if wasInteractive != isInteractive { host.model.pageTakesInputChanged(isInteractive) }
        controller.setEmbeddedInsets(UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0))
        // Zoomed into the grid or mid-swipe the page is a picture: SwiftUI's
        // `accessibilityHidden` does not reach a representable's UIKit views,
        // so its composer, Return and Scroll to bottom stayed exposed and took
        // taps and VoiceOver focus inside the card (V3-4, T-TABS-14).
        //
        // A zoom to the grid, a swipe or the page menu takes the page: its
        // keyboard goes, as in Safari. Only on the update the page stops taking
        // input, and only a keyboard its own composer or terminal holds: every
        // live page hears every keyboard, so the page sliding out took down the
        // keyboard of the tab New Tab slid in, and that tab's own page, not yet
        // taking input mid-slide, took down the keyboard its composer raised as
        // it reached the window (I24: the keyboard rose and fell during the slide).
        // The owner lets its keyboard go first; `expose` then never takes one. A held page hands
        // its keyboard over: the new page's composer takes it as it reaches the window.
        TerminalTabPage.takeInput(controller.view, wasInteractive: wasInteractive, isInteractive: isInteractive,
                                  handsKeyboardOver: heldOver)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Whether the page took input on its last update (nil before its first).
    final class Coordinator {
        var wasInteractive: Bool?
    }

    static func dismantleUIViewController(_ controller: TerminalViewController, coordinator: Coordinator) {}
}

extension TerminalTabPage {
    /// The page stops taking input on this update (a zoom, a swipe or the page menu takes it). A
    /// page built not taking input (a tab sliding in, a live host a takeover put in a page's place)
    /// never stopped: the keyboard it raises stays.
    static func stopsTakingInput(wasInteractive: Bool?, isInteractive: Bool) -> Bool {
        wasInteractive == true && !isInteractive
    }

    /// One update of a page's input: the page that stops taking input lets its own keyboard go
    /// first, then the page is put in or out of hit-testing and accessibility. No other page's
    /// update touches a keyboard: a warm neighbour, never interactive, leaves the active page's
    /// terminal or composer keyboard up (keyboard P0, 008ef517).
    /// `handsKeyboardOver`: the page a takeover replaced, whose keyboard the new page's composer
    /// takes; it keeps the keyboard (and the touches that keep it) until then.
    static func takeInput(_ view: UIView, wasInteractive: Bool?, isInteractive: Bool, handsKeyboardOver: Bool = false) {
        if !handsKeyboardOver, stopsTakingInput(wasInteractive: wasInteractive, isInteractive: isInteractive) {
            TerminalTabHost.releaseKeyboard(view)
        }
        TerminalTabHost.expose(view, isInteractive)
    }
}

extension UIView {
    /// This view or one inside it holds the keyboard.
    var holdsFirstResponder: Bool {
        isFirstResponder || subviews.contains { $0.holdsFirstResponder }
    }
}
#endif
