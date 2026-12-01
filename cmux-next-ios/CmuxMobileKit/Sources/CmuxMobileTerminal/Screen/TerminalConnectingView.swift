#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// What a terminal page shows over its surface until the Mac's terminal is
/// attached: the page as last seen on this phone, as it was (never dimmed,
/// never covered), or, for a terminal never opened on this phone, a skeleton
/// of terminal lines with the shimmer (SPEC 7.1). Never made-up output, and
/// never a status pill over the content: the connection's state is one quiet
/// line by the composer, and only after ``QuietStatusGate/threshold``
/// (``TerminalModel/connectionLine``).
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
    /// The Mac's screen as text, as its `tabs` service last pushed it: drawn dimmed where
    /// there is no frame, for a tab not opened on this phone yet. Real rows, not live yet.
    let screenText: String?

    /// How far above this view's bottom edge the page's rows end now (the composer's top as it
    /// rests, keyboard up or down): the cover ends there (``coverBottom(height:rowsLift:)``). Nil:
    /// the view does not know (a grid card), and draws to its bottom.
    let rowsLift: CGFloat?
    /// The tab's Mac's terminal theme: ``screenText`` draws in its colors and font.
    let theme: CmuxMobileTerminalTheme?

    public init(topInset: CGFloat = 0, lastFrame: UIImage? = nil, showsPlaceholder: Bool = true,
                screenText: String? = nil, rowsLift: CGFloat? = nil, theme: CmuxMobileTerminalTheme? = nil) {
        self.topInset = topInset
        self.lastFrame = lastFrame
        self.showsPlaceholder = showsPlaceholder
        self.screenText = screenText
        self.rowsLift = rowsLift
        self.theme = theme
    }

    /// What the view draws: the cached frame wins; the skeleton only with no
    /// cache at all.
    enum Content: Equatable {
        case lastFrame
        case screenText
        case skeleton
        case nothing
    }

    /// Where a cover with no kept frame (the Mac's screen text or the skeleton) ends: the
    /// composer's top as it rests (`rowsLift` above the view's bottom), never below it.
    static func coverBottom(height: CGFloat, rowsLift: CGFloat?) -> CGFloat {
        max(0, height - max(0, rowsLift ?? 0))
    }

    static func content(hasLastFrame: Bool, showsPlaceholder: Bool, hasScreenText: Bool = false) -> Content {
        if hasLastFrame { return .lastFrame }
        // Only where the skeleton would be: a warm surface keeps its own live rows.
        if hasScreenText, showsPlaceholder { return .screenText }
        return showsPlaceholder ? .skeleton : .nothing
    }

    /// Line widths of the skeleton, as fractions of the width: a prompt, some
    /// output, a prompt.
    private static let lines: [CGFloat] = [0.42, 0.78, 0.64, 0.86, 0.52, 0.7, 0.3]

    private var skeleton: some View {
        GeometryReader { proxy in
            VStack(alignment: .leading, spacing: 10) {
                // visible-only: seven fixed skeleton bars, all on screen at once
                ForEach(Self.lines.indices, id: \.self) { index in
                    let fraction = Self.lines[index]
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
            switch Self.content(hasLastFrame: lastFrame != nil, showsPlaceholder: showsPlaceholder,
                                hasScreenText: screenText?.isEmpty == false) {
            case .lastFrame:
                if let lastFrame {
                    GeometryReader { proxy in
                        // As it was taken, top-anchored; it ends at the composer's top (never
                        // under the composer bar, as the other covers).
                        Image(uiImage: lastFrame)
                            .resizable()
                            .interpolation(.medium)
                            .frame(width: proxy.size.width,
                                   height: proxy.size.width * lastFrame.size.height / max(1, lastFrame.size.width))
                            .frame(width: proxy.size.width, height: Self.coverBottom(height: proxy.size.height, rowsLift: rowsLift), alignment: .top)
                            .clipped()
                            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                    }
                    .accessibilityHidden(true)
                    // R1: the page drawn from this phone's own frame cache (LaunchMarks.firstContent).
                    .onAppear { LaunchMarks.shared.firstContent("terminal", cached: true) }
                }
            case .screenText:
                GeometryReader { proxy in
                    // Ends at the composer's top, as the skeleton and a kept frame do: the Mac's
                    // rows never run on under the composer bar (Aziz, 2026-11-26: "the loading
                    // terminal placeholder shouldnt leak under the composer bar").
                    let bottom = Self.coverBottom(height: proxy.size.height, rowsLift: rowsLift)
                    TerminalCardScreenText(text: screenText ?? "", topInset: topInset, width: proxy.size.width,
                                           visibleHeight: rowsLift == nil ? nil : bottom, theme: theme)
                        .opacity(0.55)
                        .frame(width: proxy.size.width, height: bottom, alignment: .top)
                        .clipped()
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                }
                .accessibilityHidden(true)
            case .skeleton:
                GeometryReader { proxy in
                    skeleton
                        .frame(width: proxy.size.width, height: Self.coverBottom(height: proxy.size.height, rowsLift: rowsLift), alignment: .top)
                        .clipped()
                }
                .accessibilityHidden(true)
            case .nothing:
                EmptyView()
            }
        }
        .allowsHitTesting(false)
        .accessibilityIdentifier("terminal.connecting")
        .environment(\.colorScheme, .dark)
    }
}

/// The bound on a terminal page's connecting cover. A page whose Mac's rows never came drew the
/// skeleton's gray bars for good (Aziz's TestFlight build, 2026-11-25). Now the cover is a
/// skeleton only for ``bound``: past it, or at once when the session gave up or the Mac is
/// offline, the page says what is going on in words with Retry, and tries the attach again by
/// itself after each of ``retryDelays`` (the last one repeating) while the cover is up.
enum TerminalLoadWatch {
    /// How long the skeleton shows before the page says it is still connecting.
    static let bound: Duration = .seconds(8)
    /// The waits between the page's own retries of the attach, the first after ``bound``.
    static let retryDelays: [Duration] = [.seconds(8), .seconds(15), .seconds(30), .seconds(60)]

    /// The wait before the page's `attempt`th own retry (0 is the first).
    static func retryDelay(_ attempt: Int) -> Duration {
        retryDelays[min(max(0, attempt), retryDelays.count - 1)]
    }

    /// What the cover draws.
    enum Stage: Equatable {
        /// The skeleton (or the Mac's screen text): the rows are on their way.
        case loading
        /// Words and Retry, no gray bars (``TerminalLoadStalledPanel/notice(_:)``).
        case stalled
    }

    static func stage(_ state: TerminalConnectionState, waited: Duration) -> Stage {
        switch state {
        case .attached:
            return .loading
        case .failed, .offline:
            return .stalled
        case .connecting, .reattaching:
            guard waited >= bound else { return .loading }
            return .stalled
        }
    }
}

/// The connecting cover past ``TerminalLoadWatch/bound``: what is going on and Retry, centered
/// on the page, in place of the skeleton.
public struct TerminalLoadStalledPanel: View {
    let state: TerminalConnectionState
    /// The link's own status line for the Mac (``TerminalModel/linkStatus``): a network that
    /// blocks the link says so there, and that is the reason shown, over the generic words.
    let linkStatus: String?
    let retry: @MainActor () async -> Void

    public init(state: TerminalConnectionState, linkStatus: String? = nil, retry: @escaping @MainActor () async -> Void) {
        self.state = state
        self.linkStatus = linkStatus
        self.retry = retry
    }

    /// What the panel says: what is going on, and what Retry does about it (nil: attached).
    static func notice(_ state: TerminalConnectionState, linkStatus: String? = nil) -> (title: String, detail: String)? {
        func named(_ mac: String?) -> String { mac.flatMap { $0.isEmpty ? nil : $0 } ?? "your Mac" }
        // "Offline" alone repeats the title: the generic reason stays.
        let status = linkStatus.flatMap { $0.isEmpty || $0 == "Offline" ? nil : $0 }
        switch state {
        case .failed:
            return ("Can't reach this terminal", status ?? "Check that the Mac is on and cmux is open.")
        case .offline:
            return (state.quietLine ?? "Your Mac is offline", status ?? "The terminal opens when it is back.")
        case .connecting(let mac), .reattaching(let mac):
            // retry-prompt-ok: progress text: the view is already retrying on its own, it asks nothing of the person
            return ("Still connecting to \(named(mac))", "Trying again.")
        case .attached:
            return nil
        }
    }

    /// Whether the panel draws Retry: for every state it can show in (Leo, 2026-11-27:
    /// "Hidden-error changes keep Retry tested."; held by `HiddenWordsKeepRetryTests`).
    static func offersRetry(_ state: TerminalConnectionState) -> Bool { !state.isAttached }

    public var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "terminal")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(Color.white.opacity(0.6))
                .accessibilityHidden(true)
            if let notice = Self.notice(state, linkStatus: linkStatus) {
                Text(verbatim: notice.title)
                    .font(.headline)
                    .foregroundStyle(Color.white)
                    .multilineTextAlignment(.center)
                Text(verbatim: notice.detail)
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.7))
                    .multilineTextAlignment(.center)
            }
            if Self.offersRetry(state) {
                RetryButton(action: retry)
                    .accessibilityIdentifier("terminal.connecting.retry")
            }
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal.connecting.stalled")
        .environment(\.colorScheme, .dark)
    }
}
#endif
