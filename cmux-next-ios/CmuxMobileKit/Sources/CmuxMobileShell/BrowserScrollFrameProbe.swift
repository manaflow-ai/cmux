#if DEBUG && os(iOS)
import QuartzCore
import SwiftUI
import UIKit

/// DEBUG: the frame pacing and the main thread's busy time while one scroll view moves (dragged or
/// decelerating), for BrowserImageReportScrollUITests. Every display-link frame while it moves is
/// counted; a frame that came more than one and a half frame durations after the last is a hitch
/// (its time over one frame is hitch time). The main run loop's busy time (from waking to going
/// back to sleep) is summed over those frames. Read through `BrowserScrollFrameProbeView`'s
/// accessibility value, as cumulative counts: a test reads it before and after its flings.
@MainActor
final class BrowserScrollFrameProbe {
    static let shared = BrowserScrollFrameProbe()

    private weak var scrollView: UIScrollView?
    private var link: CADisplayLink?
    private var observer: CFRunLoopObserver?
    private var last: CFTimeInterval = 0
    private var wasMoving = false
    private var busyStart: CFTimeInterval = 0
    private var busyInFrame: CFTimeInterval = 0
    private var frames = 0
    private var movingSeconds = 0.0
    private var hitches = 0
    private var hitchSeconds = 0.0
    private var busySeconds = 0.0
    private var worstFrame = 0.0

    var summary: String {
        String(format: "frames=%d moving_ms=%.1f hitches=%d hitch_ms=%.1f busy_ms=%.1f worst_ms=%.1f watching=%@",
               frames, movingSeconds * 1000, hitches, hitchSeconds * 1000, busySeconds * 1000, worstFrame * 1000,
               scrollView == nil ? "no" : "yes")
    }

    func watch(_ scroll: UIScrollView) {
        scrollView = scroll
        guard link == nil else { return }
        let link = CADisplayLink(target: Ticker.shared, selector: #selector(Ticker.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            let now = CACurrentMediaTime()
            MainActor.assumeIsolated { BrowserScrollFrameProbe.shared.runLoop(activity, at: now) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    private func runLoop(_ activity: CFRunLoopActivity, at now: CFTimeInterval) {
        if activity == .afterWaiting {
            busyStart = now
        } else if busyStart > 0 {
            busyInFrame += now - busyStart
            busyStart = 0
        }
    }

    fileprivate func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        let moving = scrollView.map { $0.isDragging || $0.isDecelerating } ?? false
        let clock = CACurrentMediaTime()
        if busyStart > 0 {
            busyInFrame += clock - busyStart
            busyStart = clock
        }
        defer {
            last = now
            wasMoving = moving
            busyInFrame = 0
        }
        guard last > 0, wasMoving, moving else { return }
        let interval = now - last
        let frame = link.duration > 0 ? link.duration : 1.0 / 60
        frames += 1
        movingSeconds += interval
        busySeconds += busyInFrame
        worstFrame = max(worstFrame, interval)
        if interval > frame * 1.5 {
            hitches += 1
            hitchSeconds += interval - frame
        }
    }

    @MainActor
    private final class Ticker: NSObject {
        static let shared = Ticker()
        @objc func tick(_ link: CADisplayLink) { BrowserScrollFrameProbe.shared.tick(link) }
    }
}

/// The probe's reading for a UI test: an invisible element whose value is read when asked, so
/// nothing redraws as the counts change.
struct BrowserScrollFrameProbeView: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView { ProbeView(frame: CGRect(x: 0, y: 0, width: 2, height: 2)) }
    func updateUIView(_ view: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = true
            accessibilityIdentifier = "browser.scrollProbe"
            accessibilityLabel = "scroll probe"
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var accessibilityValue: String? {
            get { BrowserScrollFrameProbe.shared.summary }
            set {}
        }
    }
}
#endif
