import CmuxNextWakeups
import Foundation
public import IOSurface
import os

private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "phone.live-screen")

/// One phone tab's live screen of one wired iPhone. cmux-phone-core's `live_screen` decides each step (ask for the
/// Camera, find the phone's capture device, start, show the stream, fall back to still frames, back off); this
/// applies them to a ``IPhoneCaptureSource`` and keeps the one deadline. While it is not live the tab keeps loading
/// `devicectl`'s still frames, so a capture that never delivers costs nothing the person sees.
///
/// Rust answers each event but not each frame: after the first, frames go straight to ``onFrame``. An app FFI from
/// before `live_screen` answers nothing; the tab then stays on still frames.
@MainActor
final class IPhoneScreenStream {
    let udid: String
    private let deviceName: String
    private let source: any IPhoneCaptureSource
    private let now: @MainActor () -> UInt64
    private let arm: @MainActor (Duration, @escaping @MainActor () -> Void) -> Void
    private var state: Any = [String: Any]()
    private(set) var isLive = false
    private var applying = false
    private var queued: [[String: Any]] = []
    /// Bumped by every deadline armed, so an older one that still fires is dropped.
    private var deadlineGeneration = 0

    /// Each frame's surface while live.
    var onFrame: (@MainActor (IOSurface) -> Void)?
    /// The first frame came: the tab stops loading still frames.
    var onLive: (@MainActor () -> Void)?
    /// The stream ended after it was live: the tab loads still frames again.
    var onStills: (@MainActor (String) -> Void)?

    /// - Parameters:
    ///   - deviceName: the phone's name (its lockdown `DeviceName`), for a capture device not listed by its UDID.
    ///   - now: monotonic milliseconds (tests: a counter).
    ///   - arm: runs its action once after the delay, replacing the one armed before (tests: by hand).
    init(udid: String, deviceName: String, source: any IPhoneCaptureSource,
         now: @escaping @MainActor () -> UInt64 = IPhoneScreenStream.uptimeMilliseconds,
         arm: (@MainActor (Duration, @escaping @MainActor () -> Void) -> Void)? = nil) {
        self.udid = udid
        self.deviceName = deviceName
        self.source = source
        self.now = now
        if let arm {
            self.arm = arm
        } else {
            let timer = DemandTimer(owner: "phone.live-screen.deadline")
            self.arm = { delay, action in timer.schedule(after: delay) { @MainActor in action() } }
        }
    }

    /// The pane shows this phone, ready and wired (visible, or the phone changed). Cheap to call again.
    func want() { apply(["kind": "want", "camera": source.cameraAccess.rawValue]) }

    /// The pane no longer shows this phone (hidden, closed, another phone picked, unplugged).
    func unwanted() { apply(["kind": "unwanted"]) }

    nonisolated static func uptimeMilliseconds() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000 }

    private func apply(_ event: [String: Any]) {
        queued.append(event)
        // A source may answer inside a call (a device already listed); its event runs after this one's actions.
        guard !applying else { return }
        applying = true
        defer { applying = false }
        while !queued.isEmpty {
            let next = queued.removeFirst()
            guard let reply = PhoneRules.ask("iphone_live_screen", ["state": state, "event": next, "now_ms": now()]),
                  let newState = reply["state"], let actions = reply["actions"] as? [[String: Any]] else {
                logger.info("live screen has no rules in this build; still frames")
                return queued.removeAll()
            }
            state = newState
            actions.forEach(perform)
        }
    }

    private func perform(_ action: [String: Any]) {
        switch action["do"] as? String {
        case "ask_camera":
            // task-owner: one question to macOS; it ends with the person's answer.
            Task { [weak self, source] in
                let granted = await source.askCamera()
                self?.apply(["kind": "camera_answered", "granted": granted])
            }
        case "find_device":
            source.watchDevices { [weak self] devices in self?.listed(devices) }
        case "start":
            guard let uniqueID = action["unique_id"] as? String else { return }
            source.start(uniqueID: uniqueID, frame: { [weak self] surface in self?.frame(surface) },
                         failed: { [weak self] why in self?.apply(["kind": "failed", "why": why]) })
        case "stop":
            source.stop()
            deadlineGeneration += 1
        case "show_live":
            isLive = true
            logger.info("live screen of \(self.udid, privacy: .public)")
            onLive?()
        case "show_stills":
            isLive = false
            let reason = action["reason"] as? String ?? ""
            logger.info("still frames for \(self.udid, privacy: .public): \(reason, privacy: .public)")
            onStills?(reason)
        case "deadline":
            guard let at = (action["at_ms"] as? NSNumber)?.uint64Value else { return }
            deadlineGeneration += 1
            let generation = deadlineGeneration
            let delay = at > now() ? at - now() : 0
            arm(.milliseconds(Int64(clamping: delay))) { [weak self] in
                guard let self, self.deadlineGeneration == generation else { return }
                self.apply(["kind": "deadline"])
            }
        default:
            break
        }
    }

    private func listed(_ devices: [IPhoneCaptureDevice]) {
        let fields: [String: Any] = ["udid": udid, "device_name": deviceName, "devices": PhoneRules.field(devices)]
        guard let uniqueID = PhoneRules.ask("iphone_capture_pick", fields)?["unique_id"] as? String else { return }
        apply(["kind": "found", "unique_id": uniqueID])
    }

    private func frame(_ surface: IOSurface) {
        if !isLive {
            apply(["kind": "frame"])
            if !isLive { return }
        }
        onFrame?(surface)
    }
}
