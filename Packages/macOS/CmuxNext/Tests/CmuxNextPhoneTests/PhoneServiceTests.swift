import Foundation
import Testing
@testable import CmuxNextPhone

@MainActor
@Suite struct PhoneServiceTests {
    final class Inbox: PhoneFeedbackSink {
        var clips: [PhoneFeedbackClip] = []
        func send(_ clip: PhoneFeedbackClip) async throws { clips.append(clip) }
    }

    func service(_ runner: FakePhoneRunner) throws -> PhoneService {
        runner.answer(["simctl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("simctl-list")))
        runner.answer(["devicectl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("devicectl-list")))
        let backend = XcodePhoneBackend(runner: runner)
        return PhoneService(backend: backend, recorder: PhoneRecorder(backend: backend, root: temporaryFolder(), makeID: { "rec" }),
                            scratch: temporaryFolder())
    }

    @Test func theDefaultPhoneIsTheReadySimulator() async throws {
        let phone = try await service(FakePhoneRunner()).defaultDevice()
        #expect(phone.name == "iPhone 18 Pro")
    }

    @Test func inputDuringARecordingIsLoggedThenSentAsFeedback() async throws {
        let runner = FakePhoneRunner()
        let phones = try service(runner)
        let inbox = Inbox()
        phones.feedbackSink = inbox
        let phone = try await phones.defaultDevice()
        try await phones.startRecording(phone.id)
        #expect(phones.recording != nil)
        try await phones.send(.openURL(URL(string: "myapp://cart")!), to: phone.id)
        let clip = try await phones.sendFeedback(notes: "cart is empty")
        #expect(phones.recording == nil)
        #expect(clip.recording.events.map(\.detail) == ["myapp://cart"])
        #expect(clip.recording.notes == "cart is empty")
        #expect(inbox.clips == [clip])
    }

    @Test func inputTheDeviceCannotTakeFailsBeforeAnyCommandRuns() async throws {
        let runner = FakePhoneRunner()
        let phones = try service(runner)
        let real = PhoneDeviceID(mode: .device, raw: "00008140-0000000000000001")
        await #expect(throws: PhoneError.unsupported(mode: .device, what: "open-url")) {
            try await phones.send(.openURL(URL(string: "https://cmux.com")!), to: real)
        }
        #expect(!runner.runs.contains { $0.contains("openurl") })
    }

    @Test func everyChangeBumpsTheChangeCountSoTabsRefreshOnEvents() async throws {
        let phones = try service(FakePhoneRunner())
        let phone = try await phones.defaultDevice()
        let before = phones.changeCount
        try await phones.send(.pasteboard("x"), to: phone.id)
        try await phones.boot(phone.id)
        #expect(phones.changeCount == before + 2)
    }

    @Test func framesAreOneFilePerDevice() async throws {
        let phones = try service(FakePhoneRunner())
        let phone = try await phones.defaultDevice()
        let first = try await phones.frame(phone.id)
        let second = try await phones.frame(phone.id)
        #expect(first == second)
        #expect(first.lastPathComponent == "frame-sim-6A05764C-FFD1-4B40-AA2E-AD27ADAC7A56.png")
    }

    @Test func phoneElementCountFlattenedAndSortedJSONMatchTreeOrder() async throws {
        let rect = PhoneRect(x: 0, y: 0, width: 10, height: 10)
        let leafA = PhoneElement(role: "Button", label: "A", frame: rect)
        let leafB = PhoneElement(role: "StaticText", label: "B", frame: rect)
        let group = PhoneElement(role: "Group", label: "G", frame: rect, children: [leafA, leafB])
        let tree = PhoneElement(role: "Window", label: "Root", frame: rect, children: [group])
        #expect(tree.elementCount == 4)
        #expect(tree.flattened.map(\.label) == ["Root", "G", "A", "B"])
        let json = try await tree.encodedSortedJSON()
        let decoded = try JSONDecoder().decode(PhoneElement.self, from: Data(json.utf8))
        #expect(decoded == tree)
    }

    @Test func encodedDeviceListJSONProducesSortedKeyRows() async throws {
        let phones = try service(FakePhoneRunner())
        let devices = try await phones.devices()
        let encoded = try await phones.encodedDeviceListJSON(devices)
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [[String: Any]])
        #expect(parsed.count == devices.count)
        let first = try #require(parsed.first)
        #expect(first["id"] as? String == devices[0].id.description)
        #expect(first["name"] as? String == devices[0].name)
        #expect(first["ready"] as? Bool == devices[0].state.isReady)
        #expect(first["capabilities"] as? [String] == phones.capabilities(devices[0]).names)
        let keyOrder = try #require(encoded.range(of: #""capabilities""#)).lowerBound
            < (try #require(encoded.range(of: #""id""#)).lowerBound)
        #expect(keyOrder)
    }
}
