#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// Setup's first page after sign-in: a paged strip of real cmux screens (Aziz
/// 2026-11-28: "screenshot previews in an inline paged scroll ... with concise
/// text"), one per thing the phone does on the Mac: its terminals, its agent
/// sessions, Chief and its browser. Each page is a screenshot of the app itself
/// and one short line (Aziz 2026-12-01: two lines were excessive). No page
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
            PrimaryCapsule(String(localized: "Continue", bundle: .module), action: advance)
                .accessibilityIdentifier("setup.intro.continue")
                .frame(maxWidth: 440)
                .padding(.horizontal, theme.metrics.sideMargin)
                .padding(.top, 12)
                .padding(.bottom, 24)
        }
        .background(theme.colors.bg.color.ignoresSafeArea())
        .toolbar {
            // Hidden on the last page, where Continue already leaves. The item stays in the bar,
            // unseen and without its glass: a bar left with no item collapsed and the strip jumped
            // up and grew (Aziz 2026-12-02: "preserve the top inset"). `.toolbarVisibility(.visible)`
            // kept the empty bar's height on iPhone, but not on iPhone Duo's inner display, a
            // regular width, where the empty bar took none.
            ToolbarItem(placement: .topBarTrailing) {
                let last = pageAfter == nil
                if CmuxMobileDevice.isPad && last {
                    // An invisible toolbar button can still appear in the iPad
                    // accessibility tree. Keep the row without a button in it.
                    Color.clear.frame(width: 44, height: 44)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                } else {
                    Button(String(localized: "Skip", bundle: .module), action: next)
                        .accessibilityIdentifier("setup.intro.skip")
                        .opacity(last ? 0 : 1)
                        .disabled(last)
                        .accessibilityHidden(last)
                }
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

    /// The strip, the current page's line and the dots. `shotHeight`: a fixed screenshot
    /// height (accessibility sizes), else the screenshots fit the height the strip is given.
    private func tour(shotHeight: CGFloat?) -> some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                // The next page peeks in: each page is the width less a margin on both sides.
                let peek: CGFloat = min(56, proxy.size.width * 0.14)
                ScrollView(.horizontal) {
                    // Not lazy: four fixed pages, all laid out, so a dot can jump to any page, the
                    // last one included, and land on it exactly.
                    HStack(alignment: .top, spacing: 12) {
                        // visible-only: four fixed pages (IntroTourPage.all), never a growing list.
                        ForEach(IntroTourPage.all) { item in
                            IntroTourShot(page: item)
                                .frame(width: max(proxy.size.width - peek * 2, 1), height: proxy.size.height)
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
                .contentMargins(.horizontal, peek, for: .scrollContent)
                // One page per swipe, as a pager. `.viewAligned`'s automatic limit holds only in a
                // compact width: on iPhone Duo's inner display (regular) a fling crossed every page.
                .scrollTargetBehavior(.viewAligned(limitBehavior: .always))
                .scrollPosition(id: $page)
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
            }
            .frame(height: shotHeight)
            .accessibilityIdentifier("setup.intro.tour")
            .onboardingRise(0)
            caption
                .padding(.top, 20)
                .onboardingRise(1)
            dots
                .padding(.top, 8)
                .onboardingRise(2)
        }
        .padding(.top, 24)
    }

    /// The current page's line, under the strip. Every page's line is laid out in one place
    /// and only the current one shows, so a swipe never changes the page's height, and a
    /// neighbour's line never peeks in at the edges.
    private var caption: some View {
        ZStack(alignment: .top) {
            ForEach(IntroTourPage.all) { item in
                let current = page == item.id
                Text(item.detail)
                    .font(theme.type.sheetTitle)
                    .foregroundStyle(theme.colors.label)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    // The line hands over as the page does: out softly, the next one up and in focus.
                    .opacity(current ? 1 : 0)
                    .blur(radius: current ? 0 : 5)
                    .offset(y: current ? 0 : 6)
                    // With no page title, the current page's line is the page's heading;
                    // VoiceOver hears the page's name with it.
                    .accessibilityLabel(item.spoken)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityHidden(page != item.id)
                    .accessibilityIdentifier("setup.intro.caption.\(item.id)")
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
                .accessibilityValue(Text("\(index + 1) of \(IntroTourPage.all.count)", bundle: .module))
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
    /// The image set in the module's asset catalog (any and dark appearances).
    let image: String
    /// The page's name: the dots' VoiceOver label, and said before the line. Every text here is
    /// already in the phone's language, from this package's catalog: a `LocalizedStringResource`
    /// literal looked in the app's main bundle, which has none, and read English everywhere.
    let title: String
    /// The line under the screenshot.
    let detail: String
    /// What the screenshot shows, for VoiceOver.
    let shows: String

    /// The catalog has the screenshot.
    var hasImage: Bool { UIImage(named: image, in: .module, with: nil) != nil }

    /// What VoiceOver says for the page's line: its name, then the line.
    var spoken: String {
        "\(title). \(detail)"
    }

    /// The page after `id` in the strip; nil after the last page (or for an unknown id).
    static func page(after id: ID?) -> IntroTourPage? {
        guard let index = all.firstIndex(where: { $0.id == id }), all.indices.contains(index + 1) else { return nil }
        return all[index + 1]
    }

    static let all: [IntroTourPage] = [
        IntroTourPage(id: "terminal", image: "OnboardingTourTerminal", title: String(localized: "Your terminals", bundle: .module),
                      detail: String(localized: "Type, scroll back, stop a process.", bundle: .module),
                      shows: String(localized: "Codex in a terminal of the Mac, open on the phone, with its key row.", bundle: .module)),
        IntroTourPage(id: "agent", image: "OnboardingTourAgent", title: String(localized: "Your agent sessions", bundle: .module),
                      detail: String(localized: "Answer your agents' questions, review the diff.", bundle: .module),
                      shows: String(localized: "A Claude Code session on the Mac, asking which transport to use, under its diff.", bundle: .module)),
        IntroTourPage(id: "chief", image: "OnboardingTourChief", title: String(localized: "Chief", bundle: .module),
                      detail: String(localized: "Say what you want. Chief runs the agents.", bundle: .module),
                      shows: String(localized: "A conversation with Chief, which starts agents on the Mac.", bundle: .module)),
        IntroTourPage(id: "browser", image: "OnboardingTourBrowser", title: String(localized: "Your browser", bundle: .module),
                      detail: String(localized: "Your Mac's tabs, streamed live.", bundle: .module),
                      shows: String(localized: "A browser tab of the Mac, open on the phone.", bundle: .module)),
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
            .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement()
            .accessibilityLabel(Text(page.shows))
            .accessibilityAddTraits(.isImage)
            .accessibilityIdentifier("setup.intro.page.\(page.id)")
    }
}

#endif
