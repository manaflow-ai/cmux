#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// "Your Mac, live on your phone", setup's first page after sign-in: a paged
/// strip of real cmux screens (Aziz 2026-11-28: "screenshot previews in an
/// inline paged scroll ... with concise text"), one per thing the phone does on
/// the Mac: its terminals, its agent sessions, Chief and its browser. Each page
/// is a screenshot of the app itself and two short lines. The next page peeks
/// in at the edge so the strip reads as one to swipe; the dots under it say
/// where you are and move there on a tap. The welcome before sign-in stays free
/// of feature copy (SPEC 5.2).
struct IntroStep: View {
    let next: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var page: IntroTourPage.ID? = IntroTourPage.all.first?.id

    var body: some View {
        let large = dynamicTypeSize.isAccessibilitySize
        VStack(spacing: 0) {
            if large {
                // Accessibility sizes: the page scrolls, the screenshots keep a readable height.
                ScrollView {
                    VStack(spacing: 0) {
                        title
                        tour(shotHeight: 320)
                    }
                    .padding(.vertical, 24)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                title.padding(.top, 20)
                // The screenshots take the height the title, captions and actions leave.
                tour(shotHeight: nil)
                    .frame(maxHeight: .infinity)
            }
            PrimaryCapsule("Continue", action: next)
                .accessibilityIdentifier("setup.intro.continue")
                .frame(maxWidth: 440)
                .padding(.horizontal, theme.metrics.sideMargin)
                .padding(.top, 12)
                .padding(.bottom, 24)
        }
        .background(theme.colors.bg.color.ignoresSafeArea())
        #if DEBUG
        .onChange(of: DemoDirector.shared.serial) { if DemoDirector.shared.command == .setupContinue { next() } }
        #endif
        #if DEBUG
        // Captures of one page of the strip: `-cmux-mobile-intro-page browser`.
        .onAppear {
            if let name = UserDefaults.standard.string(forKey: "cmux-mobile-intro-page"),
               IntroTourPage.all.contains(where: { $0.id == name }) {
                page = name
            }
        }
        #endif
    }

    private var title: some View {
        Text("Your Mac, live on your phone")
            .font(theme.type.welcomeTitle)
            .foregroundStyle(theme.colors.label)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, theme.metrics.sideMargin)
            .frame(maxWidth: .infinity)
            .accessibilityAddTraits(.isHeader)
    }

    /// The strip, the current page's two lines and the dots. `shotHeight`: a fixed screenshot
    /// height (accessibility sizes), else the screenshots fit the height the strip is given.
    private func tour(shotHeight: CGFloat?) -> some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                // The next page peeks in: each page is the width less a margin on both sides.
                let peek: CGFloat = min(56, proxy.size.width * 0.14)
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(IntroTourPage.all) { item in
                            IntroTourShot(page: item)
                                .frame(width: max(proxy.size.width - peek * 2, 1), height: proxy.size.height)
                                .id(item.id)
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, peek, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollPosition(id: $page)
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
            }
            .frame(height: shotHeight)
            .accessibilityIdentifier("setup.intro.tour")
            caption
                .padding(.top, 18)
            dots
                .padding(.top, 8)
        }
        .padding(.top, 24)
    }

    /// The current page's title and line, under the strip. Every page's lines are laid out in
    /// one place and only the current one shows, so a swipe never changes the page's height,
    /// and a neighbour's lines never peek in at the edges.
    private var caption: some View {
        ZStack(alignment: .top) {
            ForEach(IntroTourPage.all) { item in
                VStack(spacing: 4) {
                    Text(item.title)
                        .font(theme.type.rowTitle.weight(.semibold))
                        .foregroundStyle(theme.colors.label)
                    Text(item.detail)
                        .font(theme.type.rowSubtitle)
                        .foregroundStyle(theme.colors.label2)
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .opacity(page == item.id ? 1 : 0)
                .accessibilityElement(children: .combine)
                .accessibilityHidden(page != item.id)
                .accessibilityIdentifier("setup.intro.caption.\(item.id)")
            }
        }
        .frame(maxWidth: 360)
        .padding(.horizontal, theme.metrics.sideMargin)
        .animation(theme.motion.snappy.animation.unlessReduceMotion, value: page)
    }

    private var dots: some View {
        HStack(spacing: 4) {
            ForEach(Array(IntroTourPage.all.enumerated()), id: \.element.id) { index, item in
                Button {
                    withAnimation(theme.motion.smooth.animation.unlessReduceMotion) { page = item.id }
                } label: {
                    Circle()
                        .fill(page == item.id ? theme.colors.label.color : theme.colors.label3.color)
                        .frame(width: 7, height: 7)
                        // A 28 pt target around each 7 pt dot.
                        .frame(width: 28, height: 28)
                        .contentShape(.rect)
                }
                .buttonStyle(.cmuxPressFill)
                .accessibilityLabel(Text(item.title))
                .accessibilityValue(Text(page == item.id ? "Current page, \(index + 1) of \(IntroTourPage.all.count)" : "\(index + 1) of \(IntroTourPage.all.count)"))
                .accessibilityIdentifier("setup.intro.dot.\(item.id)")
            }
        }
        .animation(theme.motion.snappy.animation.unlessReduceMotion, value: page)
    }
}

/// One page of the intro's strip: a screenshot of cmux (light and dark, from the
/// app's own screens in demo mode) and two short lines.
struct IntroTourPage: Identifiable, Sendable {
    let id: String
    /// The image set in the module's asset catalog (any and dark appearances).
    let image: String
    let title: LocalizedStringResource
    let detail: LocalizedStringResource
    /// What the screenshot shows, for VoiceOver.
    let shows: LocalizedStringResource

    /// The catalog has the screenshot.
    var hasImage: Bool { UIImage(named: image, in: .module, with: nil) != nil }

    static let all: [IntroTourPage] = [
        IntroTourPage(id: "terminal", image: "OnboardingTourTerminal", title: "Your terminals",
                      detail: "Type, scroll back, stop a process.",
                      shows: "A terminal of the Mac, open on the phone, with its key row."),
        IntroTourPage(id: "agent", image: "OnboardingTourAgent", title: "Your agent sessions",
                      detail: "Answer their questions, review the diff.",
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
            .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement()
            .accessibilityLabel(Text(page.shows))
            .accessibilityAddTraits(.isImage)
            .accessibilityIdentifier("setup.intro.page.\(page.id)")
    }
}

#endif
