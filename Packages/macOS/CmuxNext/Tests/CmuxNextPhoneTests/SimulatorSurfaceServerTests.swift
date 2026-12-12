import Foundation
import Testing
@testable import CmuxNextPhone

/// The Mac side of a phone streaming a simulator (cmux-mobile-host `surface.rs`).
@MainActor
@Suite struct SimulatorSurfaceServerTests {
    func service(live: SimulatorKitHID? = nil) -> PhoneService {
        PhoneService(backend: XcodePhoneBackend(runner: FakePhoneRunner()), recordings: temporaryFolder(),
                     scratch: temporaryFolder(), live: live)
    }

    @Test func onlyABootedSimulatorStreams() async {
        let real = SimulatorSurfaceServer(service: service(), device: PhoneDeviceID(mode: .device, raw: "PHONE"))
        await #expect(throws: SimulatorSurfaceServer.Failure.self) { _ = try await real.start() }
        // No SimulatorKit (no Xcode, or one whose SimulatorKit does not load): refused with a reason, never a crash.
        let noKit = SimulatorSurfaceServer(service: service(live: SimulatorKitHID(developerDirectory: "/nonexistent")),
                                           device: PhoneDeviceID(mode: .simulator, raw: "SIM-1"))
        await #expect(throws: SimulatorSurfaceServer.Failure.self) { _ = try await noKit.start() }
    }

    /// `xcode-select` naming the Command Line Tools (no SimulatorKit) left the phone's simulator tab on "this Xcode
    /// gives no live simulator screen" with Xcode installed (2026-12-09): the installed Xcode is used instead.
    @Test func commandLineToolsSelectedStillFindsXcode() {
        let xcode = "/Applications/Xcode.app/Contents/Developer"
        let tools = "/Library/Developer/CommandLineTools"
        func pick(_ env: [String: String] = [:], apps: [String] = ["Xcode.app"], kits: [String]) -> String {
            let have = Set(kits.map { "\($0)/../SharedFrameworks/SimulatorKit.framework" })
            return SimulatorKitHID.developerDirectory(environment: env, selectLink: { tools }, applications: { apps },
                                                      exists: have.contains)
        }
        #expect(pick(kits: [xcode]) == xcode)
        // Only a versioned Xcode installed (fleet Macs: Xcode_27.2.app): that one.
        let versioned = "/Applications/Xcode_27.2.app/Contents/Developer"
        #expect(pick(apps: ["Safari.app", "Xcode_27.2.app"], kits: [versioned]) == versioned)
        // A selected Xcode with SimulatorKit is kept; with no Xcode at all, the selection stands.
        let beta = "/Applications/Xcode-beta.app/Contents/Developer"
        #expect(pick(["DEVELOPER_DIR": beta], kits: [xcode, beta]) == beta)
        #expect(pick(apps: [], kits: []) == tools)
    }

    /// The bytes cmux-mobile-host writes and reads (`SourceFrame::encode`, `SourceDeframer`).
    @Test func sf1MatchesHostd() throws {
        var wire = SurfaceSourceWire()
        // hostd's `encode {idr, kbps}` line, then an access unit as the Rust side frames one.
        let json = Data(#"{"idr":true,"kbps":2500,"t":"encode"}"#.utf8)
        var bytes = Data([1]) + withUnsafeBytes(of: UInt32(json.count).bigEndian) { Data($0) } + json
        bytes += Data([2, 0, 0, 0, 13, 1, 0, 0, 0, 0, 0, 0, 0, 42, 0, 0, 0, 1])
        wire.append(bytes.prefix(3))
        #expect(try wire.next() == nil)
        wire.append(bytes.dropFirst(3))
        #expect(try wire.next() == .json(["t": .string("encode"), "idr": .bool(true), "kbps": .number(2500)]))
        #expect(try wire.next() == .accessUnit(idr: true, captureMicros: 42, annexB: Data([0, 0, 0, 1])))
        #expect(try wire.next() == nil)
        // What the source writes reads back the same.
        var back = SurfaceSourceWire()
        back.append(SurfaceSourceWire.accessUnit(idr: false, captureMicros: 7, annexB: Data([9])))
        #expect(try back.next() == .accessUnit(idr: false, captureMicros: 7, annexB: Data([9])))
        var huge = SurfaceSourceWire()
        huge.append(Data([1, 0x7f, 0xff, 0xff, 0xff]))
        #expect(throws: SurfaceSourceWireError.tooLarge) { _ = try huge.next() }
    }

    /// hostd's `encode` line carries a bitrate from the wire; `Int(1e30)` used to trap on the main actor.
    @Test func aWireBitrateIsClampedNeverATrap() {
        #expect(SurfaceFrameEncoder.bitrate(fromWire: 1e30) == 40_000)
        #expect(SurfaceFrameEncoder.bitrate(fromWire: -1e30) == 300)
        #expect(SurfaceFrameEncoder.bitrate(fromWire: .infinity) == 40_000)
        #expect(SurfaceFrameEncoder.bitrate(fromWire: .nan) == 4_000)
        #expect(SurfaceFrameEncoder.bitrate(fromWire: nil) == 4_000)
        #expect(SurfaceFrameEncoder.bitrate(fromWire: 2500) == 2_500)
    }

    /// Every key hostd lets a phone press has a HID usage here, and nothing else does.
    @Test func theKeysHostdAllowsAreTheKeysTheSimulatorGets() {
        let hostd = ["Backspace", "Enter", "Tab", "Escape", "Delete", "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown"]
        #expect(hostd.allSatisfy { SimulatorSurfaceServer.Session.keyUsage($0) != nil })
        #expect(SimulatorSurfaceServer.Session.keyUsage("MetaLeft") == nil)
        #expect(SimulatorSurfaceServer.Session.keyUsage("Enter") == 0x28)
    }

    /// A phone's viewer sends any key with its modifiers (hostd `input.full`, T45): letters, digits and
    /// punctuation map by DOM code, and the modifier mask becomes held HID modifiers, so Shift-A types "A".
    @Test func aPhoneKeyKeepsItsCodeAndModifiers() {
        #expect(SimulatorSurfaceServer.Session.keyUsage("KeyA") == 0x04)
        #expect(SimulatorSurfaceServer.Session.keyUsage("KeyZ") == 0x1D)
        #expect(SimulatorSurfaceServer.Session.keyUsage("Digit1") == 0x1E)
        #expect(SimulatorSurfaceServer.Session.keyUsage("Digit0") == 0x27)
        #expect(SimulatorSurfaceServer.Session.keyUsage("Slash") == 0x38)
        #expect(SimulatorSurfaceServer.Session.keyUsage("Keya") == nil)
        #expect(SimulatorSurfaceServer.Session.keyUsage("KeyAA") == nil)
        #expect(SimulatorSurfaceServer.Session.modifierUsages(0) == [])
        #expect(SimulatorSurfaceServer.Session.modifierUsages(1) == [0xE1])
        #expect(SimulatorSurfaceServer.Session.modifierUsages(1 | 8) == [0xE1, 0xE3])
        #expect(SimulatorSurfaceServer.Session.modifierUsages(-1) == [0xE1, 0xE0, 0xE2, 0xE3])
    }

    /// A swipe up from the bottom over an app scrolled the app (2026-12-09): the touch carried no edge.
    /// SimulatorKit's `IndigoHIDMessageForMouseNSEvent` (Xcode 27.2) maps edge 3 to "swipe up from the edge"
    /// (`0x1040000`), 1, 2 and 4 to down, right and left; a finger snapped onto the bottom row is edge 3.
    @Test func aTouchThatStartsOnTheBottomRowCarriesTheBottomEdge() {
        #expect(SimulatorHIDTransport.Edge.bottom.rawValue == 3)
        #expect(SimulatorHIDTransport.Edge.at(x: 0.5, y: 1) == .bottom)
        var snap = PhoneEdgeSnap()
        #expect(SimulatorHIDTransport.Edge.at(x: 0.5, y: snap.apply(.began, CGPoint(x: 0.5, y: 0.98)).y) == .bottom)
        #expect(SimulatorHIDTransport.Edge.at(x: 0.5, y: 0.5) == .none)
        #expect(SimulatorHIDTransport.Edge.at(x: 0, y: 0) == .none)
    }

    @Test func aRetinaScreenIsScaledToFitAndKeptEven() {
        let portrait = SurfaceFrameEncoder.encodedSize(width: 1206, height: 2622)
        #expect(portrait.width == 882 && portrait.height == 1920)
        let small = SurfaceFrameEncoder.encodedSize(width: 750, height: 1334)
        #expect(small.width == 750 && small.height == 1334)
        let landscape = SurfaceFrameEncoder.encodedSize(width: 2622, height: 1206)
        #expect(landscape.width == 1920 && landscape.height == 882)
    }

    // MARK: Unauthenticated peers

    /// Any local process can connect before it proves it holds the secret, so what it may cost is bounded:
    /// a few sessions, a short hello deadline, and a small frame until the hello.
    @Test func onlyAFewSessionsAreAdmitted() {
        #expect(SimulatorSurfaceServer.admits(sessions: 0))
        #expect(SimulatorSurfaceServer.admits(sessions: SimulatorSurfaceServer.maximumSessions - 1))
        #expect(!SimulatorSurfaceServer.admits(sessions: SimulatorSurfaceServer.maximumSessions))
        #expect(!SimulatorSurfaceServer.admits(sessions: 300))
    }

    @Test func aFrameBeforeTheHelloIsSmall() throws {
        let hello = Data(#"{"secret":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","t":"hello"}"#.utf8)
        var wire = SurfaceSourceWire()
        wire.maximumFrame = SurfaceSourceWire.maximumBeforeHello
        wire.append(Data([1]) + withUnsafeBytes(of: UInt32(hello.count).bigEndian) { Data($0) } + hello)
        #expect(try wire.next() != nil, "the real hello fits")
        // A 1 MiB header is refused before its body is read, so nothing is buffered or parsed.
        var big = SurfaceSourceWire()
        big.maximumFrame = SurfaceSourceWire.maximumBeforeHello
        big.append(Data([1, 0, 0x10, 0, 0]))
        #expect(throws: SurfaceSourceWireError.tooLarge) { _ = try big.next() }
        // After the hello the full limit applies again.
        big.maximumFrame = SurfaceSourceWire.maximumIncoming
        #expect(try big.next() == nil)
    }

    /// A phone's Simulator tab with no device named streams the Mac's booted simulator, even while a recording
    /// runs on a real iPhone (review: `defaultDevice()` answers the recording's phone first, so it said none).
    @Test func aPhoneOpenedSimulatorTabFindsTheBootedSimulator() async throws {
        let runner = FakePhoneRunner()
        runner.answer(["simctl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("simctl-list")))
        runner.answer(["devicectl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("devicectl-list")))
        let phones = PhoneService(backend: XcodePhoneBackend(runner: runner), recordings: temporaryFolder(), scratch: temporaryFolder())
        #expect(await SimulatorSurfaceSources.bootedSimulator(phones)?.raw == "6A05764C-FFD1-4B40-AA2E-AD27ADAC7A56")
    }
}
