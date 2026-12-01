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
    static func expose(_ view: UIView, _ exposed: Bool) {
        if view.accessibilityElementsHidden == exposed { view.accessibilityElementsHidden = !exposed }
        if exposed {
            if view.accessibilityElements != nil { view.accessibilityElements = nil }
        } else if (view.accessibilityElements?.isEmpty ?? false) == false {
            view.accessibilityElements = []
        }
        if view.isUserInteractionEnabled != exposed { view.isUserInteractionEnabled = exposed }
    }

    public func prepareCard() {
        // Runs in the tabs button's tap: the still is composed off the main
        // thread, never in the zoom's first frame.
        model.captureSnapshotOffMain()
        // The grid opens: the page becomes a picture in its card. TabsKit
        // does not lay the page out again until it zooms back in, so it is
        // taken out of accessibility and hit-testing here; the page's next
        // interactive update puts it back (V3-4, T-TABS-14).
        controller.viewIfLoaded.map { Self.expose($0, false) }
    }

    /// The page that last appeared. A retained tab can show on a new page before SwiftUI
    /// tears the old one down; only the current owner may change the size claim, so the
    /// outgoing page's late disappearance cannot release it from under the visible one.
    private var pageOwner: UUID?

    func pageAppeared(_ page: UUID, interactive: Bool) {
        pageOwner = page
        model.setPageShown(interactive)
    }

    func pageSettled(_ page: UUID, interactive: Bool) {
        guard pageOwner == page else { return }
        model.setPageShown(interactive)
    }

    func pageDisappeared(_ page: UUID) {
        guard pageOwner == page else { return }
        pageOwner = nil
        model.setPageShown(false)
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
    /// This page's own identity for the host's size-claim ownership.
    @State private var pageID = UUID()
    /// When the connecting cover went up (nil: no cover), for ``TerminalLoadWatch``.
    @State private var coverSince: ContinuousClock.Instant?
    /// The cover has been up past ``TerminalLoadWatch/bound``.
    @State private var coverOverdue = false

    public init(host: TerminalTabHost, insets: EdgeInsets, isInteractive: Bool) {
        self.host = host
        self.insets = insets
        self.isInteractive = isInteractive
    }

    /// How far above the page's bottom inset its rows end now: the dock at rest (key row
    /// and one-line composer) over the keyboard when it is up (``TerminalConnectingView``).
    private var rowsLift: CGFloat {
        let model = host.model
        let stack = TerminalDockMetrics().restingStackHeight(
            lineHeight: UIFont.preferredFont(forTextStyle: .body).lineHeight,
            visibility: TerminalDockVisibility(chromeHidden: model.chromeHidden, composerPresented: model.composerPresented))
        let keyboard = model.keyboardVisible ? TerminalKeyboardHeight.shared.height : 0
        return max(0, keyboard - insets.bottom) + stack + TerminalDocumentLayout.composerGap
    }

    public var body: some View {
        @Bindable var model = host.model
        EmbeddedTerminalControllerView(host: host, insets: insets, isInteractive: isInteractive)
            // Zoomed into the grid or mid-swipe, the page is a picture: its
            // composer and key bar are not controls then (R4-3).
            .accessibilityHidden(!isInteractive)
            // Only a page on screen, settled and taking input sizes the Mac's
            // terminal; the grid, a swipe away, another tab or leaving the
            // workspace release it (PROTOCOL.md, "Terminal size claims").
            .onAppear { host.pageAppeared(pageID, interactive: isInteractive) }
            .onChange(of: isInteractive) { _, interactive in host.pageSettled(pageID, interactive: interactive) }
            .onDisappear { host.pageDisappeared(pageID) }
            .ignoresSafeArea()
            .background(Color.black)
            // Not attached: the page as last seen on this phone, as it was (a
            // warm surface keeps its own rows, live and scrollable, under
            // nothing). A skeleton only for a terminal never opened here. No
            // status over the content: the connection's line is by the
            // composer after 10 s (`TerminalModel.connectionLine`).
            .overlay {
                let warm = model.connectionState.keepsWarmFrame
                let cover = Self.showsCover(attached: model.connectionState.isAttached, keepsWarmFrame: warm,
                                            heldFrame: model.coldFrame != nil)
                let stage = cover ? TerminalLoadWatch.stage(model.connectionState, waited: coverOverdue ? TerminalLoadWatch.bound : .zero)
                    : .loading
                // A saved copy (the Mac's screen text or the page's last still) stays up past the
                // bound; the title pill says the Mac is offline and how old it is.
                let hasSavedCopy = model.cardScreenText?.isEmpty == false || model.coldFrame != nil
                Group {
                    if cover {
                        // One view from connecting to live (R2-5): a tab back from the warm
                        // set or a cold restore shows its last frame at once; once attached the
                        // frame stays until the live rows are drawn, then goes in one frame: a
                        // cut, never a fade over live rows at other positions (R3-4). A warm
                        // surface keeps its own rows: only a kept frame goes over them. Its rows
                        // are laid out for the page as it is now (keyboard up or down).
                        // This draws the Mac's screen text, else the page's last still, and keeps
                        // drawing it past the bound (Leo, 2026-11-25: "be able to still like
                        // interact with the rest of the app with that saved copy"). Only with no
                        // saved copy at all does the page, past its bound, draw no gray bars:
                        // words and Retry instead.
                        TerminalConnectingView(topInset: insets.top,
                                               lastFrame: Self.coverFrame(coldFrame: model.coldFrame, screenText: model.cardScreenText),
                                               showsPlaceholder: !warm && (stage == .loading || hasSavedCopy),
                                               screenText: model.cardScreenText,
                                               rowsLift: rowsLift,
                                               theme: model.hostTheme ?? CmuxMobileTerminalThemes.shared.theme(for: model.hostMacID))
                            .ignoresSafeArea()
                            .padding(.bottom, insets.bottom)
                            .transition(.identity)
                            .placeholderBound("terminal.page.connecting", .milliseconds(2000))
                        if stage == .stalled, !hasSavedCopy {
                            TerminalLoadStalledPanel(state: model.connectionState, linkStatus: model.linkStatus?()) { retryAttach() }
                                .padding(.top, insets.top)
                                .padding(.bottom, insets.bottom + rowsLift)
                        }
                    }
                }
                .allowsHitTesting(isInteractive)
                .accessibilityHidden(!isInteractive)
                // The cover's bound: past it, the page says so and tries the attach again by
                // itself, again after each retry delay, for as long as the cover is up.
                .task(id: cover) {
                    guard cover else {
                        coverSince = nil
                        coverOverdue = false
                        return
                    }
                    coverSince = coverSince ?? .now
                    try? await Task.sleep(until: coverSince! + TerminalLoadWatch.bound, clock: .continuous)
                    guard !Task.isCancelled else { return }
                    coverOverdue = true
                    var attempt = 0
                    while !Task.isCancelled {
                        retryAttach()
                        try? await Task.sleep(for: TerminalLoadWatch.retryDelay(attempt))
                        attempt += 1
                    }
                }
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
    /// Tries the attach again: the shell's recovery (the Mac's link, the tab's live session
    /// in place of a placeholder, the session's attach), when there is one.
    @MainActor func retryAttach() {
        guard let reconnect = host.model.reconnect else { return }
        Task { await reconnect() }
    }

    /// Whether the page draws the connecting cover over its surface: the page as last seen
    /// (its kept frame) until the Mac's rows are drawn; else, while not attached, the Mac's
    /// screen text or a skeleton. A warm surface (reattaching, its Mac offline) keeps its own
    /// rows under nothing but a kept frame.
    /// The frame the cover draws: the page's own last frame whenever it has one. That frame is a
    /// Ghostty render of this page, in its Mac's terminal theme, font and grid; the Mac's screen
    /// as plain text (`read-screen`) only stands in where the page has none
    /// (``TerminalConnectingView/content(hasLastFrame:showsPlaceholder:hasScreenText:)``).
    /// #56636 passed nil here whenever the screen text existed, so a page waiting on its Mac drew
    /// that uncolored text in place of its real terminal (Leo, 2026-11-30: "this is still the
    /// fucked up version of the terminal though").
    static func coverFrame(coldFrame: UIImage?, screenText: String?) -> UIImage? {
        coldFrame
    }

    static func showsCover(attached: Bool, keepsWarmFrame: Bool, heldFrame: Bool) -> Bool {
        if keepsWarmFrame { return heldFrame }
        return !attached || heldFrame
    }
}

/// The tab's grid card: the last snapshot of the page (no second live
/// surface), or a quiet placeholder before the page has been on screen.
public struct TerminalTabCard: View {
    let model: TerminalModel
    let insets: EdgeInsets
    /// A picture of the tab from elsewhere (the Mac's thumbnail, kept across launches), drawn in place
    /// of the labeled placeholder: a card never blanks while any picture of its tab is known.
    let fallback: UIImage?

    public init(model: TerminalModel, insets: EdgeInsets, fallback: UIImage? = nil) {
        self.model = model
        self.insets = insets
        self.fallback = fallback
    }

    public var body: some View {
        // A picture of the page: TabsKit labels the card; nothing inside it
        // is a control (R4-3).
        cardContent.accessibilityHidden(true)
    }

    /// What the card draws: also read by the UI tests' face probe (`TabCardFaceRecord`).
    public var content: TerminalCardContent {
        let started = model.controller?.started == true
        return TerminalCardContent.choose(sessionStarted: started,
                                          connecting: model.connectionState.cardShowsConnecting(sessionStarted: started),
                                          hasSnapshot: model.snapshot != nil, screenText: model.cardScreenText,
                                          screenTextIsNewer: model.cardScreenTextIsNewer)
    }

    private var cardContent: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                // The page's ground: the Mac's wallpaper under the terminal background's tint, else that background.
                CmuxMobileBackdrop(background: Color(uiColor: (model.hostTheme
                        ?? CmuxMobileTerminalThemes.shared.theme(for: model.hostMacID))?.backgroundColor
                    ?? CmuxMobileGhosttyApp.background))
                switch content {
                case .connecting:
                    TerminalConnectingView(topInset: insets.top, lastFrame: model.snapshot)
                        .placeholderBound("tabgrid.terminal.connecting", .milliseconds(1000))
                case .screenText:
                    TerminalCardScreenText(text: model.cardScreenText ?? "", topInset: insets.top, width: geo.size.width,
                                           theme: model.hostTheme ?? CmuxMobileTerminalThemes.shared.theme(for: model.hostMacID))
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
                    // The newest rows and the prompt at the card's bottom edge (V5-6).
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.medium)
                        .frame(width: geo.size.width, height: crop.imageHeight)
                        .offset(y: crop.imageTop)
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                        .clipped()
                        // A frame from an earlier launch stands in, dimmed like a page
                        // that is not live, until the Mac's screen arrives (T-TABS-01).
                        .opacity(content.isCurrent ? 1 : 0.55)
                    }
                case .placeholder:
                    // A picture of the tab from elsewhere (the Mac's thumbnail) when there is one,
                    // else the labeled placeholder.
                    if let fallback {
                        Image(uiImage: fallback).resizable().interpolation(.medium)
                            .frame(width: geo.size.width, height: geo.size.width * fallback.size.height / max(1, fallback.size.width))
                            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                            .clipped()
                    } else {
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
                        .placeholderBound("tabgrid.terminal.placeholder", .milliseconds(1000))
                    }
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
    /// The height the rows may fill: a page's room above its composer. Nil: a grid card's crop.
    var visibleHeight: CGFloat? = nil
    /// The terminal theme of the tab's Mac: the rows draw in its foreground color and terminal
    /// font, as the page's Ghostty surface does. Nil (no Mac ever sent one): light gray in the
    /// system monospaced face.
    var theme: CmuxMobileTerminalTheme? = nil

    /// How much of the text color shows (a waiting page dims its stand-in rows); the
    /// background stays solid, so a light theme's dark rows never land on the dark page.
    var textOpacity: Double = 1

    /// The rows' colors and font family: the Mac's terminal foreground on its background and
    /// its font when this phone has it (``CmuxMobileTerminalTheme/installedFontFamily``). A
    /// foreground without its background made a light theme's dark text unreadable on the page.
    static func style(_ theme: CmuxMobileTerminalTheme?) -> (foreground: UIColor, background: UIColor?, fontFamily: String?) {
        guard let theme else { return (UIColor.white.withAlphaComponent(0.88), nil, nil) }
        return (theme.foregroundColor, theme.backgroundColor, theme.installedFontFamily)
    }

    /// A monospaced face of `family` at `size`: a family name is not a font name, so it is
    /// resolved through a descriptor; a face that is missing or not monospaced falls back to the
    /// system monospaced font.
    static func font(family: String?, size: CGFloat) -> UIFont {
        let fallback = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        guard let family else { return fallback }
        let descriptor = UIFontDescriptor(fontAttributes: [.family: family])
        let font = UIFont(descriptor: descriptor, size: size)
        guard font.familyName == family, isMonospaced(font) else { return fallback }
        return font
    }

    static func isMonospaced(_ font: UIFont) -> Bool {
        if font.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) { return true }
        return abs(advance(font, "i") - advance(font, "M")) < 0.01
    }

    /// One cell's width in `font`: its measured advance.
    static func advance(_ font: UIFont, _ glyph: String = "M") -> CGFloat {
        (glyph as NSString).size(withAttributes: [.font: font]).width
    }

    /// The font size whose cells fit `columns` across `width`, from the face's measured advance.
    static func fittingSize(family: String?, columns: Int, width: CGFloat) -> CGFloat {
        let perPoint = advance(font(family: family, size: 100)) / 100
        guard perPoint > 0 else { return 13 }
        return min(13, max(5, (width - 12) / (CGFloat(columns) * perPoint)))
    }

    var body: some View {
        let all = TerminalCardScreenLines.shown(text, capacity: .max)
        let columns = max(40, all.map(\.count).max() ?? 40)
        let style = Self.style(theme)
        // The cell width is the face's own measured advance, not an estimate.
        let size = Self.fittingSize(family: style.fontFamily, columns: columns, width: width)
        // Only the card's visible part counts: the last rows that fit, the prompt at the bottom (qa11).
        let uiFont = Self.font(family: style.fontFamily, size: size)
        let lineHeight = uiFont.lineHeight
        let shown = TerminalCardScreenLines.shown(text, capacity: TerminalCardScreenLines.capacity(
            visibleHeight: visibleHeight ?? width * TerminalCardCrop.cardAspect, topInset: topInset, lineHeight: lineHeight))
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
                Text(String(line).isEmpty ? " " : String(line))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .font(Font(uiFont as CTFont))
        .foregroundStyle(Color(uiColor: style.foreground).opacity(textOpacity))
        .padding(.horizontal, 6)
        .padding(.top, topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(style.background.map { Color(uiColor: $0) } ?? Color.clear)
        .clipped()
    }
}

struct EmbeddedTerminalControllerView: UIViewControllerRepresentable {
    let host: TerminalTabHost
    let insets: EdgeInsets
    let isInteractive: Bool

    func makeUIViewController(context: Context) -> EmbeddedTerminalContainer {
        EmbeddedTerminalContainer(terminal: host.controller)
    }

    func updateUIViewController(_ container: EmbeddedTerminalContainer, context: Context) {
        container.loadViewIfNeeded()
        let controller = container.terminal
        guard controller.parent === container else { return }
        controller.setEmbeddedInsets(UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0))
        // Zoomed into the grid or mid-swipe the page is a picture: SwiftUI's
        // `accessibilityHidden` does not reach a representable's UIKit views,
        // so its composer, Return and Scroll to bottom stayed exposed and took
        // taps and VoiceOver focus inside the card (V3-4, T-TABS-14).
        TerminalTabHost.expose(controller.view, isInteractive)
        // A zoom to the grid, a swipe or the page menu takes the page: the
        // keyboard goes, as in Safari.
        if !isInteractive, host.model.keyboardVisible {
            controller.hideKeyboard()
        }
    }

    static func dismantleUIViewController(_ controller: EmbeddedTerminalContainer, coordinator: ()) {}
}

/// SwiftUI owns one container per representable lifetime. The terminal survives
/// those lifetimes, so returning it directly lets an outgoing representable's
/// delayed teardown detach the controller already used by the incoming page.
/// Only the child moves; tearing down the old container cannot remove it again.
final class EmbeddedTerminalContainer: UIViewController {
    let terminal: TerminalViewController

    init(terminal: TerminalViewController) {
        self.terminal = terminal
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        if terminal.parent != nil {
            terminal.willMove(toParent: nil)
            terminal.view.removeFromSuperview()
            terminal.removeFromParent()
        }
        addChild(terminal)
        terminal.view.translatesAutoresizingMaskIntoConstraints = true
        terminal.view.frame = view.bounds
        terminal.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(terminal.view)
        terminal.didMove(toParent: self)
    }
}
#endif
