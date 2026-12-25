#if os(iOS)
import CmuxMobileLive
import CmuxMobileTerminal
import OSLog
import QuartzCore
import UIKit

private let sweepLog = Logger(subsystem: "dev.cmux.mobile", category: "terminal-preview")

/// Runs `TerminalPreviewSweep`: one hidden capture at a time (`TerminalPreviewCapture`) while the
/// tab grid shows and rests, stopped at once when the grid scrolls, zooms into a page or leaves
/// the screen.
@MainActor
final class TerminalPreviewSweeper {
    typealias Sweep = TerminalPreviewSweep<String>

    /// The workspace's tabs in order and the open tab's index, as they are now.
    var tabs: (() -> (tabs: [Sweep.Tab], active: Int))?
    var conditions: (() -> Sweep.Conditions)?
    /// A session that only previews tab `id`, and its Mac; nil when it cannot be attached now.
    var source: ((String) -> (session: any TerminalSession, macID: String)?)?
    /// A frame of tab `id`'s page was drawn.
    var took: ((String, UIImage) -> Void)?

    private var sweep = Sweep()
    private let capture = TerminalPreviewCapture()
    private var task: Task<Void, Never>?
    private var memoryObserver: (any NSObjectProtocol)?
    /// Captures that brought a frame since launch, and every capture's cost (tests, measurements).
    private(set) var frames = 0
    private(set) var costs: [TerminalPreviewCapture.Cost] = []

    init() {
        memoryObserver = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stop()
                self.sweep.memoryWarning(now: CACurrentMediaTime())
            }
        }
    }

    isolated deinit {
        if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) }
    }

    /// Something the sweep goes by changed: it starts when it may run and stops when it may not.
    func wake() {
        guard let conditions = conditions?(), conditions.mayRun else { return stop() }
        guard task == nil else { return }
        task = Task { @MainActor [weak self] in
            var delay = Sweep.settle
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) } catch { return }
                // Never while a finger tracks a scroll view or one decelerates.
                await Self.mainRunLoopAtRest()
                guard let self, !Task.isCancelled else { return }
                guard let state = self.tabs?(), let conditions = self.conditions?(),
                      let id = self.sweep.next(state.tabs, active: state.active, conditions: conditions, now: CACurrentMediaTime())
                else { break }
                guard let geometry = TerminalPageGeometry.last, let source = self.source?(id) else {
                    // No terminal page was laid out in this launch yet, or the tab cannot be attached now.
                    self.sweep.finished(id, drew: false, now: CACurrentMediaTime())
                    #if DEBUG
                    Self.debugNote("\(id) drew=false no \(TerminalPageGeometry.last == nil ? "page geometry" : "session")")
                    #endif
                    delay = Sweep.between
                    continue
                }
                let result = await self.draw(source.session, macID: source.macID, geometry: geometry)
                guard !Task.isCancelled else { return }
                var image = result.image
                // A preview never sends a size: a session that did is a bug, and its frame is not kept.
                if let daemon = source.session as? DaemonTerminalSession, daemon.sizesSent > 0 {
                    assertionFailure("a preview session sent a size")
                    sweepLog.fault("preview \(id, privacy: .public): the session sent a size; frame dropped")
                    image = nil
                }
                self.sweep.finished(id, drew: image != nil, now: CACurrentMediaTime())
                self.costs.append(result.cost)
                if self.costs.count > 64 { self.costs.removeFirst(self.costs.count - 64) }
                let cost = result.cost
                sweepLog.notice("preview \(id, privacy: .public): drew=\(image != nil) wall=\(cost.wallMs, format: .fixed(precision: 0)) ms main=\(cost.mainMs, format: .fixed(precision: 1)) ms bytes=\(cost.bytes)")
                #if DEBUG
                Self.debugNote("\(id) drew=\(image != nil) wall_ms=\(Int(cost.wallMs)) main_ms=\(String(format: "%.1f", cost.mainMs)) bytes=\(cost.bytes) footprint_mb=\(String(format: "%.1f", Self.footprintMB()))")
                #endif
                if let image {
                    self.frames += 1
                    self.took?(id, image)
                }
                delay = Sweep.between
            }
            if !Task.isCancelled { self?.task = nil }
        }
    }

    /// The person opened a tab, scrolls, or the grid left: the capture that is out is given up now.
    func stop() {
        task?.cancel()
        task = nil
        capture.cancel()
        sweep.cancel()
    }

    private func draw(_ session: any TerminalSession, macID: String,
                      geometry: TerminalPageGeometry) async -> (image: UIImage?, cost: TerminalPreviewCapture.Cost) {
        await withCheckedContinuation { continuation in
            capture.start(session: session, macID: macID, geometry: geometry, cap: Sweep.cap) { image, cost in
                continuation.resume(returning: (image, cost))
            }
        }
    }

    private static func mainRunLoopAtRest() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            RunLoop.main.perform(inModes: [.default]) { continuation.resume() }
        }
    }

    #if DEBUG
    /// DEBUG, `-cmux-mobile-preview-sweep-log`: one line per capture in Caches/preview-sweep.log.
    private static let debugLog: URL? = {
        guard ProcessInfo.processInfo.arguments.contains("-cmux-mobile-preview-sweep-log"),
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return caches.appendingPathComponent("preview-sweep.log")
    }()

    private static func debugNote(_ line: String) {
        guard let debugLog else { return }
        let old = (try? String(contentsOf: debugLog, encoding: .utf8)) ?? ""
        try? (old + line + "\n").write(to: debugLog, atomically: true, encoding: .utf8)
    }

    private static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
    #endif
}
#endif
