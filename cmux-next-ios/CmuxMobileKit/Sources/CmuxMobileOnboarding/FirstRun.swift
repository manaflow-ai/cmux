#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// Setup's first page after sign-in: a paged strip of real cmux screens (Aziz
/// 2026-11-28: "screenshot previews in an inline paged scroll ... with concise
/// text"), one per thing the phone does on the Mac: its terminals, its agent
/// sessions, Chief and its browser. Each page is a screenshot of the app itself
/// under its own heading: the page's name and one short line (Aziz 2026-12-10:
/// the heading every setup page shares, in place of a caption under the strip;
/// it changes with the page, so it is not the fixed header Aziz found redundant
/// on 2026-11-30). The current screenshot stands forward over the chevron's
/// colours and its neighbours peek in, smaller and dimmer, so the strip reads as
/// one to swipe; the marks under it say where you are and move there on a tap.
/// Continue moves to the next page and leaves the strip from the last one; Skip,
/// in the navigation bar, leaves it from any other page for the next thing setup
/// asks (Aziz 2026-12-01). The page arrives in order: heading, strip, marks.
/// The welcome before sign-in stays free of feature copy (SPEC 5.2).
struct IntroStep: View {
    let next: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The page's entrance has started (`onboardingEntrance`).
    @State private var shown = false
    /// The strip always opens on its first page. Pages move only after the strip is laid out
    /// (Continue, a swipe, a dot): a page set before its first layout was not reliably applied,
    /// so the line and dot could name a page the strip was not showing (round 7, fleet captures).
    @State private var page: IntroTourPage.ID? = IntroTourPage.all.first?.id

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
        .onboardingEntrance($shown)
        .toolbar {
            // Hidden on the last page, where Continue already leaves. The item stays in the bar,
            // unseen and without its glass: a bar left with no item collapsed and the strip jumped
            // up and grew (Aziz 2026-12-02: "preserve the top inset"). `.toolbarVisibility(.visible)`
            // kept the empty bar's height on iPhone, but not on iPhone Duo's inner display, a
            // regular width, where the empty bar took none.
            ToolbarItem(placement: .topBarTrailing) {
                let last = pageAfter == nil
                Button("Skip", action: next)
                    .accessibilityIdentifier("setup.intro.skip")
                    .opacity(last ? 0 : 1)
                    .disabled(last)
                    .accessibilityHidden(last)
            }
            .sharedBackgroundVisibility(pageAfter == nil ? .hidden : .automatic)
        }
        .toolbarVisibility(.visible, for: .navigationBar)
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

    /// The current page's heading, the strip and the marks. `shotHeight`: a fixed screenshot
    /// height (accessibility sizes), else the screenshots fit the height the strip is given.
    private func tour(shotHeight: CGFloat?) -> some View {
        VStack(spacing: 0) {
            heading
                .onboardingReveal(0, shown: shown)
            GeometryReader { proxy in
                // The next page peeks in: each page is the width less a margin on both sides.
                let peek: CGFloat = min(56, proxy.size.width * 0.14)
                let still = reduceMotion
                ScrollView(.horizontal) {
                    // Not lazy: four fixed pages, all laid out, so a mark can jump to any page, the
                    // last one included, and land on it exactly.
                    HStack(alignment: .top, spacing: 12) {
                        // visible-only: four fixed pages (IntroTourPage.all), never a growing list.
                        ForEach(IntroTourPage.all) { item in
                            IntroTourShot(page: item)
                                .frame(width: max(proxy.size.width - peek * 2, 1), height: proxy.size.height)
                                // The page in the middle stands forward; its neighbours sit back,
                                // smaller and dimmer, and come forward under the finger. Reduce
                                // Motion keeps the size and only dims.
                                .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                                    content
                                        .scaleEffect(still ? 1 : 1 - 0.07 * abs(phase.value))
                                        .opacity(1 - 0.5 * abs(phase.value))
                                }
                                .id(item.id)
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, peek, for: .scrollContent)
                // One page per swipe, as a pager. `.viewAligned`'s automatic limit holds only in a
                // compact width: on iPhone Duo's inner display (regular) a fling crossed every page.
                .scrollTargetBehavior(.viewAligned(limitBehavior: .always))
                .scrollPosition(id: $page)
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
                .background {
                    OnboardingAura(lean: lean)
                        .animation(theme.motion.gentle.animation.unlessReduceMotion, value: page)
                }
            }
            .frame(height: shotHeight)
            .accessibilityIdentifier("setup.intro.tour")
            .padding(.top, 22)
            .onboardingReveal(2, shown: shown)
            dots
                .padding(.top, 10)
                .onboardingReveal(3, shown: shown)
        }
        .padding(.top, 4)
    }

    /// Where the current page sits in the strip, -1 (first) … 1 (last): the light behind the
    /// strip leans with it.
    private var lean: Double {
        let pages = IntroTourPage.all
        guard pages.count > 1, let index = pages.firstIndex(where: { $0.id == page }) else { return -1 }
        return Double(index) / Double(pages.count - 1) * 2 - 1
    }

    /// The current page's heading, over the strip. Every page's heading is laid out in one place
    /// and only the current one shows, so a swipe never changes the page's height, and a
    /// neighbour's heading never peeks in at the edges. One page's heading leaves as the next
    /// arrives: a crossfade that sharpens, 6 pt of travel.
    private var heading: some View {
        ZStack(alignment: .top) {
            ForEach(IntroTourPage.all) { item in
                let current = page == item.id
                OnboardingHeading(Text(item.title), subtitle: Text(item.detail))
                    .opacity(current ? 1 : 0)
                    .blur(radius: current || reduceMotion ? 0 : 5)
                    .offset(y: current || reduceMotion ? 0 : 6)
                    // The current page's heading is the page's heading; VoiceOver hears the
                    // page's name and its line as one.
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(item.spoken)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityHidden(!current)
                    .accessibilityIdentifier("setup.intro.caption.\(item.id)")
            }
        }
        .padding(.horizontal, theme.metrics.sideMargin)
        .cmuxMobileAnimation(theme.motion.snappy, value: page)
    }

    private var dots: some View {
        HStack(spacing: 4) {
            ForEach(Array(IntroTourPage.all.enumerated()), id: \.element.id) { index, item in
                Button {
                    withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { page = item.id }
                } label: {
                    OnboardingPageMark(isCurrent: page == item.id)
                        // A 28 pt target around each mark.
                        .frame(minWidth: 28, minHeight: 28)
                        .contentShape(.rect)
                }
                .buttonStyle(.cmuxPressFill)
                .accessibilityLabel(Text(item.title))
                .accessibilityValue(Text("\(index + 1) of \(IntroTourPage.all.count)"))
                // The current page's mark is the chosen one, as in a page control: VoiceOver says
                // "Selected", and tapping it again changes nothing on purpose.
                .accessibilityAddTraits(page == item.id ? .isSelected : [])
                .accessibilityIdentifier("setup.intro.dot.\(item.id)")
            }
        }
        .animation(theme.motion.snappy.animation.unlessReduceMotion, value: page)
    }
}

/// One page of the intro's strip: a screenshot of cmux (light and dark, from the
/// app's own screens in demo mode) and one short line.
struct IntroTourPage: Identifiable, Sendable {
    let id: String
    /// The image set in the module's asset catalog (any and dark appearances).
    let image: String
    /// The page's name: its heading's title, and the marks' VoiceOver label.
    let title: LocalizedStringResource
    /// The line under the title.
    let detail: LocalizedStringResource
    /// What the screenshot shows, for VoiceOver.
    let shows: LocalizedStringResource

    /// The catalog has the screenshot.
    var hasImage: Bool { UIImage(named: image, in: .module, with: nil) != nil }

    /// What VoiceOver says for the page's line: its name, then the line.
    var spoken: String {
        String(localized: "\(String(localized: title)). \(String(localized: detail))",
               comment: "VoiceOver, setup intro: a page's name, then the line under its screenshot")
    }

    /// The page after `id` in the strip; nil after the last page (or for an unknown id).
    static func page(after id: ID?) -> IntroTourPage? {
        guard let index = all.firstIndex(where: { $0.id == id }), all.indices.contains(index + 1) else { return nil }
        return all[index + 1]
    }

    static let all: [IntroTourPage] = [
        IntroTourPage(id: "terminal", image: "OnboardingTourTerminal", title: "Your terminals",
                      detail: "Type, scroll back, stop a process.",
                      shows: "Codex in a terminal of the Mac, open on the phone, with its key row."),
        IntroTourPage(id: "agent", image: "OnboardingTourAgent", title: "Your agent sessions",
                      detail: "Answer your agents' questions, review the diff.",
                      shows: "A Claude Code session on the Mac, asking which transport to use, under its diff."),
        IntroTourPage(id: "chief", image: "OnboardingTourChief", title: "Chief",
                      detail: "Say what you want. Chief runs the agents.",
                      shows: "A conversation with Chief, which starts agents on the Mac."),
        IntroTourPage(id: "browser", image: "OnboardingTourBrowser", title: "Your browser",
                      detail: "Your Mac's tabs, streamed live.",
                      shows: "A browser tab of the Mac, open on the phone."),
    ]
}

/// A page of the strip: the screenshot, rounded like a phone's screen, as tall as the strip.
private struct IntroTourShot: View {
    let page: IntroTourPage

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        Image(page.image, bundle: .module)
            .resizable()
            .scaledToFit()
            .clipShape(shape)
            .overlay(shape.strokeBorder(theme.colors.separator.color, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement()
            .accessibilityLabel(Text(page.shows))
            .accessibilityAddTraits(.isImage)
            .accessibilityIdentifier("setup.intro.page.\(page.id)")
    }
}

#endif
