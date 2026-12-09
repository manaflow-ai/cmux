public import AppKit
public import CmuxNextDesignTokens
import os

/// The single owner of every open cmux dialog. Callers present a spec in a
/// scope and get exactly one answer; automation (the debug socket, the
/// browser automation broker) reads and answers dialogs here, through the
/// same path a click takes. Dialogs in one scope show one at a time, in
/// order (`CmuxDialogQueue`).
@MainActor
public final class CmuxDialogCenter {
    public static let shared = CmuxDialogCenter()

    /// One open dialog, as automation sees it.
    public struct Record: Equatable, Sendable {
        public var id: Int
        public var spec: CmuxDialogSpec
        public var scope: String
        public var visible: Bool
        public var values: [String: CmuxDialogValue]
    }

    public enum Event: Equatable, Sendable {
        case opened(Record)
        case answered(id: Int, answer: CmuxDialogAnswer)
    }

    private struct Entry {
        var spec: CmuxDialogSpec
        /// Weak: the dialog never keeps its tab or window alive.
        var scope: CmuxDialogWeakScope
        var completion: (CmuxDialogAnswer) -> Void
        var dialog: CmuxDialogPresentation?
        /// The tab view's deallocation marker (`CmuxDialogScopeLifetime`).
        var lifetime: UUID?
        /// The window's close observer.
        var closeObserver: (any NSObjectProtocol)?
    }

    private nonisolated enum ScopeKey: Hashable, Sendable {
        case object(ObjectIdentifier)
        case app
    }

    /// The host that places dialogs: the overlay host with the native card (``CmuxDialogNativeDrawing``) by
    /// default. A dialog shown before the host changes moves to the new host.
    public var host: any CmuxDialogHosting {
        didSet { rehost(from: oldValue) }
    }
    /// Whether an event is the person's own hardware HID input (wired to `PersonInputCheck` in the app),
    /// enabling hardware Return on ``CmuxDialogButton/personOnly`` consent dialogs while keeping posted input blocked.
    public var isPersonEvent: @MainActor (NSEvent) -> Bool = { _ in false }
    private var entries: [Int: Entry] = [:]
    private var queue = CmuxDialogQueue<ScopeKey>()
    private var nextID = 1
    private var observers: [UUID: (Event) -> Void] = [:]

    public init(host: any CmuxDialogHosting = CmuxDialogOverlayHost()) {
        self.host = host
    }

    // MARK: Presenting

    /// Shows `spec` in `scope` (after any dialog already open there) and
    /// calls `completion` once with the answer. Returns the dialog id.
    @discardableResult
    public func present(_ spec: CmuxDialogSpec, in scope: CmuxDialogScope,
                        completion: @escaping (CmuxDialogAnswer) -> Void) -> Int {
        let id = nextID
        nextID += 1
        let key = Self.key(scope)
        var entry = Entry(spec: spec, scope: CmuxDialogWeakScope(scope), completion: completion)
        // No dialog outlives its scope: a closed tab (or its pane or
        // workspace) or a closed window ends it with its cancel answer.
        if case .tab(let view) = scope {
            entry.lifetime = CmuxDialogScopeLifetime.attach(to: view) { [weak self] token in
                Task { @MainActor in self?.scopeEnded(token) }
            }
        }
        if let window = scope.window {
            entry.closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in _ = self?.dismiss(id) }
            }
        }
        entries[id] = entry
        Self.note(entry.spec, "\(id) opened in \(Self.kindName(entry.scope.kind)) window=\(scope.window?.windowNumber ?? -1) frame=\(scope.window?.frame ?? .zero)")
        if queue.enqueue(id, in: key) { show(id) }
        if let record = record(id) { emit(.opened(record)) }
        return id
    }

    /// Shows `spec` in `scope` and waits for the answer. Cancelling the waiting task dismisses the
    /// dialog, which answers its cancel (nobody waits on it any more).
    public func present(_ spec: CmuxDialogSpec, in scope: CmuxDialogScope) async -> CmuxDialogAnswer {
        let shown = Shown()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                shown.id = present(spec, in: scope) { continuation.resume(returning: $0) }
                if Task.isCancelled { shown.dismiss(from: self) }
            }
        } onCancel: {
            // task-owner: one hop to the main actor to dismiss the dialog this cancelled wait showed
            Task { @MainActor in shown.dismiss(from: self) }
        }
    }

    /// The dialog an awaited ``present(_:in:)`` showed, for its cancellation.
    @MainActor private final class Shown {
        var id: Int?
        func dismiss(from center: CmuxDialogCenter) {
            if let id { center.dismiss(id) }
        }
    }

    // MARK: Answering

    /// Presses button `button` of dialog `id` (visible or still queued),
    /// with the dialog's current field values. False when there is no such
    /// dialog or button.
    @discardableResult
    public func press(_ id: Int, button: String) -> Bool {
        guard let entry = entries[id], let pressed = entry.spec.buttons.first(where: { $0.id == button }) else { return false }
        finish(id, CmuxDialogAnswer(button: pressed.id, role: pressed.role, values: values(of: entry)))
        return true
    }

    /// Sets one field of dialog `id` (it must be visible).
    @discardableResult
    public func setValue(_ value: CmuxDialogValue, for field: String, in id: Int) -> Bool {
        entries[id]?.dialog?.setValue(value, for: field) ?? false
    }

    /// Runs one key against the visible dialog `id`, as if typed.
    @discardableResult
    public func key(_ key: CmuxDialogKeys.Key, modifiers: CmuxDialogKeys.Modifiers = [], in id: Int) -> Bool {
        entries[id]?.dialog?.handle(key, modifiers: modifiers) ?? false
    }

    /// Some dialog is open: a scan of the open dialogs (0 or 1 as a rule), so every key-down can skip the lookup.
    public var showsDialog: Bool { entries.values.contains { $0.dialog != nil } }

    /// A key-down that missed the dialog blocking keys in `host` (its overlay did not have the
    /// keyboard): the dialog keyboard answers it (`CmuxDialogKeys`: Return presses the default
    /// button, Tab moves focus), and the view under the dialog never gets it (QA chrome-parity-v2-1:
    /// a Return and a typed line under the paste confirm reached the terminal it blocks). Command and
    /// Control chords keep their routes, Escape has the caller's missed-modal route, and a key while
    /// `keyWindow`'s keyboard is in the dialog itself is AppKit's to deliver. True when it took the key.
    public func answersMissedKey(_ event: NSEvent, in host: NSWindow, focusedArea: NSView?, keyWindow: NSWindow) -> Bool {
        guard event.modifierFlags.isDisjoint(with: [.command, .control]), event.keyCode != 53 else { return false }
        if let id = dialogBlockingKeys(in: host, focusedArea: focusedArea), let dialog = entries[id]?.dialog {
            if let view = dialog.view, let responder = keyWindow.firstResponder as? NSView,
               responder === view || responder.isDescendant(of: view) { return false }
            dialog.handle(event)
            return true
        }
        guard CmuxDialogPresentation.key(event) == .return,
              let appID = visibleAppDialogID(),
              let appDialog = entries[appID]?.dialog else { return false }
        if let responder = keyWindow.firstResponder as? NSView,
           entries.values.contains(where: { entry in
               guard let view = entry.dialog?.view else { return false }
               return responder === view || responder.isDescendant(of: view)
           }) {
            return false
        }
        return appDialog.handle(event)
    }

    private func visibleAppDialogID() -> Int? {
        queue.order.first { item in
            guard queue.isVisible(item.id), case .app? = entries[item.id]?.scope.live else { return false }
            return true
        }?.id
    }

    /// Ends dialog `id` as its cancel answer (tab closed, app quitting,
    /// the asking page navigated away).
    @discardableResult
    public func dismiss(_ id: Int, file: StaticString = #fileID, line: UInt = #line) -> Bool {
        guard let entry = entries[id] else { return false }
        Self.note(entry.spec, "\(id) dismissed at \(file):\(line)")
        finish(id, .dismissed(entry.spec, values: values(of: entry)))
        return true
    }

    /// Ends every open dialog as its cancel answer (quit never waits on one).
    public func dismissAll() {
        for record in records.reversed() { dismiss(record.id) }
    }

    /// Ends every dialog shown in `view` (a tab) or `window`.
    public func dismissAll(in scope: CmuxDialogScope) {
        for id in queue.ids(in: Self.key(scope)).reversed() { dismiss(id) }
    }

    /// A tab view deallocated: end the dialogs scoped to it.
    private func scopeEnded(_ token: UUID) {
        for (id, entry) in entries where entry.lifetime == token { dismiss(id) }
    }

    // MARK: Reading

    /// Every open dialog, oldest first.
    public var records: [Record] { queue.order.compactMap { record($0.id) } }

    public func record(_ id: Int) -> Record? {
        guard let entry = entries[id] else { return nil }
        return Record(id: id, spec: entry.spec, scope: Self.kindName(entry.scope.kind), visible: queue.isVisible(id),
                      values: values(of: entry))
    }

    /// The visible dialog that blocks where `window` has the keyboard: one
    /// scoped to `window`, else one scoped to the tab view that holds the
    /// window's first responder, else, while the keyboard is in the window's
    /// chrome (the sidebar), one scoped to a tab inside `focusedArea` (the
    /// focused pane). A key that reaches `window` under the dialog's overlay
    /// (the overlay did not take the keyboard) is its key.
    public func dialogBlockingKeys(in window: NSWindow, focusedArea: NSView? = nil) -> Int? {
        let responder = window.firstResponder as? NSView
        func holds(_ area: NSView?, _ view: NSView) -> Bool {
            area.map { $0 === view || $0.isDescendant(of: view) } == true
        }
        return queue.order.first { item in
            guard queue.isVisible(item.id), let scope = entries[item.id]?.scope.live else { return false }
            switch scope {
            case .window(let scoped): return scoped === window
            case .tab(let view):
                // A parked (hidden) tab's dialog shows nothing: the shown tab's keys stay its own (review of #31849).
                guard view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
                return holds(responder, view) || focusedArea.map { view === $0 || view.isDescendant(of: $0) } == true
            case .app: return false
            }
        }?.id
    }

    /// Visible dialog `id` (screenshots, tests).
    public func dialog(_ id: Int) -> CmuxDialogPresentation? { entries[id]?.dialog }

    /// Observes opens and answers; keep the token to stop.
    public func observe(_ observer: @escaping (Event) -> Void) -> UUID {
        let token = UUID()
        observers[token] = observer
        return token
    }

    public func stopObserving(_ token: UUID) { observers[token] = nil }

    // MARK: Private

    private func show(_ id: Int) {
        guard let entry = entries[id] else { return }
        guard let scope = entry.scope.live else {
            dismiss(id)
            return
        }
        let dialog = CmuxDialogPresentation(id: id, spec: entry.spec, activeLook: scope.window?.backdropActiveLook)
        dialog.isPersonEvent = isPersonEvent
        dialog.onPress = { [weak self, weak dialog] button in
            guard let self, let dialog else { return }
            self.cardPressed(dialog, button: button)
        }
        entries[id]?.dialog = dialog
        host.show(dialog, in: scope) { [weak self] in self?.dismiss(id) }
    }

    /// A press on a shown card (a click, Return, Escape, Space): it answers the dialog the card shows. A card that is not
    /// its dialog's shown card any more (the dialog ended, or it shows again in another card) answers nothing: it leaves
    /// the screen, so no card ever stays up taking clicks and keys that end nothing.
    private func cardPressed(_ dialog: CmuxDialogPresentation, button: String) {
        if entries[dialog.id]?.dialog === dialog {
            press(dialog.id, button: button)
            return
        }
        Logger(subsystem: "com.cmuxterm.app.next", category: "dialog")
            .fault("a card took a press after its dialog \(dialog.id, privacy: .public) ended; it leaves the screen")
        host.discard(dialog)
    }

    /// Shows the dialogs `old` showed on ``host`` instead, so none is left in a host that no longer draws.
    private func rehost(from old: any CmuxDialogHosting) {
        guard old !== host else { return }
        for id in entries.keys.sorted() {
            guard let dialog = entries[id]?.dialog else { continue }
            old.hide(dialog)
            show(id)
        }
    }

    /// One app.log line per confirmation opened, dismissed (with the dismissing call site) or answered: the quit gamut's
    /// cmdq rows (startup matrix 2026-11-30) could not tell a "Quit cmux?" shown with no AX buttons from one cancelled.
    private static func note(_ spec: CmuxDialogSpec, _ line: String) {
        if spec.identifier == "cmux.dialog.confirmation" { FileHandle.standardError.write(Data("dialog confirmation \(line)\n".utf8)) }
    }

    private func finish(_ id: Int, _ answer: CmuxDialogAnswer) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        if let observer = entry.closeObserver { NotificationCenter.default.removeObserver(observer) }
        if let dialog = entry.dialog {
            host.hide(dialog)
            // The host let its card go, or the card stays up answering nothing: take it off the screen now.
            if dialog.isPresented {
                Logger(subsystem: "com.cmuxterm.app.next", category: "dialog")
                    .fault("dialog \(id, privacy: .public) ended but its host kept its card on screen; it leaves the screen")
                host.discard(dialog)
            }
        }
        let next = queue.remove(id)
        Self.note(entry.spec, "\(id) answered \(answer.button)\(answer.isDismissal ? " (dismissed)" : "")")
        entry.completion(answer)
        emit(.answered(id: id, answer: answer))
        if let next { show(next) }
    }

    /// The visible dialog's values, else the spec's initial values.
    private func values(of entry: Entry) -> [String: CmuxDialogValue] {
        entry.dialog?.values ?? CmuxDialogPresentation.initialValues(entry.spec)
    }

    private func emit(_ event: Event) {
        for observer in observers.values { observer(event) }
    }

    private static func kindName(_ kind: CmuxDialogWeakScope.Kind) -> String {
        switch kind {
        case .tab: "tab"
        case .window: "window"
        case .app: "app"
        }
    }

    private static func key(_ scope: CmuxDialogScope) -> ScopeKey {
        scope.key.map(ScopeKey.object) ?? .app
    }
}
