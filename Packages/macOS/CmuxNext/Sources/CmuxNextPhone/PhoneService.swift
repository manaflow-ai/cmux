public import CoreGraphics
public import CmuxNextWakeups
public import Foundation
import Observation

/// The app's one phone service: device list, input (logged into the running
/// recording), screenshots, recording and feedback. Every entry point (phone
/// tab, palette, `cmux phone`, MCP) calls these methods, so they all behave
/// the same.
@MainActor @Observable
public final class PhoneService {
    public private(set) var devices: [PhoneDevice] = []
    /// The running recording, if any (one at a time per app).
    public private(set) var recording: PhoneRecording?
    /// Bumped after every input, boot or recording change, so phone tabs
    /// refresh their still frame on an event instead of a timer.
    public private(set) var changeCount = 0

    public let backend: any PhoneBackend
    /// Live simulator screens and direct input; nil when SimulatorKit is unavailable.
    public let live: SimulatorKitHID?
    private let recorder: PhoneRecorder
    private let scratch: URL
    /// The App sets this to the Home chat.
    public weak var feedbackSink: (any PhoneFeedbackSink)?
    /// iPhone Use: approvals, Stop and which agent drives which phone (every agent phone action passes it).
    public let iPhoneUse: IPhoneUseSession
    /// The real-phone drivers (the same registry the backend reads).
    public let drivers: IPhoneDriverRegistry
    /// The app's one iPhone Cable helper (`cmux-iphone-cable`, started on its first call): the Cable driver and Cable's
    /// checklist share it.
    public let cableHelper: any CableHelping = CableHelperProcess()
    /// A wired iPhone's live screen through the Computer Use helper (the app sets it; nil: stills only).
    @ObservationIgnored public var liveCapture: IPhoneLiveCapture?
    /// iPhone Use's Bluetooth status for the first real iPhone: its name and the one next step, or ready
    /// (``refreshBluetoothStatus(force:)``). Settings > iPhone Use and the phone tab show it.
    public private(set) var bluetoothStatus: IPhoneBluetoothStatus?
    /// Cable's checks for the status phone, read with the Bluetooth status (``PhoneService/connectionStatus``).
    public internal(set) var cableFacts: IPhoneCableFacts?
    /// The Computer Use helper's Camera grant, which the live screen needs, read with the Bluetooth status (nil: no
    /// helper answered; ``PhoneService/allowCamera(open:)``).
    public internal(set) var camera: IPhoneCameraStatus?
    /// The Camera ask an agent's first iPhone Use action started, which later actions wait on (``askCameraForAgent()``).
    @ObservationIgnored var cameraAsk: Task<Void, Never>?
    /// How Cable's checks are read (the app sets it; nil: no Cable checks, Bluetooth's steps alone).
    @ObservationIgnored public var cableReader: IPhoneCableReader?
    /// The setting `iphoneUse.connection` (the app reads it from settings).
    @ObservationIgnored public var connectionPreference: @MainActor () -> IPhoneConnectionPreference = { .default }
    /// How the status is read (the app sets it; nil: no status).
    @ObservationIgnored public var statusReader: IPhoneBluetoothStatusReader?
    /// Asks for the one Bluetooth permission (the app sets it; nil: no button).
    @ObservationIgnored public var allowBluetooth: (@MainActor () -> Void)?
    /// Opens Settings > iPhone Use, where the whole setup checklist shows (the app sets it; nil: no link).
    @ObservationIgnored public var openIPhoneUseSettings: (@MainActor () -> Void)?
    /// Phones whose tab status line the person dismissed, for this run of the app.
    public var statusLineDismissed: Set<PhoneDeviceID> = []
    @ObservationIgnored private var statusReadAt: ContinuousClock.Instant?
    @ObservationIgnored private var statusRead: Task<Void, Never>?
    /// A forced read asked for while another ran: it runs when that one ends, so its answer isn't lost.
    @ObservationIgnored private var statusRereadQueued = false

    /// - Parameters:
    ///   - recordings: folder for recordings (build-scoped, from the App).
    ///   - scratch: folder for still frames and ad hoc screenshots.
    public init(backend: any PhoneBackend, recordings: URL, scratch: URL, live: SimulatorKitHID? = nil,
                drivers: IPhoneDriverRegistry = IPhoneDriverRegistry()) {
        self.drivers = drivers
        self.backend = backend
        self.live = live
        recorder = PhoneRecorder(backend: backend, root: recordings)
        self.scratch = scratch
        // Beside the recordings, in the build's phone folder, so each tagged build keeps its own answers.
        iPhoneUse = IPhoneUseSession(file: recordings.deletingLastPathComponent().appending(path: "iphone-use-approvals.json", directoryHint: .notDirectory))
        routeDriversByConnection()
    }

    /// For tests: a recorder with injected clocks.
    public init(backend: any PhoneBackend, recorder: PhoneRecorder, scratch: URL) {
        drivers = IPhoneDriverRegistry()
        self.backend = backend
        live = nil
        self.recorder = recorder
        self.scratch = scratch
        iPhoneUse = IPhoneUseSession(file: nil)
        routeDriversByConnection()
    }

    /// Reads the Bluetooth status again unless it was read in the last few seconds (`force`: now). Lists phones (which
    /// asks each real phone's drivers), asks the phone over the cable whether it trusts this Mac, apart from
    /// Bluetooth, so a phone shows by name even while Bluetooth can't be used, reads this Mac's Bluetooth, and
    /// reads Cable's checks (``cableFacts``) and the helper's Camera grant (``camera``), never asking for it.
    /// A forced read while another runs waits for it, then runs (its facts may predate what changed).
    public func refreshBluetoothStatus(force: Bool = false) {
        guard let reader = statusReader else { return }
        if statusRead != nil {
            if force { statusRereadQueued = true }
            return
        }
        if !force, let at = statusReadAt, at.duration(to: .now) < IPhoneBluetoothStatusReader.fresh { return }
        statusReadAt = .now
        statusRead = Task { [weak self] in
            guard let self else { return }
            defer {
                statusRead = nil
                if statusRereadQueued {
                    statusRereadQueued = false
                    refreshBluetoothStatus(force: true)
                }
            }
            _ = try? await reload()
            let phone = Self.statusPhone(devices)
            var facts = IPhoneBluetoothStatus.Facts(phone: phone, macName: await reader.macName())
            if let phone {
                let cable = await IPhoneBluetoothStatus.cable(phone.id.raw, on: reader.work)
                facts.trusted = cable.trusted
                facts.developerMode = cable.developerMode
                facts.readiness = drivers.lastReadiness(phone.id.raw)[.bluetooth]
            }
            facts.macBluetoothOn = await IPhoneBluetoothStatus.macBluetoothOn(on: reader.work)
            await readCamera()
            let cable = await readCableFacts(phone, trusted: facts.trusted, developerMode: facts.developerMode)
            if !statusRereadQueued, cable != cableFacts { cableFacts = cable }
            let status = IPhoneBluetoothStatus.make(facts)
            // A read queued behind this one has newer facts: this one's answer (from before a click) would flicker.
            if !statusRereadQueued, status != bluetoothStatus { bluetoothStatus = status }
        }
    }

    /// Allow Bluetooth was clicked: the line shows progress at once (no button) until a fresh read answers.
    public func readAllowedBluetooth() {
        if let status = bluetoothStatus, status.allowing != status { bluetoothStatus = status.allowing }
        refreshBluetoothStatus(force: true)
    }

    /// The real iPhone the Bluetooth status is about: one on the cable first (Bluetooth needs the cable to see the
    /// screen), else a paired one in reach, else any. devicectl calls every paired phone ready, even one far away.
    nonisolated static func statusPhone(_ devices: [PhoneDevice]) -> PhoneDevice? {
        let real = devices.filter { $0.mode == .device }
        return real.first { $0.transport == "usb" && $0.state == .ready } ?? real.first { $0.transport == "usb" }
            ?? real.first { $0.state == .ready && $0.transport != nil } ?? real.first { $0.state == .ready } ?? real.first
    }

    @discardableResult
    public func reload() async throws -> [PhoneDevice] {
        devices = try await backend.devices()
        return devices
    }

    /// The device for `id` (from the last list; lists again when unknown).
    public func device(_ id: PhoneDeviceID) async throws -> PhoneDevice {
        if let known = devices.first(where: { $0.id == id }) { return known }
        try await reload()
        guard let found = devices.first(where: { $0.id == id }) else { throw PhoneError.unknownDevice(id.description) }
        return found
    }

    /// The device commands use when none is named: the recorded one, else the
    /// first ready simulator, else the first ready phone (`cmux-phone-core`'s `default_device`).
    public func defaultDevice() async throws -> PhoneDevice {
        if recording == nil, devices.isEmpty { try await reload() }
        var fields: [String: Any] = ["devices": devices.map { PhoneRules.field(PhoneDeviceReply($0)) }]
        if let recording { fields["recording"] = PhoneRules.field(PhoneDeviceReply(recording.device)) }
        do {
            return try PhoneRules.decode(PhoneDeviceReply.self, "device", "default_device", fields, what: "the default phone").device
        } catch is PhoneRules.Refusal {
            throw PhoneError.unknownDevice("(none)")
        }
    }

    public func capabilities(_ device: PhoneDevice) -> PhoneCapabilities {
        backend.capabilities(for: device)
    }

    public func boot(_ id: PhoneDeviceID) async throws {
        try await backend.boot(id)
        try? await reload()
        changeCount += 1
    }

    public func shutdown(_ id: PhoneDeviceID) async throws {
        try await backend.shutdown(id)
        try? await reload()
        changeCount += 1
    }

    /// Sends `input`, logging it into the running recording first so its
    /// time matches the moment it was asked for.
    public func send(_ input: PhoneInput, to id: PhoneDeviceID) async throws {
        let device = try await device(id)
        let check = input.check(on: id, backend.capabilities(for: device))
        guard check.allowed else { throw PhoneError.unsupported(mode: id.mode, what: check.what) }
        await recorder.note(input, on: id)
        do {
            try await backend.send(input, to: id)
        } catch {
            await relist(after: error)
            throw error
        }
        changeCount += 1
    }

    /// After a call finds a phone shut down or gone (shut down outside cmux, `simctl shutdown`), lists phones again
    /// so every tab showing it offers Boot instead of a stale screen with live buttons.
    func relist(after error: any Error) async {
        switch error as? PhoneError {
        case .notRunning?, .unknownDevice?:
            try? await reload()
            changeCount += 1
        default: break
        }
    }

    /// Sends a tap or swipe the person made on the tab's still frame, in 0...1 screen coordinates.
    public func touch(from start: CGPoint, to end: CGPoint, seconds: Double, on id: PhoneDeviceID) async throws {
        let size = try await backend.screenPoints(id)
        let reply = PhoneRules.ask("touch_input", ["screen": [size.x, size.y], "from": [Double(start.x), Double(start.y)],
                                                   "to": [Double(end.x), Double(end.y)], "seconds": seconds])
        guard let wire = reply?["input"] as? [String: Any], let input = PhoneInput(touch: wire) else {
            throw PhoneError.unreadable(what: "the touch")
        }
        try await send(input, to: id)
    }

    /// The `adb` path and serial an Android phone's live screen streams from.
    func androidStreamTarget(_ id: PhoneDeviceID) async throws -> (adb: String, serial: String) {
        guard let platform = backend as? PlatformPhoneBackend else { throw PhoneError.missingTool(.androidSDK) }
        return try await platform.androidStreamTarget(id)
    }

    /// The developer tools the last device list found missing (Xcode, the Android SDK).
    public var missingTools: Set<PhoneTool> {
        get async { await (backend as? PlatformPhoneBackend)?.missingTools ?? [] }
    }

    /// The shell line that streams `id`'s log, for a terminal tab.
    public func logShellLine(_ id: PhoneDeviceID) async throws -> String {
        let argv = try await backend.logCommand(id)
        return try PhoneRules.decode(String.self, "line", "shell_line", ["argv": argv], what: "the log command")
    }

    /// Turns the phone a quarter turn (Android emulators; iOS rotation comes later).
    public func rotate(_ id: PhoneDeviceID) async throws {
        try await rotate(id, .right)
    }

    /// Turns the phone a quarter turn left or right (Android emulators; iOS rotation comes later).
    public func rotate(_ id: PhoneDeviceID, _ direction: PhoneRotation) async throws {
        guard let platform = backend as? PlatformPhoneBackend else { throw PhoneError.unsupported(mode: id.mode, what: "rotate") }
        try await platform.rotate(id, direction)
        changeCount += 1
    }

    /// Switches the phone to the other appearance (read from the phone, so a change made on the
    /// phone itself is seen) and returns the one it now shows.
    @discardableResult
    public func toggleAppearance(_ id: PhoneDeviceID) async throws -> PhoneAppearance {
        let device = try await device(id)
        guard backend.capabilities(for: device).contains(.appearance) else { throw PhoneError.unsupported(mode: id.mode, what: "appearance") }
        let next: PhoneAppearance = try await backend.appearance(id) == .dark ? .light : .dark
        try await send(.appearance(next), to: id)
        return next
    }

    /// The screen's accessibility tree (frames in tap points).
    public func accessibilityTree(_ id: PhoneDeviceID) async throws -> PhoneElement {
        let device = try await device(id)
        guard backend.capabilities(for: device).contains(.accessibility) else {
            throw PhoneError.unsupported(mode: id.mode, what: "the accessibility tree")
        }
        return try await backend.accessibilityTree(id)
    }

    /// The element at `point` (tap points), without its children; nil when nothing is there.
    public func accessibilityElement(at point: PhonePoint, of id: PhoneDeviceID) async throws -> PhoneElement? {
        let device = try await device(id)
        guard backend.capabilities(for: device).contains(.accessibility) else {
            throw PhoneError.unsupported(mode: id.mode, what: "the accessibility tree")
        }
        return try await backend.accessibilityElement(at: point, of: id)
    }

    /// Saves a PNG of `id`'s screen to `file` (a new scratch file when nil) and returns its path.
    public func screenshot(_ id: PhoneDeviceID, to file: URL? = nil) async throws -> URL {
        let target = file ?? scratch.appendingPathComponent("screenshot-\(UUID().uuidString.prefix(8)).png")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await backend.screenshot(id, to: target)
        return target
    }

    /// The still frame a phone tab shows: one file per device, rewritten.
    public func frame(_ id: PhoneDeviceID) async throws -> URL {
        let file = try PhoneRules.decode(String.self, "file", "frame_file", ["id": id.description], what: "the frame file")
        return try await screenshot(id, to: scratch.appendingPathComponent(file))
    }

    @discardableResult
    public func startRecording(_ id: PhoneDeviceID) async throws -> PhoneRecording {
        let device = try await device(id)
        guard backend.capabilities(for: device).contains(.recordVideo) else {
            throw PhoneError.unsupported(mode: id.mode, what: "recording")
        }
        let started = try await recorder.start(device)
        recording = started
        changeCount += 1
        return started
    }

    public func stopRecording(notes: String = "") async throws -> PhoneRecording {
        defer { recording = nil; changeCount += 1 }
        return try await recorder.stop(notes: notes)
    }

    /// Stops the running recording (when one runs) and sends it to the
    /// feedback sink (the Home chat) as one message with the clip attached.
    /// With no sink, returns the clip unsent.
    @discardableResult
    public func sendFeedback(notes: String = "", recording finished: PhoneRecording? = nil) async throws -> PhoneFeedbackClip {
        let done: PhoneRecording
        if let finished { done = finished } else { done = try await stopRecording(notes: notes) }
        let clip = PhoneFeedbackClip.load(done)
        try await feedbackSink?.send(clip)
        return clip
    }
}
