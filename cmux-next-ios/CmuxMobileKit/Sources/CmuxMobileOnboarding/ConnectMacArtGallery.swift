#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings > Developer > Connect Your Mac Art…: the picture in the style the switch picks, with
/// Waiting and Ready to play each state. Picking a style here sets `devswitch.onboarding.mac-art`,
/// so setup draws the same one.
public struct ConnectMacArtGallery: View {
    @AppStorage(DevSwitch.onboardingMacArt.key) private var value = DevSwitch.onboardingMacArt.defaultValue
    @State private var ready = false
    @State private var readyAt: Date?
    @State private var since = Date.now
    /// Replays the line drawing (its own clock) from the start.
    @State private var replay = 0

    public init() {}

    private var style: ConnectMacArtStyle { ConnectMacArtStyle(rawValue: value) ?? .mirror }

    public var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                Group {
                    if style == .line {
                        LineArtReplay(ready: ready, readyAt: readyAt).id(replay)
                    } else {
                        ConnectMacArt(style: style, ready: ready, readyAt: readyAt, since: since, macName: "Aziz's Mac Studio")
                    }
                }
                .frame(height: ConnectMacArt.size.height)
                .padding(.top, 24)

                Picker("State", selection: Binding(get: { ready }, set: { setReady($0) })) {
                    Text(verbatim: "Waiting").tag(false)
                    Text(verbatim: "Ready").tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("connectMacArt.state")

                VStack(spacing: 0) {
                    // visible-only: the switch's five fixed options, never more.
                    ForEach(DevSwitch.onboardingMacArt.options) { option in
                        Button {
                            value = option.value
                            setReady(ready)
                        } label: {
                            HStack {
                                Text(verbatim: option.label).foregroundStyle(theme.colors.label)
                                Spacer()
                                if option.value == value { Image(systemName: "checkmark").foregroundStyle(theme.colors.label) }
                            }
                            .padding(.vertical, 12)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("connectMacArt.style.\(option.value)")
                        if option.id != DevSwitch.onboardingMacArt.options.last?.id { Divider() }
                    }
                }
            }
            .padding(.horizontal, theme.metrics.sideMargin)
        }
        .background(theme.colors.bg.color.ignoresSafeArea())
        .navigationTitle(Text(verbatim: "Connect Your Mac Art"))
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Ready plays the ready moment from now; Waiting starts the wait over.
    private func setReady(_ isReady: Bool) {
        ready = isReady
        readyAt = isReady ? .now : nil
        since = .now
        replay += 1
    }
}

/// The line drawing as Connect your Mac plays it: resting at the ride while waiting, the ride and
/// bloom from `readyAt`.
private struct LineArtReplay: View {
    let ready: Bool
    let readyAt: Date?
    @State private var since = Date.now
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let t: Double = {
                if reduceMotion { return ready ? .infinity : WelcomeArt.rideStart }
                if ready, let readyAt { return WelcomeArt.rideStart + context.date.timeIntervalSince(readyAt) }
                return WelcomeArt.rideStart
            }()
            let idle: Double? = {
                guard !ready, !reduceMotion else { return nil }
                let u = context.date.timeIntervalSince(since).truncatingRemainder(dividingBy: 2.4)
                return u < WelcomeArt.IdleStyle.waiting.duration ? u : nil
            }()
            WelcomeArt(t: t, idle: idle, idleStyle: .waiting, width: 200)
        }
    }
}
#endif
