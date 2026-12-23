import CmuxNextSettings
import CmuxNextWakeups
import Foundation
import Testing
@testable import CmuxNextPhone
@testable import CmuxNextPhoneActions

/// iPhone Use's two connections (Cable over USB, Bluetooth): Cable's checklist and the one line saying which
/// connection a phone uses and why, Settings' JSON with both options, and the Cable checks' tool calls. The choice and
/// the parsing are cmux-phone-core's (`connection.rs`, tested there); the last tests run them through the app FFI.
@MainActor
@Suite struct IPhoneConnectionTests {
    typealias Status = IPhoneConnectionStatus

    static func status(_ connection: IPhoneConnectionKind, _ reason: Status.Reason, step: IPhoneCableStep? = nil,
                       preference: IPhoneConnectionPreference = .automatic, cableReady: Bool = false) -> Status {
        let at = step.flatMap { IPhoneCableStep.allCases.firstIndex(of: $0) } ?? (cableReady ? IPhoneCableStep.allCases.count : 0)
        let steps = IPhoneCableStep.allCases.enumerated().map { index, step in
            Status.StepRow(step: step, state: index < at ? .done : index == at ? .current : .todo)
        }
        return Status(connection: connection, preference: preference, reason: reason, step: step, cableReady: cableReady,
                      steps: steps, message: "message")
    }

    static let bluetoothReady = IPhoneBluetoothStatus(phone: nil, phoneName: "iPhone", next: nil, macName: "Mac")

    @Test func cablesChecklistIsXcodeTrustDeveloperModeThenDeveloperTools() {
        #expect(IPhoneCableStep.allCases == [.xcode, .trust, .developerMode, .developerTools])
        for step in IPhoneCableStep.allCases {
            #expect(!IPhoneConnectionStrings.title(step).isEmpty)
            #expect(!IPhoneConnectionStrings.detail(step).isEmpty)
        }
        // Trust and Developer Mode are the Bluetooth checklist's own steps, in the same words (keep it plugged in).
        #expect(IPhoneConnectionStrings.title(.trust) == IPhoneBluetoothStatusStrings.title(.trust))
        #expect(IPhoneConnectionStrings.detail(.trust) == IPhoneBluetoothStatusStrings.detail(.trust, macName: "Mac"))
        #expect(IPhoneConnectionStrings.detail(.developerMode) == IPhoneBluetoothStatusStrings.detail(.developerMode, macName: "Mac"))
    }

    /// The line says which connection is used and why, a different line for each cause.
    @Test func theLineNamesTheConnectionAndWhy() {
        let lines = [
            Self.status(.cable, .cableReady, cableReady: true),
            Self.status(.bluetooth, .cableStep, step: .xcode),
            Self.status(.bluetooth, .cableStep, step: .trust),
            Self.status(.bluetooth, .cableStep, step: .developerMode),
            Self.status(.bluetooth, .cableStep, step: .developerTools),
            Self.status(.bluetooth, .cableChecking, step: .developerMode),
            Self.status(.bluetooth, .cableNotAvailable),
            Self.status(.bluetooth, .chosen, preference: .bluetooth),
            Self.status(.cable, .chosen, preference: .cable, cableReady: true),
            Self.status(.cable, .chosen, step: .trust, preference: .cable),
            Self.status(.cable, .cableNotAvailable, preference: .cable),
        ].map(\.line)
        #expect(Set(lines).count == lines.count, "\(lines)")
        #expect(lines.allSatisfy { !$0.isEmpty })
        #expect(Self.status(.bluetooth, .cableStep, step: .developerMode).line == "Using Bluetooth: Developer Mode is off.")
    }

    /// Settings shows both options with what each needs, which one is used, and Cable's checklist.
    @Test func settingsListsBothOptionsAndMarksTheActiveOne() throws {
        let connection = Self.status(.bluetooth, .cableStep, step: .developerMode)
        guard case .object(let json) = IPhoneUsePage.connectionJSON(connection, bluetooth: Self.bluetoothReady),
              case .array(let options)? = json["options"] else { Issue.record("no options"); return }
        #expect(json["active"] == .string("bluetooth"))
        #expect(json["preference"] == .string("automatic"))
        #expect(json["reason"] == .string("cable_step"))
        #expect(json["line"] == .string(connection.line))
        let byID = Dictionary(uniqueKeysWithValues: options.compactMap { option -> (String, [String: JSONValue])? in
            guard case .object(let fields) = option, case .string(let id)? = fields["id"] else { return nil }
            return (id, fields)
        })
        #expect(options.count == 2)
        let cable = try #require(byID["cable"]), bluetooth = try #require(byID["bluetooth"])
        #expect(cable["active"] == .bool(false))
        #expect(bluetooth["active"] == .bool(true))
        #expect(bluetooth["ready"] == .bool(true))
        #expect(cable["needs"] == .string(IPhoneConnectionStrings.needs(.cable)))
        guard case .array(let steps)? = cable["steps"] else { Issue.record("no Cable steps"); return }
        let states = steps.compactMap { step -> String? in
            guard case .object(let fields) = step, case .string(let state)? = fields["state"] else { return nil }
            return state
        }
        #expect(states == ["done", "done", "current", "todo"])
        // The Bluetooth status keeps its own line and steps, and carries the connection.
        guard case .object(let status) = IPhoneUsePage.statusJSON(Self.bluetoothReady, connection: connection) else {
            Issue.record("no status"); return
        }
        #expect(status["connection"] == .object(json))
        guard case .object(let older) = IPhoneUsePage.statusJSON(Self.bluetoothReady) else { return }
        #expect(older["connection"] == .null)
    }

    @Test func phoneStatusReportsTheConnectionForAgents() {
        let fields = IPhoneConnectionAnswers.fields(Self.status(.bluetooth, .cableStep, step: .developerTools))
        #expect(fields["active"] == .string("bluetooth"))
        #expect(fields["reason"] == .string("cable_step"))
        #expect(fields["step"] == .string("developerTools"))
        #expect(fields["cable_ready"] == .bool(false))
        #expect(fields["message"] == .string("message"))
    }

    /// The phone service reads the person's `iphoneUse.connection` as it is now; no settings yet reads as Automatic.
    @Test func theSettingIsThePreference() {
        #expect(IPhoneUseActions.connectionPreference(nil) == .automatic)
        for connection in IPhoneUseConnection.allCases {
            var settings = IPhoneUseSettings()
            settings.connection = connection
            #expect(IPhoneUseActions.connectionPreference(settings).rawValue == connection.rawValue)
        }
    }

    /// The app offers Bluetooth alone until the Cable driver joins, so Automatic can't pick Cable yet.
    @Test func noCableDriverIsRegisteredYet() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "iphone-connection-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = PhoneService(backend: XcodePhoneBackend(runner: FakePhoneRunner()), recordings: folder.appending(path: "recordings"),
                                   scratch: folder.appending(path: "scratch"))
        #expect(!service.hasCableDriver)
        #expect(!service.cableDriverReady("00008140-0000000000000001"), "no Cable driver: Automatic is Bluetooth")
        #expect(service.connectionStatus == nil, "nothing read yet")
    }

    /// Automatic counts on Cable only when its driver answered ready for that phone: a driver that is missing, needs
    /// setup or is unavailable leaves the phone on Bluetooth, and Bluetooth's readiness never stands in for it.
    @Test func cableCountsOnlyWhenItsDriverIsReady() {
        #expect(!IPhoneConnectionKind.cableDriverReady([:]))
        #expect(!IPhoneConnectionKind.cableDriverReady(["bluetooth": .ready]))
        #expect(!IPhoneConnectionKind.cableDriverReady(["cable": .needsSetup("Open Xcode once.")]))
        #expect(!IPhoneConnectionKind.cableDriverReady(["cable": .unavailable("No Xcode.")]))
        #expect(IPhoneConnectionKind.cableDriverReady(["cable": .ready]))
    }

    /// An absent or untrusted phone is asked nothing but devicectl's version; a trusted one its details and its
    /// developer disk image, and the list only when the details can't be read.
    @Test func cableChecksAskOnlyWhatTheyCanRead() async {
        let runner = FakePhoneRunner()
        runner.answer(["devicectl", "--version"], PhoneCommandResult(status: 0, stdout: Data("699.4\n".utf8)))
        let reader = IPhoneCableReader(runner: runner, work: BackgroundWork(label: "test.cable"),
                                       framework: URL(fileURLWithPath: "/nonexistent/CoreDevice.framework"))
        let none = await reader.read(udid: nil, trusted: nil, developerMode: nil)
        #expect(none.trusted == false)
        #expect(none.devicectlVersion == "699.4\n")
        #expect(!none.coreDeviceFramework)
        _ = await reader.read(udid: "U", trusted: false, developerMode: nil)
        #expect(runner.runs.allSatisfy { $0 == ["devicectl", "--version"] })

        runner.answer(["devicectl", "device", "info", "details"], PhoneCommandResult(status: 1, stderr: "locked"))
        let locked = await reader.read(udid: "U", trusted: true, developerMode: true)
        #expect(locked.details == nil)
        #expect(locked.lockdownDeveloperMode == true)
        let asked = runner.runs.map { $0.prefix(4).joined(separator: " ") }
        #expect(asked.contains("devicectl device info details"))
        #expect(asked.contains("devicectl device info ddiServices"))
        #expect(asked.contains("devicectl list devices --json-output"))
        #expect(runner.runs.contains { $0.contains("--device") && $0.contains("U") })
    }

    // MARK: Through the app FFI (a stale pinned FFI answers nil: these then fail like the base's other rules tests).

    static func fixture(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../../../../cmux-tui/crates/cmux-phone-core/tests/fixtures")
        return try String(contentsOf: root.appending(path: name), encoding: .utf8)
    }

    @Test func aReadyPhoneUsesCableOnceTheDriverIsThere() throws {
        var readings = IPhoneConnectionRules.Readings()
        readings.coreDeviceFramework = true
        readings.devicectlVersion = "699.4"
        readings.trusted = true
        readings.details = try Self.fixture("devicectl-details-cable.json")
        readings.ddiServices = try Self.fixture("devicectl-ddi-services.json")
        readings.udid = "00008140-0000000000000001"
        let facts = try #require(IPhoneConnectionRules.facts(readings))
        #expect(facts == IPhoneCableFacts(xcode: true, trusted: true, developerMode: true, developerTools: true))
        let without = try #require(IPhoneConnectionRules.status(facts, preference: .automatic, cableDriver: false))
        #expect(without.connection == .bluetooth)
        #expect(without.reason == .cableNotAvailable)
        let with = try #require(IPhoneConnectionRules.status(facts, preference: .automatic, cableDriver: true))
        #expect(with.connection == .cable)
        #expect(with.steps.allSatisfy { $0.state == .done })
        let off = IPhoneCableFacts(xcode: true, trusted: true, developerMode: false)
        let bluetooth = try #require(IPhoneConnectionRules.status(off, preference: .automatic, cableDriver: true))
        #expect(bluetooth.connection == .bluetooth)
        #expect(bluetooth.reason == .cableStep)
        #expect(bluetooth.step == .developerMode)
        #expect(bluetooth.line == "Using Bluetooth: Developer Mode is off.")
    }
}
