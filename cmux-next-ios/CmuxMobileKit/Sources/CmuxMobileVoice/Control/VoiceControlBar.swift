#if os(iOS)
import CmuxMobileDesign
import CmuxSpinner
import CmuxTelemetryUplink
import SwiftUI
import UIKit

/// Voice's bar over the top of the app: what it hears, what it did, a choice when one is needed, and End.
/// It is the whole answer; voice makes no sound.
public struct VoiceControlBar: View {
    let control: VoiceControl
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(control: VoiceControl) {
        self.control = control
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                indicator.frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 2)
                        .contentTransition(.opacity)
                        .accessibilityIdentifier("voiceControl.title")
                    if let detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(typeSize.isAccessibilitySize || isFailed ? 4 : 2)
                            .accessibilityIdentifier("voiceControl.detail")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                failureButton
                closeButton
            }
            if case .choosing(let requests) = control.phase { choices(requests) }
            if control.showsHelp {
                // As tall as its lines, or a list to scroll.
                ViewThatFits(in: .vertical) {
                    help
                    ScrollView { help.frame(maxWidth: .infinity, alignment: .leading) }
                }
                .frame(maxHeight: 280)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .cmuxMobileGlassEffect(.regular, in: .rect(cornerRadius: 22, style: .continuous))
        .frame(maxWidth: 520)
        // As system bars do: past this it would cover the screen it moves around.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, 12)
        .animation(CmuxMobileTheme.standard.motion.snappy.animation.unlessReduceMotion, value: control.phase)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voiceControl.bar")
        .accessibilityValue(control.record.joined(separator: "\n"))
        // VoiceOver reads what happened; voice itself stays silent.
        .onChange(of: control.phase) { _, phase in
            switch phase {
            case .done, .refused, .unsure, .unavailable, .choosing, .failed:
                UIAccessibility.post(notification: .announcement, argument: title)
            default: break
            }
        }
        .tracksFeatureUsage(.voice)
    }

    /// A failure shares its lines with a button, and stays until it is read.
    private var isFailed: Bool { if case .failed = control.phase { true } else { false } }

    /// How far the app's own bars move down for this one: its two lines at this text size. The same whatever it
    /// says, so the page holds still.
    public static func room(for traits: UITraitCollection) -> CGFloat {
        let wanted = traits.preferredContentSizeCategory
        let size: UIContentSizeCategory = wanted.isAccessibilityCategory ? .accessibilityMedium : wanted
        let traits = UITraitCollection(preferredContentSizeCategory: size)
        let lines = [UIFont.TextStyle.subheadline, .footnote].map { UIFont.preferredFont(forTextStyle: $0, compatibleWith: traits).lineHeight }
        return max(36, lines.reduce(2, +)).rounded(.up) + 16 + 4
    }

    private var title: String {
        switch control.phase {
        case .off: ""
        case .preparing(let fraction?): VoiceControlText.downloading(Int((fraction * 100).rounded()))
        case .preparing(nil): VoiceControlText.preparing
        case .listening: VoiceControlText.listening
        case .hearing(let words): words
        case .acting(let what): what.isEmpty ? control.heard : what
        case .done(let what): what
        case .refused(let word): VoiceControlText.refused(word)
        case .unsure: VoiceControlText.unsure
        case .unavailable(let why): why
        case .choosing: VoiceControlText.choose
        case .paused: VoiceControlText.paused
        case .failed(let failure): VoiceControlText.failure(failure).title
        }
    }

    private var detail: String? {
        switch control.phase {
        case .refused: VoiceControlText.refusedDetail
        case .failed(let failure): VoiceControlText.failure(failure).detail
        case .done, .unsure, .unavailable, .choosing, .acting:
            control.heard.isEmpty || control.heard == title ? nil : "“\(control.heard)”"
        default: nil
        }
    }

    @ViewBuilder private var indicator: some View {
        switch control.phase {
        case .preparing: CmuxSpinner(role: .connecting).controlSize(.small)
        case .hearing: symbol("waveform", .tint).symbolEffect(.variableColor.iterative, isActive: true)
        case .acting, .done: symbol("checkmark.circle.fill", .tint)
        case .refused: symbol("hand.raised.fill", .orange)
        case .unsure, .choosing: symbol("questionmark.circle.fill", .secondary)
        case .unavailable: symbol("exclamationmark.circle.fill", .orange)
        case .failed(.microphoneDenied): symbol("mic.slash.fill", .red)
        case .failed(.modelNeedsNetwork): symbol("wifi.slash", .red)
        case .failed: symbol("exclamationmark.triangle.fill", .red)
        case .paused: symbol("pause.circle.fill", .secondary)
        case .listening, .off: symbol("mic.fill", .tint)
        }
    }

    private func symbol(_ name: String, _ style: some ShapeStyle) -> some View {
        Image(systemName: name)
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(style)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var failureButton: some View {
        if case .failed(let failure) = control.phase {
            if failure == .microphoneDenied {
                Button(VoiceControlText.openSettings) { control.openMicrophoneSettings?() }
                    .cmuxMobileGlassButtonStyle()
                    .accessibilityIdentifier("voiceControl.openSettings")
            } else {
                Button(VoiceControlText.tryAgain) { control.retry() }
                    .cmuxMobileGlassButtonStyle()
                    .accessibilityIdentifier("voiceControl.tryAgain")
            }
        }
    }

    private var closeButton: some View {
        Button { control.stop() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .cmuxMobilePressBackground(Color.red, in: .circle)
        }
        .buttonStyle(.cmuxPressFillInLabel)
        .accessibilityLabel(VoiceControlText.end)
        .accessibilityIdentifier("voiceControl.end")
    }

    /// One of the things to pick, by the number to say.
    private struct Choice: Identifiable {
        let number: Int
        let request: VoiceRequest
        var id: VoiceRequest { request }

        static func numbered(_ requests: [VoiceRequest]) -> [Choice] {
            requests.enumerated().map { Choice(number: $0.offset + 1, request: $0.element) }
        }
    }

    private func choices(_ requests: [VoiceRequest]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // At most six (VoiceControl.offer), all on the bar.
            ForEach(Choice.numbered(requests)) { choice in
                let request = choice.request
                Button { control.choose(request) } label: {
                    HStack(spacing: 10) {
                        Text(verbatim: "\(choice.number)").foregroundStyle(.secondary).monospacedDigit()
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: request.target?.name ?? "")
                            if let place = request.target?.detail {
                                Text(verbatim: place).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .font(.subheadline)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .buttonStyle(.cmuxPressFill)
                .accessibilityIdentifier("voiceControl.choice.\(choice.number)")
            }
        }
        .padding(.leading, 6)
    }

    private var help: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(VoiceControlText.examples) { example in
                Text(verbatim: "“\(example.words)”").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.leading, 40)
        .padding(.bottom, 6)
        .accessibilityIdentifier("voiceControl.help")
    }
}
#endif
