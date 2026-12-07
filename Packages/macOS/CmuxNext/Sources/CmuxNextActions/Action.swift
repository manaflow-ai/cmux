import Foundation
#if canImport(AppKit)
public import AppKit
#endif

/// Stable identifier for an action, e.g. `view.toggleSidebar`.
///
/// IDs are the contract shared by the palette, menus, shortcuts, the settings
/// file, and the debug socket, so never rename one without a migration.
public nonisolated struct ActionID: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }

    public var description: String { rawValue }

    /// Whether running this action opens a new tab/window that accepts rapid Cmd-T type-ahead transfer.
    public var opensNewTab: Bool {
        Self.newTabActions.contains(self)
    }

    private static let newTabActions: Set<ActionID> = [
        "newTab", "newTabPage", "newTab.default",
        "newTab.toRight", "newTab.afterCurrent", "newTab.atStart", "newTab.atEnd", "newWindow",
    ]
}

/// A key equivalent plus modifiers. `key` uses NSMenuItem key-equivalent
/// semantics: a lowercase character, or a function-key character.
public nonisolated struct Shortcut: Hashable, Sendable {
    public let key: String
    public let modifiers: NSEvent.ModifierFlags

    public init(_ key: String, modifiers: NSEvent.ModifierFlags = [.command]) {
        self.key = key.lowercased()
        self.modifiers = modifiers.intersection(Self.relevantModifiers)
    }

    /// Modifiers that participate in matching; caps lock, fn, and numeric pad
    /// flags are ignored.
    static let relevantModifiers: NSEvent.ModifierFlags = [.command, .shift, .option, .control]

    /// Whether a key-down event triggers this shortcut.
    public func matches(_ event: NSEvent, qwerty: Bool = false) -> Bool {
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags.intersection(Self.relevantModifiers)
        guard flags == modifiers else { return false }
        if let position = Self.qwertyKey(for: event, qwerty: qwerty) { return position == key }
        // `charactersIgnoringModifiers` keeps shift applied for letters on
        // some layouts, so compare lowercased.
        return event.charactersIgnoringModifiers?.lowercased() == key
    }

    // `NSEvent.ModifierFlags` is not Hashable; hash its raw value.
    public static func == (lhs: Shortcut, rhs: Shortcut) -> Bool {
        lhs.key == rhs.key && lhs.modifiers.rawValue == rhs.modifiers.rawValue
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(key)
        hasher.combine(modifiers.rawValue)
    }
}

/// One user-invocable command. Every entrypoint (palette, menu, shortcut,
/// debug socket) resolves to the same `handler`.
public struct Action: Identifiable {
    public let id: ActionID
    public var title: String
    public var keywords: [String]
    public var shortcut: Shortcut?
    public var isEnabled: @MainActor () -> Bool
    public var handler: @MainActor () -> Void
    /// Handler for argument-taking actions: the text typed into the palette's
    /// inline entry, the item picked from a nested list, or the digit of a
    /// numbered shortcut family. Nil means the action takes no argument and
    /// `handler` runs instead.
    public var argumentHandler: (@MainActor (String) -> Void)?
    /// Typed handler: receives the target and every collected argument.
    /// Takes precedence over `argumentHandler` and `handler` when set.
    public var invoke: (@MainActor (ActionInvocation) -> Void)?
    /// The pipeline handler (``ActionRegistry/bindEffect(_:isEnabled:effect:)``): applies the visible change
    /// and returns the rest as an ``ActionEffect`` the registry settles. Takes precedence over every
    /// other handler when set.
    public var effect: (@MainActor (ActionInvocation) -> ActionEffect)?
    /// Why the action cannot run right now (for example "needs daemon
    /// capability tab-groups-v1"), or nil when it can. A non-nil reason
    /// disables the action everywhere and is reported by `action.run`.
    public var unavailableReason: (@MainActor () -> String?)?
    /// Why the action cannot run on this invocation's target (for example
    /// "Add a second column first" for a screen's only column), or nil. A
    /// context menu shows it on the disabled item; `perform` refuses with it.
    public var targetUnavailableReason: (@MainActor (ActionInvocation) -> String?)?
    /// The title for this invocation's target in a context menu (Pin Tab
    /// or Unpin Tab for a toggle), or nil for the catalog title.
    public var targetTitle: (@MainActor (ActionInvocation) -> String?)?
    /// Whether a toggle is on for this invocation's target (a context menu
    /// checks its row), or nil for a plain row.
    public var targetState: (@MainActor (ActionInvocation) -> Bool?)?
    /// Whether a toggle is on for the focused object, read without refusing
    /// anything; the palette row then shows a check. Nil for a plain row.
    public var paletteState: (@MainActor () -> Bool)?
    /// Whether `paletteState` is an on/off setting's (a cmux.json key or a Debug switch that a run
    /// flips), so its palette row flips in place like a Settings row
    /// (`ActionTargetTitles.setPaletteSettingState`). A preset or choice with a state (Density: Compact)
    /// is not: its run picks one value and closes the palette.
    public var paletteStateIsSetting = false
    /// Why the palette row cannot run for the focused object, read without refusing anything; the
    /// row is then disabled with it. Nil (or nil returned) for a row that runs.
    public var paletteUnavailableReason: (@MainActor () -> String?)?
    /// The current value of this action's choices argument for a target (a
    /// context menu's choices submenu checks it); nil defers to the registry's `choiceState`.
    public var choiceState: (@MainActor (ActionTargetRef?) -> String?)?
    /// The palette row's title for the focused object (Hide Tab Bar or Show
    /// Tab Bar), or nil for the catalog title. Search still matches keywords.
    public var paletteTitle: (@MainActor () -> String?)?
    /// Whether this invocation's target leaves the row out of a context
    /// menu (Remove Icon on an object without an icon). The palette, the
    /// CLI and MCP still offer the action.
    public var targetHidden: (@MainActor (ActionInvocation) -> Bool)?
    /// Whether every menu leaves this row out now: the menu bar and right-click menus (the space
    /// rows while the person has one space, ``ActionTargetVisibility/hideFromMenus(_:in:when:)``).
    /// The palette, keys, the CLI and MCP still offer the action.
    public var menuHidden: (@MainActor () -> Bool)?
    /// The index the registry's run timing records this action's runs under, interned when it was
    /// registered (``ActionRunTiming/intern(_:)``); 0 before.
    public internal(set) var timingIndex: UInt32 = 0

    public init(
        id: ActionID,
        title: String,
        keywords: [String] = [],
        shortcut: Shortcut? = nil,
        isEnabled: @escaping @MainActor () -> Bool = { true },
        argumentHandler: (@MainActor (String) -> Void)? = nil,
        invoke: (@MainActor (ActionInvocation) -> Void)? = nil,
        unavailableReason: (@MainActor () -> String?)? = nil,
        handler: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.title = title
        self.keywords = keywords
        self.shortcut = shortcut
        self.isEnabled = isEnabled
        self.argumentHandler = argumentHandler
        self.invoke = invoke
        self.unavailableReason = unavailableReason
        self.handler = handler
    }

    /// Runs the most specific handler for `invocation`; returns what its synchronous part did
    /// (``ActionEffect/done`` for every handler but ``effect``).
    func run(_ invocation: ActionInvocation) -> ActionEffect {
        if let effect { return effect(invocation) }
        if let invoke {
            invoke(invocation)
        } else if let argumentHandler, let argument = invocation.legacyArgument {
            argumentHandler(argument)
        } else {
            handler()
        }
        return .done
    }

    /// A copy of this action under another ID (used to fold legacy IDs into
    /// their canonical catalog ID).
    func withID(_ newID: ActionID) -> Action {
        Action(
            id: newID,
            title: title,
            keywords: keywords,
            shortcut: shortcut,
            isEnabled: isEnabled,
            argumentHandler: argumentHandler,
            invoke: invoke,
            unavailableReason: unavailableReason,
            handler: handler
        ).withEffect(effect)
    }

    /// This action with the parts the app's rules gave `placeholder` (a target reason, a title or state, menu and
    /// palette visibility: `ActionTargetReasons`, `ActionTargetTitles`, `ActionTargetVisibility`) where it has none.
    /// What runs the action (its handlers, `isEnabled`, its own unavailable reason, its effect) stays this action's.
    func keepingRules(of placeholder: Action) -> Action {
        var copy = self
        copy.targetUnavailableReason = targetUnavailableReason ?? placeholder.targetUnavailableReason
        copy.targetTitle = targetTitle ?? placeholder.targetTitle
        copy.targetState = targetState ?? placeholder.targetState
        if paletteState == nil, let state = placeholder.paletteState {
            (copy.paletteState, copy.paletteStateIsSetting) = (state, placeholder.paletteStateIsSetting)
        }
        copy.paletteUnavailableReason = paletteUnavailableReason ?? placeholder.paletteUnavailableReason
        copy.choiceState = choiceState ?? placeholder.choiceState
        copy.paletteTitle = paletteTitle ?? placeholder.paletteTitle
        copy.targetHidden = targetHidden ?? placeholder.targetHidden
        copy.menuHidden = menuHidden ?? placeholder.menuHidden
        return copy
    }

    /// This action with `effect` as its pipeline handler.
    func withEffect(_ effect: (@MainActor (ActionInvocation) -> ActionEffect)?) -> Action {
        var copy = self
        copy.effect = effect
        return copy
    }
}
