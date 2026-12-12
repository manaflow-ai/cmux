import CmuxNextCompat
import CoreGraphics
import Foundation
import Testing
@testable import CmuxNextPhone

/// An element as the simulator's accessibility bridge answered it, recorded from a booted iOS 27
/// simulator (Settings > General > Keyboard) by reading each element's AXRole, AXLabel, AXValue,
/// AXIdentifier, AXFrame and AXChildren.
struct RecordedAXElement: SimulatorAXElement, Decodable {
    var role: String?
    var label: String?
    var recordedValue: String?
    var identifier: String?
    var recordedFrame: [Double]
    var pid: Int32?
    var objectID: UInt64?
    var children: [RecordedAXElement]

    enum CodingKeys: String, CodingKey {
        case role, label, identifier, pid, objectID, children
        case recordedValue = "value"
        case recordedFrame = "frame"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        role = try container.decodeIfPresent(String.self, forKey: .role)
        label = try container.decodeIfPresent(String.self, forKey: .label)
        recordedValue = try container.decodeIfPresent(String.self, forKey: .recordedValue)
        identifier = try container.decodeIfPresent(String.self, forKey: .identifier)
        recordedFrame = try container.decode([Double].self, forKey: .recordedFrame)
        pid = try container.decodeIfPresent(Int32.self, forKey: .pid)
        objectID = try container.decodeIfPresent(UInt64.self, forKey: .objectID)
        children = try container.decodeIfPresent([RecordedAXElement].self, forKey: .children) ?? []
    }

    init(role: String, label: String = "", frame: [Double], pid: Int32? = nil, objectID: UInt64? = nil,
         children: [RecordedAXElement] = []) {
        self.role = role
        self.label = label
        recordedFrame = frame
        self.pid = pid
        self.objectID = objectID
        self.children = children
    }

    var identity: SimulatorAXIdentity? {
        guard let pid, let objectID else { return nil }
        return SimulatorAXIdentity(pid: pid, objectID: objectID)
    }

    /// Switches answer a number (0 or 1) on the bridge; the recording keeps their text.
    var value: Any? {
        guard let recordedValue else { return nil }
        if let number = Int(recordedValue) { return NSNumber(value: number) }
        return recordedValue
    }

    var frame: CGRect {
        CGRect(x: recordedFrame[0], y: recordedFrame[1], width: recordedFrame[2], height: recordedFrame[3])
    }
}

/// A ``SimulatorAccessibilityReading`` that answers a fixed tree and counts its calls.
final class FakeSimulatorAccessibility: SimulatorAccessibilityReading {
    let tree: PhoneElement
    let hit: PhoneElement?
    let isAccessibilityAvailable: Bool
    private let asked = Mutex<[String]>([])
    var calls: [String] { asked.withLock { $0 } }

    init(tree: PhoneElement, hit: PhoneElement? = nil, available: Bool = true) {
        self.tree = tree
        self.hit = hit
        isAccessibilityAvailable = available
    }

    func accessibilityTree(of udid: String) async throws -> PhoneElement {
        asked.withLock { $0.append("tree \(udid)") }
        return tree
    }

    func accessibilityElement(at point: PhonePoint, of udid: String) async throws -> PhoneElement? {
        asked.withLock { $0.append("hit \(udid)") }
        return hit
    }
}

@Suite struct SimulatorAccessibilityTests {
    let sim = PhoneDeviceID(mode: .simulator, raw: "SIM-1")

    func recordedKeyboard() throws -> PhoneElement {
        let root = try JSONDecoder().decode(RecordedAXElement.self, from: try fixture("simulator-ax-keyboard"))
        return SimulatorAXTreeReader().read(root)
    }

    @Test func theRecordedTreeReadsAsShortRolesLabelsValuesAndPointFrames() throws {
        let tree = try recordedKeyboard()
        #expect(tree.role == "Application")
        #expect(tree.label == "Settings")
        #expect(tree.frame == PhoneRect(x: 0, y: 0, width: 402, height: 874))
        #expect(tree.flattened.count == 16)
        let back = try #require(tree.flattened.first { $0.identifier == "BackButton" })
        #expect(back.role == "Button")
        #expect(back.label == "General")
        #expect(back.frame.center == PhonePoint(x: 38, y: 84))
        // A switch's value is its state, as text.
        let haptics = try #require(tree.flattened.first { $0.label == "Haptic Feedback" })
        #expect(haptics.role == "CheckBox")
        #expect(haptics.value == "0")
        #expect(haptics.identifier == "KeyboardVisceral")
        #expect(tree.flattened.filter { $0.role == "CheckBox" }.count == 8)
    }

    @Test func aHitTestLandsOnTheSmallestElementUnderThePoint() throws {
        let tree = try recordedKeyboard()
        // The back button sits under a full-screen group listed after it; the smaller one wins.
        #expect(tree.element(at: PhonePoint(x: 30, y: 80))?.label == "General")
        let sound = try #require(tree.element(at: PhonePoint(x: 200, y: 560)))
        #expect(sound.label == "Sound")
        #expect(sound.children.isEmpty)
        // Between rows only the group and the app hold the point: the group is smaller.
        #expect(tree.element(at: PhonePoint(x: 5, y: 600))?.role == "Group")
        #expect(tree.element(at: PhonePoint(x: 500, y: 10)) == nil)
    }

    @Test func anElementListedInsideItselfIsReadOnce() {
        let looped = RecordedAXElement(role: "AXGroup", frame: [0, 0, 10, 10], pid: 7, objectID: 1)
        let root = RecordedAXElement(role: "AXApplication", frame: [0, 0, 10, 10], pid: 7, objectID: 1, children: [
            looped,
            RecordedAXElement(role: "AXButton", frame: [1, 1, 2, 2], pid: 7, objectID: 2),
        ])
        let tree = SimulatorAXTreeReader().read(root)
        #expect(tree.children.map(\.role) == ["Button"])
    }

    @Test func aRunawayTreeStopsAtTheElementBudget() {
        let row = RecordedAXElement(role: "AXStaticText", frame: [0, 0, 1, 1])
        let root = RecordedAXElement(role: "AXApplication", frame: [0, 0, 10, 10], children: Array(repeating: row, count: 50))
        #expect(SimulatorAXTreeReader(maxElements: 10).read(root).flattened.count == 10)
    }

    @Test func rolesWithoutThePrefixOrEmptyStillRead() {
        #expect(SimulatorAXTreeReader.shortRole("AXStaticText") == "StaticText")
        #expect(SimulatorAXTreeReader.shortRole("Custom") == "Custom")
        #expect(SimulatorAXTreeReader.shortRole(nil) == "Element")
        #expect(SimulatorAXTreeReader.text(NSAttributedString(string: "Hi")) == "Hi")
    }

    @Test func theSimulatorOffersTheTreeOnlyWhenTheBridgeLoaded() throws {
        let device = PhoneDevice(id: sim, name: "iPhone", model: "iPhone 17", osVersion: "iOS 27.0", state: .ready)
        let tree = try recordedKeyboard()
        let live = XcodePhoneBackend(runner: FakePhoneRunner(), hid: FakeSimulatorHID(),
                                     accessibility: FakeSimulatorAccessibility(tree: tree))
        #expect(live.capabilities(for: device).contains(.accessibility))
        let missing = XcodePhoneBackend(runner: FakePhoneRunner(), hid: FakeSimulatorHID(),
                                        accessibility: FakeSimulatorAccessibility(tree: tree, available: false))
        #expect(!missing.capabilities(for: device).contains(.accessibility))
        #expect(!XcodePhoneBackend(runner: FakePhoneRunner(), hid: FakeSimulatorHID()).capabilities(for: device).contains(.accessibility))
    }

    @MainActor @Test func phoneUIReadsTheBootedSimulatorsTree() async throws {
        let runner = FakePhoneRunner()
        runner.answer(["simctl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("simctl-list")))
        runner.answer(["devicectl", "list"], PhoneCommandResult(status: 1, stdout: Data()))
        let reader = FakeSimulatorAccessibility(tree: try recordedKeyboard())
        let backend = XcodePhoneBackend(runner: runner, hid: FakeSimulatorHID(), accessibility: reader)
        let phones = PhoneService(backend: backend, recorder: PhoneRecorder(backend: backend, root: temporaryFolder(), makeID: { "rec" }),
                                        scratch: temporaryFolder())
        let phone = try await phones.defaultDevice()
        let tree = try await phones.accessibilityTree(phone.id)
        #expect(tree.flattened.count == 16)
        #expect(reader.calls == ["tree \(phone.id.raw)"])
    }

    @Test func aHitTestTrustsTheSimulatorOnlyWhenItsAnswerHoldsThePoint() async throws {
        let tree = try recordedKeyboard()
        let heading = PhoneElement(role: "Heading", label: "Settings", frame: PhoneRect(x: 16, y: 120, width: 133, height: 42))
        let reader = FakeSimulatorAccessibility(tree: tree, hit: heading)
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), hid: FakeSimulatorHID(), accessibility: reader)
        // The bridge named a nearby heading: the tree decides.
        #expect(try await backend.accessibilityElement(at: PhonePoint(x: 30, y: 80), of: sim)?.label == "General")
        #expect(reader.calls == ["hit SIM-1", "tree SIM-1"])
        // Its answer holds the point: one round trip.
        #expect(try await backend.accessibilityElement(at: PhonePoint(x: 20, y: 130), of: sim) == heading)
    }

    @Test func realPhonesNeverReadTheSimulatorTree() async throws {
        let reader = FakeSimulatorAccessibility(tree: try recordedKeyboard())
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), accessibility: reader)
        // A real phone's tree comes from its driver; with none registered the call refuses and the bridge is never asked.
        await #expect(throws: PhoneError.unsupported(mode: .device, what: "input")) {
            try await backend.accessibilityTree(PhoneDeviceID(mode: .device, raw: "D"))
        }
        #expect(reader.calls.isEmpty)
    }

    /// The real bridge against a booted simulator, on a Mac that names one (`CMUX_PHONE_AX_SIMULATOR=<udid>`):
    /// CI hosts without a booted simulator skip it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_PHONE_AX_SIMULATOR"] != nil))
    func theBridgeReadsABootedSimulator() async throws {
        let udid = try #require(ProcessInfo.processInfo.environment["CMUX_PHONE_AX_SIMULATOR"])
        let kit = await SimulatorKitHID(developerDirectory: SimulatorKitHID.selectedDeveloperDirectory())
        #expect(kit.isAccessibilityAvailable)
        let tree = try await kit.accessibilityTree(of: udid)
        #expect(tree.role == "Application")
        #expect(tree.frame.width > 0)
        let center = try #require(tree.flattened.last { $0.frame.width > 0 && $0.frame.height > 0 }).frame.center
        #expect(try await kit.accessibilityElement(at: center, of: udid) != nil)
    }
}
