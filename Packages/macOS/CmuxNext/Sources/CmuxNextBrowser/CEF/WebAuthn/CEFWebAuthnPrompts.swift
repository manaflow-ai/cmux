import AppKit
import CmuxNextCompat
import CmuxNextDesign
import Security

/// The passkey requests Chromium hands to cmux (fork API 45; cef_cmux.h `cmux_set_webauthn_delegate`):
/// those of tabs in `CMUX_WEBAUTHN_MODE_DELEGATE` (``CEFTabPasskeyRoute``) and of pages nobody
/// sees. Chromium sends a page's `navigator.credentials.create` / `get` here after its own origin, RP ID
/// and TLS checks. cmux asks the person first, in the visible cmux window that holds the tab: the real
/// origin and RP ID, create or sign in, and whether the page asked by itself. "Use iPhone" then shows it
/// on the approved iPhone (``CEFPhonePasskeys``); Continue runs the system passkey sheet in that window
/// (`CEFWebAuthnCeremony`, signed builds only). The credential goes back through `cmux_webauthn_complete`,
/// which checks it against the request first. One instance per process, as ``CEFRuntime``.
///
/// The delegate is set the first time a phone listens, never before: without a phone, and on a fork
/// without the two calls, every page keeps Chromium's behavior. Conditional (autofill) requests stay
/// refused (`conditional_mediation` 0) until cmux offers passkeys in its own autofill.
@MainActor
final class CEFWebAuthnPrompts {
    static let shared = CEFWebAuthnPrompts()

    /// The dialog's identifier: only the person answers it (`DebugDialog.userOnly` in the App lists it).
    static let dialogIdentifier = "browser.webauthnRequest"
    static let entitlement = "com.apple.developer.web-browser.public-key-credential"

    private enum Stage {
        case asking(dialog: Int)
        case authorizing
        case running(CEFWebAuthnCeremony)
        case onPhone(Task<Void, Never>, dialog: Int)
    }

    private var pending: [Int32: Stage] = [:]
    private var installed = false
    private var phone: (any CEFPhonePasskeys)?
    private var following: Task<Void, Never>?
    /// A phone listens and the delegate is set: person-driven tabs send their requests to cmux.
    private(set) var asksPhone = false

    /// Offers `phone` in the dialog while it listens.
    func follow(_ phone: any CEFPhonePasskeys) {
        following?.cancel()
        // task-owner: kept for the life of the process; one pass each time the phone starts or stops listening.
        following = Task {
            for await listening in ObservationStream({ phone.isListening }) {
                self.phone = listening ? phone : nil
                route()
            }
        }
    }

    /// Points every person-driven tab at cmux while a phone listens, else at Chromium. Runs at each change
    /// and once Chromium is ready (`CEFEngine.onReady`); a new tab takes the route when it attaches.
    func route() {
        let runtime = CEFRuntime.shared
        guard runtime.state == .ready else { return }
        if phone != nil { install() }
        let asks = phone != nil && installed
        guard asks != asksPhone else { return }
        asksPhone = asks
        runtime.tabsByBrowser.values.forEach { CEFTabPasskeyRoute(tab: $0).apply() }
    }

    /// The delegate's context holds this object for the rest of the process.
    private func install() {
        let runtime = CEFRuntime.shared
        guard !installed, let set = runtime.shim?.webAuthnSetDelegate else { return }
        let platform: Int32 = Self.entitled && WebKitPasskeyAuthorization.shared.state != .denied ? 1 : 0
        let context = Unmanaged.passRetained(self)
        installed = set(CEFWebAuthnCallbacks.request, CEFWebAuthnCallbacks.cancel, context.toOpaque(), platform) == 1
        if !installed { context.release() }
        runtime.logger.notice("WebAuthn delegate \(self.installed ? "set" : "not available (fork without API 45)", privacy: .public) platform=\(platform)")
    }

    /// Whether this app may run browser passkey ceremonies (signed builds; tagged DEV builds lack it).
    static let entitled: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, entitlement as CFString, nil) as? Bool == true
    }()

    // MARK: Requests

    func arrived(json: String) {
        guard let request = CEFWebAuthnRequest(json: json) else {
            if let id = Self.requestID(in: json) { complete(id, error: "NotAllowedError", "cmux could not read this request.") }
            return
        }
        // Conditional, immediate and ambient requests never show modal UI; cmux has no autofill for them yet.
        guard request.mediation == .modal else {
            return complete(request.id, error: "NotAllowedError", "cmux offers passkeys only after a prompt.")
        }
        // A request whose tab cmux does not know (browser 0, a popup Chromium made) cannot say which tab
        // asked, nor show in that tab's window: refuse it instead of prompting in some other window.
        guard let tab = CEFRuntime.shared.tabsByBrowser[request.browserID] else {
            return complete(request.id, error: "NotAllowedError", "cmux does not know the tab that asked.")
        }
        // The fork refuses a tab an agent acts in before it asks anyone; a request that raced it stops here. The
        // refusal, not `webAuthnAgentActs`: a page handed to the person asks while the hand-over's own click runs
        // (``CEFTab/handOverWebAuthn(during:)``).
        guard !tab.webAuthnRefused else {
            return complete(request.id, error: "NotAllowedError", "An agent acts in this tab.")
        }
        let offersPhone = phone != nil && request.fitsPhone
        guard offersPhone || Self.entitled else {
            return complete(request.id, error: "NotAllowedError", "No authenticator can answer this request here.")
        }
        guard let (placement, window) = scope(for: tab) else {
            return complete(request.id, error: "NotAllowedError", "No cmux window can show this request.")
        }
        var shown = false
        if case .tab = placement { shown = true }
        let spec = Self.spec(for: request, tab: tab, tabShown: shown, offersPhone: offersPhone)
        let dialog = CmuxDialogCenter.shared.present(spec, in: placement) { [weak self] answer in
            switch answer.button {
            case "phone": self?.askPhone(request, in: placement)
            default: self?.answered(request, continued: answer.button == "continue", window: window)
            }
        }
        pending[request.id] = .asking(dialog: dialog)
        #if DEBUG
        // pair-e2e's passkey leg (scripts/ci/cmux_next_pair_passkey.py): the dialog takes no click from the control
        // socket, so this launch chooses "Use iPhone" itself. The phone still asks its person.
        if offersPhone, ProcessInfo.processInfo.environment["CMUX_NEXT_PASSKEY_E2E"] == "use-iphone" {
            _ = CmuxDialogCenter.shared.press(dialog, button: "phone")
        }
        #endif
        // Never takes focus: the Dock icon asks for attention when cmux is in the background.
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        CEFRuntime.shared.logger.notice("WebAuthn request \(request.id) \(request.kind == .create ? "create" : "get", privacy: .public) browser=\(request.browserID) detached=\(request.detached)")
    }

    /// Chromium ended a request without cmux's answer (abort, timeout, the document is gone).
    func cancelled(_ id: Int32) {
        switch pending.removeValue(forKey: id) {
        case .asking(let dialog): CmuxDialogCenter.shared.dismiss(dialog)
        case .running(let ceremony): ceremony.cancel()
        case .onPhone(let ask, let dialog):
            ask.cancel()
            CmuxDialogCenter.shared.dismiss(dialog)
        case .authorizing, nil: break
        }
    }

    /// Shows the request on the iPhone, with a card here that says so; its Cancel, a navigation and the phone's
    /// answer each end both.
    private func askPhone(_ request: CEFWebAuthnRequest, in placement: CmuxDialogScope) {
        guard case .asking = pending[request.id] else { return }
        guard let phone else {
            pending[request.id] = nil
            return complete(request.id, error: "NotAllowedError", "The iPhone is gone.")
        }
        let id = request.id
        let dialog = CmuxDialogCenter.shared.present(Self.waitingSpec(for: request), in: placement) { [weak self] _ in
            guard let self, case .onPhone(let ask, _) = pending.removeValue(forKey: id) else { return }
            ask.cancel()
            complete(id, error: "NotAllowedError", "The person declined.")
        }
        let asked = CEFPhonePasskeyRequest(creates: request.kind == .create, origin: request.origin, rpID: request.rpID,
                                           crossOrigin: request.crossOrigin, optionsJSON: request.optionsJSON)
        // task-owner: `pending` holds it until the phone answers; a cancel on either side ends it.
        let ask = Task { @MainActor [weak self] in
            let json = await phone.credential(for: asked)
            guard let self, case .onPhone(_, let dialog) = pending.removeValue(forKey: id) else { return }
            CmuxDialogCenter.shared.dismiss(dialog)
            if let json { complete(id, json: json) } else { complete(id, error: "NotAllowedError", "The iPhone gave no passkey.") }
        }
        pending[id] = .onPhone(ask, dialog: dialog)
    }

    private func answered(_ request: CEFWebAuthnRequest, continued: Bool, window: NSWindow) {
        guard case .asking = pending[request.id] else { return }
        guard continued else {
            pending[request.id] = nil
            return complete(request.id, error: "NotAllowedError", "The person declined.")
        }
        pending[request.id] = .authorizing
        // task-owner: one main-actor hop while the system asks once for passkey access; a cancel meanwhile drops it.
        Task { @MainActor [weak self] in
            let state = Self.entitled ? await WebKitPasskeyAuthorization.shared.requestIfNeeded() : .denied
            self?.run(request, platform: state == .authorized, window: window)
        }
    }

    private func run(_ request: CEFWebAuthnRequest, platform: Bool, window: NSWindow) {
        guard case .authorizing = pending[request.id] else { return }
        let ceremony = CEFWebAuthnCeremony(request: request, window: window)
        pending[request.id] = .running(ceremony)
        ceremony.start(platform: platform) { [weak self] outcome in
            guard let self, case .running = pending.removeValue(forKey: request.id) else { return }
            switch outcome {
            case .credential(let json): complete(request.id, json: json)
            case .failure(let name, let message): complete(request.id, error: name, message)
            }
        }
    }

    private func complete(_ id: Int32, json: String? = nil, error name: String? = nil, _ message: String? = nil) {
        let runtime = CEFRuntime.shared
        guard let answer = runtime.shim?.webAuthnComplete else { return }
        let result = answer(id, json, name, message)
        if result == -1 { runtime.logger.error("WebAuthn request \(id): the credential failed the fork's checks; the page got NotAllowedError") }
    }

    private static func requestID(in json: String) -> Int32? {
        let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        return (object?["request_id"] as? Int).map { Int32(truncatingIfNeeded: $0) }
    }

    /// The tab that asked when the person can see it (only that tab is blocked); else its window, the
    /// window that showed a Chromium tab last, or any visible cmux window.
    private func scope(for tab: CEFTab?) -> (CmuxDialogScope, NSWindow)? {
        if let view = tab?.contentView, let window = view.window, window.isVisible, !view.isHiddenOrHasHiddenAncestor {
            return (.tab(view), window)
        }
        let candidates = [tab?.contentView.window, CEFRuntime.shared.lastShownHost?.visibleTab?.contentView.window]
        if let window = candidates.compactMap(\.self).first(where: \.isVisible) { return (.window(window), window) }
        let window = NSApp.windows.first { $0.isVisible && $0.parent == nil && !($0 is NSPanel) && $0.canBecomeMain }
        return window.map { (.window($0), $0) }
    }

    // MARK: The dialog

    static func spec(for request: CEFWebAuthnRequest, tab: CEFTab?, tabShown: Bool, offersPhone: Bool) -> CmuxDialogSpec {
        var lines: [String] = []
        if request.crossOrigin { lines.append(Strings.webAuthnFrame(request.topOrigin)) }
        // The tab is named by its URL's host, never its title: the page sets the title and could name another site.
        if !tabShown, let tab { lines.append(Strings.webAuthnTab(tab.state.url?.host() ?? request.origin)) }
        if !request.userActivation { lines.append(Strings.webAuthnNoGesture) }
        if request.detached { lines.append(Strings.webAuthnNotOnScreen) }
        var buttons = [CmuxDialogButton(id: "cancel", title: Strings.webAuthnCancel, role: .cancel)]
        if entitled {
            lines.append(request.kind == .create ? Strings.webAuthnCreateNext : Strings.webAuthnSignInNext)
            buttons.append(CmuxDialogButton(id: "continue", title: Strings.webAuthnContinue, role: offersPhone ? .normal : .default))
        }
        if offersPhone {
            lines.append(Strings.webAuthnPhoneNext)
            // Never the default, and no key or Accessibility press takes it: a page can make this dialog come up under
            // the person's typing. A click another process posts still does; the phone's own approval is the grant.
            buttons.append(CmuxDialogButton(id: "phone", title: Strings.webAuthnUsePhone, role: .normal, personOnly: true))
        }
        return CmuxDialogSpec(
            title: request.kind == .create ? Strings.webAuthnCreateTitle(request.rpID) : Strings.webAuthnSignInTitle(request.rpID),
            lines: lines, origin: request.origin,
            buttons: buttons, identifier: dialogIdentifier)
    }

    static func waitingSpec(for request: CEFWebAuthnRequest) -> CmuxDialogSpec {
        CmuxDialogSpec(title: Strings.webAuthnPhoneWaitingTitle, lines: [Strings.webAuthnPhoneWaiting(request.rpID)], origin: request.origin,
                       buttons: [CmuxDialogButton(id: "cancel", title: Strings.webAuthnCancel, role: .cancel)],
                       identifier: dialogIdentifier)
    }
}
