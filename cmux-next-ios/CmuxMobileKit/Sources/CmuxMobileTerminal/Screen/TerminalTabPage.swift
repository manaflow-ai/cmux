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
        // Made while the tab grid has the screen: its dock comes in as a fade once the page is
        // shown, as a page made before does (`TerminalZoomDock`).
        if self.madeForGrid { controller.zoomDock(.gridOpens) }
        // And it stands in for its rows with the text its card showed, until it has drawn them
        // (`TerminalCardTextHold`).
        self.model.pageMade(openedFromGrid: self.madeForGrid)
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
    /// The tab grid has the screen and no page of this tab was made yet.
    private var madeForGrid = false
    /// Counts the zoom's events heard: a later one overrules a forgetting still owed (`zoomDock`).
    private var zoomEvents = 0
    /// The pages that show the controller (`SharedContentHomes`).
    private var pageHomes = SharedContentHomes<TerminalPageHome>()
    /// A turn of the main queue is asked for to settle the page's input (`settleInputAfterPass`).
    private var settleOwed = false

    public init(model: TerminalModel) {
        self.model = model
    }

    /// A page's home was made: the controller moves into it (from a page being replaced).
    func claimPage(_ home: TerminalPageHome) {
        pageHomes.claim(home)
        placeController()
    }

    /// A page's home goes. If it held the controller, the newest page left takes it, so the
    /// page that stays never ends up empty.
    func releasePage(_ home: TerminalPageHome) {
        let next = pageHomes.release(home, held: controllerMade && controller.parent === home)
        // Dropped inside a move (the page the controller was going to), the move itself goes on to
        // the newest page left (`placeController`).
        if next != nil { placeController() }
    }

    /// The controller is moving between pages (`placeController`).
    private var placing = false

    /// The controller goes to the newest page (`SharedContentHomes`), and only one move runs at a
    /// time. A move takes the terminal's view out of the window, and what that runs (the page's
    /// `viewWillDisappear`, a first responder resigning, the keyboard going, a layout of the pages
    /// around it) can make or drop a page of this tab before the move is done. Moved into that page
    /// from inside the first move, the controller was let go by the first move's end with its view
    /// still in the new page, and taken as the first page's child, which UIKit refuses
    /// (`UIViewControllerHierarchyInconsistency`, the tab bench after a new terminal from the grid's
    /// (+) menu, 2026-12-21). So a page made or dropped meanwhile only changes the pages, and the
    /// move goes on until the controller is in the newest page there is.
    private func placeController() {
        guard !placing else { return }
        placing = true
        defer { placing = false }
        // Each pass ends in the newest page or finds it there; a bound against pages that keep
        // coming in each other's moves.
        for _ in 0..<8 {
            guard let newest = pageHomes.homes.last, !newest.holds(controller) else { return }
            newest.adopt(controller)
        }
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

    /// Puts the page's views in (or out of) accessibility and hit-testing.
    /// SwiftUI's bridge reads a hosted view's `accessibilityElements`, so an
    /// empty list is set as well as the hidden flag.
    static func expose(_ view: UIView, _ exposed: Bool) {
        exposeToAccessibility(view, exposed)
        if view.isUserInteractionEnabled != exposed { view.isUserInteractionEnabled = exposed }
    }

    private static func exposeToAccessibility(_ view: UIView, _ exposed: Bool) {
        if view.accessibilityElementsHidden == exposed { view.accessibilityElementsHidden = !exposed }
        if exposed {
            if view.accessibilityElements != nil { view.accessibilityElements = nil }
        } else if (view.accessibilityElements?.isEmpty ?? false) == false {
            view.accessibilityElements = []
        }
    }

    /// The same from inside SwiftUI's update of the page (`updateUIViewController`), where no
    /// first responder may change, in either direction. UIKit changes it with a view's user
    /// interaction: turned off over a first responder it ends the editing on the spot, and turned
    /// back on it gives the keyboard back to the responder it took it from. A first responder
    /// that changes inside the pass asks the hosting view, mid-update, whether it takes the
    /// keyboard: the graph reads itself and the app hangs at 100 % CPU (the tab drawer opened
    /// over a terminal holding the keyboard; a tab left with the keyboard up and come back to,
    /// 2026-12-14).
    ///
    /// So the pass changes accessibility, and hit-testing only where that can move no keyboard
    /// (off, over a page that holds none). Anything else is left to `settleInput`, and this
    /// answers that it is owed.
    static func exposeInPass(_ view: UIView, _ exposed: Bool) -> Bool {
        exposeToAccessibility(view, exposed)
        guard view.isUserInteractionEnabled != exposed else { return false }
        if !exposed, !view.holdsFirstResponder {
            view.isUserInteractionEnabled = false
            return false
        }
        return true
    }

    /// The page's update left its keyboard or hit-testing owed: it is settled on the main queue's
    /// next turn, once for however many updates asked. Not in the update, and not in an
    /// `onChange` behind it either: SwiftUI can run the update from inside the change of an
    /// observed value (the drawer's `chrome.drawerChrome`), and a keyboard let go there made the
    /// views that read the value render the old one and keep it (the host's Back stayed over the
    /// drawer's close button, 2026-12-14).
    func settleInputAfterPass() {
        guard !settleOwed else { return }
        settleOwed = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.settleOwed = false
            self.settleInput()
        }
    }

    /// The page that shows the controller says whether it takes input (`TerminalPageHome`): a
    /// page being replaced stops while the one that took its controller goes on. A page that
    /// stopped taking input (a zoom to the grid, a swipe, the page menu or the tab drawer took
    /// it) lets go of the keyboard its own composer or terminal holds (`hideKeyboard`), as in
    /// Safari. A page built not taking input never stopped: the keyboard it raises stays (I24),
    /// and its hit-testing with it until that keyboard goes.
    func settleInput() {
        guard controllerMade, let home = controller.parent as? TerminalPageHome, let takesInput = home.takesInput else { return }
        if takesInput {
            home.stoppedTakingInput = false
            Self.expose(controller.view, true)
            return
        }
        if home.stoppedTakingInput {
            home.stoppedTakingInput = false
            if controller.view.holdsFirstResponder { controller.hideKeyboard() }
        }
        if !controller.view.holdsFirstResponder { Self.expose(controller.view, false) }
    }

    /// The tab grid is about to show this tab's card.
    public func prepareCard() {
        // The page's frame is copied here and composed off the main thread: this runs in the
        // tap that opens the grid, before the zoom's first frame, and the composing on the main
        // thread held that frame 8 to 10 ms (a 60 Hz frame's budget is 16.7). The page itself
        // flies in the zoom; its card shows this still only once the grid has settled.
        model.refreshCardSnapshot()
        // The grid opens: the page becomes a picture in its card. TabsKit
        // does not lay the page out again until it zooms back in, so it is
        // taken out of accessibility and hit-testing here; the page's next
        // interactive update puts it back (V3-4, T-TABS-14).
        controller.viewIfLoaded.map { Self.expose($0, false) }
        // And its dock goes: the card's still has none (`TerminalZoomDock`).
        controller.zoomDock(.gridOpens)
    }

    /// The tab zoom took the page or gave it back: its dock follows (`TerminalZoomDock`). A host
    /// only ever shown as a grid card has no page, and makes none here: it remembers that the
    /// grid has the screen for the page it may make as its card is opened.
    public func zoomDock(_ event: TerminalZoomDock.Event) {
        zoomEvents += 1
        guard controllerMade else {
            var dock = TerminalZoomDock()
            if madeForGrid { _ = dock.take(.gridOpens) }
            // A zoom that heads to a page leaves it: the page is made as that zoom lands.
            if event != .headsToPage { _ = dock.take(event) }
            if event == .gridCovered, madeForGrid {
                // The page that covers the grid can be this tab's own, made in the update that
                // says so (the zoom landed on its card): heard before the page is made, this
                // gave it its dock whole in the landing's frame and none of its card's text. So
                // the grid is forgotten a turn of the main queue later, when that update is over;
                // a page made by then hears it there, and its dock fades in.
                let heard = zoomEvents
                Task { @MainActor [weak self] in
                    guard let self, self.zoomEvents == heard else { return }
                    if self.controllerMade { self.controller.zoomDock(.gridCovered) } else { self.madeForGrid = false }
                }
                return
            }
            madeForGrid = dock.away
            return
        }
        controller.zoomDock(event)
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
    /// Status bar (top) and toolbar (bottom) over the page, and the screen's side insets.
    let insets: EdgeInsets
    /// The page is settled full screen (no zoom, swipe or open menu).
    let isInteractive: Bool
    /// Something of the workspace covers the page while it stays settled (its chat face, a
    /// sheet that takes the screen): it takes input as before, but its size goes back to the Mac.
    let isCovered: Bool
    /// A live page beside the active one (a warm neighbour of the horizontal tabs).
    let isNeighbour: Bool

    /// The tab grid's card shape, its height over its width (TabsKit's `tabsKitCardAspect`): the
    /// text a card opened from the grid showed is held over the page as the card laid it out.
    let cardAspect: CGFloat

    public init(host: TerminalTabHost, insets: EdgeInsets, isInteractive: Bool, isCovered: Bool = false, isNeighbour: Bool = false,
                cardAspect: CGFloat = TerminalCardCrop.cardAspect) {
        self.cardAspect = cardAspect
        self.host = host
        self.insets = insets
        self.isInteractive = isInteractive
        self.isCovered = isCovered
        self.isNeighbour = isNeighbour
    }

    public var body: some View {
        @Bindable var model = host.model
        EmbeddedTerminalControllerView(host: host, insets: insets, isInteractive: isInteractive, cardAspect: cardAspect)
            // Zoomed into the grid or mid-swipe, the page is a picture: its
            // composer and key bar are not controls then (R4-3).
            .accessibilityHidden(!isInteractive)
            // Only a page on screen, settled and taking input sizes the Mac's
            // terminal; the grid, a swipe away, another tab, its chat face, a
            // sheet over it or leaving the workspace release it (PROTOCOL.md,
            // "Terminal size claims"). A neighbour says so before it says it
            // is not shown, so one never shown releases at once.
            .onAppear {
                host.model.setPageNeighbour(isNeighbour)
                host.model.setCoveredByWorkspace(isCovered)
                host.model.setPageShown(isInteractive)
            }
            .onChange(of: isNeighbour) { _, neighbour in host.model.setPageNeighbour(neighbour) }
            .onChange(of: isCovered) { _, covered in host.model.setCoveredByWorkspace(covered) }
            .onChange(of: isInteractive) { _, interactive in host.model.setPageShown(interactive) }
            .onDisappear { host.model.setPageShown(false) }
            // No `.ignoresSafeArea()`: TabsKit lays the page out full screen and its insets
            // (`insets`) place the rows. SwiftUI measures a view's safe area on screen, through
            // the zoom's scale: ignoring it stretched the zooming page out to the screen's edges
            // wherever it crossed one (the Duo's Workspaces list, the side strip, the status bar
            // and toolbar), so the terminal was laid out again mid-zoom at another width and
            // place: its rows cut or gone from the card, rewrapped, or a row lower for a frame.
            .background(Color.black)
            // Not attached, the page as last seen on this phone (or a skeleton for a terminal
            // never opened here) is drawn by the controller under the key row and the composer
            // (`TerminalPageCover`): an overlay here covered them until the attach. No status
            // over the content: the connection's line is the workspace's top toast after the
            // link's grace, 3.5 s (`TerminalModel.connectionLine`, `LinkNoticeGrace.delay`).
            // Presented by the controller (UIKit), not with `.sheet` here: a
            // SwiftUI sheet presented from inside the TabsKit page left the
            // controller's keyboard layout guide at 172 pt with no keyboard
            // (the stack jumped to the top) until the next keyboard change.
            .onChange(of: model.showArtifacts) { _, shown in
                if shown { host.controller.presentArtifacts() } else { host.controller.dismissArtifacts() }
            }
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
    /// The grid card's height over its width (TabsKit's `tabsKitCardAspect`): how much of the page it shows.
    let cardAspect: CGFloat
    /// The card stands in for its page in TabsKit's zoom (`tabsKitCardAnchored`): the frame is drawn
    /// from the page's top, as the page shows it, and the kit moves it to the card's crop
    /// (`anchorOffset`) with the zoom's scale, as it moves the live page. Before, the page shrank
    /// onto its card showing its top rows and cut to the newest ones when the zoom landed
    /// (2026-12-14), and cut back as it left. On the grid the card places the frame itself.
    let kitAnchored: Bool

    public init(model: TerminalModel, insets: EdgeInsets, prefersFrame: Bool = false,
                cardAspect: CGFloat = TerminalCardCrop.cardAspect, kitAnchored: Bool = false) {
        self.cardAspect = cardAspect
        self.kitAnchored = kitAnchored
        self.model = model
        self.insets = insets
        self.prefersFrame = prefersFrame
    }

    public var body: some View {
        // A picture of the page: TabsKit labels the card; nothing inside it
        // is a control (R4-3).
        cardContent.accessibilityHidden(true)
    }

    /// Page points under a terminal's rows at rest: the bottom bar's inset and the dock (the key
    /// row and the composer), less the 6 pt a still's last row keeps over them. The whole dock,
    /// as a page starts with: what a grid's cards of one shape end above (`TabsKitCardShape.viewport`).
    @MainActor
    public static func bottomChrome(insets: EdgeInsets, visibility: TerminalDockVisibility = TerminalDockVisibility()) -> CGFloat {
        insets.bottom + TerminalDockMetrics().restingStackHeight(
            lineHeight: UIFont.preferredFont(forTextStyle: .body).lineHeight, visibility: visibility) - 6
    }

    /// The still's place on a card `width` wide that shows `width x aspect` points of the page.
    private static func crop(model: TerminalModel, image: UIImage, insets: EdgeInsets, width: CGFloat, aspect: CGFloat) -> TerminalCardCrop {
        let scale = width / max(1, image.size.width)
        // A still holds the rows only (qa11): the card ends just under the
        // last row, which rests on the dock's top (the key row) at rest.
        let chrome = bottomChrome(insets: insets, visibility: TerminalDockVisibility(chromeHidden: model.chromeHidden,
                                                                                    composerPresented: model.composerPresented))
        // And no lower than the rows drawn: a short screen is shown from its top (`bottomTrim`).
        let imageHeight = image.size.height * scale
        return TerminalCardCrop(width: width, imageHeight: imageHeight,
                                bottomTrim: TerminalCardCrop.bottomTrim(chrome: chrome * scale, imageHeight: imageHeight,
                                                                        rowsEnd: model.snapshotRowsEnd, margin: 6 * scale),
                                aspect: aspect)
    }

    /// TabsKit's `zoomContentOffset` for this terminal: how far (page points) the page, and its
    /// card drawn `kitAnchored`, move up so a card that shows the top `visibleHeight` points ends
    /// just under the newest rows. 0 when the card shows no frame of the page (the Mac's screen
    /// as text, connecting, the placeholder), which is laid out from the card's top. Read in view
    /// updates: it makes nothing.
    @MainActor
    public static func anchorOffset(model: TerminalModel, insets: EdgeInsets, pageWidth: CGFloat, visibleHeight: CGFloat) -> CGFloat {
        guard pageWidth > 0, visibleHeight > 0, let image = model.heldCardFrame ?? model.snapshot else { return 0 }
        // The page made as this card opens asks what its card showed at this width (`pageMade`).
        model.cardPageWidth = pageWidth
        switch chosen(model, pageWidth: pageWidth) {
        case .snapshot, .savedFrame:
            return crop(model: model, image: image, insets: insets, width: pageWidth, aspect: visibleHeight / pageWidth).anchorOffset
        default:
            return 0
        }
    }

    /// What the card shows of `model` now, on a page `pageWidth` wide. While the page holds what
    /// its card showed over its rows (`TerminalCardTextHold`: the Mac's screen as text, or a kept
    /// frame) the card is that too: the card that stood in for the page dissolves into it as the
    /// zoom lands, and a card that turned to "connecting" in those frames (its page's session had
    /// just started) showed the skeleton or the frame from the page's top instead.
    @MainActor
    private static func chosen(_ model: TerminalModel, pageWidth: CGFloat) -> TerminalCardContent {
        if model.heldCardText != nil { return .screenText }
        if model.heldCardFrame != nil { return .savedFrame }
        let started = model.controller?.started == true
        return TerminalCardContent.choose(sessionStarted: started,
                                          connecting: model.connectionState.cardShowsConnecting(sessionStarted: started),
                                          hasSnapshot: TerminalCardFrameFit.shows(frameWidth: model.cardFramePageWidth, started: started,
                                                                                  pageWidth: pageWidth, screenText: model.cardScreenText),
                                          screenText: model.cardScreenText, screenTextIsNewer: model.cardScreenTextIsNewer)
    }

    private var cardContent: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                // The page's ground (`pageBackground`, which the top bar's band paints too).
                Color(uiColor: model.pageBackground)
                let started = model.controller?.started == true
                let held = model.heldCardText
                let chosen = Self.chosen(model, pageWidth: geo.size.width)
                let content = prefersFrame ? chosen.preferringFrame(hasSnapshot: model.snapshot != nil, started: started) : chosen
                switch content {
                case .connecting:
                    TerminalConnectingView(topInset: insets.top, lastFrame: model.snapshot,
                                           leading: insets.leading, trailing: insets.trailing)
                case .screenText:
                    TerminalCardScreenText(text: held ?? model.cardScreenText ?? "", topInset: insets.top, width: geo.size.width,
                                           pageFont: prefersFrame, pageHeight: prefersFrame ? geo.size.height - insets.bottom : nil,
                                           cardAspect: cardAspect, leading: insets.leading, trailing: insets.trailing)
                case .snapshot, .savedFrame:
                    if let image = model.heldCardFrame ?? model.snapshot {
                    let crop = Self.crop(model: model, image: image, insets: insets, width: geo.size.width, aspect: cardAspect)
                    // The newest rows and the prompt at the card's bottom edge (V5-6). A frozen
                    // preview is the page as the page shows it: the frame's top on the card's top. Cut
                    // to the grid card's bottom, a fresh shell's prompt (on the page's first rows) went
                    // off the card's top and the dock showed an empty card (Aziz, 2026-12-03).
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.medium)
                        .frame(width: geo.size.width, height: crop.imageHeight)
                        .offset(y: TerminalCardCrop.top(crop, asPage: prefersFrame || kitAnchored))
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                        .clipped()
                        // Never dimmed: a frame kept from an earlier launch is the page as this
                        // phone drew it, and the card shows it as the page would open.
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
                    // Where the page's rows start: between the side insets (iPhone Duo's Workspaces list
                    // and side strip), which is the part of the page a card of its band shows. At 12 pt
                    // from the page's edge the prompt sat under the list and the dock's card was black.
                    .padding(.leading, 12 + insets.leading)
                    .padding(.trailing, 12 + insets.trailing)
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
    /// The grid card's height over its width (`TerminalCardCrop.aspect`).
    var cardAspect: CGFloat = TerminalCardCrop.cardAspect
    /// The page's side insets (iPhone Duo: the floating Workspaces list, the side strip): the rows
    /// start and fit where the page's terminal does, which is what a card of the page's band shows.
    var leading: CGFloat = 0
    var trailing: CGFloat = 0

    /// A cell's width over the font size, of the font the rows are drawn in: measured, since the
    /// system's monospaced cell is wider than the 0.6 em assumed before (about 0.62), which put
    /// the last column or two of a full-width row past the card's right edge (2026-12-15).
    static let cellWidth: CGFloat = {
        let font = UIFont.monospacedSystemFont(ofSize: 100, weight: .regular)
        return max(0.6, ("0" as NSString).size(withAttributes: [.font: font]).width / 100)
    }()

    /// The font size the rows are drawn at: the page's (`pageFont`), else one that fits
    /// `columns` across `width` (``cellWidth``), between 5 and 13.
    static func fontSize(width: CGFloat, columns: Int, pageFont: Bool) -> CGFloat {
        if pageFont { return CGFloat(CmuxMobilePreferences.terminalFontSize()) }
        return min(13, max(5, (width - 12) / (CGFloat(max(40, columns)) * cellWidth)))
    }

    var body: some View {
        let all = TerminalCardScreenLines.shown(text, capacity: .max)
        let size = Self.fontSize(width: width - leading - trailing, columns: all.map(\.count).max() ?? 40, pageFont: pageFont)
        // Only the card's visible part counts: the last rows that fit, the prompt at the bottom (qa11).
        let lineHeight = UIFont.monospacedSystemFont(ofSize: size, weight: .regular).lineHeight
        let shown = TerminalCardScreenLines.shown(text, capacity: TerminalCardScreenLines.capacity(
            visibleHeight: pageHeight ?? width * cardAspect, topInset: topInset, lineHeight: lineHeight))
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
                Text(String(line).isEmpty ? " " : String(line))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .font(.system(size: size, design: .monospaced))
        .foregroundStyle(Color.white.opacity(0.88))
        .padding(.leading, 6 + leading)
        .padding(.trailing, 6 + trailing)
        .padding(.top, topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }
}

struct EmbeddedTerminalControllerView: UIViewControllerRepresentable {
    let host: TerminalTabHost
    let insets: EdgeInsets
    let isInteractive: Bool
    var cardAspect: CGFloat = TerminalCardCrop.cardAspect

    func makeUIViewController(context: Context) -> TerminalPageHome {
        // The same controller comes back when the tab is shown again, and a page being
        // replaced may still hold it for a moment: each page is a home of its own, and the
        // host moves the controller between them (`TerminalTabHost.claimPage`).
        let home = TerminalPageHome(host: host)
        host.claimPage(home)
        return home
    }

    func updateUIViewController(_ home: TerminalPageHome, context: Context) {
        let controller = host.controller
        // The side insets too (iPhone Duo's vertical bar): the rows, the grid the phone claims and
        // the composer keep between them. The hosted controller has no safe area of its own.
        controller.setEmbeddedInsets(UIEdgeInsets(insets, layoutDirection: context.environment.layoutDirection))
        controller.setCardAspect(cardAspect)
        // Zoomed into the grid or mid-swipe the page is a picture: SwiftUI's
        // `accessibilityHidden` does not reach a representable's UIKit views,
        // so its composer, Return and Scroll to bottom stayed exposed and took
        // taps and VoiceOver focus inside the card (V3-4, T-TABS-14).
        //
        // Never a first responder change in here, in either direction: this runs inside
        // SwiftUI's update, and a keyboard let go or taken back in it hangs the app
        // (`TerminalTabHost.exposeInPass`). A zoom to the grid, a swipe, the page menu or the tab
        // drawer takes the page and its keyboard goes, as in Safari, after the pass
        // (`settleInput`). Only when the page stops taking input, and only a keyboard its own
        // composer or terminal holds: every live page hears every keyboard, so the page sliding
        // out took down the keyboard of the tab New Tab slid in, and that tab's own page, not yet
        // taking input mid-slide, took down the keyboard its composer raised as it reached the
        // window (I24: the keyboard rose and fell during the slide).
        // A settled page has its dock, whatever the zoom left (`TerminalZoomDock`): an alpha, never a
        // first responder change.
        if isInteractive { controller.zoomDock(.takesInput) }
        home.inPass = true
        defer { home.inPass = false }
        if TerminalTabPage.stopsTakingInput(wasInteractive: home.takesInput, isInteractive: isInteractive) {
            home.stoppedTakingInput = true
        }
        home.takesInput = isInteractive
        let owed = TerminalTabHost.exposeInPass(controller.view, isInteractive)
        if owed || home.stoppedTakingInput { host.settleInputAfterPass() }
    }

    static func dismantleUIViewController(_ home: TerminalPageHome, coordinator: Coordinator) {
        home.host?.releasePage(home)
    }
}

/// One page's place for its tab's terminal controller (see `TerminalTabHost.claimPage`).
final class TerminalPageHome: UIViewController {
    private(set) weak var host: TerminalTabHost?
    /// Whether the page took input on its last update (nil before its first).
    var takesInput: Bool?
    /// The page stopped taking input and its keyboard is still to go (`TerminalTabHost.settleInput`).
    var stoppedTakingInput = false
    /// SwiftUI is updating the page (`updateUIViewController` is running): no first responder
    /// changes while this is set.
    fileprivate(set) var inPass = false

    init(host: TerminalTabHost) {
        self.host = host
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (home: TerminalPageHome, _: UITraitCollection) in
            home.passInterfaceStyle()
        }
    }

    /// Takes the controller from wherever it is: from its parent, and its view from wherever it
    /// still is. A page SwiftUI took out can leave the controller with no parent while its view is
    /// still inside that page's view (kept a moment for the removal); UIKit refuses a child whose
    /// view another controller's view holds (`UIViewControllerHierarchyInconsistency`). The tab
    /// bench's app crashed in `adopt` at base and at head; this is one refusal that ends there
    /// (`TerminalPageHomeTests`).
    ///
    /// Letting go runs other code: the view leaving the window runs the page's `viewWillDisappear`,
    /// a first responder resigning and the keyboard going, and those can put the controller in a
    /// page again (the bench crashed in `adopt` once more: another page of the tab was made inside
    /// the move and took the controller, `TerminalTabHost.placeController`). So the controller is
    /// let go until it is free, whatever ran meanwhile, and never taken while its view is in
    /// another controller's view.
    func adopt(_ controller: UIViewController) {
        guard !holds(controller) else { return }
        for _ in 0..<4 where !Self.isFree(controller) {
            Self.letGo(controller)
        }
        guard Self.isFree(controller) else { return }
        addChild(controller)
        passInterfaceStyle()
        controller.view.frame = view.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(controller.view)
        controller.didMove(toParent: self)
    }

    /// This page shows `controller`: its child, its view in the page's.
    func holds(_ controller: UIViewController) -> Bool {
        controller.parent === self && controller.viewIfLoaded?.superview === viewIfLoaded
    }

    /// No parent, and its view (if made) in no other view.
    private static func isFree(_ controller: UIViewController) -> Bool {
        controller.parent == nil && controller.viewIfLoaded?.superview == nil
    }

    /// Takes `controller` out of its parent and its view out of wherever it is, each step only when
    /// it is still needed: the steps before can have moved it.
    private static func letGo(_ controller: UIViewController) {
        let parent = controller.parent
        if parent != nil { controller.willMove(toParent: nil) }
        if let view = controller.viewIfLoaded, view.superview != nil { view.removeFromSuperview() }
        // Another parent took it meanwhile: the next pass lets go of that one, told first.
        if let now = controller.parent, now === parent { controller.removeFromParent() }
    }

    /// The page's light or dark goes to the controller over the controller's own terminal style, as
    /// SwiftUI gives it to a controller it hosts with no home between them. With the controller's
    /// style the page's top scroll edge drew dark over a light page: a 1 px line under the status
    /// bar and a darker blur in light mode on iPhone.
    private func passInterfaceStyle() {
        let style = UITraitCollection(userInterfaceStyle: traitCollection.userInterfaceStyle)
        for child in children {
            setOverrideTraitCollection(style, forChild: child)
        }
    }
}

extension TerminalTabPage {
    /// The page stops taking input on this update (a zoom, a swipe or the page menu takes it). A
    /// page built not taking input (a tab sliding in, a live host a takeover put in a page's place)
    /// never stopped: the keyboard it raises stays.
    static func stopsTakingInput(wasInteractive: Bool?, isInteractive: Bool) -> Bool {
        wasInteractive == true && !isInteractive
    }
}

private extension UIView {
    /// This view or one inside it holds the keyboard.
    var holdsFirstResponder: Bool {
        isFirstResponder || subviews.contains { $0.holdsFirstResponder }
    }
}
#endif
