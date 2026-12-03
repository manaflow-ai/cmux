#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import os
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
                Group {
                    if cover {
                        // One view from connecting to live (R2-5): a tab back from the warm
                        // set or a cold restore shows its last frame at once; once attached the
                        // frame stays until the live rows are drawn, then goes in one frame: a
                        // cut, never a fade over live rows at other positions (R3-4). A warm
                        // surface keeps its own rows: only a kept frame goes over them. Its rows
                        // are laid out for the page as it is now (keyboard up or down). Past its
                        // bound it draws no gray bars: words and Retry instead.
                        TerminalConnectingView(topInset: insets.top, lastFrame: Self.coverFrame(coldFrame: model.coldFrame, screenText: model.cardScreenText),
                                               showsPlaceholder: !warm && stage == .loading,
                                               screenText: model.cardScreenText,
                                               rowsLift: rowsLift,
                                               theme: model.hostTheme ?? CmuxMobileTerminalThemes.shared.theme(for: model.hostMacID))
                            .ignoresSafeArea()
                            .padding(.bottom, insets.bottom)
                            .transition(.identity)
                            .placeholderBound("terminal.page.connecting", .milliseconds(2000))
                        if stage == .stalled {
                            TerminalLoadStalledPanel(state: model.connectionState) { retryAttach() }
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

    /// What the card draws.
    public var content: TerminalCardContent {
        let started = model.controller?.started == true
        let content = TerminalCardContent.choose(sessionStarted: started,
                                                 connecting: model.connectionState.cardShowsConnecting(sessionStarted: started),
                                                 hasSnapshot: model.snapshot != nil, screenText: model.cardScreenText,
                                                 screenTextIsNewer: model.cardScreenTextIsNewer)
        return prefersFrame ? content.preferringFrame(hasSnapshot: model.snapshot != nil, started: started) : content
    }

    private var cardContent: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                // The page's ground: the Mac's wallpaper under the terminal background's tint, else that
                // background (`pageBackground`, which the top bar's band paints too).
                CmuxMobileBackdrop(background: Color(uiColor: model.pageBackground))
                switch content {
                case .connecting:
                    TerminalConnectingView(topInset: insets.top, lastFrame: model.snapshot)
                        .placeholderBound("tabgrid.terminal.connecting", .milliseconds(1000))
                case .screenText:
                    TerminalCardScreenText(text: model.cardScreenText ?? "", topInset: insets.top, width: geo.size.width,
                                           theme: model.hostTheme ?? CmuxMobileTerminalThemes.shared.theme(for: model.hostMacID),
                                           pageFont: prefersFrame)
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
                    .placeholderBound("tabgrid.terminal.placeholder", .milliseconds(1000))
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
    /// Draw the rows at the page's own terminal font size (the Mac's theme's, else the phone's
    /// setting) and clip what runs past the right edge, as the page shows them, instead of
    /// shrinking the font until the Mac's widest row fits.
    var pageFont = false

    /// The font size the rows are drawn at: the page's (`pageFont`), else one that fits
    /// `columns` across `width` (a Menlo cell is about 0.6 em wide), between 5 and 13.
    static func fontSize(width: CGFloat, columns: Int, pageFont: Bool, theme: CmuxMobileTerminalTheme?) -> CGFloat {
        if pageFont { return CGFloat(theme?.fontSize ?? Double(CmuxMobilePreferences.terminalFontSize())) }
        return min(13, max(5, (width - 12) / (CGFloat(max(40, columns)) * 0.6)))
    }

    /// The rows' color and font family: the Mac's terminal foreground and its font when this
    /// phone has it (``CmuxMobileTerminalTheme/installedFontFamily``).
    static func style(_ theme: CmuxMobileTerminalTheme?) -> (foreground: UIColor, fontFamily: String?) {
        guard let theme else { return (UIColor.white.withAlphaComponent(0.88), nil) }
        return (theme.foregroundColor, theme.installedFontFamily)
    }

    var body: some View {
        let all = TerminalCardScreenLines.shown(text, capacity: .max)
        let size = Self.fontSize(width: width, columns: all.map(\.count).max() ?? 40, pageFont: pageFont, theme: theme)
        // Only the card's visible part counts: the last rows that fit, the prompt at the bottom (qa11).
        let style = Self.style(theme)
        let uiFont = style.fontFamily.flatMap { UIFont(name: $0, size: size) }
            ?? UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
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
        .foregroundStyle(Color(uiColor: style.foreground))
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

    func makeUIViewController(context: Context) -> EmbeddedTerminalContainer {
        EmbeddedTerminalContainer(terminal: host.controller)
    }

    func updateUIViewController(_ container: EmbeddedTerminalContainer, context: Context) {
        container.loadViewIfNeeded()
        // A container that lost the terminal to one gone from the window takes it back.
        container.adoptIfStranded()
        let controller = container.terminal
        // Kept by the container: the controller is shared by every page of the tab, and the
        // one holding it must lay it out for its own page, not for the last page that updated.
        container.pageInsets = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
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
private let embeddedContainerLog = Logger(subsystem: "dev.cmux.mobile", category: "terminal-container")

final class EmbeddedTerminalContainer: UIViewController {
    let terminal: TerminalViewController

    init(terminal: TerminalViewController) {
        self.terminal = terminal
        super.init(nibName: nil, bundle: nil)
        Self.containers(of: terminal).add(self)
    }

    /// Every live container of each terminal, so one leaving the window can hand it on.
    private static var registry: [ObjectIdentifier: NSHashTable<EmbeddedTerminalContainer>] = [:]

    private static func containers(of terminal: TerminalViewController) -> NSHashTable<EmbeddedTerminalContainer> {
        let key = ObjectIdentifier(terminal)
        if let table = registry[key] { return table }
        registry = registry.filter { !$0.value.allObjects.isEmpty }
        let table = NSHashTable<EmbeddedTerminalContainer>.weakObjects()
        registry[key] = table
        return table
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Loading is not showing: a page built off screen (a navigation page restored under
        // the one shown) leaves the terminal where it is on screen, and takes it as it appears.
        if !Self.holderIsOnScreen(terminal) { adopt() }
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        // The page coming on screen takes the terminal (the newest of two on screen, as before).
        if terminal.parent !== self { adopt() }
    }

    /// Leaving the window with the terminal: a page of the same tab still on screen takes it,
    /// at once (no SwiftUI update has to come for that page to show its terminal again).
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard terminal.parent === self, viewIfLoaded?.window == nil else { return }
        Self.containers(of: terminal).allObjects
            .first { $0 !== self && $0.viewIfLoaded?.window != nil }?
            .adoptIfStranded()
    }

    /// Takes the terminal back when the container holding it is no longer on screen. One tab
    /// has one controller; a second page built for it took it in its `viewDidLoad` and kept it
    /// off screen, and the page on screen drew nothing, or a controller laid out for the
    /// other page, until the tab was opened again (Aziz, 2026-11-28: "terminal view overlays
    /// everything").
    func adoptIfStranded() {
        guard terminal.parent !== self, viewIfLoaded?.window != nil, !Self.holderIsOnScreen(terminal) else { return }
        adopt()
        terminal.view.setNeedsLayout()
    }

    /// Whether a container on screen holds `terminal` now.
    static func holderIsOnScreen(_ terminal: UIViewController) -> Bool {
        terminal.parent?.viewIfLoaded?.window != nil
    }

    /// The container that held the terminal before this one took it: it gets it back when this
    /// one goes, even one that never reached a window (a page SwiftUI built and dropped at launch
    /// left the page on screen with an empty container, a black page).
    private weak var previousHolder: EmbeddedTerminalContainer?
    /// This page's insets, applied to the terminal whenever this page takes it.
    var pageInsets: UIEdgeInsets?

    deinit {
        let terminal = terminal, previous = previousHolder
        Task { @MainActor in
            guard terminal.parent == nil else { return }
            if let previous { previous.adoptIfStranded() } else {
                EmbeddedTerminalContainer.containers(of: terminal).allObjects
                    .first { $0.viewIfLoaded?.window != nil }?.adoptIfStranded()
            }
        }
    }

    private func adopt() {
        embeddedContainerLog.debug("adopt \(ObjectIdentifier(self).debugDescription, privacy: .public) from \(self.terminal.parent.map { ObjectIdentifier($0).debugDescription } ?? "none", privacy: .public) inWindow=\(self.viewIfLoaded?.window != nil, privacy: .public)")
        if let holder = terminal.parent as? EmbeddedTerminalContainer, holder !== self { previousHolder = holder }
        if terminal.parent != nil {
            terminal.willMove(toParent: nil)
            terminal.view.removeFromSuperview()
            terminal.removeFromParent()
        } else if terminal.isViewLoaded {
            // Its last container went away without removing it (its view stayed in that dead tree).
            terminal.view.removeFromSuperview()
        }
        addChild(terminal)
        terminal.view.translatesAutoresizingMaskIntoConstraints = true
        terminal.view.frame = view.bounds
        terminal.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(terminal.view)
        terminal.didMove(toParent: self)
        // Laid out for this page: a page that held it before left its own insets on it (the
        // composer and rows sat 26 pt off on a cold launch, over each other on the phone).
        if let pageInsets { terminal.setEmbeddedInsets(pageInsets) }
    }
}
#endif
