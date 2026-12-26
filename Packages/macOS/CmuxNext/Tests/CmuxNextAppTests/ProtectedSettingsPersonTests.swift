import AppKit
@testable import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextDesign
import CmuxNextPages
@testable import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextApp

/// Every security setting (`SettingsSchema.agentRefusedKeys` `.person`) needs the person at this Mac in the
/// app's own controls too: a page script, a posted click or an Accessibility press in the Settings page or
/// a menu changes none of them. Touch ID or the login password is the other way in, for a person whose
/// assistive technology presses controls with no click of the HID system.
@MainActor @Suite(.serialized) struct ProtectedSettingsPersonTests {
    @MainActor final class Owner: DeviceOwnerAuthenticating {
        var answer = false
        var reasons: [String] = []
        func authenticate(reason: String) async -> Bool {
            reasons.append(reason)
            return answer
        }
    }

    @MainActor struct Harness {
        let page: SettingsPageProvider
        let settings: SettingsController
        let directory: URL

        /// Whether `op` was refused as not the person's. `person`: the gesture is the person's own click.
        func refused(_ op: String, _ params: JSONValue, gesture: Bool = false, person: Bool = false) async throws -> Bool {
            page.personBacksGesture = { _ in person }
            let context = PageCallContext(page: PageDescriptor.settings.id, userGesture: gesture, gestureEvent: gesture ? 100 : nil)
            do {
                _ = try await page.call(op, params: params, context: context)
                return false
            } catch let error as PageError where error.code == PageNativeOp.userOnlyCode {
                return true
            }
        }
    }

    static let keys = SettingsSchema.agentRefusedKeys.filter { $0.value == .person }.map(\.key).sorted()

    private func make(_ text: String = "{}") async throws -> Harness {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-protected-settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "cmux.json")
        try Data(text.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
            managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        return Harness(page: SettingsPageProvider(settings: settings), settings: settings, directory: directory)
    }

    @Test func everyProtectedSettingNeedsThePersonsOwnInputInThePage() async throws {
        let h = try await make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        #expect(Self.keys.count > 38)
        for key in Self.keys {
            #expect(try await h.refused("cmux.settings.reset", ["key": .string(key)]), "a call with no click reset \(key)")
            #expect(try await h.refused("cmux.settings.reset", ["key": .string(key)], gesture: true), "a posted click reset \(key)")
            #expect(try await !h.refused("cmux.settings.reset", ["key": .string(key)], gesture: true, person: true), "\(key)")
        }
        #expect(try await h.refused("cmux.settings.set", ["key": "agents.trust.autoTrust", "value": true]))
        #expect(try await h.refused("cmux.settings.preview", ["key": "agents.trust.autoTrust", "value": true]))
        // Every other row still takes any interaction with the page.
        #expect(try await !h.refused("cmux.settings.set", ["key": "appearance.density", "value": "comfortable"]))
    }

    @Test func aFolderOfAProtectedListNeedsThePersonBeforeThePicker() async throws {
        let h = try await make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        var opened = 0
        h.page.pickFolders = { opened += 1; return ["/tmp/other"] }
        for key in ["agents.trust.projectRoots", "agents.additionalDirectories"] {
            #expect(try await h.refused("cmux.settings.folders.add", ["key": .string(key)]), "\(key)")
        }
        #expect(opened == 0, "the picker opened for a call that was not the person's")
        #expect(try await !h.refused("cmux.settings.folders.add", ["key": "agents.trust.projectRoots"], gesture: true, person: true))
        #expect(opened == 1)
    }

    @Test func touchIDOrThePasswordIsTheOtherWayIn() async throws {
        let h = try await make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let owner = Owner()
        h.page.ownerConfirm = owner
        let row = try #require(SettingsSchema.descriptor(for: ["agents", "trust", "autoTrust"]))
        let on: JSONValue = ["key": .string(row.id), "value": true]
        // The preview of a drag never asks.
        #expect(try await h.refused("cmux.settings.preview", on))
        #expect(owner.reasons.isEmpty)
        #expect(try await h.refused("cmux.settings.set", on), "a cancelled Touch ID changed the setting")
        #expect(owner.reasons.count == 1)
        #expect(owner.reasons.first?.contains(row.title) == true, "the question does not name the setting: \(owner.reasons)")
        #expect(row.storedValue(in: h.settings.snapshot.root) != .bool(true))
        owner.answer = true
        #expect(try await !h.refused("cmux.settings.set", on))
        #expect(row.storedValue(in: h.settings.snapshot.root) == .bool(true))
        // The person's own click asks nothing more.
        #expect(try await !h.refused("cmux.settings.reset", ["key": .string(row.id)], gesture: true, person: true))
        #expect(owner.reasons.count == 2)
    }

    /// The Customizations menu and the palette toggle through `palette.toggleSetting`.
    @Test func aMenuPressWithNoClickOfThePersonChangesNothing() async throws {
        _ = NSApplication.shared
        let h = try await make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.settings = h.settings
        func toggle(_ key: String) async {
            let work = services.registry.capturingWork {
                _ = services.registry.perform("palette.toggleSetting", invocation: ActionInvocation(
                    arguments: ["setting": .string(key), "on": .bool(true)], origin: .user))
            }
            for task in work { _ = await task.value }
        }
        let join = try #require(SettingsSchema.descriptor(for: ["labs", "machineJoin"]))
        let badges = try #require(SettingsSchema.descriptor(for: CmuxConfigSnapshot.agentBadgesPath))
        await toggle(join.id)
        await toggle(badges.id)
        #expect(join.storedValue(in: h.settings.snapshot.root) == nil, "the menu turned \(join.id) on with no click")
        #expect(badges.storedValue(in: h.settings.snapshot.root) == .bool(true))
    }

    /// Each control that can change any setting asks for the person before a security setting, and for no other.
    @Test func theGenericControlsAskForThePerson() async throws {
        let h = try await make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let join = try #require(SettingsSchema.descriptor(for: ["labs", "machineJoin"]))
        let badges = try #require(SettingsSchema.descriptor(for: CmuxConfigSnapshot.agentBadgesPath))
        var asked: [String] = []
        var answer = false
        h.settings.personGate.ask = { asked.append($0); return answer }
        await #expect(throws: SettingUserOnly.self) { try await h.settings.commitPreview(join, .bool(true)) }
        await #expect(throws: SettingUserOnly.self) { try await h.settings.flip(join) }
        #expect(!h.settings.isOn(join))
        answer = true
        try await h.settings.commitPreview(join, .bool(true))
        #expect(h.settings.isOn(join))
        answer = false
        let groups = SettingsSchema.quickToggleGroups(developerTools: true)
        await #expect(throws: SettingUserOnly.self) { try await h.settings.turnAllOff(in: groups) }
        #expect(h.settings.isOn(join))
        #expect(asked.count == 4)
        #expect(asked.allSatisfy { $0.contains(join.title) }, "\(asked)")
        try await h.settings.flip(badges)
        #expect(h.settings.isOn(badges))
        #expect(asked.count == 4)
    }

    /// A menu's choice counts by the event AppKit dispatches with it: menu tracking hides it from the monitor.
    @Test func aMenuChoiceCountsByItsOwnEvent() throws {
        let now = ProcessInfo.processInfo.systemUptime
        func event(_ type: NSEvent.EventType, _ time: TimeInterval) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: time, windowNumber: 0,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        }
        let person = PersonInputLedger(check: { _ in true }), poster = PersonInputLedger(check: { _ in false })
        #expect(try person.backsChoice(event(.leftMouseUp, now)))
        #expect(!person.backsChoice(nil))
        #expect(try !person.backsChoice(event(.leftMouseUp, now - 5)), "an old click")
        #expect(try !person.backsChoice(event(.mouseMoved, now)), "a move is no choice")
        #expect(try !poster.backsChoice(event(.leftMouseUp, now)))
        var byPerson = false
        let mixed = PersonInputLedger(check: { _ in byPerson })
        mixed.record(try event(.leftMouseUp, now))
        byPerson = true
        #expect(try !mixed.backsChoice(event(.leftMouseUp, now - 0.2)), "someone else's click came after it")
    }
}
