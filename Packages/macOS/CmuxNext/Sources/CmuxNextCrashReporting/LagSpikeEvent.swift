import Foundation
public import Sentry

/// A crash-reporting event for a finished main-thread lag spike (a stall
/// shorter than a hang, for example 250 ms to 2 s): the main thread's stack
/// sampled during the stall as raw return addresses with their debug
/// images, so the server symbolicates and groups it by stack.
///
/// Warning level: one spike is a dropped-frames bug, not a failure. The
/// exception value names a duration bucket, never the exact time, so
/// grouping depends only on the stack.
public nonisolated struct LagSpikeEvent: Sendable {
    public let duration: Duration
    /// Main-thread CPU time during the stall: near ``duration`` for app
    /// work, much lower for a blocking wait.
    public let cpu: Duration
    /// Return addresses, innermost first; empty when sampling failed.
    public let addresses: [UInt]
    /// Counts and states that describe the app at the spike (window count,
    /// for example). Values must hold no user content.
    public let context: [String: String]

    public init(duration: Duration, cpu: Duration, addresses: [UInt], context: [String: String] = [:]) {
        self.duration = duration
        self.cpu = cpu
        self.addresses = addresses
        self.context = context
    }

    /// The duration bucket: `250-500ms`, `500ms-1s`, `1-2s` or `2s+`.
    public var bucket: String {
        let ms = Int(duration / .milliseconds(1))
        switch ms {
        case ..<500: return "250-500ms"
        case ..<1_000: return "500ms-1s"
        case ..<2_000: return "1-2s"
        default: return "2s+"
        }
    }

    /// Whether the main thread mostly waited (CPU under a third of the wall time).
    public var mostlyBlocked: Bool { cpu * 3 < duration }

    /// Whether this spike names nothing to fix: ``isUnattributed(duration:cpu:addresses:)``.
    public var isUnattributed: Bool { Self.isUnattributed(duration: duration, cpu: cpu, addresses: addresses) }

    /// A spike with no stack sample in which the main thread used under a tenth of the wall time:
    /// the process, not its main thread's code, was off the CPU.
    ///
    /// The watchdog samples the main thread from its own thread 30 ms into a turn
    /// (`MainThreadWatchdog`); with no sample, that thread did not run either for the whole
    /// spike. With the main thread also nearly idle, nothing in the app ran: an App Nap'd
    /// (inactive) app throttled by the system, or a Mac that held every thread off the CPU. These
    /// were about half of all `MainThreadStall` events on cmux NEXT nightlies (2026-12-01..03:
    /// 250 ms to 1.5 s, 0 to 5 ms of CPU, `app_active=no`, no frames; Sentry CMUXTERM-MACOS-44XQ,
    /// 44XS, 44XZ, 468V), each one issue per duration bucket with nothing to group or fix, and each
    /// took a rate-limit token from a real spike. The hourly summary still counts them.
    public static func isUnattributed(duration: Duration, cpu: Duration, addresses: [UInt]) -> Bool {
        addresses.isEmpty && duration > .zero && cpu * 10 < duration
    }

    /// Builds the event. Resolves debug images (dladdr): call off the main thread.
    public func event() -> Event {
        let event = Event(level: .warning)
        event.platform = "cocoa"
        let stall = Exception(value: "main thread stalled \(bucket)", type: "MainThreadStall")
        let mechanism = Mechanism(type: "main_thread_watchdog")
        mechanism.handled = true
        stall.mechanism = mechanism
        let images = MainThreadHangEvent.images(for: addresses)
        let frames: [Frame] = addresses.reversed().map { address in
            let frame = Frame()
            frame.instructionAddress = MainThreadHangEvent.hex(UInt64(address))
            if let image = images.first(where: { $0.contains(address) }) {
                frame.imageAddress = MainThreadHangEvent.hex(image.base)
                frame.package = image.path
            }
            return frame
        }
        if !frames.isEmpty { stall.stacktrace = SentryStacktrace(frames: frames, registers: [:]) }
        event.exceptions = [stall]
        event.debugMeta = images.map { image in
            let meta = DebugMeta()
            meta.type = "macho"
            meta.debugID = image.uuid
            meta.imageAddress = MainThreadHangEvent.hex(image.base)
            meta.imageSize = NSNumber(value: image.size)
            meta.codeFile = image.path
            return meta
        }
        event.tags = [
            "hang_source": "main_thread_stall",
            "stall_bucket": bucket,
            "stall_blocked": mostlyBlocked ? "yes" : "no",
        ]
        var extra: [String: Any] = [
            "stall_ms": Int(duration / .milliseconds(1)),
            "cpu_ms": Int(cpu / .milliseconds(1)),
            "frames": addresses.count,
        ]
        for (key, value) in context { extra[key] = value }
        event.extra = extra
        // A spike with no stack has nothing to group by: one issue per bucket.
        if frames.isEmpty { event.fingerprint = ["main_thread_stall", "no_stack", bucket] }
        return event
    }
}
