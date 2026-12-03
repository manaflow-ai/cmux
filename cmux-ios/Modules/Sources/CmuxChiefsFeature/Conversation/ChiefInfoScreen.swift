import CmuxDesignSystem
import CmuxDomain
import SwiftUI
import UIKit

/// Chief's info, laid out as Messages' contact details: the avatar in the navigation bar's row
/// next to the back chevron, the name and status under it, round quick actions, then inset
/// grouped cards over a backdrop tinted by the avatar.
///
/// Every control acts on the Chief or on this phone's settings; nothing here is decoration.
/// Pushed from the conversation header, as Messages pushes details: the back chevron and the
/// edge swipe return.
struct ChiefInfoScreen: View {
    let model: ChiefConversationModel
    /// Message: back to the conversation with the keyboard up.
    let onMessage: () -> Void

    @State private var stopping = false
    @State private var stopNote: String?
    @State private var muted: Bool
    @State private var receipts: Bool
    @State private var sharesWithAI: Bool
    /// The window's top safe inset (the status bar): where Messages' avatar starts.
    @State private var windowSafeTop: CGFloat = 0
    /// The header row's top at rest, in the window; -1 until measured.
    @State private var restRowTop: CGFloat
    /// How far the cards are scrolled from rest.
    @State private var scrolled: CGFloat = 0

    init(model: ChiefConversationModel, onMessage: @escaping () -> Void) {
        self.model = model
        self.onMessage = onMessage
        _muted = State(initialValue: model.isMuted)
        _receipts = State(initialValue: model.sendsReadReceipts)
        _sharesWithAI = State(initialValue: model.consent.isGranted)
        _restRowTop = State(initialValue: model.infoRestRowTop)
    }

    private var conversation: any ChiefConversation { model.conversation }

    private var runsInCloud: Bool {
        if case .cloud = conversation.chief.home { return true }
        return false
    }

    var body: some View {
        Form {
            statusSection
            notificationsSection
            if conversation.sharesWithAIProviders { aiSection }
        }
        .listSectionSpacing(ChiefInfoGeometry.sectionGap)
        .scrollContentBackground(.hidden)
        // The bar floats over the content, and the avatar sits in the bar's row. The list starts
        // under the bar, so the header is never clipped to its row.
        .ignoresSafeArea(.container, edges: .top)
        .background { ChiefInfoBackdrop() }
        .background { ChiefInfoWindowProbe { windowSafeTop = $0 } }
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, now in
            scrolled = now
        }
        // No edge blur over the avatar until the cards scroll under the bar.
        .scrollEdgeEffectHidden(scrolled < ChiefInfoGeometry.edgeEffectAfter, for: .top)
        // The header names Chief: no title in the bar, as Messages. The title still names the
        // page for VoiceOver and the back menu.
        .navigationTitle(model.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        .toolbar(.visible, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        // Hide Alerts changed elsewhere (the Chiefs list): the switch follows, animated.
        .onChange(of: model.isMuted) { _, on in if muted != on { withAnimation(.default.unlessReduceMotion) { muted = on } } }
        .onChange(of: model.sendsReadReceipts) { _, on in if receipts != on { withAnimation(.default.unlessReduceMotion) { receipts = on } } }
        .accessibilityIdentifier("chief.settings")
    }

    // MARK: Sections

    /// The header's top padding: from the row's resting top down to the status bar's bottom.
    private var headerTop: CGFloat {
        guard windowSafeTop > 0, restRowTop >= 0 else { return windowSafeTop }
        return max(0, windowSafeTop - restRowTop)
    }

    private var header: some View {
        VStack(spacing: 0) {
            ChiefMonogram(text: model.avatar, size: ChiefInfoGeometry.avatarSize)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Avatar, \(model.avatar)"))
                .accessibilityAddTraits(.isImage)
                .accessibilityIdentifier("chief.settings.avatarImage")
                .padding(.bottom, ChiefInfoGeometry.titleTopFromAvatar - ChiefInfoGeometry.avatarSize)
            // Explicit label colors: a section header's hierarchical styles are one level dimmer.
            Text(verbatim: model.title)
                .font(Typeface.heroTitle)
                .foregroundStyle(Palette.label)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("chief.settings.title")
            Text(verbatim: statusLine)
                .font(Typeface.rowSubtitle)
                .foregroundStyle(Palette.label2)
                .multilineTextAlignment(.center)
                .padding(.top, 2)
                .accessibilityIdentifier("chief.settings.status")
            quickActions
                .padding(.top, ChiefInfoGeometry.quickActionsBelowTitle)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, ChiefInfoGeometry.sectionGap)
        .frame(maxWidth: .infinity)
        .padding(.top, headerTop)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { top in
            // The row's own frame: the padding is inside it, so it does not move what it is
            // measured from. Only at rest.
            guard abs(scrolled) < 0.5, top >= 0, abs(top - restRowTop) > 0.5 else { return }
            restRowTop = top
            model.infoRestRowTop = top
        }
        .textCase(nil)
        .listRowInsets(EdgeInsets())
    }

    /// Messages' round quick actions, with Chief's own real ones: Message (back to the
    /// conversation, keyboard up) and Stop (Chief's running turn; dimmed while there is none,
    /// as Messages dims an action a contact cannot take).
    private var quickActions: some View {
        HStack(spacing: ChiefInfoGeometry.quickActionSpacing) {
            ChiefQuickAction(symbol: "message.fill", title: "Message", enabled: true, action: onMessage)
                .accessibilityIdentifier("chief.settings.message")
            if !runsInCloud {
                ChiefQuickAction(
                    symbol: "stop.fill", title: "Stop",
                    enabled: conversation.availability == .ready && model.isWorking && !stopping, busy: stopping
                ) { Task { await stop() } }
                    .accessibilityIdentifier("chief.settings.stop")
            }
        }
    }

    /// Never claims Chief runs on a Mac it cannot reach: without the Mac the status is the reason.
    private var statusLine: String {
        let reason: String? = switch conversation.availability {
        case let .unavailable(reason, _, _), let .macAway(reason): reason.isEmpty ? nil : reason
        case .connecting, .ready: nil
        }
        if runsInCloud {
            if !conversation.availability.isConnected { return reason ?? "Connecting to cmux Cloud" }
            return model.isWorking ? "Working in cmux Cloud" : "Runs in cmux Cloud"
        }
        guard conversation.availability == .ready else { return reason ?? "Not connected to your Mac" }
        var mac = "your Mac"
        if case let .mac(_, name) = conversation.chief.home, !name.isEmpty { mac = name }
        return model.isWorking ? "Working on \(mac)" : "Runs on \(mac)"
    }

    /// The header, and under it where this Chief runs and what Stop did.
    private var statusSection: some View {
        Section {
            if runsInCloud {
                Text("This Chief runs in cmux Cloud.")
                    .foregroundStyle(.secondary)
            }
            if let stopNote {
                Text(verbatim: stopNote).font(Typeface.meta).foregroundStyle(.secondary)
            }
        } header: {
            header
        }
        .listRowBackground(Palette.card.color)
    }

    private var notificationsSection: some View {
        Section {
            Toggle("Hide Alerts", isOn: $muted)
                .tint(Palette.success)
                .accessibilityIdentifier("chief.settings.hideAlerts")
                .onChange(of: muted) { _, on in
                    guard on != model.isMuted else { return }
                    model.setMuted(on) { withAnimation(.default.unlessReduceMotion) { muted = !on } }
                }
            Toggle("Send Read Receipts", isOn: $receipts)
                .tint(Palette.success)
                .accessibilityIdentifier("chief.settings.readReceipts")
                .onChange(of: receipts) { _, on in
                    guard on != model.sendsReadReceipts else { return }
                    model.setSendsReadReceipts(on) { withAnimation(.default.unlessReduceMotion) { receipts = !on } }
                }
        } footer: {
            Text("These settings apply to this iPhone.")
        }
        .disabled(model.conversationID == nil)
        .listRowBackground(Palette.card.color)
    }

    /// The AI sharing the person agreed to, which they can withdraw here, and a way to report
    /// a reply.
    private var aiSection: some View {
        Section {
            Toggle(ChiefAIConsent.toggleTitle, isOn: $sharesWithAI)
                .tint(Palette.success)
                .accessibilityIdentifier("chief.settings.aiConsent")
                .onChange(of: sharesWithAI) { _, on in model.consent.set(on) }
            Button(ChiefReport.title) { ChiefReport.open(conversationID: model.conversationID) }
                .accessibilityIdentifier("chief.settings.report")
        } footer: {
            Text(verbatim: ChiefAIConsent.footer)
        }
        .listRowBackground(Palette.card.color)
    }

    // MARK: Actions

    private func stop() async {
        stopping = true
        defer { stopping = false }
        do throws(UserFacingError) {
            stopNote = try await conversation.stop() ? "Chief stopped." : "Chief had nothing running."
            Haptics.send()
        } catch {
            stopNote = error.title
            Haptics.error()
        }
    }
}

/// Messages' details geometry (iOS 26 contact details).
enum ChiefInfoGeometry {
    static let avatarSize: CGFloat = 80
    static let titleTopFromAvatar: CGFloat = 84
    static let quickActionSize: CGFloat = 48
    static let quickActionSpacing: CGFloat = 20
    static let quickActionsBelowTitle: CGFloat = 16
    static let sectionGap: CGFloat = 20
    /// Scrolled this far, the cards reach the bar and its edge blur returns.
    static let edgeEffectAfter: CGFloat = 40
}

/// Messages' details backdrop: the page's ground under the cards, with a soft wash of the
/// contact's color behind the header. Chief's color is its monogram's.
struct ChiefInfoBackdrop: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack(alignment: .top) {
            Palette.bg.color
            Ellipse()
                .fill(LinearGradient(
                    colors: [Palette.monogramTop.color, Palette.monogramBottom.color],
                    startPoint: .top, endPoint: .bottom
                ))
                .frame(width: 520, height: 360)
                .offset(y: -150)
                .blur(radius: 90)
                .opacity(scheme == .dark ? 0.9 : 0.55)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// One of Messages' round quick actions: a 48 pt circle in the tertiary fill with the filled
/// glyph, unlabeled as in Messages (VoiceOver reads its name); an action that cannot run now
/// dims its glyph.
struct ChiefQuickAction: View {
    let symbol: String
    let title: LocalizedStringKey
    let enabled: Bool
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(Palette.chatQuickActionFill)
                if busy {
                    Spinner()
                } else {
                    Image(systemName: symbol)
                        .font(Typeface.body)
                        .foregroundStyle(enabled ? Palette.label : Palette.label3)
                }
            }
            .frame(width: ChiefInfoGeometry.quickActionSize, height: ChiefInfoGeometry.quickActionSize)
            .contentShape(.circle)
        }
        .buttonStyle(.pressFillCircle)
        .disabled(!enabled)
        .accessibilityLabel(title)
        .accessibilityValue(busy ? Text("In progress") : Text(verbatim: ""))
    }
}

/// Reports the window's top safe inset (the status bar), which a pushed page's own safe area
/// hides under the navigation bar, and keeps the back swipe on: SwiftUI turns the stack's pop
/// gestures off while the screen under this one (the conversation) hides the bar, and does not
/// always turn them on again for a page pushed over it. A child view controller gets each
/// appearance once the transition has finished, after SwiftUI's own bar updates.
struct ChiefInfoWindowProbe: UIViewControllerRepresentable {
    let report: (CGFloat) -> Void

    func makeUIViewController(context: Context) -> Probe {
        let probe = Probe()
        probe.report = report
        return probe
    }

    func updateUIViewController(_ probe: Probe, context: Context) { probe.report = report }

    final class Probe: UIViewController {
        var report: ((CGFloat) -> Void)?
        private var reported: CGFloat = -1

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        override func viewIsAppearing(_ animated: Bool) {
            super.viewIsAppearing(animated)
            send()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            enableBackSwipe()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            send()
        }

        override func viewSafeAreaInsetsDidChange() {
            super.viewSafeAreaInsetsDidChange()
            send()
        }

        private func send() {
            guard let top = view.window?.safeAreaInsets.top, top != reported else { return }
            reported = top
            // Not inside SwiftUI's update of this view.
            Task { @MainActor [report] in report?(top) }
        }

        /// Only while this page is the settled top of its stack, with nothing over it.
        private func enableBackSwipe() {
            guard view.window != nil, let navigation = navigationController, navigation.viewControllers.count > 1,
                  navigation.transitionCoordinator == nil, navigation.presentedViewController == nil,
                  let top = navigation.topViewController else { return }
            var ancestor: UIViewController? = self
            while let current = ancestor, current !== top { ancestor = current.parent }
            guard ancestor != nil else { return }
            navigation.interactivePopGestureRecognizer?.isEnabled = true
            navigation.interactiveContentPopGestureRecognizer?.isEnabled = true
        }
    }
}
