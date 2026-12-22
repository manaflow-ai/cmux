#if os(iOS)
import CmuxConversationCore
import CmuxMobileArtifacts
import CmuxConversationUI
import CmuxMobileDesign
import CmuxMobileModel
import Observation
import CmuxMobileSupport
import CmuxTelemetryUplink
import SwiftUI
import UIKit

/// A navigation value that opens the Chief conversation.
public struct ChiefRoute: Hashable, Sendable {
    /// Which Chief, fixed when the route is pushed: an open conversation
    /// never switches Chief when the default one changes under it.
    public enum Place: Hashable, Sendable {
        case cloud
        case mac
    }

    /// Message Chief: the keyboard rises once the push settles.
    public var focusesComposer: Bool
    public var place: Place

    public init(focusesComposer: Bool = false, place: Place = .mac) {
        self.focusesComposer = focusesComposer
        self.place = place
    }
}

/// The Chief conversation: CmuxConversation's Messages-style
/// `ConversationViewController` over the shared `ChiefSession` store. The main
/// Chief's is the Chief tab's root (``ChiefHome``): its leading circle opens the
/// team drawer and the tab bar stays under it. Any other is pushed on the tab's
/// stack, with the tab bar hidden, and its back button and the system left-edge
/// swipe both pop it. It draws its own glass header (back or Teams, avatar,
/// name), so the SwiftUI navigation bar is hidden while it is up.
///
/// The header's avatar and name push Chief's info (``ChiefSettingsView``)
/// on the same stack, as Messages pushes contact details from the
/// conversation header: a back chevron and the system swipe back return to
/// the conversation. The trailing button is Chief's page menu: Invite to
/// cmux (``ChiefInvite``, the share sheet with a note and the public cmux
/// link) and the Chief zoom (``ChiefTextZoom``).
public struct ChiefConversationScreen: View {
    let session: ChiefSession
    let compose: ChiefComposer?
    let focusesComposer: Bool
    /// A Chief's look (header menu, "Message Chief"), or a conversation with people's.
    let options: ConversationPresentationOptions
    /// The Chief tab's root (``ChiefHome``): Teams in Back's place, the tab's items in the "…"
    /// menu and its top toast. Nil for a conversation pushed on a stack.
    let root: ChiefRootChrome?
    @Environment(\.dismiss) private var dismiss
    @State private var showsInfo = false
    @State private var link = ChiefScreenLink()

    public init(session: ChiefSession = .shared, compose: ChiefComposer? = nil, focusesComposer: Bool = false,
                options: ConversationPresentationOptions = .chief, root: ChiefRootChrome? = nil) {
        self.root = root
        #if DEBUG
        if DeveloperOptions.mockContentEnabled, CommandLine.arguments.contains("-cmux-mobile-chief-stale-demo") {
            self.session = Self.staleDemo
        } else {
            self.session = session
        }
        #else
        self.session = session
        #endif
        self.compose = compose
        self.focusesComposer = focusesComposer
        var options = options
        // The system navigation bar carries Back (or Teams) and the "…" menu: a push or pop morphs
        // them from the screen before into this one's and back, as Mail's and Conductor's bars do
        // (Aziz, 2026-12-06). The header keeps the avatar and the name.
        options.header.systemBar = true
        if root != nil {
            // Nothing to go back to: the leading circle opens the team drawer, as every tab root's does.
            options.header.leading = ChiefRootChrome.teamsButton
            // The root is the first screen the app shows: before its Mac answers (Chief not started,
            // the link down, a first launch with nothing kept) its header still says Chief.
            options.header.placeholder = self.session.identity.info(id: self.session.conversationID ?? "")
            // The app opens on it: an empty Chief does not raise the keyboard over the tab bar by itself.
            options.focusesComposerWhenEmpty = false
        }
        self.options = options
    }

    #if DEBUG
    /// A Mac conversation kept from a dropped link (CMUX-30), as ``MacConversationLoader``
    /// marks it; memory only.
    private static let staleDemo: ChiefSession = {
        let session = ChiefSession(backend: ChiefOfflineBackend())
        MacConversationLoader.markStale(session, tryAgain: {})
        return session
    }()
    #endif

    public var body: some View { screenBody.tracksFeatureUsage(.chat) }

    @ViewBuilder private var screenBody: some View {
        #if DEBUG
        let _ = ChiefBarTrace.mark("screen body root=\(root != nil)")
        #endif
        ChiefConversationController(session: session, compose: compose, focusesComposer: focusesComposer, options: options, link: link,
                                    root: root, back: { if let root { root.openTeams() } else { dismiss() } }, openInfo: { showsInfo = true })
            // The conversation draws one store; a new backend (Try Again, a new link) makes a
            // new store, so the open screen is rebuilt on it instead of waiting on the old one.
            .id(ObjectIdentifier(session.store))
            // Focus carries only to a screen rebuilt in place; one that never
            // showed leaves none for the next visit (its text stays).
            .onDisappear { session.dropCarriedComposerFocus() }
            // Keep long messages and their composer in one readable column on a landscape iPad.
            .frame(maxWidth: UIDevice.current.userInterfaceIdiom == .pad ? 840 : nil)
            .ignoresSafeArea()
            // The root's top toast (the link to the Mac, Chief not there, no Mac yet) just under
            // the header and any bar under it: it covers neither the header's buttons nor the
            // composer, as a workspace page's toast sits under its top bar.
            .overlay(alignment: .top) {
                if let root {
                    ChiefRootToast(notice: root.notice, link: link)
                        .padding(.top, link.toastTop)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .ignoresSafeArea(edges: .top)
                }
            }
            .navigationBarOwned(.visible)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { barItems }
            .navigationDestination(isPresented: $showsInfo) {
                // Message: back to the conversation with the keyboard up.
                ChiefSettingsView(session: session) { [link] in
                    link.container?.focusesComposerOnAppear = true
                    showsInfo = false
                }
            }
    }
}

extension ChiefConversationScreen {
    /// The navigation bar's items (``ConversationHeaderPresentation/systemBar``): Teams on the root
    /// (a pushed conversation has the system Back), the avatar's tap target in the middle (the bar
    /// takes the touches in its row, over the header's avatar), and the conversation's own "…".
    @ToolbarContentBuilder var barItems: some ToolbarContent {
        if let root {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: root.openTeams) {
                    Label(String(localized: "mobile.chief.tab.teams", defaultValue: "Teams", bundle: .module),
                          systemImage: ChiefRootChrome.teamsButton.symbol)
                }
                .accessibilityIdentifier("chief.teams")
            }
        }
        CmuxMobileToolbarItem(placement: .principal, hidden: true) {
            // In the title's place, so the tab's title ("Chief") never shows over the avatar.
            ChiefHeaderInfoTarget(leadingFrame: link.headerInfoFrame) { link.container?.presentSettings() }
                .accessibilityHidden(true)
        }
        ToolbarItem(placement: .topBarTrailing) {
            // The bar puts a custom item on glass 4 pt wider on each side than the item: 36 pt makes
            // that glass a 44 pt circle, as Teams' (44 pt drew an oval, 52 by 44).
            ChiefBarTrailingItem(link: link)
        }
        // iPhone Duo: into the vertical bar under Teams (or Back), as Messages keeps its header's
        // buttons there and the top-leading corner for the avatar and name. A custom view stays in
        // a horizontal bar unless it asks.
        .chiefVerticalPreferred()
    }
}

/// The bar's tap target over the header's avatar and name, which open Chief's settings: the bar
/// spans the header's row and takes its touches. The centred header's avatar is under the bar's
/// middle, where an 80 pt target sits. iPhone Duo's leading header (the bar's items in the vertical
/// bar) has the avatar and name in the top-leading corner, under the bar's empty row: there the
/// target spans the row and takes a tap that lands on them (`leadingFrame`, window space), and the
/// rest of the row stays inert, as before (Aziz, 2026-12-21: tapping the header did nothing).
struct ChiefHeaderInfoTarget: View {
    let leadingFrame: CGRect?
    let open: () -> Void

    var body: some View {
        if let leadingFrame {
            // The bar sizes a principal item to its ideal width (a bare `maxWidth: .infinity` came
            // out 10 pt wide): ask for more than any row, and the bar gives it the whole row.
            Color.clear
                .frame(idealWidth: Self.rowIdealWidth, maxWidth: .infinity, minHeight: 44)
                .fixedSize(horizontal: true, vertical: false)
                .contentShape(.rect)
                .onTapGesture(coordinateSpace: .global) { location in
                    if Self.opens(at: location, leadingFrame: leadingFrame) { open() }
                }
        } else {
            Color.clear
                .frame(width: 80, height: 44)
                .contentShape(.rect)
                .onTapGesture(perform: open)
        }
    }

    /// Wider than any bar's row, so the bar clamps the item to the row it has.
    static let rowIdealWidth: CGFloat = 2000

    /// A tap in the bar's row opens the settings when it lands on the avatar or the name, across
    /// their whole height and a little past them (the row is the bar's, so only `x` decides).
    static func opens(at location: CGPoint, leadingFrame: CGRect) -> Bool {
        location.x >= leadingFrame.minX - 8 && location.x <= leadingFrame.maxX + 8
    }
}

/// The "…" as the bar's item, sized for the bar it is in: 36 by 44 in a horizontal bar (a 44 pt
/// circle of glass), and square in iPhone Duo's vertical bar, so its glass is a circle like the
/// bar's other buttons.
struct ChiefBarTrailingItem: View {
    let link: ChiefScreenLink

    var body: some View {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            EdgeAware(link: link)
        } else {
            sized(inVerticalBar: false)
        }
        #else
        sized(inVerticalBar: false)
        #endif
    }

    func sized(inVerticalBar: Bool) -> some View {
        ChiefBarTrailing(link: link)
            .frame(width: ChiefBarTrailing.width, height: inVerticalBar ? ChiefBarTrailing.width : 44)
    }

    #if compiler(>=6.4)
    /// Reads where the system puts its vertical bar here (nil where it never does).
    @available(iOS 27.1, *)
    private struct EdgeAware: View {
        let link: ChiefScreenLink
        @Environment(\.toolbarVerticalEdge) private var verticalEdge

        var body: some View { ChiefBarTrailingItem(link: link).sized(inVerticalBar: verticalEdge != nil) }
    }
    #endif
}

extension ToolbarContent {
    /// `axisBehavior(.verticalPreferred)` where the SDK and the system have it (iOS 27.1).
    @ToolbarContentBuilder func chiefVerticalPreferred() -> some ToolbarContent {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            self.axisBehavior(.verticalPreferred)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

/// The conversation's own trailing control (``ConversationViewController/headerTrailingControl``)
/// as the bar's item: its menu, and the X of reply, edit and select, as in the header before. The
/// screen's container may come after the bar asks for the item, so the host takes the control
/// in as soon as both are in a window.
struct ChiefBarTrailing: UIViewRepresentable {
    let link: ChiefScreenLink

    /// The item's width: the bar's glass around it is this plus 4 pt a side, a 44 pt circle.
    static let width: CGFloat = 36

    func makeUIView(context: Context) -> Host {
        let host = Host()
        host.link = link
        return host
    }

    func updateUIView(_ host: Host, context: Context) {
        host.link = link
        host.adopt()
    }

    final class Host: UIView {
        weak var link: ChiefScreenLink?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            adopt()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            adopt()
            subviews.first?.frame = bounds
        }

        func adopt() {
            guard let control = link?.container?.conversation.headerTrailingControl, control.superview !== self else { return }
            control.removeFromSuperview()
            control.frame = bounds
            control.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(control)
        }
    }
}

/// The conversation screen's UIKit container, for the info page's Message
/// button (it focuses the composer once the pop settles), and where the root's
/// top toast goes (under the header and the bar under it).
@MainActor @Observable final class ChiefScreenLink {
    @ObservationIgnored weak var container: ChiefConversationContainer?
    /// The route's composer focus was handed to a container already.
    @ObservationIgnored var focusedComposer = false
    /// The top toast's top edge in the screen: 4 pt under the header, or under Chief's bar while one shows.
    var toastTop: CGFloat = 0
    /// iPhone Duo's leading header: the avatar and name in the window's space, where the bar's tap
    /// target goes (``ChiefHeaderInfoTarget``); nil for the centred header.
    var headerInfoFrame: CGRect?
    /// The root's top toast shows: it says why Chief is not answering, so the header's
    /// "Connecting…" line stays off (one thing said once).
    @ObservationIgnored var toastShows = false {
        didSet { container?.conversation.connectionStatusHidden = toastShows }
    }
}

/// What the Chief tab's root conversation has that a pushed one has not (``ChiefHome``): its
/// leading circle opens the team drawer (there is nothing to go back to), the tab's own items lead
/// the header's "…" menu (New Message, Chief on another Mac, the Mac's other Chiefs), and its top
/// toast says what stands between the person and Chief (the link, no Mac, Chief not started).
public struct ChiefRootChrome {
    /// The leading circle: Teams.
    public var openTeams: () -> Void
    /// The tab's items at the top of the "…" menu, built each time it opens.
    public var menu: @MainActor () -> [UIMenuElement]
    /// The top toast now (read in a view body, so a change redraws it).
    public var notice: @MainActor () -> PageNotice?

    public init(openTeams: @escaping () -> Void, menu: @escaping @MainActor () -> [UIMenuElement],
                notice: @escaping @MainActor () -> PageNotice?) {
        self.openTeams = openTeams
        self.menu = menu
        self.notice = notice
    }

    /// Every tab root's leading button (`SidebarToolbarItem`), in the conversation header's circle.
    static var teamsButton: ConversationHeaderPresentation.Leading {
        ConversationHeaderPresentation.Leading(symbol: "line.3.horizontal", accessibilityLabel: String(localized: "mobile.chief.tab.teams", defaultValue: "Teams", bundle: .module),
                                               accessibilityIdentifier: "chief.teams")
    }
}

/// The root's top toast (``ChiefRootChrome/notice``): its own view, so a notice that comes or goes
/// redraws only it.
struct ChiefRootToast: View {
    let notice: @MainActor () -> PageNotice?
    let link: ChiefScreenLink

    var body: some View {
        let current = notice()
        ConnectionToast(current)
            .onChange(of: current != nil, initial: true) { _, shows in link.toastShows = shows }
    }
}

/// Chief's service line in the transcript's start header, replacing
/// Messages' "iMessage / Encrypted".
extension ConversationPresentationOptions {
    /// A conversation with people (New Message's DM or group): the Messages placeholder, no Chief header menu.
    /// No start line: the header already names the person, and naming the service says nothing new.
    public static func people(_ title: String) -> ConversationPresentationOptions {
        ConversationPresentationOptions(placeholder: String(localized: "Message"), serviceTitle: "", serviceSubtitle: "")
    }

    public static var chief: ConversationPresentationOptions {
        ConversationPresentationOptions(
            placeholder: String(localized: "Message Chief"),
            serviceTitle: "Chief",
            serviceSubtitle: String(localized: "mobile.chief.serviceSubtitle", defaultValue: "Runs your agents", bundle: .module),
            // The header's trailing button is Chief's page menu (Invite to cmux, the zoom).
            trailingSymbol: ChiefPageMenu.symbol,
            header: ConversationHeaderPresentation(
                actionAccessibilityLabel: ChiefPageMenu.title,
                avatarAccessibilityLabel: String(localized: "Chief"),
                avatarAccessibilityHint: String(localized: "Opens Chief's settings")
            )
        )
    }
}

struct ChiefConversationController: UIViewControllerRepresentable {
    let session: ChiefSession
    let compose: ChiefComposer?
    let focusesComposer: Bool
    let options: ConversationPresentationOptions
    let link: ChiefScreenLink
    let root: ChiefRootChrome?
    let back: () -> Void
    let openInfo: () -> Void

    func makeUIViewController(context: Context) -> ChiefConversationContainer {
        let conversation = ConversationViewController(store: session.store, options: options,
                                                      keyboard: context.environment.mobileKeyboardFrameTracker)
        // A screen rebuilt in place (a new store) takes over the old one's
        // composer now, before either appears or disappears: SwiftUI may show
        // the new one before the old one leaves.
        if let previous = link.container { previous.handOffComposer() }
        let container = ChiefConversationContainer(conversation: conversation, session: session)
        // A conversation with Chief (not one with people) asks before its first send (5.1.2(i)).
        container.asksAIConsent = options.serviceTitle == "Chief"
        // Home's compose focuses the composer once: a container rebuilt on a
        // new store (Try Again) opens without the keyboard.
        container.focusesComposerOnAppear = focusesComposer && !link.focusedComposer
        link.focusedComposer = true
        container.openInfo = openInfo
        container.root = root
        container.screenLink = link
        link.container = container
        conversation.connectionStatusHidden = root != nil && link.toastShows
        configure(conversation)
        #if DEBUG
        ChiefDemoHook.shared.controller = conversation
        #endif
        return container
    }

    func updateUIViewController(_ container: ChiefConversationContainer, context: Context) {
        container.openInfo = openInfo
        container.root = root
        container.screenLink = link
        link.container = container
        configure(container.conversation)
    }

    private func configure(_ conversation: ConversationViewController) {
        conversation.onBack = back
        // A file link in a Chief message opens the file preview (read from
        // Chief's Mac), a cmux link what it names; web links open in Safari as before.
        conversation.onOpenLink = { [weak session, weak conversation] url in
            if CmuxLinkOpener.shared.open(url) { return true }
            guard let link = FileLink(url: url), let session, let conversation else { return false }
            // Something is already up (Quick Look, a sheet): the tap does nothing.
            guard conversation.presentedViewController == nil else { return true }
            let source = session.fileSource ?? UnavailableArtifactSource()
            FilePreviewRequest(reference: link.reference, source: source, line: link.line).present(from: conversation)
            return true
        }
        // Select mode's Forward opens New Message with the draft, as in the lab.
        // A conversation of the Mac's Home list has no composer: no Forward
        // button there (it did nothing when tapped).
        conversation.onForward = compose.map { compose in { draft in compose.present(forwarding: draft) } }
        // Reply with Selection (the Mac's `home.replyToSelection`): the reply to that
        // message opens with the selected words quoted, then whatever was typed.
        conversation.onReplyWithSelection = { [weak conversation] reply in
            guard let conversation else { return }
            ChiefPageMenu.replyWithSelection(reply, in: conversation)
        }
    }
}

/// Holds the conversation as a child, as the package's lab host does with
/// its navigation controller (bar hidden; the package draws the header,
/// backdrop and composer and owns safe areas and the keyboard), and keeps the
/// left-edge swipe back that SwiftUI turns off while the bar is hidden. The
/// transcript's pans wait for that swipe, so a drag from the edge pops
/// instead of replying to the bubble under it or opening the send times.
public final class ChiefConversationContainer: UIViewController, UIGestureRecognizerDelegate {
    let conversation: ConversationViewController
    let session: ChiefSession
    /// Sends ask ``ChiefAIConsent`` first until the person agrees (a conversation with Chief).
    var asksAIConsent = false
    /// The Chief tab's root (``ChiefRootChrome``): its items lead the "…" menu.
    var root: ChiefRootChrome?
    /// Where the root's top toast goes (``ChiefScreenLink/toastTop``).
    weak var screenLink: ChiefScreenLink?
    private var popRecognizers: [UIGestureRecognizer] = []
    private var previousPopDelegates: [ObjectIdentifier: WeakDelegate] = [:]
    private struct WeakDelegate { weak var value: (any UIGestureRecognizerDelegate)? }

    init(conversation: ConversationViewController, session: ChiefSession) {
        self.conversation = conversation
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func viewDidLoad() {
        #if DEBUG
        let benchOpenStart = ConversationBenchSections.begin()
        defer { ConversationBenchSections.end("open chief viewDidLoad", since: benchOpenStart) }
        #endif
        super.viewDidLoad()
        addChild(conversation)
        conversation.view.frame = view.bounds
        conversation.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(conversation.view)
        conversation.didMove(toParent: self)
        takeOverHeader()
        installQuestionBar()
        // The header redraws only when the title changes; a new avatar from
        // the Mac (chief-profile-changed) redraws it in place.
        headerAvatar = chiefInitials
        conversation.store.addObserver { [weak self] _ in
            guard let self, self.isViewLoaded else { return }
            self.updateAvailability()
            // A send clears the field from code, which posts no text change.
            if !self.slashSuggestions.isHidden { self.updateSlashSuggestions() }
            // The conversation becomes known on connect (or the store moves to another
            // Chief): that chat's own colours apply then.
            if self.chatColorsKey != self.appliedChatColorsKey { self.applyChatColors() }
            guard self.chiefInitials != self.headerAvatar else { return }
            self.headerAvatar = self.chiefInitials
            if self.view.window != nil { self.conversation.setBackUnreadCount(self.backUnreadCount) }
        }
        installSendGate()
        observeSceneActivation()
        observeAvailability()
        installPageMenu()
        installSlashSuggestions()
    }

    // MARK: Chief unavailable (full verify D2, D3)

    /// The package's send action, kept while the gate holds the button.
    private var packageSendActions: [UIAction] = []
    private weak var sendButton: UIButton?

    /// Before Chief ever connected, the package's send clears the composer
    /// and then drops the message (its store has no sender yet). The send
    /// button goes through this gate: once Chief takes sends it runs the
    /// package's own action; until then the text stays in the composer and
    /// the screen says why, with Try Again.
    private func installSendGate() {
        // App Review 5.1.2(i): nothing goes to the AI providers before the person agrees.
        // The conversation asks this before every send path (Send, Return, the effect
        // picker, voice, polls, Send Now); Not Now keeps the draft and sends nothing.
        // The question names the services of the engine Chief runs on (the Mac's engine
        // report); it is asked once per installation of the app (``ChiefAIConsent``).
        // This Chief's outbox has no room for one more (``ChiefSendOutbox/refusal(messages:mediaBytes:)``):
        // the message stays in the field and the screen says why.
        conversation.onSendRefused = { [weak self] refusal in self?.holdRefusedMessage(refusal) }
        conversation.sendGate = { [weak self] retry in
            // The App Review demo Mac's Chief answers in the phone and shares nothing with any AI: no ask.
            guard let self, self.asksAIConsent, !(self.session.backend is ReviewDemoChiefBackend),
                  !ChiefAIConsent.isGranted else { return true }
            if self.presentedViewController == nil {
                // Agreeing sends it, unless Chief can't take sends yet: then the draft stays.
                self.present(ChiefAIConsent.alert(for: self.session.aiProviders) { [weak self] in
                    guard let self else { return }
                    if self.session.acceptsSendsNow { retry() } else { self.holdUnsentMessage() }
                }, animated: true)
            }
            return false
        }
        guard let button = conversation.view.firstSubview(where: { $0.accessibilityIdentifier == "conversation.composer.send" }) as? UIButton
        else { return }
        var actions: [UIAction] = []
        button.enumerateEventHandlers { action, _, event, _ in
            if event == .touchUpInside, let action { actions.append(action) }
        }
        guard !actions.isEmpty else { return }
        sendButton = button
        packageSendActions = actions
        for action in actions { button.removeAction(action, for: .touchUpInside) }
        button.addAction(UIAction { [weak self] _ in self?.sendTapped() }, for: .touchUpInside)
        updateAvailability()
    }

    private func sendTapped() {
        guard let button = sendButton else { return }
        if session.acceptsSendsNow {
            for action in packageSendActions { button.sendAction(action) }
            return
        }
        holdUnsentMessage()
    }

    /// The composer's `/` list (ChiefSlashSuggestionsView.swift).
    let slashSuggestions = ChiefSlashSuggestionsView()

    var composerTextView: UITextView? {
        conversation.view.firstSubview { $0.accessibilityIdentifier == "conversation.composer.text" } as? UITextView
    }

    /// The message stays in the composer; the alert says why and offers to
    /// try Chief again.
    private func holdUnsentMessage() {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: String(localized: "mobile.chief.notSent", defaultValue: "Not sent", bundle: .module),
            message: String(localized: "mobile.chief.draftKept", defaultValue: "Your draft is saved here.", bundle: .module),
            preferredStyle: .alert)
        if session.canRetryConnecting {
            alert.addAction(UIAlertAction(title: String(localized: "Try Again"), style: .default) { [weak self] _ in
                self?.session.retryConnecting()
            })
        }
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .cancel))
        present(alert, animated: true)
    }

    /// A message the outbox has no room for: it is still in the field; this says why.
    private func holdRefusedMessage(_ refusal: ConversationSendRefusal) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: String(localized: "mobile.chief.notSent", defaultValue: "Not sent", bundle: .module),
            message: Self.refusalText(refusal), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .cancel))
        present(alert, animated: true)
    }

    /// Why a message was not taken, in the person's words.
    static func refusalText(_ refusal: ConversationSendRefusal) -> String {
        switch refusal {
        case .tooManyWaiting:
            String(localized: "mobile.chief.unsent.tooManyWaiting",
                   defaultValue: "Too many messages are waiting. Send this after some go out.", bundle: .module)
        case .mediaRoomUsed:
            String(localized: "mobile.chief.unsent.mediaRoomUsed",
                   defaultValue: "Photos and files waiting to send have used the space kept for them. This one stays here until some go out, or delete some.", bundle: .module)
        case .attachmentsTooLarge:
            String(localized: "mobile.chief.unsent.attachmentsTooLarge",
                   defaultValue: "These attachments are too large to send together. Send fewer at once.", bundle: .module)
        }
    }

    /// Follows the session for the gate and the spinner.
    private func observeAvailability() {
        withObservationTracking {
            _ = session.barItem
            _ = session.isConnected
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.updateAvailability()
                self?.observeAvailability()
            }
        }
    }

    /// The package's first-load spinner never ends while Chief is unavailable:
    /// hidden while the bar says why. The effect long-press on Send would
    /// also clear and drop: off until Chief takes sends.
    private func updateAvailability() {
        let unavailable: Bool
        if case .unavailable? = session.barItem { unavailable = true } else { unavailable = false }
        let sends = session.acceptsSendsNow
        // Found once (the store changes on every keystroke and stream chunk); looked for at
        // once when what they show changes.
        let gate = [unavailable, sends]
        findGatedViews(now: gate != gatedViews.applied)
        gatedViews.applied = gate
        gatedViews.spinner?.alpha = unavailable ? 0 : 1
        // Voice messages, photos, polls and Send Later clear and drop the same way before
        // Chief connects: off until it takes sends (the text field and its gated Send stay).
        gatedViews.record?.isEnabled = sends
        gatedViews.plus?.isEnabled = sends
        for recognizer in sendButton?.gestureRecognizers ?? [] where recognizer is UILongPressGestureRecognizer {
            recognizer.isEnabled = sends
        }
    }

    /// With the Mac offline (the Mac Chief on its cloud copy), the bar's Ask
    /// Cloud Chief hands the composer's text, or my newest message, to the
    /// Cloud Chief with the recent messages as context (``ChiefSources/askCloudChief(_:)``).
    private func askCloudChief() {
        let typed = composerTextView?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let mine = session.store.newestLoaded.last { $0.senderID == session.identity.meID }?.text ?? ""
        let request = typed.isEmpty ? mine : typed
        guard !request.isEmpty else { return }
        Task { await ChiefSources.shared.askCloudChief(request) }
        if !typed.isEmpty, let field = composerTextView {
            field.text = ""
            field.delegate?.textViewDidChange?(field)
        }
        let alert = UIAlertController(
            title: String(localized: "Sent to Cloud Chief"),
            message: String(localized: "mobile.chief.continueInCloud", defaultValue: "Continue in the Cloud Chief chat.", bundle: .module),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .cancel))
        present(alert, animated: true)
    }

    private struct GatedViews {
        weak var spinner: UIView?
        weak var record: UIControl?
        weak var plus: UIControl?
        /// When the conversation's views were last searched for the ones still missing.
        var searchedAt: CFTimeInterval?
        /// The availability last applied to them (unavailable, takes sends).
        var applied: [Bool] = []
    }

    private var gatedViews = GatedViews()

    /// One walk of the conversation's views for the gated ones still missing, at most once a
    /// second. Until every one was found, each store change walked the whole tree again, every
    /// cell on screen included, once per missing view: a tenth of the main thread's time in a
    /// burst of messages (the Chief bench's samples), for a view this composer does not have.
    private func findGatedViews(now isDue: Bool) {
        if gatedViews.spinner != nil, gatedViews.record != nil, gatedViews.plus != nil { return }
        // Before the screen shows, its views are still being made: every change looks.
        let now = CACurrentMediaTime()
        if !isDue, let searched = gatedViews.searchedAt, now - searched < 1 { return }
        gatedViews.searchedAt = viewIfLoaded?.window == nil ? nil : now
        var spinner = gatedViews.spinner, record = gatedViews.record, plus = gatedViews.plus
        _ = conversation.view.firstSubview { view in
            switch view.accessibilityIdentifier {
            case "conversation.initialLoading": spinner = spinner ?? view
            case "conversation.composer.record": record = record ?? view as? UIControl
            case "conversation.composer.plus": plus = plus ?? view as? UIControl
            default: break
            }
            return spinner != nil && record != nil && plus != nil
        }
        gatedViews.spinner = spinner
        gatedViews.record = record
        gatedViews.plus = plus
    }

    // MARK: Chief's questions

    /// The bar under the header: the Mac away (``ChiefQuestionBar``). A failed turn offers Try Again under its reply in the transcript.
    lazy var questionBar: UIHostingController<ChiefQuestionBar> = {
        var bar = ChiefQuestionBar(session: session)
        bar.resized = { [weak self] in self?.view.setNeedsLayout() }
        bar.askCloudChief = { [weak self] in self?.askCloudChief() }
        bar.fading = { [weak self] out, duration in
            guard let self else { return }
            Self.fadeBand(self.topBand, out: out, duration: duration, reduceMotion: UIAccessibility.isReduceMotionEnabled)
        }
        let host = UIHostingController(rootView: bar)
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        // The bar is placed under the header, never under a bar, and its height is its content's
        // alone. A host that counts safe area measured the status bar and the navigation bar over
        // it (116 pt on an iPhone 17 Pro) while it showed nothing, the first time the screen laid
        // out with the host still at the top: an empty strip that tall under the header took
        // every touch that began in it, and the transcript kept its room (2026-12-12).
        host.safeAreaRegions = []
        return host
    }()

    /// One solid band behind the bar, from the header's bottom edge to just
    /// below the bar (R3-1): no scrolled-out bubble shows around the bar, so
    /// the bar reads as part of the top bar. The header keeps its own wash.
    private let topBand: UIView = {
        let band = UIView()
        band.backgroundColor = .systemBackground
        band.isUserInteractionEnabled = false
        band.alpha = 0
        return band
    }()

    /// Fades the band behind the question bar with it; at once under Reduce Motion or with no
    /// duration, so the system setting holds even when the bar's own reading of it lags.
    static func fadeBand(_ band: UIView, out: Bool, duration: Double, reduceMotion: Bool) {
        let alpha: CGFloat = out ? 0 : 1
        guard duration > 0, !reduceMotion else {
            band.layer.removeAllAnimations()
            band.alpha = alpha
            return
        }
        UIView.animate(withDuration: duration) { band.alpha = alpha }
    }

    /// Marks the header (and the bar under it) for the app's top toast (``TopBannerMarkView``): the
    /// header's name hangs below the navigation bar, so a toast placed under the bar alone would
    /// cover it. The shell's toast (a failed turn's, a workspace's) starts under the name instead,
    /// where the root's own toast sits (``placeRootToast()``).
    let toastMark = TopBannerMarkView()

    private func installQuestionBar() {
        view.addSubview(toastMark)
        view.addSubview(topBand)
        addChild(questionBar)
        view.addSubview(questionBar.view)
        questionBar.didMove(toParent: self)
    }

    /// The bar sits under the header, as Messages pins a business chat's
    /// request under its name (U8), and takes its own room there: the
    /// transcript starts the bar's height + 8 pt lower
    /// (``ConversationViewController/headerAccessoryRoom``), so nothing in
    /// the conversation is ever under it (R2-1). The header never moves:
    /// the back button stays in the top-left corner whether or not Chief is
    /// asking or messages wait to send (CMUX-25: the bar used to sit above
    /// the header and push the back button about 70 pt down).
    private func layoutQuestionBar() {
        guard questionBar.parent === self else { return }
        conversation.view.layoutIfNeeded()
        let size = questionBar.sizeThatFits(in: CGSize(width: view.bounds.width, height: .greatestFiniteMagnitude))
        let height = size.height < 1 ? 0 : size.height
        let top = conversation.view.convert(CGPoint(x: 0, y: conversation.headerMaxY), to: view).y + 4
        questionBar.view.frame = CGRect(x: 0, y: top, width: view.bounds.width, height: height)
        if height > 0 { topBand.frame = CGRect(x: 0, y: top - 4, width: view.bounds.width, height: height + 8) }
        let room: CGFloat = height > 0 ? height + 8 : 0
        guard conversation.headerAccessoryRoom != room else { return }
        let apply = { [conversation] in
            conversation.headerAccessoryRoom = room
            conversation.view.layoutIfNeeded()
        }
        if view.window != nil, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0, options: [.allowUserInteraction], animations: apply)
        } else {
            apply()
        }
    }

    /// Where the bar's header target goes (``ChiefHeaderInfoTarget``): the leading header's avatar and
    /// name in the window's space, or nil for the centred header.
    private func placeHeaderInfoTarget() {
        guard let screenLink else { return }
        let frame = conversation.headerLeadingInfoFrame.map { conversation.view.convert($0, to: nil) }
        if screenLink.headerInfoFrame != frame { screenLink.headerInfoFrame = frame }
    }

    /// The root's top toast sits 4 pt under the header, or under Chief's bar while one shows
    /// (``ChiefScreenLink/toastTop``), so it covers neither.
    private func placeRootToast() {
        guard root != nil, let screenLink else { return }
        let bar = slashCeilingBelowQuestionBar
        let top = (bar > 0 ? bar : conversation.view.convert(CGPoint(x: 0, y: conversation.headerMaxY), to: view).y) + 4
        if abs(screenLink.toastTop - top) > 0.5 { screenLink.toastTop = top }
    }

    /// The toast mark from the top of the screen down to the header's bottom, or the bar's under it.
    private func layoutToastMark() {
        let bar = slashCeilingBelowQuestionBar
        let bottom = bar > 0 ? bar : conversation.view.convert(CGPoint(x: 0, y: conversation.headerMaxY), to: view).y
        toastMark.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: max(0, bottom))
    }

    /// The bottom of Chief's question bar while it shows, else 0: the `/` list stays below it.
    var slashCeilingBelowQuestionBar: CGFloat {
        let bar = questionBar.view.frame
        return bar.height > 0 && !questionBar.view.isHidden ? bar.maxY : 0
    }

    private var headerAvatar: String?
    /// The chat whose colours the conversation draws (``applyChatColors()``).
    var appliedChatColorsKey: String?
    private var chiefInitials: String? {
        conversation.store.info?.participants.first { $0.id == session.identity.chiefID }?.initials
    }

    // MARK: Chief settings in place of contact details

    /// Public package actions preserve the close behavior in reply/edit/select
    /// modes and work for touch, VoiceOver and keyboard activation alike.
    private(set) var headerTakenOver = false

    private func takeOverHeader() {
        conversation.onHeaderInfo = { [weak self] in self?.presentSettings() }
        // The page menu (``ChiefPageMenu``) replaces this tap; kept for a package without menus.
        conversation.onHeaderAction = { [weak self] anchor in self?.presentInvite(anchor: anchor) }
        headerTakenOver = true
    }

    /// Pushes Chief's info on the navigation stack (``ChiefConversationScreen``).
    var openInfo: (() -> Void)?

    public func presentSettings() {
        guard presentedViewController == nil, conversation.presentedViewController == nil else { return }
        view.endEditing(true)
        openInfo?()
    }

    /// Invite to cmux: the share sheet over the conversation, anchored to the
    /// trailing button (a popover on iPad).
    public func presentInvite(anchor: UIView? = nil) {
        guard presentedViewController == nil, conversation.presentedViewController == nil else { return }
        view.endEditing(true)
        let sheet = ChiefInvite.shareSheet()
        if let popover = sheet.popoverPresentationController {
            if let anchor {
                popover.sourceView = anchor
                popover.sourceRect = anchor.bounds
            } else {
                popover.sourceView = view
                popover.sourceRect = CGRect(x: view.bounds.maxX - 44, y: view.safeAreaInsets.top, width: 1, height: 1)
            }
        }
        present(sheet, animated: true)
    }

    /// The back button's count of other unread conversations, the way the
    /// package's lab host feeds it (`ConversationUnreadBadge`). Setting it
    /// also configures the header from the store; the shared Chief store is
    /// usually connected before this screen exists, so no later store change
    /// would configure it once the header is in a window.
    var backUnreadCount = 0 {
        didSet { if isViewLoaded, view.window != nil { conversation.setBackUnreadCount(backUnreadCount) } }
    }

    public override func viewIsAppearing(_ animated: Bool) {
        #if DEBUG
        let benchOpenStart = ConversationBenchSections.begin()
        defer { ConversationBenchSections.end("open chief viewIsAppearing", since: benchOpenStart) }
        #endif
        super.viewIsAppearing(animated)
        conversation.setBackUnreadCount(backUnreadCount)
        // The person's text size is final once the screen is in the window.
        applyTextZoom()
    }

    /// SwiftUI turns the edge pop off again whenever it updates the hidden
    /// bar (appear and layout), as the workspace screen found
    /// (verify/navigation.md), so it is re-enabled on every layout.
    /// Covered by a pushed page (Chief's info): its view stays in the window
    /// through the push, and the back swipes belong to the page on top.
    private var isCovered = false
    #if DEBUG
    private var barTraceLink: CADisplayLink?
    private var barTraceFrames: [String] = []
    private var barTraceCount = 0
    #endif

    public override func viewWillAppear(_ animated: Bool) {
        #if DEBUG
        let benchOpenStart = ConversationBenchSections.begin()
        defer { ConversationBenchSections.end("open chief viewWillAppear", since: benchOpenStart) }
        #endif
        super.viewWillAppear(animated)
        #if DEBUG
        if let navigation = navigationController, navigation.transitionCoordinator != nil {
            ChiefBarTrace.watch(navigation, "willAppear root=\(root != nil)")
        }
        #endif
        isCovered = false
        restoreCarriedComposer()
        session.unsentTextSink = self
        #if DEBUG
        if Self.probesTabBar, root != nil { traceBarOnAppear() }
        #endif
    }

    #if DEBUG
    /// UI tests only (`-cmux-mobile-tabbar-probe`): where the bar's "…" and the header's name are on
    /// each frame for half a second after the root appears (a tab switch to Chief, the launch), with
    /// the bar's frame and the stack's top safe area, in `chief.root.barTrace`. On the base the
    /// bar's items came in a bar's height low and rose into place (Aziz, 2026-12-10).
    private func traceBarOnAppear() {
        barTraceLink?.invalidate()
        barTraceFrames = []
        let link = CADisplayLink(target: BarTraceTarget(self), selector: #selector(BarTraceTarget.tick))
        link.add(to: .main, forMode: .common)
        barTraceLink = link
    }

    fileprivate func sampleBar() {
        guard let window = view.window else {
            // Not in the window yet (the frame before a tab's view is put back): a dash.
            barTraceFrames.append("-")
            if barTraceFrames.count >= 40 { finishBarTrace() }
            return
        }
        let bar = navigationController?.navigationBar
        let more = bar.flatMap { Self.firstSubview(of: $0) { $0 is ChiefBarTrailing.Host } }
        // On screen (presentation layers: an animation's frame now), and the model's "…" for contrast.
        let windowLayer = window.layer.presentation() ?? window.layer
        func shown(_ view: UIView?) -> Int {
            guard let view else { return -1 }
            let layer = view.layer.presentation() ?? view.layer
            return Int(layer.convert(layer.bounds, to: windowLayer).minY.rounded())
        }
        let modelMore = more.map { Int($0.convert($0.bounds, to: nil).minY.rounded()) } ?? -1
        let name = Int(conversation.view.convert(CGPoint(x: 0, y: conversation.headerMaxY), to: nil).y.rounded())
        let navTop = Int(navigationController?.view.safeAreaInsets.top ?? -1)
        let hidden = bar?.isHidden == true || navigationController?.isNavigationBarHidden == true ? "h" : ""
        barTraceFrames.append("\(shown(more))/\(shown(bar))/\(modelMore)/\(name)/\(navTop)\(hidden)")
        if barTraceFrames.count >= 40 { finishBarTrace() }
    }

    private func finishBarTrace() {
        barTraceLink?.invalidate()
        barTraceLink = nil
        barTraceCount += 1
        barTraceProbe.accessibilityValue = "#\(barTraceCount) " + barTraceFrames.joined(separator: " ")
    }

    private static func firstSubview(of view: UIView, where match: (UIView) -> Bool) -> UIView? {
        for sub in view.subviews {
            if match(sub) { return sub }
            if let found = firstSubview(of: sub, where: match) { return found }
        }
        return nil
    }

    /// "moreY/barY/modelMoreY/headerBottom/stackSafeTop[h]" per frame (window points; the first two
    /// as drawn), h when the bar is hidden.
    private lazy var barTraceProbe: UIView = {
        let probe = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        probe.isUserInteractionEnabled = false
        probe.isAccessibilityElement = true
        probe.accessibilityIdentifier = "chief.root.barTrace"
        probe.accessibilityLabel = "Bar trace"
        view.addSubview(probe)
        return probe
    }()
    #endif

    // MARK: Composer across screens and app switches

    /// This screen was replaced in place; its composer went to the new one.
    private var handedOffComposer = false
    /// The carried field had the keyboard: focus it once on screen.
    private var focusesCarriedComposer = false
    /// The field had the keyboard when the scene left the foreground.
    private var composerFocusedWhenSceneLeft = false

    /// Gives the unsent text and focus to the screen replacing this one.
    func handOffComposer() {
        guard !handedOffComposer, isViewLoaded else { return }
        handedOffComposer = true
        // Its field is handed off: unsent text waits for the screen replacing it.
        if session.unsentTextSink === self { session.unsentTextSink = nil }
        let focused = composerTextView?.isFirstResponder == true || composerFocusedWhenSceneLeft
        session.carryComposerText(composerTextView?.text ?? "", focused: focused)
    }

    /// The text written on the screen this one replaces (or the last visit's),
    /// in the field before the screen shows, so a reopened Chief opens with it
    /// instead of filling it in after the push settles.
    private func restoreCarriedComposer() {
        if let carried = session.takeCarriedComposer() {
            if let text = carried.text, let field = composerTextView, field.text.isEmpty {
                field.text = text
                field.delegate?.textViewDidChange?(field)
            }
            if carried.focused { focusesCarriedComposer = true }
        }
        // After it, a message Chief could not send while no Chief screen was open (no outbox).
        if let unsent = session.takeUnsentText() { showUnsent(unsent) }
    }

    /// Back in the foreground the field gets its keyboard again if it had it
    /// when the app left, whatever hid it meanwhile. Selector observers end
    /// with the screen.
    private func observeSceneActivation() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(sceneWillDeactivate(_:)), name: UIScene.willDeactivateNotification, object: nil)
        center.addObserver(self, selector: #selector(sceneDidActivate(_:)), name: UIScene.didActivateNotification, object: nil)
    }

    @objc private func sceneWillDeactivate(_ note: Notification) {
        guard let scene = note.object as? UIScene, scene === view.window?.windowScene else { return }
        composerFocusedWhenSceneLeft = composerTextView?.isFirstResponder == true
    }

    @objc private func sceneDidActivate(_ note: Notification) {
        guard let scene = note.object as? UIScene, scene === view.window?.windowScene else { return }
        let refocus = composerFocusedWhenSceneLeft
        composerFocusedWhenSceneLeft = false
        guard refocus, canFocusComposer, composerTextView?.isFirstResponder == false else { return }
        focusComposer()
    }

    /// On screen, in front, with nothing presented over it (here or by an
    /// ancestor, such as a sheet from Home).
    var canFocusComposer: Bool {
        guard let window = view.window, !isCovered, !handedOffComposer,
              presentedViewController == nil, conversation.presentedViewController == nil else { return false }
        var top = window.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        guard let top else { return false }
        return top === self || view.isDescendant(of: top.view)
    }

    public override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        clearTabBar()
        liftOverBar()
    }

    /// The navigation bar shows over the header's top row (``ConversationHeaderPresentation/systemBar``):
    /// the header rises by the bar's height (``ConversationViewController/headerLift``), so the
    /// avatar and name sit on the bar's row, between its Teams (or Back) and "…", as they sat
    /// between the header's own circles.
    private func liftOverBar() {
        guard conversation.isViewLoaded, let window = view.window else { return }
        // The iPad's floating tab bar can sit between the status bar and this navigation bar.
        // Convert into the conversation's coordinates, including during a resize or a push.
        let bar = navigationController?.navigationBar
        let navigationTop = traitCollection.userInterfaceIdiom == .pad
            ? bar.flatMap { $0.window === window && !$0.isHidden ? $0.convert($0.bounds, to: view).minY : nil }
            : nil
        conversation.headerLift = Self.barLift(shownTop: view.safeAreaInsets.top, windowTop: window.safeAreaInsets.top,
                                              navigationTop: navigationTop)
    }

    static func barLift(shownTop: CGFloat, windowTop: CGFloat, navigationTop: CGFloat? = nil) -> CGFloat {
        max(0, shownTop - max(windowTop, navigationTop ?? windowTop))
    }

    public override func viewDidLayoutSubviews() {
        #if DEBUG
        let benchOpenStart = ConversationBenchSections.begin()
        defer { ConversationBenchSections.end("chief viewDidLayoutSubviews", since: benchOpenStart) }
        #endif
        super.viewDidLayoutSubviews()
        clearTabBar()
        liftOverBar()
        if view.window != nil, !isCovered { enableEdgePop() }
        layoutQuestionBar()
        placeRootToast()
        layoutToastMark()
        placeHeaderInfoTarget()
        // The keyboard moved the field: the list follows it.
        if !slashSuggestions.isHidden { updateSlashSuggestions() }
    }

    /// The message field's bottom edge over the tab bar's top on the tab's root.
    static let tabBarGap: CGFloat = 8

    /// The Chief tab's root sits over the floating tab bar. Its bottom safe area ends at the bar's
    /// top, and the message field rests below that edge, as Messages' rests in the home
    /// indicator's area (``ConversationViewController/restingFieldDrop``): the field sat on the
    /// bar's glass, partly under it. That drop, any of the bar the safe area misses, and a gap
    /// (``tabBarGap``) go into the conversation's bottom safe area, so the field rests above the
    /// bar and the transcript still scrolls under it. The
    /// conversation's own (`additionalSafeAreaInsets` of the child): SwiftUI owns the safe area
    /// of the view it hosts. The keyboard is unchanged: it covers the bar, and the message box
    /// rides its top. A pushed Chief (no tab bar) gets nothing, and so does a bar that is not
    /// along the bottom edge (iPhone Duo's side bar, ``liesAlongBottom(_:viewHeight:)``).
    private func clearTabBar() {
        guard root != nil, conversation.isViewLoaded else { return }
        let content = conversation.view!
        var inset: CGFloat = 0
        var barFrame: CGRect?
        let base = content.safeAreaInsets.bottom - conversation.additionalSafeAreaInsets.bottom
        if let bar = shownTabBar {
            let frame = bar.convert(bar.bounds, to: content)
            barFrame = frame
            inset = Self.tabBarInset(viewHeight: content.bounds.height, barFrame: frame, safeBottom: base)
        }
        if abs(conversation.additionalSafeAreaInsets.bottom - inset) > 0.5 { conversation.additionalSafeAreaInsets.bottom = inset }
        #if DEBUG
        guard Self.probesTabBar else { return }
        let safe = content.safeAreaInsets
        tabBarClearanceProbe.accessibilityValue = "inset=\(Int(inset)) barTop=\(barFrame.map { "\(Int($0.minY))" } ?? "-") "
            + "safeBottom=\(Int(base)) height=\(Int(content.bounds.height)) width=\(Int(content.bounds.width)) "
            + "bar=\(barFrame.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" } ?? "-") "
            + "safe=\(Int(safe.top)),\(Int(safe.left)),\(Int(safe.bottom)),\(Int(safe.right)) "
            + "top=\(Int(view.window?.safeAreaInsets.top ?? -1)),\(Int(view.safeAreaInsets.top)),\(Int(conversation.headerLift))"
        #endif
    }

    /// The tab bar on screen under the root: its tab bar controller's (an ancestor's, else the
    /// window's), while it shows.
    private var shownTabBar: UITabBar? {
        var tabs = tabBarController
        if tabs == nil, let rootController = view.window?.rootViewController {
            var queue = [rootController]
            while tabs == nil, !queue.isEmpty {
                let next = queue.removeFirst()
                tabs = next as? UITabBarController
                queue += next.children
            }
        }
        guard let tabs, !tabs.isTabBarHidden else { return nil }
        let bar = tabs.tabBar
        guard bar.window != nil, !bar.isHidden, bar.alpha > 0.01 else { return nil }
        return bar
    }

    #if DEBUG
    /// UI tests only (`-cmux-mobile-tabbar-probe`, as the shell's tab bar probe).
    private static let probesTabBar = CommandLine.arguments.contains("-cmux-mobile-tabbar-probe")

    /// What ``clearTabBar()`` measured, for a UI test's message (`chief.root.tabBarClearance`).
    private lazy var tabBarClearanceProbe: UIView = {
        let probe = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        probe.isUserInteractionEnabled = false
        probe.isAccessibilityElement = true
        probe.accessibilityIdentifier = "chief.root.tabBarClearance"
        probe.accessibilityLabel = "Tab bar clearance"
        view.addSubview(probe)
        return probe
    }()
    #endif

    /// The extra bottom safe area that puts the message field ``tabBarGap`` above a tab bar at
    /// `barFrame` (in a view `viewHeight` tall whose own bottom safe area is `safeBottom`; the
    /// field rests `fieldDrop` below that safe area's edge). Nothing for a bar that does not lie
    /// along the bottom edge (``liesAlongBottom(_:viewHeight:)``): nothing under the field to clear.
    static func tabBarInset(viewHeight: CGFloat, barFrame: CGRect, safeBottom: CGFloat,
                            fieldDrop: CGFloat = ConversationViewController.restingFieldDrop) -> CGFloat {
        guard liesAlongBottom(barFrame, viewHeight: viewHeight) else { return 0 }
        return max(0, (viewHeight - barFrame.minY) - safeBottom + fieldDrop + tabBarGap)
    }

    /// Whether a tab bar at `frame` lies along the bottom edge of a view `viewHeight` tall: wider
    /// than tall, its top above that edge and its bottom on it (or past it, while it slides off).
    /// Every iPhone's bar does. iPhone Duo's side bar (taller than wide, from the window's top)
    /// and a bar across the top of a wide display do not; measured from their top, the window's
    /// whole height went into the bottom safe area and the field sat above the window.
    static func liesAlongBottom(_ frame: CGRect, viewHeight: CGFloat) -> Bool {
        frame.width > frame.height && frame.minY < viewHeight && frame.maxY >= viewHeight - 1
    }

    /// The back swipe from the left edge, as in Messages. On iOS 26 and later
    /// UIKit drives that swipe with the content pop recognizer, which also
    /// takes a rightward drag anywhere; Chief limits it to the edge strip,
    /// because a rightward drag on a bubble replies to it and a leftward
    /// drag on the transcript reveals send times.
    private func enableEdgePop() {
        guard let navigation = navigationController else { return }
        var recognizers: [UIGestureRecognizer] = []
        if let pop = navigation.interactivePopGestureRecognizer { recognizers.append(pop) }
        if #available(iOS 26.0, *), let content = navigation.interactiveContentPopGestureRecognizer { recognizers.append(content) }
        for recognizer in recognizers {
            if recognizer.delegate !== self {
                // A Chief screen rebuilt on a new store (Try Again) takes over from the old one:
                // keep the navigation's own delegate, never the outgoing Chief screen.
                if let outgoing = recognizer.delegate as? ChiefConversationContainer {
                    previousPopDelegates[ObjectIdentifier(recognizer)] = outgoing.previousPopDelegates[ObjectIdentifier(recognizer)]
                } else {
                    previousPopDelegates[ObjectIdentifier(recognizer)] = WeakDelegate(value: recognizer.delegate)
                }
            }
            recognizer.isEnabled = true
            recognizer.delegate = self
        }
        guard popRecognizers.map(ObjectIdentifier.init) != recognizers.map(ObjectIdentifier.init) else { return }
        popRecognizers = recognizers
        // Every pan of the transcript waits for the back swipe to fail: the
        // reply swipe, the composer swipe, and the transcript's scroll pan,
        // which also tracks sideways drags (the send-time drawer) and would
        // otherwise take an edge swipe before the pop could begin. The pops
        // fail as soon as a drag starts outside the edge strip.
        for recognizer in conversation.view.allGestureRecognizersInSubtree()
        where recognizer is UIPanGestureRecognizer && !recognizers.contains(recognizer) {
            for pop in recognizers { recognizer.require(toFail: pop) }
        }
    }

    /// The strip along the left edge where a back swipe may start.
    static let backSwipeEdgeWidth: CGFloat = 16
    /// How far the finger has moved when the content pop asks to begin.
    static let contentPopSlop: CGFloat = 30

    /// Home's compose pushed this screen: focus the composer once the push
    /// has settled, in the same turn as `viewDidAppear` (no delay).
    var focusesComposerOnAppear = false

    /// The package's composer field, found by its accessibility marker
    /// (CmuxConversation has no public focus call). A later package that
    /// renames it opens without the keyboard, never wrongly.
    func focusComposer() {
        let field = conversation.view.firstSubview { $0.accessibilityIdentifier == "conversation.composer.text" }
        field?.becomeFirstResponder()
    }

    /// The Chief screen on screen now: a rebuilt one may appear before the old one disappears.
    private static weak var shown: ChiefConversationContainer?

    /// The conversation the Chief screen on screen shows (``ChiefSession/conversationOnScreen``).
    static var shownConversation: String? {
        guard let shown, shown.session.isVisible else { return nil }
        return shown.session.conversationID
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        clearTabBar()
        enableEdgePop()
        Self.shown = self
        session.isVisible = true
        session.markSeen()
        if focusesComposerOnAppear || focusesCarriedComposer {
            focusesComposerOnAppear = false
            focusesCarriedComposer = false
            if view.window?.windowScene?.activationState == .foregroundActive {
                if presentedViewController == nil { focusComposer() }
            } else {
                // Rebuilt while the app comes back: focus once the scene is active.
                composerFocusedWhenSceneLeft = true
            }
        }
        #if DEBUG
        ChiefDemoHook.shared.container = self
        #endif
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // A sheet over Chief keeps it on screen; so does the screen that replaced this one.
        // Chief's info pushed over it does not: the transcript is off screen.
        // Another Chief's screen pushed over this one: this Chief is not seen
        // (it no longer marks its messages seen or holds back their alerts).
        if presentedViewController == nil, Self.shown === self || Self.shown == nil || Self.shown?.session !== session {
            session.isVisible = false
        }
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        #if DEBUG
        if let navigation = navigationController { ChiefBarTrace.watch(navigation, "willDisappear root=\(root != nil)") }
        #endif
        isCovered = true
        if session.unsentTextSink === self { session.unsentTextSink = nil }
        // Unsent text goes with the session to the next screen (it reads it
        // before appearing); a screen replaced in place already handed it off.
        if !handedOffComposer { session.carryComposerText(composerTextView?.text ?? "") }
        // Hand the recognizers back to their own delegates for the next screen.
        for recognizer in popRecognizers where recognizer.delegate === self {
            recognizer.delegate = previousPopDelegates[ObjectIdentifier(recognizer)]?.value
        }
        popRecognizers = []
    }

    public func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard popRecognizers.contains(recognizer) else { return true }
        guard let navigation = navigationController, navigation.viewControllers.count > 1 else { return false }
        // UIKit already limits the edge pop to the screen edge.
        if recognizer === navigation.interactivePopGestureRecognizer { return true }
        // On iOS 26 and later the content pop drives the edge swipe too, and
        // it would take a rightward drag anywhere: only from the edge strip
        // here. UIKit asks once the finger has travelled its slop (measured:
        // a drag from x = 1 is asked at x = 31, with no translation yet).
        return recognizer.location(in: view).x <= Self.backSwipeEdgeWidth + Self.contentPopSlop
    }

    public func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }
}

/// The Chief tab's root shares the rightward swipe with the team drawer (``TeamDrawerSwipe``): the
/// transcript's own drags (the reply swipe on a message, an audio message's scrub) go first away
/// from the left edge, and a swipe from the edge or from empty space opens Teams. The transcript's
/// scroll pan, which also reveals the send times on a leftward drag, never holds the drawer back.
/// A pushed conversation shares nothing: its rightward swipe from the edge is the back swipe.
extension ChiefConversationContainer: TeamDrawerSwipeSharing {
    public func takesRightwardDrags(_ recognizer: UIGestureRecognizer) -> Bool {
        guard root != nil, recognizer is UIPanGestureRecognizer, let view = recognizer.view,
              view.isDescendant(of: conversation.view) else { return false }
        return (view as? UIScrollView)?.panGestureRecognizer !== recognizer
    }
}

private extension UIView {
    func allGestureRecognizersInSubtree() -> [UIGestureRecognizer] {
        (gestureRecognizers ?? []) + subviews.flatMap { $0.allGestureRecognizersInSubtree() }
    }

    func subviewsOfType<T: UIView>(_ type: T.Type) -> [T] {
        subviews.flatMap { view -> [T] in
            if let match = view as? T { return [match] }
            return view.subviewsOfType(type)
        }
    }
}

extension UIView {
    /// The first view under this one that matches (CmuxConversation marks its
    /// composer and header controls with accessibility identifiers).
    func firstSubview(where match: (UIView) -> Bool) -> UIView? {
        for view in subviews {
            if match(view) { return view }
            if let found = view.firstSubview(where: match) { return found }
        }
        return nil
    }
}

#if DEBUG
/// DEBUG: lets the demo driver run CmuxConversation's lab verbs (`send`,
/// `doubletap`, `react`, `timestamps`, ...) on the open Chief conversation,
/// the same paths its gestures take, and scroll its transcript.
@MainActor
public final class ChiefDemoHook {
    public static let shared = ChiefDemoHook()
    weak var controller: ConversationViewController?
    weak var container: ChiefConversationContainer?
    /// The open New Message sheet, if any.
    weak var compose: ConversationComposeViewController?

    @discardableResult
    public func lab(_ line: String) -> String {
        controller?.labCommand(line) ?? "error no conversation"
    }

    /// CmuxConversation's photo lab verbs (`drawer`, `send`, `viewer`, `close`).
    @discardableResult
    public func photoLab(_ line: String) -> String {
        controller?.photoLabCommand(line) ?? "error no conversation"
    }

    /// New Message's lab verbs (`to`, `pick`, `body`, `send`, ...).
    @discardableResult
    public func composeLab(_ line: String) -> String {
        compose?.labCommand(line) ?? "error no compose"
    }

    /// Picks a photo as the composer's attachment, as the Photos drawer does.
    public func attachPhoto(_ image: UIImage) {
        guard let controller, let data = image.jpegData(compressionQuality: 0.85) else { return }
        controller.store.send(text: "", images: [(data: data, width: Int(image.size.width * image.scale), height: Int(image.size.height * image.scale), mimeType: "image/jpeg")])
    }

    /// Opens Chief's settings, as the header's avatar does.
    public func openSettings() {
        container?.presentSettings()
    }

    /// Opens the Invite to cmux share sheet, as the page menu's Invite to cmux does.
    public func openInvite() {
        container?.presentInvite()
    }

    /// The header controls Chief took over (avatar, name, trailing).
    public var headerTakenOver: Bool { container?.headerTakenOver ?? false }

    /// Scrolls the transcript to the top (true) or the bottom (false).
    public func scroll(toTop: Bool) {
        guard let view = controller?.view,
              let transcript = view.subviews.compactMap({ $0 as? UICollectionView }).first else { return }
        let bottom = max(-transcript.adjustedContentInset.top,
                         transcript.contentSize.height + transcript.adjustedContentInset.bottom - transcript.bounds.height)
        let y = toTop ? -transcript.adjustedContentInset.top : bottom
        UIView.animate(withDuration: 0.9, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            transcript.contentOffset.y = y
        }
    }
}
#endif
extension ChiefSession {
    /// The conversation a Chief screen shows now, nil when none is on screen:
    /// a notification about it needs no banner.
    public static var conversationOnScreen: String? { ChiefConversationContainer.shownConversation }
}

extension ChiefConversationContainer: ChiefUnsentTextSink {
    /// A message Chief could not send, back in the field (no outbox), after what is typed.
    public func showUnsent(_ text: String) {
        guard let field = composerTextView, !handedOffComposer else {
            session.keepForNextScreen(text)
            return
        }
        field.text = field.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : field.text + "\n" + text
        // The composer follows its field through the delegate (send button, height).
        field.delegate?.textViewDidChange?(field)
    }

    /// Message Chief while this screen is up (the Chief tab's root): the text into the field and the keyboard up.
    public func takeComposer(_ text: String) -> Bool {
        guard canFocusComposer, let field = composerTextView else { return false }
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { showUnsent(text) }
        if !field.isFirstResponder { focusComposer() }
        return true
    }
}

#if DEBUG
/// The bar trace's display link target, weak to its container (a link holds its target).
private final class BarTraceTarget: NSObject {
    weak var container: ChiefConversationContainer?
    init(_ container: ChiefConversationContainer) { self.container = container }
    @MainActor @objc func tick() { container?.sampleBar() }
}
#endif
#endif
