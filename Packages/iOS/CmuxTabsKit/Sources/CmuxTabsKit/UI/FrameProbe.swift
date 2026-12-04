#if os(iOS)
import OSLog
import QuartzCore
import SwiftUI
import UIKit

/// DEBUG transition probe (only with `-cmux-frame-probe`, UI tests): every display frame of a
/// transition, where each marked view was drawn (`FrameTrace`). A view is marked by a `UIView` whose
/// `accessibilityIdentifier` starts with `frameprobe.` posting `TabsKitFrameProbe.markerNotification`
/// as it reaches a window (`frameProbeMarker(_:)` in SwiftUI); modules without CmuxTabsKit post the
/// same notification name. The keyboard's host view is sampled as `keyboard`.
public enum TabsKitFrameProbe {
    public static let markerNotification = Notification.Name("frameprobe.marker")
    /// A named moment posted from another module (its object the name, an `NSString`).
    public static let eventNotification = Notification.Name("frameprobe.event")
    public static let markerPrefix = "frameprobe."
    /// Whether the probe runs in this process (`-cmux-frame-probe`).
    public static var isOn: Bool { ProcessInfo.processInfo.arguments.contains("-cmux-frame-probe") }
    /// Notes a named moment in the running trace (ms from its start).
    @MainActor public static func event(_ name: String) { FrameProbe.shared?.event(name) }
}

private let frameProbeLog = Logger(subsystem: "dev.cmux.mobile", category: "frame-probe")

@MainActor
@Observable
final class FrameProbe {
    static let shared: FrameProbe? = TabsKitFrameProbe.isOn ? FrameProbe() : nil

    /// The last report and trace as JSON, for the probe's labels.
    private(set) var reportText = "{}"
    private(set) var traceText = "{}"

    @ObservationIgnored private let markers = NSHashTable<UIView>.weakObjects()
    @ObservationIgnored private var instances: [ObjectIdentifier: Int] = [:]
    @ObservationIgnored private var nextInstance = 1
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var trace: FrameTrace?
    @ObservationIgnored private var started: CFTimeInterval = 0
    @ObservationIgnored private var last: CFTimeInterval = 0
    @ObservationIgnored private var until: CFTimeInterval = 0
    @ObservationIgnored private var observer: CFRunLoopObserver?
    @ObservationIgnored private var busySince: CFTimeInterval?
    @ObservationIgnored private var busy: CFTimeInterval = 0
    @ObservationIgnored private var keyboardHost: UIView?

    @ObservationIgnored private var markerObserver: MarkerObserver?

    private init() {
        let observer = MarkerObserver(self)
        markerObserver = observer
        NotificationCenter.default.addObserver(observer, selector: #selector(MarkerObserver.marker(_:)),
                                               name: TabsKitFrameProbe.markerNotification, object: nil)
        NotificationCenter.default.addObserver(observer, selector: #selector(MarkerObserver.event(_:)),
                                               name: TabsKitFrameProbe.eventNotification, object: nil)
    }

    fileprivate func addMarker(_ view: UIView) { markers.add(view) }

    /// Samples every frame for `seconds`, under `label`; the report replaces the last one.
    func begin(_ label: String, seconds: Double = 3) {
        link?.invalidate()
        let screen = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen
        let fps = Double(screen?.maximumFramesPerSecond ?? 60)
        trace = FrameTrace(label: label, frameMs: 1000 / max(1, fps))
        started = CACurrentMediaTime()
        last = started
        until = started + seconds
        busy = 0
        busySince = nil
        keyboardHost = nil
        let link = CADisplayLink(target: Ticker(self), selector: #selector(Ticker.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(fps), maximum: Float(fps), preferred: Float(fps))
        link.add(to: .main, forMode: .common)
        self.link = link
        startBusyObserver()
        frameProbeLog.notice("frame probe begin \(label, privacy: .public) at \(fps, privacy: .public) Hz")
    }

    func event(_ name: String) {
        guard trace != nil, trace?.events[name] == nil else { return }
        trace?.events[name] = (CACurrentMediaTime() - started) * 1000
    }

    fileprivate func tick(_ link: CADisplayLink) {
        guard var trace else { return link.invalidate() }
        let now = CACurrentMediaTime()
        var marks: [String: FrameTrace.Mark] = [:]
        for view in markers.allObjects {
            guard let window = view.window, let name = view.accessibilityIdentifier, name.hasPrefix(TabsKitFrameProbe.markerPrefix) else { continue }
            let key = String(name.dropFirst(TabsKitFrameProbe.markerPrefix.count))
            guard let mark = sample(view, in: window) else { continue }
            // Two views under one name: the one drawn more strongly is the one seen.
            if let other = marks[key], other.alpha >= mark.alpha { continue }
            marks[key] = mark
        }
        // Content markers (`terminal.`) are keyed by the page they are drawn in, so two tabs'
        // terminals are told apart: the page whose rect holds most of them.
        let pages = marks.filter { $0.key.hasPrefix("page.") }
        for (key, mark) in marks where key.hasPrefix("terminal.") {
            marks[key] = nil
            let page = pages.max { overlap($0.value, mark) < overlap($1.value, mark) }
            let owner = page.map { overlap($0.value, mark) > 0 ? $0.key : "none" } ?? "none"
            let scoped = "\(key)@\(owner)"
            if let other = marks[scoped], other.alpha >= mark.alpha { continue }
            marks[scoped] = mark
        }
        if let keyboard = keyboardView(), let window = keyboard.window, let mark = sample(keyboard, in: window), mark.h > 1 {
            marks["keyboard"] = mark
        }
        trace.frames.append(FrameTrace.Frame(t: ((now - started) * 100_000).rounded() / 100,
                                             dt: ((now - last) * 100_000).rounded() / 100, marks: marks))
        last = now
        self.trace = trace
        if now >= until { finish() }
    }

    private func finish() {
        link?.invalidate()
        link = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
        guard var trace else { return }
        trace.mainBusyMs = busy * 1000
        self.trace = nil
        let report = FrameTraceReport.make(trace)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) {
            reportText = text
            frameProbeLog.notice("frame probe report \(text, privacy: .public)")
        }
        if let data = try? encoder.encode(trace), let text = String(data: data, encoding: .utf8) { traceText = text }
    }

    private func overlap(_ a: FrameTrace.Mark, _ b: FrameTrace.Mark) -> Double {
        let w = min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
        let h = min(a.y + a.h, b.y + b.h) - max(a.y, b.y)
        return w > 0 && h > 0 ? w * h : 0
    }

    /// The view's rect in its window as drawn: through the presentation layers, and its opacity
    /// with every ancestor's.
    private func sample(_ view: UIView, in window: UIWindow) -> FrameTrace.Mark? {
        let layer = view.layer.presentation() ?? view.layer
        let root = window.layer.presentation() ?? window.layer
        let rect = layer.convert(layer.bounds, to: root)
        var alpha = 1.0
        var current: CALayer? = layer
        while let l = current {
            if l.isHidden { alpha = 0; break }
            alpha *= Double(l.opacity)
            current = l.superlayer
        }
        let id = ObjectIdentifier(view)
        let instance: Int
        if let known = instances[id] { instance = known } else {
            instance = nextInstance
            nextInstance += 1
            instances[id] = instance
        }
        // Hundredths of a point (the report's threshold is half a point): a smaller trace label.
        func r(_ v: CGFloat) -> Double { (Double(v) * 100).rounded() / 100 }
        return FrameTrace.Mark(x: r(rect.minX), y: r(rect.minY), w: r(rect.width), h: r(rect.height),
                               alpha: (alpha * 1000).rounded() / 1000, instance: instance)
    }

    /// The keyboard's host view (`UIInputSetHostView`) in the text effects window, found once a trace.
    private func keyboardView() -> UIView? {
        if let keyboardHost, keyboardHost.window != nil { return keyboardHost }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for window in windows where String(describing: type(of: window)).contains("TextEffects") || String(describing: type(of: window)).contains("Keyboard") {
            if let host = find(in: window, named: "UIInputSetHostView") {
                keyboardHost = host
                return host
            }
        }
        return nil
    }

    private func find(in view: UIView, named name: String) -> UIView? {
        if String(describing: type(of: view)) == name { return view }
        for sub in view.subviews { if let found = find(in: sub, named: name) { return found } }
        return nil
    }

    /// Main-thread busy time: from each wake of the main run loop to its next wait.
    private func startBusyObserver() {
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                if activity == .afterWaiting { self.busySince = now } else if let since = self.busySince {
                    self.busy += now - since
                    self.busySince = nil
                }
            }
        }
        if let observer { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }

    /// The display link's target, so the link (which retains it) does not retain the probe. The
    /// link is added to the main run loop, so it calls on the main thread.
    @MainActor private final class Ticker: NSObject {
        weak var probe: FrameProbe?
        init(_ probe: FrameProbe) { self.probe = probe }
        @objc func tick(_ link: CADisplayLink) { probe?.tick(link) }
    }

    /// Markers announce themselves from `didMoveToWindow`, and events are posted, on the main thread.
    @MainActor private final class MarkerObserver: NSObject {
        weak var probe: FrameProbe?
        init(_ probe: FrameProbe) { self.probe = probe }
        @objc func marker(_ note: Notification) {
            guard let view = note.object as? UIView else { return }
            probe?.addMarker(view)
        }
        @objc func event(_ note: Notification) {
            guard let name = note.object as? NSString else { return }
            probe?.event(name as String)
        }
    }
}

/// A zero-size view the probe samples under `frameprobe.<name>`, filling its SwiftUI frame.
private final class FrameProbeMarkerView: UIView {
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { NotificationCenter.default.post(name: TabsKitFrameProbe.markerNotification, object: self) }
    }
}

private struct FrameProbeMarker: UIViewRepresentable {
    let name: String
    func makeUIView(context: Context) -> FrameProbeMarkerView {
        let view = FrameProbeMarkerView()
        view.isUserInteractionEnabled = false
        view.accessibilityIdentifier = TabsKitFrameProbe.markerPrefix + name
        return view
    }
    func updateUIView(_ view: FrameProbeMarkerView, context: Context) {
        view.accessibilityIdentifier = TabsKitFrameProbe.markerPrefix + name
    }
}

extension View {
    /// Marks this view's frame for the frame probe (nothing without `-cmux-frame-probe`).
    @ViewBuilder func frameProbeMarker(_ name: String) -> some View {
        if FrameProbe.shared != nil {
            background { FrameProbeMarker(name: name).allowsHitTesting(false).accessibilityHidden(true) }
        } else {
            self
        }
    }
}

/// The probe's labels (invisible, for UI tests): the last report, and its frames.
struct FrameProbeLabel: View {
    var body: some View {
        if let probe = FrameProbe.shared {
            ZStack {
                Text(probe.reportText).accessibilityIdentifier("tabs.frame.probe").accessibilityLabel(probe.reportText)
                Text(probe.traceText.count > 1 ? "trace" : "").accessibilityIdentifier("tabs.frame.trace").accessibilityLabel(probe.traceText)
            }
            .lineLimit(1)
            .frame(width: 4, height: 4)
            .clipped()
            .opacity(0.02)
            .allowsHitTesting(false)
        }
    }
}
#endif
