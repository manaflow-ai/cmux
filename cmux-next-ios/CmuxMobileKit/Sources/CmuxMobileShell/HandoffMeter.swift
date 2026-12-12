#if DEBUG && os(iOS)
import CmuxMobileDesign
import QuartzCore
import UIKit

/// `-cmux-mobile-handoff-meter`: when the root's screen changes (Welcome, setup, Home), reads the window
/// as the screen shows it at each display link frame for `duration` seconds and writes the frames to
/// `Documents/handoff-meter/` (`NNN.png`, 6 points a pixel, and `index.txt`, one line per
/// frame: `n=<n> t=<s> gap=<ms> cpu=<ms>`). The first frame is read in the update that changes the screen,
/// before it is drawn: the screen being left. `drawHierarchy(afterScreenUpdates: false)` draws what was
/// on screen then, sheets and animations in flight included; the keyboard is another window and is
/// not in the frames. A read costs about 10 to 20 ms on a fleet simulator; T48's runs read every
/// display frame at the median (17 ms), missing one now and then (`gap=`). `cpu=`: the main thread's own
/// CPU time since the frame before, the meter's reads left out: the app's work in that gap. A host that
/// keeps the app off its cores stretches `gap` but not `cpu`.
///
/// SignInHandoffUITests judges the frames: T48 (Aziz, 2026-12-05, "code success to onboarding had no
/// transition"): the email sheet went in one frame when its code signed in. A screenshot loop in the
/// test read one frame in five, which cannot tell a sheet that vanished from one that slid away fast.
///
/// `events.txt`: what `ScreenHandoff` did in the run, one line per event (`t=<s> started`, `t=<s> still`,
/// `t=<s> ran <name>`): when the change's motion started and ended, and when work waiting for it ran.
///
/// It never changes the app's views: it adds a 1 pt probe label at the window's corner that takes no
/// touches, whose value names the folder (`dir=`), the frames read and `done=1` when the run ended.
@MainActor
final class HandoffMeter: NSObject {
    static let flag = "-cmux-mobile-handoff-meter"
    static let isRequested = CommandLine.arguments.contains(flag)
    static let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("handoff-meter", isDirectory: true)
    /// Long enough for the slowest hand-off (a 0.5 s spring) to settle, with room for a loaded host.
    static let duration: CFTimeInterval = 2.0
    /// Points a pixel: 67 x 146 px for a 402 x 874 pt window.
    static let pointsPerPixel: CGFloat = 6

    private static var current: HandoffMeter?

    private let window: UIWindow
    private var link: CADisplayLink?
    private let start = CACurrentMediaTime()
    private var lastRead: CFTimeInterval?
    private var frames: [(t: CFTimeInterval, gap: Double, cpu: Double, image: CGImage)] = []
    /// The main thread's CPU time (ms) when the last read ended.
    private var cpuAfterRead: Double?
    private var events: [(t: CFTimeInterval, event: ScreenHandoff.Event)] = []
    private let width: Int
    private let height: Int
    private let probe: UILabel

    /// The root's screen is about to change: reads the screen being left at once, then every frame.
    /// A change while a run is going on is part of that run.
    static func screenChanging() {
        guard isRequested, current == nil, let window = keyWindow else { return }
        current = HandoffMeter(window: window)
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
    }

    private static var probes: [ObjectIdentifier: UILabel] = [:]

    private init(window: UIWindow) {
        self.window = window
        width = max(1, Int((window.bounds.width / Self.pointsPerPixel).rounded()))
        height = max(1, Int((window.bounds.height / Self.pointsPerPixel).rounded()))
        if let kept = Self.probes[ObjectIdentifier(window)] {
            probe = kept
        } else {
            probe = UILabel(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            probe.isUserInteractionEnabled = false
            probe.alpha = 0.02
            probe.isAccessibilityElement = true
            probe.accessibilityIdentifier = "debug.handoff-meter"
            probe.accessibilityLabel = "hand-off meter"
            window.addSubview(probe)
            Self.probes[ObjectIdentifier(window)] = probe
        }
        super.init()
        try? FileManager.default.removeItem(at: Self.directory)
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        updateProbe(done: false)
        ScreenHandoff.observer = { [weak self] event in
            guard let self else { return }
            events.append((CACurrentMediaTime() - start, event))
        }
        read(at: start)
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        read(at: link.timestamp)
        guard link.timestamp - start >= Self.duration else { return }
        link.invalidate()
        self.link = nil
        finish()
    }

    /// The calling thread's CPU time in ms (the meter reads on the main thread).
    private static var threadCPU: Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000 }

    private func read(at time: CFTimeInterval) {
        let cpuBefore = Self.threadCPU
        defer { cpuAfterRead = Self.threadCPU }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: width, height: height)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            _ = window.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: false)
        }
        guard let cg = image.cgImage else { return }
        let gap = lastRead.map { (time - $0) * 1000 } ?? 0
        lastRead = time
        frames.append((time - start, gap, cpuAfterRead.map { max(0, cpuBefore - $0) } ?? 0, cg))
    }

    private func finish() {
        var index = ""
        for (n, frame) in frames.enumerated() {
            let url = Self.directory.appendingPathComponent(String(format: "%03d.png", n))
            try? UIImage(cgImage: frame.image).pngData()?.write(to: url)
            index += String(format: "n=%d t=%.4f gap=%.1f cpu=%.1f\n", n, frame.t, frame.gap, frame.cpu)
        }
        try? Data(index.utf8).write(to: Self.directory.appendingPathComponent("index.txt"))
        ScreenHandoff.observer = nil
        let lines = events.map { item in
            let what = switch item.event {
            case .started: "started"
            case .still: "still"
            case let .ran(name): "ran \(name)"
            }
            return String(format: "t=%.4f ", item.t) + what + "\n"
        }
        try? Data(lines.joined().utf8).write(to: Self.directory.appendingPathComponent("events.txt"))
        updateProbe(done: true)
        Self.current = nil
    }

    private func updateProbe(done: Bool) {
        let path = Self.directory.path.replacingOccurrences(of: " ", with: "%20")
        probe.accessibilityValue = "frames=\(frames.count) done=\(done ? 1 : 0) dir=\(path)"
    }
}
#endif
