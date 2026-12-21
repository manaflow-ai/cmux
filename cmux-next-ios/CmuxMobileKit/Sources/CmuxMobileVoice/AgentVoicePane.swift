#if os(iOS)
public import CmuxMobileRealtime
import CmuxMobileDesign
import CmuxSpinner
import CmuxTelemetryUplink
public import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Voice mode as a pane of its own (Live Build): what the person and the agent say, the state in
/// words, mute and skip. `compact` is the one-line bar, for when something else has the screen.
/// It draws the app's one voice mode (``AgentVoiceMode``) and starts nothing by itself.
public struct AgentVoicePane: View {
    let source: any AgentVoiceSource
    let compact: Bool
    /// Leaves the screen the pane is on: Settings opens under it.
    let close: @MainActor () -> Void
    private let mode: AgentVoiceMode

    public init(source: any AgentVoiceSource, compact: Bool, mode: AgentVoiceMode = .shared, close: @escaping @MainActor () -> Void) {
        self.source = source
        self.compact = compact
        self.mode = mode
        self.close = close
    }

    private var session: AgentVoiceSession? { mode.isOn(source) ? mode.session : nil }

    public var body: some View {
        Group {
            if compact { bar } else { full }
        }
        .tracksFeatureUsage(.voice)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voicePane")
    }

    @ViewBuilder private var bar: some View {
        if let session, session.failure == nil {
            HStack(spacing: 12) {
                VoiceOrb(session: session, size: 36)
                Text(session.lines.last?.text ?? status(session))
                    .font(.footnote)
                    .foregroundStyle(theme.colors.label2.color)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                muteButton(session, size: 44)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        } else {
            problem
        }
    }

    @ViewBuilder private var full: some View {
        if let session, session.failure == nil {
            VStack(spacing: 16) {
                captions(session)
                VoiceOrb(session: session, size: 88)
                Text(status(session))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.colors.label2.color)
                    .contentTransition(.opacity)
                    .accessibilityIdentifier("voicePane.status")
                HStack(spacing: 24) {
                    muteButton(session, size: 52)
                    Button { session.skip() } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .frame(width: 52, height: 52)
                            .cmuxMobilePressBackground(Color.cmuxMobileFill, in: .circle)
                    }
                    .buttonStyle(.cmuxPressFillInLabel)
                    .disabled(!session.agentSpeaking)
                    .opacity(session.agentSpeaking ? 1 : 0.4)
                    .accessibilityLabel(AgentVoiceText.skip)
                    .accessibilityIdentifier("voicePane.skip")
                }
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            problem.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The recent words, newest at the bottom: the agent's as body text, the person's quieter above them.
    private func captions(_ session: AgentVoiceSession) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(session.lines.filter { !$0.text.isEmpty }) { line in
                    Text(line.text)
                        .font(line.role == .you ? .title3.weight(.semibold) : .body)
                        .foregroundStyle(line.role == .you ? theme.colors.label.color : theme.colors.label2.color)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier(line.role == .you ? "voicePane.you" : "voicePane.agent")
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 8)
        }
        .defaultScrollAnchor(.bottom)
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: .infinity)
    }

    private func status(_ session: AgentVoiceSession) -> String {
        if case .connecting = session.phase { return LiveCallText.connecting }
        if session.isMuted { return LiveCallText.muted }
        if session.agentSpeaking { return LiveCallText.speaking }
        return session.userSpeaking ? LiveCallText.listening : LiveCallText.yourTurn
    }

    private func muteButton(_ session: AgentVoiceSession, size: CGFloat) -> some View {
        Button { session.setMuted(!session.isMuted) } label: {
            Image(systemName: session.isMuted ? "mic.slash.fill" : "mic.fill")
                .font(.system(size: size * 0.36, weight: .semibold))
                .frame(width: size, height: size)
                .cmuxMobilePressBackground(session.isMuted ? Color.cmuxMobileAccent.opacity(0.18) : Color.cmuxMobileFill, in: .circle)
        }
        .buttonStyle(.cmuxPressFillInLabel)
        .accessibilityLabel(session.isMuted ? AgentVoiceText.unmute : LiveCallText.mute)
        .accessibilityIdentifier("voicePane.mute")
    }

    /// Voice is not on: it failed (why, and the way on), it has no key, or it was ended.
    @ViewBuilder private var problem: some View {
        let failure = session?.failure ?? (mode.hasKey ? nil : .keyMissing)
        let layout = compact ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 12))
        layout {
            if let failure {
                Image(systemName: failure.symbol)
                    .font(.system(size: compact ? 18 : 30, weight: .regular))
                    .foregroundStyle(theme.colors.label2.color)
                    .accessibilityHidden(true)
                Text(failure.title).font(compact ? .footnote.weight(.semibold) : .headline)
                if !compact {
                    Text(failure.detail)
                        .font(.subheadline)
                        .foregroundStyle(theme.colors.label2.color)
                        .multilineTextAlignment(.center)
                }
                if compact { Spacer(minLength: 0) }
            }
            if let failure, failure.opensKeySettings {
                Button(LiveCallText.openSettings) {
                    mode.stop()
                    close()
                    mode.openKeySettings?()
                }
                .cmuxMobileGlassButtonStyle(prominent: !compact)
            } else if failure == nil || failure?.retries == true {
                Button(failure == nil ? AgentVoiceText.start : LiveCallText.tryAgain) {
                    if failure == nil { mode.start(source) } else { mode.retry() }
                }
                .cmuxMobileGlassButtonStyle(prominent: !compact)
                .accessibilityIdentifier("voicePane.start")
            }
        }
        .padding(.horizontal, compact ? 16 : 28)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voicePane.problem")
    }
}

/// Who has the word, without reading: the ring grows while the person talks, the waveform runs
/// while the agent does. With Reduce Motion only the symbol and its color change.
private struct VoiceOrb: View {
    let session: AgentVoiceSession
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let talking = session.userSpeaking && !session.isMuted
        ZStack {
            Circle()
                .fill(Color.cmuxMobileAccent.opacity(talking ? 0.22 : 0.08))
                .scaleEffect(talking && !reduceMotion ? 1.18 : 1)
                .animation(.easeOut(duration: 0.25).unlessReduceMotion, value: talking)
            if case .connecting = session.phase {
                CmuxSpinner(role: .connecting)
            } else {
                Image(systemName: session.isMuted ? "mic.slash.fill" : talking ? "mic.fill" : "waveform")
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(session.agentSpeaking || talking ? theme.colors.label.color : theme.colors.label2.color)
                    .symbolEffect(.variableColor.iterative, isActive: session.agentSpeaking && !reduceMotion)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
#endif
