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

    @Test func aRunSaysWhetherThePersonPressedTheActionsOwnKey() throws {
        _ = NSApplication.shared
        let runs = Box()
        let registry = Self.registry(runs)
        // The key dispatcher's run carries the key context.
        #expect(registry.perform("test.new", invocation: ActionInvocation(keyContext: registry.context)))
        // A menu bar click: no key context, no key being dispatched.
        #expect(registry.perform("test.new"))
        // The palette's Return is a key, but not the action's own.
        let enter = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                  context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        registry.dispatchingInputEvent = { enter }
        #expect(registry.perform("test.new"))
        // The menu bar's key equivalent: the action's own key, run as a menu item.
        let commandT = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0,
                                                     context: nil, characters: "t", charactersIgnoringModifiers: "t", isARepeat: false, keyCode: 17))
        registry.dispatchingInputEvent = { commandT }
        #expect(registry.perform("test.new"))
        // Scripts and the CLI teach nobody.
        #expect(registry.perform("test.new", invocation: ActionInvocation(origin: .cli)))
        #expect(runs.value.map(\.0) == ["test.new", "test.new", "test.new", "test.new"])
        #expect(runs.value.map(\.1) == [true, false, false, true])
    }
}
