#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// What a terminal page shows in place of its rows until the Mac's terminal is
/// attached: the page as last seen on this phone, as it was (never dimmed,
/// never covered), or, for a terminal never opened on this phone, a skeleton
/// of terminal lines with the shimmer (SPEC 7.1). Never made-up output, and
/// never a status pill over the content: the connection's state is one quiet
/// line in the page's top toast, and only after ``LinkNoticeGrace/delay``
/// (``TerminalModel/connectionLine``). It lies under the page's key row and
/// composer (``TerminalPageCover``), never over them.
///
/// Leo, 2026-11-12, on LTE: "wack reconnection state / just show the cache".
public struct TerminalConnectingView: View {
    /// The status bar area over the page.
    let topInset: CGFloat
    /// The page as last seen (a tab coming back from the warm set, a cold
    /// launch, or a dropped link).
    let lastFrame: UIImage?
    /// Whether a page with no frame draws the skeleton (a warm surface that
    /// keeps its own live rows draws nothing over them).
    let showsPlaceholder: Bool
    /// The page's side insets (iPhone Duo's Workspaces list and side strip): the skeleton's lines
    /// sit between them, where the rows will be. A last frame is the whole page and ignores them.
    let leading: CGFloat
    let trailing: CGFloat

    public init(topInset: CGFloat = 0, lastFrame: UIImage? = nil, showsPlaceholder: Bool = true,
                leading: CGFloat = 0, trailing: CGFloat = 0) {
        self.topInset = topInset
        self.lastFrame = lastFrame
        self.showsPlaceholder = showsPlaceholder
        self.leading = leading
        self.trailing = trailing
    }

    /// What the view draws: the cached frame wins; the skeleton only with no
    /// cache at all.
    enum Content: Equatable {
        case lastFrame
        case skeleton
        case nothing
    }

    static func content(hasLastFrame: Bool, showsPlaceholder: Bool) -> Content {
        if hasLastFrame { return .lastFrame }
        return showsPlaceholder ? .skeleton : .nothing
    }

    /// Line widths of the skeleton, as fractions of the width: a prompt, some
    /// output, a prompt.
    private static let lines: [CGFloat] = [0.42, 0.78, 0.64, 0.86, 0.52, 0.7, 0.3]

    private var skeleton: some View {
        GeometryReader { proxy in
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(Self.lines.enumerated()), id: \.offset) { _, fraction in
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                        .frame(width: max(0, proxy.size.width - 24 - leading - trailing) * fraction, height: 12)
                }
            }
            .padding(.leading, 12 + leading)
            .padding(.trailing, 12 + trailing)
            .padding(.top, topInset + 16)
            .cmuxMobileShimmer()
        }
        .accessibilityHidden(true)
    }

    public var body: some View {
        ZStack(alignment: .top) {
            switch Self.content(hasLastFrame: lastFrame != nil, showsPlaceholder: showsPlaceholder) {
            case .lastFrame:
                if let lastFrame {
                    GeometryReader { proxy in
                        Image(uiImage: lastFrame)
                            .resizable()
                            .interpolation(.medium)
                            .frame(width: proxy.size.width,
                                   height: proxy.size.width * lastFrame.size.height / max(1, lastFrame.size.width))
                            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                            .clipped()
                    }
                    .accessibilityHidden(true)
                }
            case .skeleton:
                skeleton
            case .nothing:
                EmptyView()
            }
        }
        .allowsHitTesting(false)
        #if DEBUG
        // An element of its own while it is up, so a UI test can tell a page still waiting from an
        // attached one (TerminalAttachUITests); its children are all hidden.
        .accessibilityElement(children: .ignore)
        #endif
        .accessibilityIdentifier("terminal.connecting")
        .environment(\.colorScheme, .dark)
    }
}

/// Where the page's cover goes: under the status bar area (the skeleton's first line), and what
/// places the card's text held over the page as its grid card placed it (`TerminalCardTextHold`).
@MainActor @Observable final class TerminalCoverLayout {
    var topInset: CGFloat = 0
    /// The page's side insets (iPhone Duo's Workspaces list and side strip).
    var leading: CGFloat = 0
    var trailing: CGFloat = 0
    /// The tab grid's card shape, its height over its width.
    var cardAspect: CGFloat = TerminalCardCrop.cardAspect
}

/// The page's cover (``TerminalConnectingView``) as the controller places it: in the page,
/// over the rows and under the dock, so the key row and the composer are there in their full
/// form from the first frame in every state of the link (cold launch, connecting, offline,
/// reattaching, attached). Over the whole page, a kept frame (a page-size still whose rows end
/// at the composer's top, the terminal background below them) hid both on every launch until
/// the attach drew the live rows (Aziz, 2026-12-03: "the composer bar doesn't appear after
/// launch ... the composer bar must always exist in its entire form").
struct TerminalPageCover: View {
    let model: TerminalModel
    let layout: TerminalCoverLayout

    /// What the cover draws in a state: the kept frame whenever the page has one (until the
    /// live rows are drawn, `TerminalModel.liveOutputDrawn`), else the skeleton while a page
    /// never opened here connects; a warm surface (reattaching, its Mac offline) keeps its own
    /// rows under nothing.
    enum Shown: Equatable {
        case frame
        case skeleton
        case nothing
    }

    static func shown(_ state: TerminalConnectionState, hasFrame: Bool) -> Shown {
        if hasFrame { return .frame }
        if state.keepsWarmFrame || state.isAttached { return .nothing }
        return .skeleton
    }

    var body: some View {
        // The card's place, read here: the page's first layout sets it after the cover is first
        // drawn, and a read inside the geometry reader below did not draw the text again (it
        // stayed at the page's top edge, 2026-12-15).
        let top = layout.topInset, leading = layout.leading, trailing = layout.trailing, aspect = layout.cardAspect
        let ground = model.pageBackground
        ZStack(alignment: .top) {
            waiting
            // A card opened from the tab grid that showed the Mac's screen as text: the same text,
            // laid out as the card stood in for the page (page-size, anchored at its top), over
            // whatever the page shows while it waits, until a frame with the Mac's rows is on
            // screen (`TerminalCardTextHold`). It takes no touches, as the whole cover takes none.
            if let text = model.heldCardText {
                GeometryReader { proxy in
                    ZStack(alignment: .top) {
                        // The page's ground, as on the card: the terminal behind has no rows yet.
                        Color(uiColor: ground)
                        TerminalCardScreenText(text: text, topInset: top, width: proxy.size.width,
                                               cardAspect: aspect, leading: leading, trailing: trailing)
                    }
                }
                .accessibilityHidden(true)
                .environment(\.colorScheme, .dark)
                // It dissolves into the rows, as the grown card dissolves into the page.
                .transition(.opacity)
            }
            // A card that showed a frame kept of the page: the same frame, from the page's top as
            // the card that stood in for the page drew it, until a frame with the Mac's rows is on
            // screen. The page's own kept frame (`waiting`) goes when the rows are parsed, which
            // is a frame or two before they are drawn: an empty page with a cursor in between.
            if let frame = model.heldCardFrame {
                GeometryReader { proxy in
                    Image(uiImage: frame)
                        .resizable()
                        .interpolation(.medium)
                        .frame(width: proxy.size.width, height: proxy.size.width * frame.size.height / max(1, frame.size.width))
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                        .clipped()
                }
                .ignoresSafeArea()
                .accessibilityHidden(true)
                .transition(.opacity)
            }
        }
        // The dissolve only: a cut with Reduce Motion (`unlessReduceMotion`).
        .animation(Animation.easeOut(duration: TerminalCardTextHold.dissolve).unlessReduceMotion,
                   value: model.heldCardText == nil && model.heldCardFrame == nil)
    }

    @ViewBuilder private var waiting: some View {
        // One view from connecting to live (R2-5): a tab back from the warm set or a cold
        // restore shows its last frame at once; once attached the frame stays until the live
        // rows are drawn, then goes in one frame: a cut, never a fade over live rows at other
        // positions (R3-4).
        switch Self.shown(model.connectionState, hasFrame: model.coldFrame != nil) {
        case .frame, .skeleton:
            TerminalConnectingView(topInset: layout.topInset, lastFrame: model.coldFrame,
                                   showsPlaceholder: !model.connectionState.keepsWarmFrame)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea()
                .transition(.identity)
        case .nothing:
            Color.clear
        }
    }
}
#endif
