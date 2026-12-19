import Foundation
import IOSurface
import Testing
@testable import CmuxNextPhone

/// A wired iPhone's live screen in its tab (``IPhoneScreenStream``) against a fake capture source, the boundary where
/// AVFoundation would be: the stream asks cmux-phone-core's `live_screen` each step (tested there in
/// live_screen_tests.rs) and applies it. AVFoundation itself (``AVIPhoneCaptureSource``) needs a wired phone.
@MainActor @Suite struct IPhoneScreenStreamTests {
    static let udid = "00008140-001E3C840E8B001C"

    @MainActor final class Harness {
        let source = FakeCaptureSource()
        var clock: UInt64 = 1_000
        var deadline: (@MainActor () -> Void)?
        var shown: [IOSurface] = []
        var live = 0
        var stills: [String] = []
        private(set) var stream: IPhoneScreenStream!

        init() {
            stream = IPhoneScreenStream(udid: IPhoneScreenStreamTests.udid, deviceName: "Phone", source: source,
                                        now: { [unowned self] in self.clock },
                                        arm: { [unowned self] _, action in self.deadline = action })
            stream.onFrame = { [unowned self] in self.shown.append($0) }
            stream.onLive = { [unowned self] in self.live += 1 }
            stream.onStills = { [unowned self] in self.stills.append($0) }
        }

        func fireDeadline(after ms: UInt64) {
            clock += ms
            let action = deadline
            deadline = nil
            action?()
        }
    }

    static func surface() -> IOSurface {
        IOSurface(properties: [.width: 2, .height: 2, .bytesPerElement: 4])!
    }

    static let phone = IPhoneCaptureDevice(uniqueID: "00008140001E3C840E8B001C", modelID: "iOS Device", name: "Phone")

    @Test func theFirstFrameMakesTheTabLiveAndEveryFrameShows() throws {
        let harness = Harness()
        harness.stream.want()
        #expect(harness.source.watches == 1)
        harness.source.list([IPhoneCaptureDevice(uniqueID: "cam", modelID: "UVC Camera", name: "Phone"), Self.phone])
        #expect(harness.source.started == ["00008140001E3C840E8B001C"])
        #expect(!harness.stream.isLive)
        let first = Self.surface(), second = Self.surface()
        harness.source.send(first)
        harness.source.send(second)
        #expect(harness.stream.isLive)
        #expect(harness.live == 1)
        #expect(harness.shown.count == 2 && harness.shown[0] === first && harness.shown[1] === second)
        harness.stream.want()
        #expect(harness.source.watches == 1, "asking again while live starts nothing")
    }

    /// macOS 27 with iOS 27.2: the device is listed, no frame ever comes ("valeria connection not seen").
    @Test func noFrameInTimeStopsAndTheTabStaysOnStillsUntilTheBackOffPasses() {
        let harness = Harness()
        harness.stream.want()
        harness.source.list([Self.phone])
        harness.fireDeadline(after: 6_000)
        #expect(harness.source.stops == 1)
        #expect(!harness.stream.isLive)
        #expect(harness.stills.isEmpty, "it never went live: the tab was loading still frames all along")
        harness.clock += 1_000
        harness.stream.want()
        #expect(harness.source.watches == 1, "no new attempt inside the back-off")
        harness.clock += 30_000
        harness.stream.want()
        #expect(harness.source.watches == 2)
    }

    @Test func aPhoneThatIsNeverListedFallsBack() {
        let harness = Harness()
        harness.stream.want()
        harness.source.list([])
        harness.fireDeadline(after: 3_000)
        #expect(harness.source.started.isEmpty)
        #expect(harness.source.stops == 1)
    }

    @Test func cameraIsAskedOnceAndARefusalStartsNothing() async {
        let harness = Harness()
        harness.source.access = .notDetermined
        harness.source.answer = false
        harness.stream.want()
        await harness.source.asked.wait()
        #expect(harness.source.watches == 0)
        harness.source.access = .denied
        harness.stream.want()
        #expect(harness.source.askCount == 1)
        #expect(harness.source.watches == 0)
    }

    @Test func aLiveStreamThatStopsLoadsStillsAndHidingStopsTheSource() {
        let harness = Harness()
        harness.stream.want()
        harness.source.list([Self.phone])
        harness.source.send(Self.surface())
        harness.source.fail("disconnected")
        #expect(harness.stills == ["disconnected"])
        #expect(!harness.stream.isLive)
        harness.stream.want()
        harness.source.list([Self.phone])
        harness.source.send(Self.surface())
        harness.stream.unwanted()
        #expect(harness.stills == ["disconnected", "unwanted"])
        #expect(harness.source.stops == 2)
        harness.source.send(Self.surface())
        #expect(harness.shown.count == 2, "a frame after the stop is not shown")
    }
}

/// The capture source as the stream sees it; the test lists devices and sends frames by hand.
@MainActor final class FakeCaptureSource: IPhoneCaptureSource {
    var access = IPhoneCameraAccess.granted
    var answer = true
    var askCount = 0
    let asked = Signal()
    var watches = 0
    var started: [String] = []
    var stops = 0
    private var changed: (@MainActor ([IPhoneCaptureDevice]) -> Void)?
    private var frame: (@MainActor (IOSurface) -> Void)?
    private var failed: (@MainActor (String) -> Void)?

    var cameraAccess: IPhoneCameraAccess { access }

    func askCamera() async -> Bool {
        askCount += 1
        access = answer ? .granted : .denied
        defer { asked.fire() }
        return answer
    }

    func watchDevices(_ changed: @escaping @MainActor ([IPhoneCaptureDevice]) -> Void) {
        watches += 1
        self.changed = changed
    }

    func start(uniqueID: String, frame: @escaping @MainActor (IOSurface) -> Void, failed: @escaping @MainActor (String) -> Void) {
        started.append(uniqueID)
        self.frame = frame
        self.failed = failed
    }

    func stop() {
        stops += 1
        changed = nil
        frame = nil
        failed = nil
    }

    func list(_ devices: [IPhoneCaptureDevice]) { changed?(devices) }
    func send(_ surface: IOSurface) { frame?(surface) }
    func fail(_ why: String) { failed?(why) }

    /// Resumes a waiter once the camera answer is applied.
    @MainActor final class Signal {
        private var fired = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func fire() {
            fired = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
        func wait() async {
            if fired { return }
            await withCheckedContinuation { waiters.append($0) }
        }
    }
}
