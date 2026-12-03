import CmuxConversationCore
import CmuxConversationUI
import CmuxDesignSystem
import CmuxDomain
import Observation
import SwiftUI
import UIKit

/// Holds the conversation as a child (the library draws the header, the backdrop and the composer,
/// and owns safe areas and the keyboard) and adds what is Chief's own around it: the bar under the
/// header, the streaming reply above the composer, the page menu, and the gate that keeps a
/// message in the field when Chief can't take it.
///
/// It also keeps the left-edge swipe back that SwiftUI turns off while the navigation bar is
/// hidden. The transcript's pans wait for that swipe, so a drag from the edge pops instead of
/// replying to the bubble under it or opening the send times.
final class ChiefConversationContainer: UIViewController, UIGestureRecognizerDelegate {
    let conversation: ConversationViewController
    let model: ChiefConversationModel
    /// Pushes Chief's info on the navigation stack (``ChiefConversationScreen``).
    var openInfo: (() -> Void)?
    /// The info page's Message: focus the composer once the pop has settled.
    var focusesComposerOnAppear = false

    private var popRecognizers: [UIGestureRecognizer] = []
    private var previousPopDelegates: [ObjectIdentifier: WeakDelegate] = [:]
    private struct WeakDelegate { weak var value: (any UIGestureRecognizerDelegate)? }

    init(conversation: ConversationViewController, model: ChiefConversationModel) {
        self.conversation = conversation
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(conversation)
        conversation.view.frame = view.bounds
        conversation.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(conversation.view)
        conversation.didMove(toParent: self)
        conversation.onHeaderInfo = { [weak self] in self?.presentInfo() }
        installStatusBar()
        installLiveBubble()
        installSendGate()
        installPageMenu()
        observeSceneActivation()
        observeAvailability()
    }

    // MARK: Chief's info in place of contact details

    func presentInfo() {
        guard presentedViewController == nil, conversation.presentedViewController == nil else { return }
        view.endEditing(true)
        openInfo?()
    }

    // MARK: A message Chief can't take stays in the field

    /// The library's send action, kept while the gate holds the button.
    private var packageSendActions: [UIAction] = []
    private weak var sendButton: UIButton?

    /// Before Chief ever connected, the library's send clears the composer and then drops the
    /// message (its store has no sender yet). The send button goes through this gate: once Chief
    /// takes sends it runs the library's own action; until then the text stays in the composer
    /// and an alert says so, with Try Again.
    private func installSendGate() {
        // Nothing goes to the AI providers before the person agrees. The library asks this before
        // every send path (Send, Return, the effect picker, polls); Not Now keeps the draft.
        conversation.sendGate = { [weak self] retry in
            guard let self, self.model.conversation.sharesWithAIProviders, !self.model.consent.isGranted else { return true }
            if self.presentedViewController == nil {
                // Agreeing sends it, unless Chief can't take sends yet: then the draft stays.
                self.present(self.model.consent.alert { [weak self] in
                    guard let self else { return }
                    if self.model.acceptsSends { retry() } else { self.holdUnsentMessage() }
                }, animated: true)
            }
            return false
        }
        guard let button = packageView("conversation.composer.send") as? UIButton else { return }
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
        if model.acceptsSends {
            for action in packageSendActions { button.sendAction(action) }
            return
        }
        holdUnsentMessage()
    }

    /// The message stays in the composer; the alert says why and offers to try Chief again.
    private func holdUnsentMessage() {
        guard presentedViewController == nil else { return }
        Haptics.error()
        let alert = UIAlertController(title: "Not sent", message: "Your draft is saved here.", preferredStyle: .alert)
        if model.canRetryConnecting {
            alert.addAction(UIAlertAction(title: "Try Again", style: .default) { [weak self] _ in
                self?.model.retryConnecting()
            })
        }
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        present(alert, animated: true)
    }

    /// Follows the port for the gate and the first-load spinner.
    private func observeAvailability() {
        withObservationTracking {
            _ = model.conversation.availability
            _ = model.acceptsSends
            _ = model.isConnected
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.updateAvailability()
                self?.observeAvailability()
            }
        }
    }

    private struct GatedViews {
        weak var spinner: UIView?
        weak var record: UIControl?
        weak var plus: UIControl?
    }

    private var gatedViews = GatedViews()

    /// The library's first-load spinner never ends while Chief is unavailable: hidden then. Voice
    /// messages, photos, polls and the effect long-press on Send would clear and drop the same
    /// way before Chief connects: off until it takes sends (the field and its gated Send stay).
    private func updateAvailability() {
        guard isViewLoaded else { return }
        let sends = model.acceptsSends
        if gatedViews.spinner == nil { gatedViews.spinner = packageView("conversation.initialLoading") }
        if gatedViews.record == nil { gatedViews.record = packageView("conversation.composer.record") as? UIControl }
        if gatedViews.plus == nil { gatedViews.plus = packageView("conversation.composer.plus") as? UIControl }
        gatedViews.spinner?.alpha = model.isUnavailable ? 0 : 1
        gatedViews.record?.isEnabled = sends
        gatedViews.plus?.isEnabled = sends
        for recognizer in sendButton?.gestureRecognizers ?? [] where recognizer is UILongPressGestureRecognizer {
            recognizer.isEnabled = sends
        }
    }

    /// A view of the library, found by the accessibility identifier it marks its controls with.
    func packageView(_ identifier: String) -> UIView? {
        conversation.view.firstSubview { $0.accessibilityIdentifier == identifier }
    }

    var composerTextView: UITextView? { packageView("conversation.composer.text") as? UITextView }

    // MARK: The bar under the header

    /// A failed turn or the Mac away (``ChiefStatusBar``).
    private lazy var statusBar: UIHostingController<ChiefStatusBar> = {
        var bar = ChiefStatusBar(model: model)
        bar.resized = { [weak self] in self?.view.setNeedsLayout() }
        bar.askCloudChief = { [weak self] in self?.askCloudChief() }
        bar.fading = { [weak self] out, duration in
            guard let self else { return }
            Self.fadeBand(self.topBand, out: out, duration: duration, reduceMotion: UIAccessibility.isReduceMotionEnabled)
        }
        let host = UIHostingController(rootView: bar)
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        return host
    }()

    /// One solid band behind the bar, from the header's bottom edge to just below the bar: no
    /// scrolled-out bubble shows around the bar, so it reads as part of the top bar.
    private let topBand: UIView = {
        let band = UIView()
        band.backgroundColor = .systemBackground
        band.isUserInteractionEnabled = false
        band.alpha = 0
        return band
    }()

    /// Fades the band with the bar; at once under Reduce Motion or with no duration.
    static func fadeBand(_ band: UIView, out: Bool, duration: Double, reduceMotion: Bool) {
        let alpha: CGFloat = out ? 0 : 1
        guard duration > 0, !reduceMotion else {
            band.layer.removeAllAnimations()
            band.alpha = alpha
            return
        }
        UIView.animate(withDuration: duration) { band.alpha = alpha }
    }

    private func installStatusBar() {
        view.addSubview(topBand)
        addChild(statusBar)
        view.addSubview(statusBar.view)
        statusBar.didMove(toParent: self)
    }

    /// The bar sits under the header, as Messages pins a business chat's request under its name,
    /// and takes its own room there: the transcript starts the bar's height + 8 pt lower, so
    /// nothing in the conversation is ever under it. The header never moves.
    private func layoutStatusBar() {
        guard statusBar.parent === self else { return }
        conversation.view.layoutIfNeeded()
        let size = statusBar.sizeThatFits(in: CGSize(width: view.bounds.width, height: .greatestFiniteMagnitude))
        let height = size.height < 1 ? 0 : size.height
        let top = conversation.view.convert(CGPoint(x: 0, y: conversation.headerMaxY), to: view).y + 4
        statusBar.view.frame = CGRect(x: 0, y: top, width: view.bounds.width, height: height)
        if height > 0 { topBand.frame = CGRect(x: 0, y: top - 4, width: view.bounds.width, height: height + 8) }
        let room: CGFloat = height > 0 ? height + 8 : 0
        guard conversation.headerAccessoryRoom != room else { return }
        let apply = { [conversation] in
            conversation.headerAccessoryRoom = room
            conversation.view.layoutIfNeeded()
        }
        if view.window != nil, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0,
                           options: [.allowUserInteraction], animations: apply)
        } else {
            apply()
        }
    }

    /// With the Mac away, the bar's Ask Cloud Chief hands the composer's text, or my newest
    /// message, to the Cloud Chief with the recent messages as context.
    private func askCloudChief() {
        let typed = composerTextView?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let request = typed.isEmpty ? model.newestOwnText : typed
        guard !request.isEmpty else { return }
        if !typed.isEmpty, let field = composerTextView {
            field.text = ""
            field.delegate?.textViewDidChange?(field)
        }
        Task { [weak self, model] in
            do throws(UserFacingError) {
                try await model.conversation.askCloudChief(request)
                Haptics.send()
                self?.say("Sent to Cloud Chief", "Continue in the Cloud Chief chat.")
            } catch {
                // Not sent: the words go back in the field, after what was typed meanwhile.
                Haptics.error()
                if !typed.isEmpty { self?.showUnsent(typed) }
                self?.say(error.title, error.message)
            }
        }
    }

    private func say(_ title: String, _ message: String?) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        present(alert, animated: true)
    }

    /// Text that was not sent, back in the field after what is typed there.
    private func showUnsent(_ text: String) {
        guard let field = composerTextView else { return }
        field.text = field.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : field.text + "\n" + text
        field.delegate?.textViewDidChange?(field)
    }

    // MARK: Chief's streaming reply

    /// The streaming reply bubble and status line (``ChiefLiveBubble``), over the end of the
    /// transcript. Only the status line and its details take touches; everywhere else the
    /// transcript under it scrolls and takes long-presses as usual.
    private let liveHitArea = ChiefLiveHitArea()
    private lazy var liveBubble: UIHostingController<ChiefLiveBubble> = {
        let host = UIHostingController(rootView: ChiefLiveBubble(model: model, hitArea: liveHitArea))
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        host.view.translatesAutoresizingMaskIntoConstraints = false
        return host
    }()
    private lazy var liveBubbleContainer: ChiefLivePassthroughView = {
        let container = ChiefLivePassthroughView(hitArea: liveHitArea)
        container.translatesAutoresizingMaskIntoConstraints = false
        return container
    }()
    /// The bubble's bottom: on the composer once it is found, else the safe area.
    private var liveBubbleBottom: NSLayoutConstraint?
    private var liveBubbleOnComposer = false

    private func installLiveBubble() {
        view.addSubview(liveBubbleContainer)
        addChild(liveBubble)
        liveBubbleContainer.addSubview(liveBubble.view)
        liveBubble.didMove(toParent: self)
        NSLayoutConstraint.activate([
            liveBubbleContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            liveBubbleContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            liveBubble.view.leadingAnchor.constraint(equalTo: liveBubbleContainer.leadingAnchor),
            liveBubble.view.trailingAnchor.constraint(equalTo: liveBubbleContainer.trailingAnchor),
            liveBubble.view.topAnchor.constraint(equalTo: liveBubbleContainer.topAnchor),
            liveBubble.view.bottomAnchor.constraint(equalTo: liveBubbleContainer.bottomAnchor),
        ])
        anchorLiveBubble()
    }

    /// Pins the bubble just above the library's composer field, so it rides the keyboard with
    /// it. A library that renames the field's marker leaves it above the bottom safe area.
    private func anchorLiveBubble() {
        guard !liveBubbleOnComposer, liveBubble.parent === self else { return }
        let bottom: NSLayoutConstraint
        if let field = composerTextView {
            bottom = liveBubbleContainer.bottomAnchor.constraint(equalTo: field.topAnchor, constant: -18)
            liveBubbleOnComposer = true
        } else if liveBubbleBottom == nil {
            bottom = liveBubbleContainer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -72)
        } else {
            return
        }
        liveBubbleBottom?.isActive = false
        bottom.isActive = true
        liveBubbleBottom = bottom
    }

    // MARK: Appearing, the draft and the keyboard

    /// Covered by a pushed page (Chief's info): its view stays in the window through the push,
    /// and the back swipes belong to the page on top.
    private var isCovered = false
    /// The field had the keyboard when the scene left the foreground.
    private var composerFocusedWhenSceneLeft = false

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        // Configures the header from the store, which may be connected before this screen exists.
        conversation.setBackUnreadCount(0)
        // The person's text size is final once the screen is in the window.
        applyTextZoom()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isCovered = false
        // The text written on the last visit, in the field before the screen shows.
        let draft = model.conversation.draft
        if !draft.isEmpty, let field = composerTextView, field.text.isEmpty {
            field.text = draft
            field.delegate?.textViewDidChange?(field)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        enableEdgePop()
        if focusesComposerOnAppear {
            focusesComposerOnAppear = false
            if view.window?.windowScene?.activationState == .foregroundActive {
                if presentedViewController == nil { composerTextView?.becomeFirstResponder() }
            } else {
                composerFocusedWhenSceneLeft = true
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isCovered = true
        // Unsent text stays with the Chief for the next visit.
        if let field = composerTextView {
            let text = field.text ?? ""
            model.conversation.draft = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : text
        }
        // Hand the recognizers back to their own delegates for the next screen.
        for recognizer in popRecognizers where recognizer.delegate === self {
            recognizer.delegate = previousPopDelegates[ObjectIdentifier(recognizer)]?.value
        }
        popRecognizers = []
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if view.window != nil, !isCovered { enableEdgePop() }
        layoutStatusBar()
        anchorLiveBubble()
    }

    /// Back in the foreground the field gets its keyboard again if it had it when the app left,
    /// whatever hid it meanwhile. Selector observers end with the screen.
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
        composerTextView?.becomeFirstResponder()
    }

    /// On screen, in front, with nothing presented over it (here or by an ancestor).
    private var canFocusComposer: Bool {
        guard let window = view.window, !isCovered,
              presentedViewController == nil, conversation.presentedViewController == nil else { return false }
        var top = window.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        guard let top else { return false }
        return top === self || view.isDescendant(of: top.view)
    }

    // MARK: The back swipe

    /// The strip along the left edge where a back swipe may start.
    static let backSwipeEdgeWidth: CGFloat = 16
    /// How far the finger has moved when the content pop asks to begin.
    static let contentPopSlop: CGFloat = 30

    /// The back swipe from the left edge, as in Messages. UIKit drives that swipe with the
    /// content pop recognizer, which also takes a rightward drag anywhere; here it is limited to
    /// the edge strip, because a rightward drag on a bubble replies to it and a leftward drag on
    /// the transcript reveals send times. SwiftUI turns the pop off again whenever it updates
    /// the hidden bar, so this runs on every layout.
    private func enableEdgePop() {
        guard let navigation = navigationController else { return }
        var recognizers: [UIGestureRecognizer] = []
        if let pop = navigation.interactivePopGestureRecognizer { recognizers.append(pop) }
        if let content = navigation.interactiveContentPopGestureRecognizer { recognizers.append(content) }
        for recognizer in recognizers {
            if recognizer.delegate !== self {
                // Another Chief's screen leaving: keep the navigation's own delegate, never that screen.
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
        // Every pan of the transcript waits for the back swipe to fail: the reply swipe, the
        // composer swipe, and the transcript's scroll pan, which also tracks sideways drags (the
        // send-time drawer). The pops fail as soon as a drag starts outside the edge strip.
        for recognizer in conversation.view.allGestureRecognizersInSubtree()
        where recognizer is UIPanGestureRecognizer && !recognizers.contains(recognizer) {
            for pop in recognizers { recognizer.require(toFail: pop) }
        }
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard popRecognizers.contains(recognizer) else { return true }
        guard let navigation = navigationController, navigation.viewControllers.count > 1 else { return false }
        // UIKit already limits the edge pop to the screen edge.
        if recognizer === navigation.interactivePopGestureRecognizer { return true }
        // UIKit asks once the finger has travelled its slop (a drag from x = 1 is asked at x = 31).
        return recognizer.location(in: view).x <= Self.backSwipeEdgeWidth + Self.contentPopSlop
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }
}

extension UIView {
    /// The first view under this one that matches.
    func firstSubview(where match: (UIView) -> Bool) -> UIView? {
        for view in subviews {
            if match(view) { return view }
            if let found = view.firstSubview(where: match) { return found }
        }
        return nil
    }

    func allGestureRecognizersInSubtree() -> [UIGestureRecognizer] {
        (gestureRecognizers ?? []) + subviews.flatMap { $0.allGestureRecognizersInSubtree() }
    }
}
