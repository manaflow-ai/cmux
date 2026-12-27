#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Live Build: talk to the agent and watch the app it builds change.
///
/// - `wide` layout (iPhone Duo's inner display, iPad): both at once, split at the middle of the
///   display, where iPhone Duo folds: the voice leading and the app trailing, or in portrait the
///   app over the voice.
/// - `phone` layout (every iPhone, iPhone Duo's cover display): one at a time under a Talk | App
///   switch, voice staying on in a bar under the app.
///
/// Folding keeps the voice session, the page and its state: both live in their models.
struct LiveBuildScreen: View {
    let model: LiveBuildModel
    let voice: LiveBuildVoice
    let close: @MainActor () -> Void
    @Environment(\.cmuxMobileLayoutClass) private var layoutClass
    @State private var side = Side.talk

    enum Side: Hashable { case talk, app }

    var body: some View {
        ZStack {
            theme.colors.bg.color.ignoresSafeArea()
            if layoutClass == .wide { halves } else { single }
        }
        .onChange(of: model.tabKeys) { model.tabsChanged() }
        .onChange(of: model.isDown, initial: true) { _, down in model.offlineQuiet.update(down: down) }
        .onChange(of: model.finished) { old, new in
            guard new.turn != nil else { return }
            Task { await model.turnFinished(edited: new.edit != nil && new.edit != old.edit) }
        }
        .onChange(of: model.isLoading) { _, loading in
            if !loading { Task { await model.loadFinished() } }
        }
    }

    private var halves: some View {
        GeometryReader { geometry in
            let insets = geometry.safeAreaInsets
            let width = geometry.size.width + insets.leading + insets.trailing
            let height = geometry.size.height + insets.top + insets.bottom
            // Halves of the display, not of the safe area: iPhone Duo's side bar is on one side only,
            // and the line between the halves belongs on the fold.
            if width >= height {
                HStack(spacing: 0) {
                    talk.frame(width: max(0, width / 2 - insets.leading))
                    LiveBuildAppPane(model: model)
                        .frame(width: max(0, width / 2 - insets.trailing))
                }
            } else {
                VStack(spacing: 0) {
                    LiveBuildAppPane(model: model)
                        .frame(height: max(0, height / 2 - insets.top))
                    talk.frame(height: max(0, height / 2 - insets.bottom))
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("liveBuild.halves")
    }

    private var talk: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                closeButton
                titles
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            voicePane(compact: false)
        }
    }

    private var single: some View {
        VStack(spacing: 0) {
            ZStack {
                HStack {
                    closeButton
                    Spacer()
                }
                Picker(LiveBuildText.title, selection: $side) {
                    Text(LiveBuildText.talk).tag(Side.talk)
                    Text(LiveBuildText.app).tag(Side.app)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 200)
                .accessibilityIdentifier("liveBuild.side")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            switch side {
            case .talk:
                voicePane(compact: false)
            case .app:
                LiveBuildAppPane(model: model)
                voicePane(compact: true)
            }
        }
    }

    private func voicePane(compact: Bool) -> some View {
        VStack(spacing: 8) {
            if compact {
                LiveBuildAgentLine(model: model, appShows: true, close: close)
                voice.pane(model.voiceSource, true, close)
            } else {
                voice.pane(model.voiceSource, false, close)
                LiveBuildAgentLine(model: model, appShows: layoutClass == .wide, close: close)
            }
        }
        .padding(.bottom, 8)
    }

    private var closeButton: some View {
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(.circle)
        }
        .buttonStyle(.cmuxPressGlass)
        .cmuxMobileGlassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(LiveBuildText.close)
        .accessibilityIdentifier("liveBuild.close")
    }

    private var titles: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(model.chat.summary.agentName).font(.headline)
            Text(model.source.macName).font(.footnote).foregroundStyle(theme.colors.label2.color)
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

/// What the agent does now, in one line; a permission it waits on is answered here, so talking
/// never stalls on a card in the chat behind this screen.
private struct LiveBuildAgentLine: View {
    let model: LiveBuildModel
    /// The app is on screen beside or above this line.
    let appShows: Bool
    let close: @MainActor () -> Void

    var body: some View {
        if model.isOffline {
            // The dimmed app says it already where it shows.
            if !appShows || model.shownTab == nil { line(LiveBuildText.offline(model.source.macName), symbol: "wifi.slash") }
        } else if let request = model.chat.pendingPermission?.request {
            VStack(spacing: 10) {
                Text(request.heading ?? request.toolCall.title)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                // Why the last answer did not go, beside the choices, which stay.
                if let failure = model.chat.clientError { line(failure, symbol: "exclamationmark.triangle") }
                PermissionActionBar(request: request, approvingOptionID: model.chat.approvingOptionID,
                                    respond: { model.chat.respond(to: request, option: $0) })
            }
            .padding(.horizontal, 20)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("liveBuild.permission")
        } else if model.chat.pendingQuestion != nil || model.chat.pendingElevation != nil {
            // Its card (choices, a password) is the chat's: go there.
            Button(LiveBuildText.answerInChat, action: close)
                .cmuxMobileGlassButtonStyle(prominent: true)
                .accessibilityIdentifier("liveBuild.answerInChat")
        } else if let failure = model.chat.clientError {
            line(failure, symbol: "exclamationmark.triangle")
        } else if let work {
            HStack(spacing: 8) {
                CmuxSpinner().controlSize(.small)
                Text(work).lineLimit(1).truncationMode(.middle)
            }
            .font(.footnote)
            .foregroundStyle(theme.colors.label2.color)
            .padding(.horizontal, 20)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("liveBuild.work")
        }
    }

    /// The running turn's newest tool call ("Edit Hero.tsx"), else "Working…".
    private var work: String? {
        guard let turn = model.chat.turns.last, turn.status == .running else { return nil }
        for case .tool(let call) in turn.items.reversed() where !call.title.isEmpty { return call.title }
        return LiveBuildText.working
    }

    private func line(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.footnote.weight(.medium))
            .foregroundStyle(theme.colors.label2.color)
            .lineLimit(2)
            .padding(.horizontal, 20)
            .accessibilityIdentifier("liveBuild.notice")
    }
}
#endif
