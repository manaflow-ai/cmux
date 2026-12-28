import AppKit
import CmuxNextAccounts
@testable import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextDesign
import CmuxNextHome
import CmuxNextHomeModel
@testable import CmuxNextPages
@testable import CmuxNextSettings
import CmuxNextTestSupport
import enum CmuxNextDaemon.DaemonError
import Foundation
import Testing
@testable import CmuxNextApp

/// Every security setting (`SettingsSchema.agentRefusedKeys` `.person`) needs the person at this Mac in the
/// app's own controls too: a page script, a posted click or an Accessibility press in the Settings page or
/// a menu changes none of them. Touch ID or the login password is the other way in, for a person whose
/// assistive technology presses controls with no click of the HID system.
@MainActor @Suite(.serialized) struct ProtectedSettingsPersonTests {
    @MainActor final class Owner: DeviceOwnerAuthenticating {
        var answer = OwnerAnswer.cancelled
        var reasons: [String] = []
        func authenticate(reason: String) async -> OwnerAnswer {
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
        var clock = ContinuousClock.now
        h.page.wideningGate.ownerPause = OwnerQuestionPause(now: { clock })
        let row = try #require(SettingsSchema.descriptor(for: ["agents", "trust", "autoTrust"]))
        let on: JSONValue = ["key": .string(row.id), "value": true]
        // The preview of a drag never asks.
        #expect(try await h.refused("cmux.settings.preview", on))
        #expect(owner.reasons.isEmpty)
        // A wrong finger, or macOS taking the question away, is no cancel: the person may try again at once.
        owner.answer = .failed
        #expect(try await h.refused("cmux.settings.set", on), "a failed Touch ID changed the setting")
        #expect(h.page.wideningGate.ownerWaits == nil && owner.reasons.count == 1)
        owner.reasons = []
        h.page.wideningGate.ownerPause = OwnerQuestionPause(now: { clock })
        owner.answer = .cancelled
        #expect(try await h.refused("cmux.settings.set", on), "a cancelled Touch ID changed the setting")
        #expect(owner.reasons.count == 1)
        #expect(owner.reasons.first?.contains(row.title) == true, "the question does not name the setting: \(owner.reasons)")
        #expect(row.storedValue(in: h.settings.snapshot.root) != .bool(true))
        // Any program can press again: a cancelled question does not come back at once.
        for _ in 0..<5 { #expect(try await h.refused("cmux.settings.set", on)) }
        #expect(owner.reasons.count == 1, "\(owner.reasons.count) questions, one after the other")
        // The card of a command shares that wait and says how much of it is left.
        clock += .seconds(3)
        #expect(h.page.wideningGate.ownerWaits?.contains(Duration.seconds(7).formatted(.units(allowed: [.seconds], width: .wide))) == true)
        clock += OwnerQuestionPause.first
        #expect(h.page.wideningGate.ownerWaits == nil)
        owner.answer = .yes
        #expect(try await !h.refused("cmux.settings.set", on))
        #expect(row.storedValue(in: h.settings.snapshot.root) == .bool(true))
        // The person's own click asks nothing more.
        #expect(try await !h.refused("cmux.settings.reset", ["key": .string(row.id)], gesture: true, person: true))
        #expect(owner.reasons.count == 2)
    }

    /// A dialog's or menu's write shares the page's wait: a cancelled question there is not asked again here, nor back.
    @Test func aWriteOutsideThePageSharesTheWait() async throws {
        let h = try await make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let owner = Owner()
        var clock = ContinuousClock.now
        let gate = h.page.wideningGate
        gate.ownerPause = OwnerQuestionPause(now: { clock })
        gate.answer(for: h.settings.personGate, in: { nil }, owner: { await owner.authenticate(reason: $0) })
        let join = try #require(SettingsSchema.descriptor(for: ["labs", "machineJoin"]))
        for _ in 0..<5 { await #expect(throws: SettingUserOnly.self) { try await h.settings.flip(join) } }
        #expect(owner.reasons.count == 1, "\(owner.reasons.count) questions, one after the other")
        clock += OwnerQuestionPause.first
        owner.answer = .yes
        try await h.settings.flip(join)
        #expect(owner.reasons.count == 2 && h.settings.isOn(join))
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

    /// SECURITY: the `--confirm` sheet comes up over whatever the person does: a Return or a Space they type for
    /// something else, or an Accessibility press, answers it with nothing.
    @Test func theConfirmSheetTakesNoKeyAndNoPress() throws {
        _ = NSApplication.shared
        let spec = UserOnlySettingConfirmation.spec(key: "chief.permissionMode", value: "bypassPermissions")
        #expect(spec.defaultButton == nil, "Return confirms")
        let confirm = try #require(spec.buttons.first { $0.title == ConfirmationStrings.userOnlySettingButton })
        #expect(confirm.personOnly, "a press that is not the person's click confirms")
    }

    /// The one write path asks for the person, so no dialog, switch or card of the app can go around the check.
    @Test func everyWriteOfAProtectedSettingAsksForThePerson() async throws {
        let h = try await make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        var asked = 0
        h.settings.personGate.ask = { _ in asked += 1; return false }
        for key in Self.keys {
            let row = try #require(SettingsSchema.descriptor(for: CmuxConfigFile.keyPath(from: key)))
            let value = row.defaultValue
            await #expect(throws: SettingUserOnly.self, "\(key)") { try await h.settings.setSetting(row, to: value, by: .user) }
            await #expect(throws: SettingUserOnly.self, "\(key)") { try await h.settings.resetSettings([row], by: .user) }
            await #expect(throws: SettingUserOnly.self, "\(key)") { try await h.settings.set(value ?? .null, at: row.path) }
        }
        #expect(asked >= Self.keys.count * 2)
        await #expect(throws: SettingUserOnly.self) { try await h.settings.resetAllSettings(by: .user) }
        #expect(h.settings.fileRoot == .object([:]), "\(h.settings.fileRoot)")
    }

    @Test func theDialogsThatWriteAProtectedSettingAskForThePerson() async throws {
        let h = try await make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        var asked: [String] = []
        var answer = false
        h.settings.personGate.ask = { asked.append($0); return answer }
        await #expect(throws: SettingUserOnly.self) { try await h.settings.allowSSHLinkHost("build.example.com") }
        let chief = HomeChiefOnboardingSettings { h.settings }
        await #expect(throws: SettingUserOnly.self) { try await chief.setMode(.manual) }
        #expect(asked.count == 2)
        #expect(h.settings.fileRoot == .object([:]))
        answer = true
        try await h.settings.allowSSHLinkHost("build.example.com")
        try await chief.setMode(.manual)
        #expect(SSHLinkHostsSetting().hosts(in: h.settings.snapshot.root) == ["build.example.com"])
        #expect(chief.mode == .manual)
        // Any other setting asks nothing.
        try await chief.setAutoRouteSubagents(true)
        #expect(asked.count == 4)
    }

    /// Settings' Undo, and Reset of a card, write protected settings too. The daemon knows what an undo changes: it
    /// refuses one that only says it is the person's (origin `user`) when a protected setting is in it.
    @Test func theHistoryOpsOfThePageNeedThePerson() async throws {
        let h = try await make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        var written: [String] = []
        var protected = true
        let history = SettingsHistoryPage(read: { nil }, write: { op, _, _, origin in
            if protected, origin != "app" { throw SettingUserOnly(key: "agents.trust.autoTrust", writer: .user) }
            written.append(op)
            return Data(#"{"keys":[],"history_revision":"1"}"#.utf8)
        }, settings: h.settings, writer: SettingsPageProvider.writer, personOnly: SettingsPageProvider.personOnly,
            person: { try await h.page.requirePerson($0, for: $1) })
        SettingsHistoryPage.ops.forEach { h.page.parts[$0] = history }
        for op in ["undo", "restore", "reset_group"] {
            #expect(try await h.refused("cmux.settings." + op, ["group": "agents", "revision": "1"]), "\(op)")
        }
        #expect(try await h.refused("cmux.settings.reset_keys", ["keys": ["agents.trust.autoTrust"]]))
        #expect(written.isEmpty, "\(written)")
        #expect(try await !h.refused("cmux.settings.undo", ["revision": "1"], gesture: true, person: true))
        #expect(try await !h.refused("cmux.settings.reset_keys", ["keys": ["agents.trust.autoTrust"]], gesture: true, person: true))
        protected = false
        #expect(try await !h.refused("cmux.settings.undo", ["revision": "1"]), "any other undo stays as free as it was")
        #expect(written == ["settings.undo", "settings.undo"])
    }

    /// Undo and Restore of the page can change several protected settings: the question names each of them, never
    /// a part of them.
    @Test func theQuestionAboutAnUndoNamesEachProtectedSetting() async throws {
        let h = try await make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let keys = Array(Self.keys.prefix(6))
        let titles = try keys.map { try #require(SettingsSchema.descriptor(for: CmuxConfigFile.keyPath(from: $0))).title }
        let refusal = DaemonError.command(cmd: "settings.undo", message: "", code: "settings.agent_refused",
                                          details: ["key": .string(keys[0]), "keys": .array(keys.map { .string($0) })], retryable: false)
        var asked: [[SettingDescriptor]?] = []
        let history = SettingsHistoryPage(read: { nil }, write: { _, _, _, origin in
            if origin != "app" { throw refusal }
            return Data(#"{"keys":[],"history_revision":"1"}"#.utf8)
        }, settings: h.settings, writer: SettingsPageProvider.writer, personOnly: SettingsPageProvider.personOnly, person: { asked.append($1) })
        _ = try await history.call("cmux.settings.undo", params: ["revision": "1"], context: PageCallContext(page: PageDescriptor.settings.id))
        #expect(asked.map { $0?.map(\.id) } == [keys])
        let question = SettingsSchema.protectedChangeReason(titles)
        #expect(titles.allSatisfy { question.contains($0) }, "\(question)")
    }

    /// The person's yes is for the undo they were asked about: the write after the question names the revision of the
    /// refusal, so a change made meanwhile makes the daemon refuse it, not undo something else.
    @Test func theUndoAfterTheQuestionIsTheOneAskedAbout() async throws {
        let h = try await make()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let refusal = DaemonError.command(cmd: "settings.undo", message: "", code: "settings.agent_refused",
                                          details: ["key": .string(Self.keys[0]), "revision": "41"], retryable: false)
        var sent: [[String: JSONValue]] = []
        let history = SettingsHistoryPage(read: { nil }, write: { _, params, _, origin in
            sent.append(try JSONDecoder().decode([String: JSONValue].self, from: params))
            if origin != "app" { throw refusal }
            return Data(#"{"keys":[],"history_revision":"43"}"#.utf8)
        }, settings: h.settings, writer: SettingsPageProvider.writer, personOnly: SettingsPageProvider.personOnly, person: { _, _ in })
        for (op, field) in [("undo", nil), ("restore", "revision"), ("reset_group", "group")] as [(String, String?)] {
            sent = []
            let params: JSONValue = field.map { .object([$0: "7"]) } ?? .object([:])
            _ = try await history.call("cmux.settings." + op, params: params, context: PageCallContext(page: PageDescriptor.settings.id))
            let own: [String: JSONValue] = field.map { [$0: "7"] } ?? [:]
            #expect(sent == [own, own.merging(["if_revision": "41"]) { $1 }], "\(op)")
        }
    }

    /// Putting saved values back (the first run's Skip, Undo of a keymap, the tour) is a write like any other.
    @Test func aRestoreOfAProtectedSettingAsksForThePerson() async throws {
        let h = try await make(#"{"computerUse":{"mode":"fullAccess"},"appearance":{"density":"cozy"}}"#)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let mode = ["computerUse", "mode"], density = ["appearance", "density"]
        var asked: [String] = []
        var answer = false
        h.settings.personGate.ask = { asked.append($0); return answer }
        let saved = try await h.settings.fileValues(at: [mode, density])
        #expect(try await !h.settings.restore(saved), "nothing differs: nothing is asked or written")
        #expect(asked.isEmpty)
        let now = #"{"computerUse":{"mode":"off"},"appearance":{"density":"compact"}}"#
        try Data(now.utf8).write(to: h.directory.appending(path: "cmux.json"))
        await #expect(throws: SettingUserOnly.self) { try await h.settings.restore(saved) }
        #expect(h.settings.fileRoot.value(at: mode) == "off")
        #expect(h.settings.fileRoot.value(at: density) == "cozy", "the rest goes back")
        answer = true
        #expect(try await h.settings.restore(saved))
        #expect(h.settings.fileRoot.value(at: mode) == "fullAccess")
        #expect(asked.count == 2)
    }
}
