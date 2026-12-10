import AppKit
@testable import CmuxNextActions
import Testing

/// The key after the act (CMUX-2255): the registry says, after each of a person's runs, whether they pressed the
/// action's own key, and ``ShortcutHintRecord`` decides whether its key may show: at most 3 times per action, one
/// hint every 5 minutes, never again once the key was pressed.
@MainActor
@Suite struct ShortcutHintTests {
    static func defaults() -> UserDefaults {
        let name = "ShortcutHintTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name) ?? .standard
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func eachActionsKeyShowsAtMostThreeTimesAndOneHintEveryFiveMinutes() {
        let record = ShortcutHintRecord(defaults: Self.defaults())
        let start = Date(timeIntervalSince1970: 1_000_000)
        for n in 0..<3 {
            let at = start.addingTimeInterval(Double(n) * ShortcutHintRecord.minimumGap)
            #expect(record.mayShow("newTab", at: at))
            record.didShow("newTab", at: at)
            #expect(!record.mayShow("closeTab", at: at.addingTimeInterval(60)), "another hint waits 5 minutes")
        }
        #expect(!record.mayShow("newTab", at: start.addingTimeInterval(3_600)), "three times, then never")
        #expect(record.mayShow("closeTab", at: start.addingTimeInterval(3_600)))
    }

    @Test func pressingTheKeyEndsItsHintsForGood() {
        let record = ShortcutHintRecord(defaults: Self.defaults())
        record.learned("newTab")
        #expect(!record.mayShow("newTab", at: Date()))
        record.didShow("closeTab", at: Date(timeIntervalSince1970: 0))
        record.learned("closeTab")
        #expect(!record.mayShow("closeTab", at: Date()))
    }

    static func registry(_ runs: Box) -> ActionRegistry {
        let registry = ActionRegistry(catalog: [])
        registry.register(Action(id: "test.new", title: "New", shortcut: Shortcut("t", modifiers: [.command])) {})
        registry.onPersonRun = { id, byItsKey in runs.value.append((id.rawValue, byItsKey)) }
        return registry
    }

    final class Box { var value: [(String, Bool)] = [] }

    static func key(_ characters: String, _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        _ = NSApplication.shared
        return try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                                             context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                             isARepeat: false, keyCode: keyCode))
    }

    static func click() throws -> NSEvent {
        _ = NSApplication.shared
        return try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                               context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
    }

    @Test func aRunSaysWhetherThePersonPressedAKeyForIt() throws {
        let runs = Box()
        let registry = Self.registry(runs)
        let (commandT, enter, click) = (try Self.key("t", 17, .command), try Self.key("\r", 36), try Self.click())
        // The key dispatcher's run of a pressed key binding.
        registry.dispatchingInputEvent = { commandT }
        #expect(RegistryKeyBindings(registry).run(KeyBinding(keys: [], command: "test.new"), keyContext: registry.context))
        // The menu bar's key equivalent: the action's own key, run as a menu item.
        #expect(registry.perform("test.new"))
        // The palette's Return is a key, but not the action's own.
        registry.dispatchingInputEvent = { enter }
        #expect(registry.perform("test.new"))
        // A menu row picked with Return passes its facts as a key context: no key binding.
        #expect(registry.perform("test.new", invocation: ActionInvocation(keyContext: registry.context)))
        // A double-click that passes a key context (a file in the explorer) is no key.
        registry.dispatchingInputEvent = { click }
        #expect(registry.perform("test.new", invocation: ActionInvocation(keyContext: registry.context)))
        // A menu item chosen with the pointer runs after the menu's tracking, with no event.
        registry.dispatchingInputEvent = { nil }
        var picked = ActionInvocation()
        picked.menuPick = true
        #expect(registry.perform("test.new", invocation: picked))
        #expect(runs.value.map(\.0) == Array(repeating: "test.new", count: 6))
        #expect(runs.value.map(\.1) == [true, true, false, false, false, false])
    }

    @Test func runsThePersonDidNotMakeTeachNothing() throws {
        let runs = Box()
        let registry = Self.registry(runs)
        // The app's own run with no gesture under way (a page's message).
        #expect(registry.perform("test.new"))
        // Scripts, the CLI and a run naming an agent chat, even during a click.
        let click = try Self.click()
        registry.dispatchingInputEvent = { click }
        #expect(registry.perform("test.new", invocation: ActionInvocation(origin: .cli)))
        var byAgent = ActionInvocation()
        byAgent.callerAgentSession = "s1"
        #expect(registry.perform("test.new", invocation: byAgent))
        // A run a handler makes inside another run.
        registry.register(Action(id: "test.outer", title: "Outer") { _ = registry.perform("test.new") })
        #expect(registry.perform("test.outer"))
        #expect(runs.value.map(\.0) == ["test.outer"])
    }
}
