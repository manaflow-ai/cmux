#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// What a terminal page shows in place of its rows until the Mac's terminal is
/// attached: the page as last seen on this phone, as it was (never dimmed,
/// never covered), or, for a terminal never opened on this phone, a skeleton
/// of terminal lines with the shimmer (SPEC 7.1). Never made-up output, and
/// never a status pill over the content: the connection's state is one quiet
/// line by the composer, and only after ``QuietStatusGate/threshold``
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

    public init(topInset: CGFloat = 0, lastFrame: UIImage? = nil, showsPlaceholder: Bool = true) {
        self.topInset = topInset
        self.lastFrame = lastFrame
        self.showsPlaceholder = showsPlaceholder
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
                        .frame(width: (proxy.size.width - 24) * fraction, height: 12)
                }
            }
            .padding(.horizontal, 12)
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

/// Where the page's cover goes: under the status bar area (the skeleton's first line).
@MainActor @Observable final class TerminalCoverLayout {
    var topInset: CGFloat = 0
    /// The page is a takeover's held page (`TerminalTabPage.heldOver`): its cover is named apart
    /// in the frame probe.
    var heldOver = false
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
        // One view from connecting to live (R2-5): a tab back from the warm set or a cold
        // restore shows its last frame at once; once attached the frame stays until the live
        // rows are drawn, then goes in one frame: a cut, never a fade over live rows at other
        // positions (R3-4).
        // A held frame goes in one frame; the skeleton, which stands for no rows, fades out on
        // the app's 120 ms step as the live rows come (I24, `TerminalTabPage.coverFades`).
        let fades = TerminalTabPage.coverFades(heldFrame: model.coldFrame != nil)
        ZStack {
            switch Self.shown(model.connectionState, hasFrame: model.coldFrame != nil) {
            case .frame, .skeleton:
                TerminalConnectingView(topInset: layout.topInset, lastFrame: model.coldFrame,
                                       showsPlaceholder: !model.connectionState.keepsWarmFrame)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .ignoresSafeArea()
                    .transition(fades ? .opacity : .identity)
                    .cmuxFrameProbeMarker(layout.heldOver ? "terminal.heldcover" : "terminal.cover")
            case .nothing:
                Color.clear
            }
        }
        .animation(fades ? .easeOut(duration: 0.12) : nil, value: model.connectionState.isAttached)
    }
}
#endif
