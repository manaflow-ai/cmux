#if os(iOS)
import CmuxMobileDesign
import CmuxSpinner
import CmuxMobileModel
import SwiftUI
import UIKit

/// cmux Wrapped, full screen: reads the year from the account's Macs, then plays it as story cards.
struct WrappedScreen: View {
    let presentation: WrappedPresentation
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let loader = presentation.loader
        ZStack {
            switch loader.state {
            case .idle, .loading:
                WrappedLoadingView(state: loader.state, year: presentation.year, close: close)
                    .transition(.opacity)
            case .unreachable(let count):
                WrappedUnreachableView(macs: count, retry: { Task { await load() } }, close: close)
                    .transition(.opacity)
            case .loaded(let counted):
                WrappedStory(year: counted, index: Bindable(presentation).cardIndex, close: close)
                    .transition(.opacity.combined(with: .scale(scale: 1.04)))
            }
        }
        .animation(.smooth(duration: 0.5), value: loader.state)
        .statusBarHidden()
        .task {
            // Once per showing: a view rebuilt mid-story keeps the year it read.
            if loader.state == .idle { await load() }
        }
    }

    private func load() async {
        await presentation.loader.load(source: presentation.source, macs: presentation.macs,
                                       snapshot: presentation.snapshot, year: presentation.year)
    }
}

/// Reading the year: the command and what it reads, as a terminal would print it.
private struct WrappedLoadingView: View {
    let state: WrappedLoader.State
    let year: Int
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let palette = WrappedPalette.of(.intro, scheme: scheme)
        ZStack(alignment: .topTrailing) {
            WrappedBackground(palette: palette, animated: !reduceMotion)
            VStack(alignment: .leading, spacing: 10) {
                Spacer()
                HStack(spacing: 8) {
                    Text(verbatim: "❯").foregroundStyle(palette.accent)
                    Text(verbatim: "cmux wrapped --year \(year)").foregroundStyle(palette.ink)
                }
                if case .loading(let mac, let read) = state {
                    Text(wl("reading \(mac)… \(read.formatted()) sessions"))
                        .foregroundStyle(palette.secondaryInk)
                        .contentTransition(.numericText(value: Double(read)))
                        .animation(.snappy, value: read)
                } else {
                    Text(wl("finding your Macs…")).foregroundStyle(palette.secondaryInk)
                }
                CmuxSpinner()
                    .foregroundStyle(palette.accent)
                    .padding(.top, 8)
                Spacer()
            }
            .font(.system(.body, design: .monospaced).weight(.semibold))
            .padding(.horizontal, 28)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            WrappedCloseButton(palette: palette, close: close)
                .padding(.trailing, 16)
                .padding(.top, 8)
        }
    }
}

private struct WrappedUnreachableView: View {
    let macs: Int
    let retry: () -> Void
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = WrappedPalette.of(.fresh, scheme: scheme)
        ZStack(alignment: .topTrailing) {
            WrappedBackground(palette: palette, animated: false)
            VStack(alignment: .leading, spacing: 18) {
                Spacer()
                WrappedEyebrow(text: macs == 0 ? wl("no Macs yet") : wl("can't reach your Macs"), palette: palette)
                Text(macs == 0 ? wl("Connect a Mac to unwrap your year.") : wl("Your year lives on your Macs."))
                    .font(.system(.largeTitle).weight(.heavy).width(.condensed))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(macs == 0
                     ? wl("Wrapped counts the agent sessions on your Macs. Pair one with this iPhone and come back.")
                     : wl("Wrapped reads your agent sessions straight from your Macs, and none of them is reachable right now. Open cmux on a Mac and try again."))
                    .font(.title3.weight(.medium))
                    .foregroundStyle(palette.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                if macs > 0 {
                    Button(action: retry) {
                        Label(wl("Try Again"), systemImage: "arrow.clockwise")
                            .font(.headline)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 14)
                            .foregroundStyle(palette.base)
                            .background(palette.ink, in: Capsule())
                    }
                    .accessibilityIdentifier("wrapped.retry")
                    .padding(.top, 8)
                }
                Spacer()
            }
            .padding(.horizontal, 28)
            WrappedCloseButton(palette: palette, close: close)
                .padding(.trailing, 16)
                .padding(.top, 8)
        }
    }
}

struct WrappedCloseButton: View {
    let palette: WrappedPalette
    let close: () -> Void

    var body: some View {
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(palette.ink)
                .frame(width: 36, height: 36)
                .background(.ultraThinMaterial, in: Circle())
        }
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityLabel(Text(wl("Close")))
        .accessibilityIdentifier("wrapped.close")
    }
}

/// The cards as a story: progress segments on top, tap right for the next card and left for the
/// previous, touch and hold to pause. Cards advance on their own unless VoiceOver runs; the last card
/// (the share card) stays.
struct WrappedStory: View {
    let year: WrappedYear
    @Binding var index: Int
    let close: () -> Void

    static let cardDuration: TimeInterval = 7

    @State private var forward = true
    @State private var held = false
    @State private var pausedByButton = false
    @State private var startedAt = Date()
    @State private var elapsedBefore: TimeInterval = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    private var cards: [WrappedCard] { WrappedDeck.cards(for: year) }
    private var card: WrappedCard { cards[min(index, cards.count - 1)] }
    private var paused: Bool { held || pausedByButton }
    private var autoAdvances: Bool { !voiceOver && card != .summary }

    var body: some View {
        let palette = WrappedPalette.of(card, scheme: scheme)
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                WrappedBackground(palette: palette, animated: !reduceMotion)
                    .id(card)
                    .transition(.opacity)
                VStack(spacing: 0) {
                    topBar(palette: palette)
                    ScrollView {
                        Group {
                            if card == .summary {
                                WrappedSummaryCard(year: year, palette: palette, replay: replay)
                            } else {
                                WrappedCardView(card: card, year: year, palette: palette)
                            }
                        }
                        .padding(.horizontal, 28)
                        .padding(.vertical, 24)
                        .frame(maxWidth: 560, minHeight: proxy.size.height - 90, alignment: .leading)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .id(card)
                        .transition(cardTransition)
                        .gesture(SpatialTapGesture().onEnded { tap in
                            if tap.location.x < proxy.size.width * 0.3 { previous() } else { next() }
                        }, isEnabled: card != .summary)
                        .onLongPressGesture(minimumDuration: 0.25, maximumDistance: 12, perform: {}, onPressingChanged: { pressing in
                            setHeld(pressing)
                        })
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
                }
            }
        }
        .accessibilityAction(named: Text(wl("Next card"))) { next() }
        .accessibilityAction(named: Text(wl("Previous card"))) { previous() }
        .accessibilityAction(.escape) { close() }
        .cmuxMobileSensoryFeedback(.impact(weight: .light, intensity: 0.8), trigger: index)
        .cmuxMobileSensoryFeedback(.selection, trigger: pausedByButton)
        .task(id: AdvanceKey(index: index, paused: paused, autoAdvances: autoAdvances)) {
            guard autoAdvances, !paused else { return }
            let remaining = max(0.1, Self.cardDuration - elapsedBefore)
            try? await Task.sleep(for: .seconds(remaining))
            if !Task.isCancelled { next() }
        }
        .onAppear(perform: applyLaunchOptions)
    }

    private var cardTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .offset(x: forward ? 40 : -40).combined(with: .opacity).combined(with: .scale(scale: 0.97)),
            removal: .offset(x: forward ? -40 : 40).combined(with: .opacity))
    }

    private func topBar(palette: WrappedPalette) -> some View {
        VStack(spacing: 10) {
            TimelineView(.animation(paused: paused || !autoAdvances)) { context in
                let elapsed = elapsedBefore + (paused ? 0 : context.date.timeIntervalSince(startedAt))
                let current = autoAdvances ? min(1, elapsed / Self.cardDuration) : 1
                HStack(spacing: 4) {
                    ForEach(cards.indices, id: \.self) { position in
                        GeometryReader { bar in
                            Capsule().fill(palette.ink.opacity(0.22))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(palette.ink)
                                        .frame(width: bar.size.width * (position < index ? 1 : position == index ? current : 0))
                                }
                        }
                        .frame(height: 3)
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(wl("Card \(index + 1) of \(cards.count)")))
            HStack(spacing: 8) {
                Text(verbatim: "cmux wrapped")
                    .font(.system(.footnote, design: .monospaced).weight(.bold))
                    .foregroundStyle(palette.secondaryInk)
                Spacer()
                if card != .summary {
                    Button {
                        pausedByButton.toggle()
                        pausedByButton ? pause() : resume()
                    } label: {
                        Image(systemName: pausedByButton ? "play.fill" : "pause.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(palette.ink)
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel(Text(pausedByButton ? wl("Play") : wl("Pause")))
                    .accessibilityIdentifier("wrapped.pause")
                }
                WrappedCloseButton(palette: palette, close: close)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        // The story's chrome stays one line at any text size; the card below grows with it.
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    private func next() {
        guard index < cards.count - 1 else { return }
        forward = true
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.5)) { index += 1 }
        restartClock()
    }

    private func previous() {
        guard index > 0 else {
            restartClock()
            return
        }
        forward = false
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.5)) { index -= 1 }
        restartClock()
    }

    private func replay() {
        forward = false
        pausedByButton = false
        withAnimation(.smooth(duration: 0.6)) { index = 0 }
        restartClock()
    }

    private func restartClock() {
        elapsedBefore = 0
        startedAt = Date()
    }

    private func setHeld(_ pressing: Bool) {
        guard pressing != held else { return }
        if pressing, !pausedByButton { pause() }
        if !pressing, !pausedByButton { resume() }
        held = pressing
    }

    private func pause() { elapsedBefore += Date().timeIntervalSince(startedAt) }
    private func resume() { startedAt = Date() }

    /// DEBUG: `-cmux-mobile-wrapped-card NAME` opens on that card; `-cmux-mobile-wrapped-paused` holds it.
    private func applyLaunchOptions() {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let at = arguments.firstIndex(of: "-cmux-mobile-wrapped-card"), at + 1 < arguments.count,
           let wanted = WrappedCard(rawValue: arguments[at + 1]), let position = cards.firstIndex(of: wanted) {
            index = position
        }
        if arguments.contains("-cmux-mobile-wrapped-paused") { pausedByButton = true }
        #endif
    }

    private struct AdvanceKey: Equatable {
        var index: Int
        var paused: Bool
        var autoAdvances: Bool
    }
}

/// The last card: the share card, Share, and Replay, and whose sessions the year counts.
struct WrappedSummaryCard: View {
    let year: WrappedYear
    let palette: WrappedPalette
    let replay: () -> Void
    @State private var image: UIImage?
    @State private var shown = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .center, spacing: 18) {
            WrappedEyebrow(text: wl("that's a wrap"), palette: palette)
                .frame(maxWidth: .infinity, alignment: .leading)
            WrappedShareCard(year: year, scheme: scheme)
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(palette.ink.opacity(0.12)))
                .scaleEffect(0.78)
                .frame(width: WrappedShareCard.size.width * 0.78, height: WrappedShareCard.size.height * 0.78)
                .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.18), radius: 30, y: 16)
                .rotation3DEffect(.degrees(shown || reduceMotion ? 0 : 18), axis: (x: 1, y: 0, z: 0), perspective: 0.6)
                .scaleEffect(shown || reduceMotion ? 1 : 0.9)
                .opacity(shown ? 1 : 0)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("wrapped.shareCard")
            HStack(spacing: 12) {
                if let image {
                    ShareLink(item: Image(uiImage: image), preview: SharePreview(wl("My \(String(year.year)) in cmux"), image: Image(uiImage: image))) {
                        Label(wl("Share"), systemImage: "square.and.arrow.up")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .foregroundStyle(palette.base)
                            .background(palette.ink, in: Capsule())
                    }
                    .accessibilityIdentifier("wrapped.share")
                }
                Button(action: replay) {
                    Label(wl("Replay"), systemImage: "arrow.counterclockwise")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
                        .foregroundStyle(palette.ink)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .accessibilityIdentifier("wrapped.replay")
            }
            .opacity(shown ? 1 : 0)
            Text(coverageLine)
                .font(.footnote)
                .foregroundStyle(palette.secondaryInk)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .cmuxMobileSensoryFeedback(.success, trigger: shown)
        .task {
            // After the card's first frame: the 1080×1920 render is not in the way of its entrance.
            image = WrappedShareImage.render(year: year, scheme: scheme)
        }
        .onAppear {
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.9, bounce: 0.3).delay(0.15)) { shown = true }
        }
        .onChange(of: scheme) { _, scheme in image = WrappedShareImage.render(year: year, scheme: scheme) }
    }

    private var coverageLine: String {
        let coverage = year.coverage
        var parts: [String] = []
        if !coverage.read.isEmpty {
            let macs = coverage.read.formatted(.list(type: .and))
            if let since = year.countedSince {
                parts.append(wl("Counted from the agent sessions on \(macs), since \(since.formatted(.dateTime.month(.abbreviated).day()))."))
            } else {
                parts.append(wl("Counted from the agent sessions on \(macs)."))
            }
        }
        if !coverage.missing.isEmpty {
            parts.append(wl("Not reachable: \(coverage.missing.formatted(.list(type: .and)))."))
        }
        if coverage.truncated {
            parts.append(wl("Only each Mac's latest \((WrappedLoader.maxPages * WrappedLoader.pageSize).formatted()) sessions were read."))
        }
        return parts.joined(separator: " ")
    }
}
#endif
