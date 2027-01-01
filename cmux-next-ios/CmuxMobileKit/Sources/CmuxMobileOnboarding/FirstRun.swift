#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// Setup's first page after sign-in: a paged strip of real cmux screens (Aziz
/// 2026-11-28: "screenshot previews in an inline paged scroll ... with concise
/// text"), one per thing the phone does on the Mac: its terminals, its agent
/// sessions, Chief and its browser. Each page is a screenshot of the app itself
/// under one short line (Aziz 2026-12-01: two lines were excessive; 2026-12-17:
/// the line goes above the screenshot, every page's line in one size, at one
/// width, its lines balanced). No page
/// title over the strip (Aziz 2026-11-30: the header was redundant). The next
/// page peeks in at the edge so the strip reads as one to swipe; the dots under
/// it say where you are and move there on a tap. Continue moves to the next
/// page and leaves the strip from the last one; Skip, in the navigation bar,
/// leaves it from any other page for the next thing setup asks (Aziz
/// 2026-12-01). The welcome before sign-in stays free of feature copy (SPEC 5.2).
struct IntroStep: View {
    let next: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The strip always opens on its first page. Pages move only after the strip is laid out
    /// (Continue, a swipe, a dot): a page set before its first layout was not reliably applied,
    /// so the line and dot could name a page the strip was not showing (round 7, fleet captures).
    @State private var page: IntroTourPage.ID? = IntroTourPage.all.first?.id
    /// The display the previews are drawn for; it changes as the device turns or folds.
    @State private var display: IntroDisplay?

    /// The page after the current one, or nil on the last page (Continue then leaves). The
    /// strip's scroll position can read nil mid-bounce; that is the first page, not the last.
    private var pageAfter: IntroTourPage? { IntroTourPage.page(after: page ?? IntroTourPage.all.first?.id) }

    var body: some View {
        let large = dynamicTypeSize.isAccessibilitySize
        VStack(spacing: 0) {
            if large {
                // Accessibility sizes: the page scrolls, the screenshots keep a readable height.
                ScrollView {
                    tour(shotHeight: 320)
                        .padding(.bottom, 24)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                // The screenshots take the height the captions and actions leave.
                tour(shotHeight: nil)
                    .frame(maxHeight: .infinity)
            }
            PrimaryCapsule("Continue", action: advance)
                .accessibilityIdentifier("setup.intro.continue")
                .frame(maxWidth: 440)
                .padding(.horizontal, theme.metrics.sideMargin)
                .padding(.top, 12)
                .padding(.bottom, 24)
        }
        .background(theme.colors.bg.color.ignoresSafeArea())
        .background(IntroDisplayReader { display = $0 }.accessibilityHidden(true))
        .toolbar {
            // Hidden on the last page, where Continue already leaves. The item stays in the bar,
            // unseen and without its glass: a bar left with no item collapsed and the strip jumped
            // up and grew (Aziz 2026-12-02: "preserve the top inset"). `.toolbarVisibility(.visible)`
            // kept the empty bar's height on iPhone, but not on iPhone Duo's inner display, a
            // regular width, where the empty bar took none.
            CmuxMobileToolbarItem(placement: .topBarTrailing, hidden: pageAfter == nil) {
                let last = pageAfter == nil
                if CmuxMobileDevice.isPad && last {
                    // An invisible toolbar button can still appear in the iPad
                    // accessibility tree. Keep the row without a button in it.
                    Color.clear.frame(width: 44, height: 44)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                } else {
                    Button("Skip", action: next)
                        .accessibilityIdentifier("setup.intro.skip")
                        .opacity(last ? 0 : 1)
                        .disabled(last)
                        .accessibilityHidden(last)
                }
            }
        }
        .toolbarVisibility(.visible, for: .navigationBar)
        // Inline: the page has no title, and the bar's empty large-title band (52 pt) put the
        // caption 90 pt under Skip while every other gap on the page is about 20 pt (Aziz
        // 2026-12-18: "the margins look off"). The band's height goes to the screenshots.
        .toolbarTitleDisplayMode(.inline)
        #if DEBUG
        // The recorded onboarding demo leaves the strip in one step, as Skip does.
        .onChange(of: DemoDirector.shared.serial) { if DemoDirector.shared.command == .setupContinue { next() } }
        #endif
    }

    /// Continue: the next page of the strip, or the next thing setup asks from the last one.
    /// VoiceOver stays on Continue, so it hears the page it moved to.
    private func advance() {
        guard let after = pageAfter else {
            next()
            return
        }
        withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { page = after.id }
        // High priority: the scroll, the caption swap and (on the last page) Skip leaving the
        // navigation bar all change what VoiceOver sees in the same pass, and would cut off a
        // default-priority announcement.
        UIAccessibility.post(notification: .announcement, argument: NSAttributedString(
            string: after.spoken,
            attributes: [.accessibilitySpeechAnnouncementPriority: UIAccessibilityPriority.high]))
    }

    /// The current page's line, the strip and the dots. `shotHeight`: a fixed screenshot
    /// height (accessibility sizes), else the screenshots fit the height the strip is given.
    private func tour(shotHeight: CGFloat?) -> some View {
        VStack(spacing: 0) {
            caption
                .onboardingRise(0)
            GeometryReader { proxy in
                // The next page peeks in: each page is the width less a margin on both sides.
                let peek: CGFloat = min(56, proxy.size.width * 0.14)
                let shot = display.map { Self.shotSize(ratio: $0.ratio, in: CGSize(width: proxy.size.width - peek * 2, height: proxy.size.height)) }
                // A page is no wider than its preview and the peek on both sides of it, so the
                // neighbours show in a wide window too; the current page stays in the middle.
                let width = max(min(proxy.size.width - peek * 2, (shot?.width ?? .infinity) + peek * 2), 1)
                ScrollView(.horizontal) {
                    // Not lazy: four fixed pages, all laid out, so a dot can jump to any page, the
                    // last one included, and land on it exactly.
                    HStack(alignment: .top, spacing: 12) {
                        // visible-only: four fixed pages (IntroTourPage.all), never a growing list.
                        ForEach(IntroTourPage.all) { item in
                            ZStack {
                                if let display, let shot { IntroTourShot(page: item, display: display, size: shot) }
                            }
                                .frame(width: width, height: proxy.size.height)
                                // Depth as it pages: the neighbours sit a little back and dim,
                                // the current page comes forward with the finger.
                                .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                                    content
                                        .scaleEffect(phase.isIdentity ? 1 : 0.94)
                                        .opacity(phase.isIdentity ? 1 : 0.6)
                                }
                                .id(item.id)
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, max((proxy.size.width - width) / 2, 0), for: .scrollContent)
                // One page per swipe, as a pager. `.viewAligned`'s automatic limit holds only in a
                // compact width: on iPhone Duo's inner display (regular) a fling crossed every page.
                .scrollTargetBehavior(.viewAligned(limitBehavior: .always))
                .scrollPosition(id: $page)
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
            }
            .frame(height: shotHeight)
            .accessibilityIdentifier("setup.intro.tour")
            .padding(.top, 20)
            .onboardingRise(1)
            dots
                .padding(.top, 12)
                .onboardingRise(2)
        }
        .padding(.top, 24)
    }

    /// The largest size of `ratio` (the display's width over its height) that fits `room`.
    static func shotSize(ratio: CGFloat, in room: CGSize) -> CGSize {
        let width = max(min(room.width, room.height * ratio), 1)
        return CGSize(width: width, height: width / ratio)
    }

    /// The current page's line, above the strip. Every page's line is laid out in one place
    /// and only the current one shows, so a swipe never changes the page's height, and a
    /// neighbour's line never peeks in at the edges. Every line has the same font and the
    /// same column (360 pt at most, less the side margins), and wraps balanced within it, so
    /// a line that takes two rows splits them about evenly (Aziz 2026-12-17).
    private var caption: some View {
        ZStack(alignment: .center) {
            ForEach(IntroTourPage.all) { item in
                let current = page == item.id
                BalancedLines {
                    Text(item.detail)
                        .font(theme.type.sheetTitle)
                        .foregroundStyle(theme.colors.label)
                        .multilineTextAlignment(.center)
                        // With no page title, the current page's line is the page's heading;
                        // VoiceOver hears the page's name with it.
                        .accessibilityLabel(item.spoken)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityHidden(page != item.id)
                        .accessibilityIdentifier("setup.intro.caption.\(item.id)")
                }
                // The line hands over as the page does: out softly, the next one up and in focus.
                .opacity(current ? 1 : 0)
                .blur(radius: current ? 0 : 5)
                .offset(y: current ? 0 : 6)
            }
        }
        .frame(maxWidth: 360)
        .padding(.horizontal, theme.metrics.sideMargin)
        .animation(theme.motion.snappy.animation.unlessReduceMotion, value: page)
    }

    private var dots: some View {
        HStack(spacing: 0) {
            ForEach(Array(IntroTourPage.all.enumerated()), id: \.element.id) { index, item in
                Button {
                    withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { page = item.id }
                } label: {
                    // The current page's dot stretches into a pill (the ramp is setup's progress, above).
                    Capsule()
                        .fill(page == item.id ? theme.colors.label.color : theme.colors.label3.color)
                        .frame(width: page == item.id ? 20 : 7, height: 7)
                        // A 28 pt target around each dot.
                        .frame(width: page == item.id ? 34 : 22, height: 28)
                        .contentShape(.rect)
                }
                .buttonStyle(.cmuxPressFill)
                .accessibilityLabel(Text(item.title))
                .accessibilityValue(Text("\(index + 1) of \(IntroTourPage.all.count)"))
                // The current page's dot is the chosen one, as in a page control: VoiceOver says
                // "Selected", and tapping it again changes nothing on purpose.
                .accessibilityAddTraits(page == item.id ? .isSelected : [])
                .accessibilityIdentifier("setup.intro.dot.\(item.id)")
            }
        }
        .animation(.spring(duration: 0.45, bounce: 0.2).unlessReduceMotion, value: page)
    }
}

/// One page of the intro's strip: a screenshot of cmux (light and dark, from the
/// app's own screens in demo mode) and one short line.
struct IntroTourPage: Identifiable, Sendable {
    let id: String
    /// The image set in the module's asset catalog (any and dark appearances), before its display's
    /// suffix (``image(on:)``).
    let image: String
    /// The page's name: the dots' VoiceOver label, and said before the line.
    let title: LocalizedStringResource
    /// The line under the screenshot.
    let detail: LocalizedStringResource
    /// What the screenshot shows, for VoiceOver.
    let shows: LocalizedStringResource

    /// The module's bundle, whose asset catalog has the screenshots.
    static var bundle: Bundle { .module }

    /// The image set of this page's screenshot on `layout`'s display.
    func image(on layout: IntroShotLayout) -> String { image + layout.suffix }

    /// What VoiceOver says for the page's line: its name, then the line.
    var spoken: String {
        String(localized: "\(String(localized: title)). \(String(localized: detail))",
               comment: "VoiceOver, setup intro: a page's name, then the line under its screenshot")
    }

    /// The page after `id` in the strip; nil after the last page (or for an unknown id).
    @MainActor static func page(after id: ID?) -> IntroTourPage? {
        guard let index = all.firstIndex(where: { $0.id == id }), all.indices.contains(index + 1) else { return nil }
        return all[index + 1]
    }

    @MainActor static let all = pages(isPad: CmuxMobileDevice.isPad)

    /// The strip's pages, naming the device they are read on.
    static func pages(isPad: Bool) -> [IntroTourPage] {
        [
            IntroTourPage(id: "terminal", image: "OnboardingTourTerminal", title: "Your terminals",
                          detail: isPad ? "Ghostty terminals on your iPad, with smooth scrolling."
                              : "Ghostty terminals on your phone, with smooth scrolling.",
                          shows: isPad ? "A terminal of the Mac, open on the iPad, with its key row."
                              : "Codex in a terminal of the Mac, open on the phone, with its key row."),
            IntroTourPage(id: "agent", image: "OnboardingTourAgent", title: "Your agent sessions",
                          detail: "Agent chats, diff views and session artifacts in one place.",
                          shows: "A Claude Code session on the Mac, asking which transport to use, under its diff."),
            IntroTourPage(id: "chief", image: "OnboardingTourChief", title: "Chief",
                          detail: "Orchestrate your cmux experience with Chief.",
                          shows: "A conversation with Chief, which starts agents on the Mac."),
            IntroTourPage(id: "browser", image: "OnboardingTourBrowser", title: "Your browser",
                          detail: "Stream your browser sessions.",
                          shows: isPad ? "A browser tab of the Mac, open on the iPad." : "A browser tab of the Mac, open on the phone."),
        ]
    }
}

/// Wraps its one text child balanced: at the narrowest width that keeps the number of rows it
/// takes at the full width, centered in that width. The layout itself always takes the full
/// width it is offered, so every page's line sits in the same column. SwiftUI has no balanced
/// wrap of its own.
struct BalancedLines: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        let width = proposal.width ?? text.sizeThatFits(.unspecified).width
        return CGSize(width: width, height: text.sizeThatFits(ProposedViewSize(width: width, height: nil)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let text = subviews.first else { return }
        let width = Self.balancedWidth(full: bounds.width) { text.sizeThatFits(ProposedViewSize(width: $0, height: nil)).height }
        text.place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
                   proposal: ProposedViewSize(width: width, height: nil))
    }

    /// The narrowest width, to a point, whose height is the height at `full`: a narrower width
    /// only adds rows, so a binary search finds it.
    static func balancedWidth(full: CGFloat, height: (CGFloat) -> CGFloat) -> CGFloat {
        guard full > 1 else { return full }
        let rows = height(full)
        var low: CGFloat = 0
        var high = full
        while high - low > 1 {
            let mid = (low + high) / 2
            if height(mid) > rows + 0.5 { low = mid } else { high = mid }
        }
        return high
    }
}

/// A page of the strip: the screenshot of cmux on this display, in the display's exact shape.
private struct IntroTourShot: View {
    let page: IntroTourPage
    let display: IntroDisplay
    let size: CGSize

    var body: some View {
        let layout = IntroShotLayout.best(for: display)
        let shape = RoundedRectangle(cornerRadius: layout.cornerRadius(width: size.width, height: size.height), style: .continuous)
        Image(page.image(on: layout), bundle: IntroTourPage.bundle)
            .resizable()
            .scaledToFill()
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .overlay(shape.strokeBorder(theme.colors.separator.color, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
            .accessibilityElement()
            .accessibilityLabel(Text(page.shows))
            .accessibilityAddTraits(.isImage)
            .accessibilityIdentifier("setup.intro.page.\(page.id)")
    }
}

#endif
