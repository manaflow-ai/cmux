import AppKit
package import CmuxNextActions
import CmuxNextCompat
import Observation
import os

/// Registers every catalog action marked `isGlobalHotKey` as a system-wide
/// hot key with every effective single-key binding, so it runs while another app is
/// frontmost. Follows rebinds (Settings, cmux.json) and keyboard layout
/// changes. A press runs the action through `ActionRegistry.perform`, the
/// same path as the palette, the menu and the CLI.
///
/// Show/Hide All Windows registers only while `app.globalHotKey` is on
/// (off by default, coordinator decision 2026-10-06: a system-wide key is
/// taken from every other app only when the user asks for it), and Start
/// Agent from Any App only while `app.startAgentGlobalHotKey` is on
/// (cx-hkat), and Capture Screenshot to Chat only while
/// `app.captureScreenshotGlobalHotKey` is on; turning a setting off releases
/// its key. Each gate's default is off, as each setting's is; the App's
/// `GlobalHotKeyService.app(_:)` reads the live settings.
@Observable
package final class GlobalHotKeyService {
    /// Actions whose key is not registered: another app holds it, or
    /// another global action already holds or (listed earlier) takes the
    /// same key. Retried on the next change; Settings marks their rows.
    package private(set) var conflicts: Set<ActionID> = []
    @ObservationIgnored private let registry: ActionRegistry
    @ObservationIgnored private let registrar: any GlobalHotKeyRegistrar
    @ObservationIgnored private let layout: @MainActor () -> KeyCodeLayout
    /// `app.globalHotKey`, read on every apply (observed, so a change applies).
    @ObservationIgnored private let showHideEnabled: @MainActor () -> Bool
    /// `app.startAgentGlobalHotKey`, read the same way.
    @ObservationIgnored private let startAgentEnabled: @MainActor () -> Bool
    /// `app.captureScreenshotGlobalHotKey`, read the same way.
    @ObservationIgnored private let captureEnabled: @MainActor () -> Bool
    @ObservationIgnored private var registered: [GlobalHotKeyBinding: UInt32] = [:]
    @ObservationIgnored private var nextNumber: UInt32 = 1
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var layoutObserver: KeyboardLayoutObserver?
    @ObservationIgnored private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.hotkeys")

    package init(
        registry: ActionRegistry,
        registrar: any GlobalHotKeyRegistrar = CarbonHotKeyRegistrar(),
        layout: @escaping @MainActor () -> KeyCodeLayout = KeyCodeLayout.current,
        showHideEnabled: @escaping @MainActor () -> Bool = { false },
        startAgentEnabled: @escaping @MainActor () -> Bool = { false },
        captureEnabled: @escaping @MainActor () -> Bool = { false }
    ) {
        self.registry = registry
        self.registrar = registrar
        self.layout = layout
        self.showHideEnabled = showHideEnabled
        self.startAgentEnabled = startAgentEnabled
        self.captureEnabled = captureEnabled
    }

    /// The action `app.globalHotKey` gates.
    package static let gatedAction: ActionID = "showHideAllWindows"
    /// The action `app.startAgentGlobalHotKey` gates.
    package static let startAgentAction: ActionID = "palette.startAgentFromAnyApp"
    /// The action `app.captureScreenshotGlobalHotKey` gates. Off, its key still works inside cmux.
    package static let captureAction: ActionID = "palette.captureScreenshotToChat"

    /// The global hot keys that may register now: the catalog's, without
    /// each gated action whose setting is off.
    private func allowedHotKeys() -> [ActionID: [Shortcut]] {
        var keys = registry.globalHotKeys()
        if !showHideEnabled() { keys[Self.gatedAction] = nil }
        if !startAgentEnabled() { keys[Self.startAgentAction] = nil }
        if !captureEnabled() { keys[Self.captureAction] = nil }
        return keys
    }

    /// Registers now, then follows shortcut and layout changes.
    package func start() {
        guard tasks.isEmpty else { return }
        registrar.onPress = { [weak self] number in self?.press(number) }
        apply()
        let registry = registry
        let showHideEnabled = showHideEnabled
        let startAgentEnabled = startAgentEnabled
        let captureEnabled = captureEnabled
        tasks.append(Task { [weak self] in
            // Skip the changes that move none of the keys.
            var last: (keys: [ActionID: [Shortcut]], enabled: Bool, startAgent: Bool, capture: Bool, qwerty: Bool)?
            for await next in ObservationStream({
                (keys: registry.globalHotKeys(), enabled: showHideEnabled(),
                 startAgent: startAgentEnabled(), capture: captureEnabled(), qwerty: registry.matchesQwertyPositions)
            }) {
                if let last, last == next { continue }
                last = next
                self?.apply()
            }
        })
        // Suspension reads the whole focus context (`registry.context`), which the App writes on most focus moves: its
        // own stream, so such a write compares one Bool instead of walking the catalog for `globalHotKeys()` again.
        let applied = registry.globalHotKeysSuspended // what `apply()` above read
        tasks.append(Task { [weak self] in
            var suspended = applied
            for await next in ObservationStream({ registry.globalHotKeysSuspended }) where next != suspended {
                suspended = next
                self?.apply()
            }
        })
        layoutObserver = KeyboardLayoutObserver { [weak self] in self?.apply() }
    }

    package func stop() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        layoutObserver = nil
        for number in registered.values { registrar.unregister(number: number) }
        registered.removeAll()
    }

    /// Brings the registered hot keys in line with the catalog. While a
    /// shortcut recorder is open every key is released and `conflicts`
    /// keeps its last value; closing it registers them again.
    package func apply() {
        if registry.globalHotKeysSuspended {
            for number in registered.values { registrar.unregister(number: number) }
            registered.removeAll()
            return
        }
        let layout = registry.matchesQwertyPositions ? KeyCodeLayout.ansi : layout()
        var wanted: Set<GlobalHotKeyBinding> = []
        for (id, shortcuts) in allowedHotKeys() {
            for shortcut in shortcuts {
                guard let hotKey = CarbonHotKey(shortcut, layout: layout) else {
                    let name = id.rawValue
                    let keys = shortcut.displayString
                    logger.notice("global hot key \(name, privacy: .public): no key types \(keys, privacy: .public)")
                    continue
                }
                wanted.insert(GlobalHotKeyBinding(id: id, hotKey: hotKey))
            }
        }
        for (registration, number) in registered where !wanted.contains(registration) {
            registrar.unregister(number: number)
            registered[registration] = nil
        }
        var refused: Set<ActionID> = []
        // Two shortcuts can land on one physical key (a character the layout
        // lacks falls back to its ANSI key). An action already holding the
        // key keeps it; among new registrations, catalog order decides.
        var taken = Set(registered.keys.map(\.hotKey))
        let order = Dictionary(registry.descriptors.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        for registration in wanted.sorted(by: { order[$0.id, default: .max] < order[$1.id, default: .max] }) where registered[registration] == nil {
            let id = registration.id
            let hotKey = registration.hotKey
            guard !taken.contains(hotKey) else {
                refused.insert(id)
                let name = id.rawValue
                logger.notice("global hot key \(name, privacy: .public) refused: another global action uses the same key")
                continue
            }
            let number = nextNumber
            nextNumber += 1
            if registrar.register(hotKey, number: number) {
                registered[registration] = number
                taken.insert(hotKey)
            } else {
                refused.insert(id)
                let name = id.rawValue
                logger.notice("global hot key \(name, privacy: .public) refused: another app holds it")
            }
        }
        if conflicts != refused { conflicts = refused }
    }

    private func press(_ number: UInt32) {
        guard let id = registered.first(where: { $0.value == number })?.key.id else { return }
        registry.perform(id)
    }
}
