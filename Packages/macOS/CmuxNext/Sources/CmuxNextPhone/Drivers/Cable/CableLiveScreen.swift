import CmuxNextCompat
public import Foundation
import os

private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "phone.cable")

/// The Cable driver's screen from the phone's live capture (``IPhoneLiveCapture``): a screenshot is the newest frame,
/// written in tens of milliseconds once the session runs (stills through CoreDevice took 1.05 to 2.2 s each,
/// 2026-12-19). Whenever the capture refuses or gives no frame in time, the still comes from `fallback` (the helper's
/// session stills, then devicectl's), so a screenshot never fails because of the capture.
///
/// The screen in points is the newest frame's size divided by the phone's scale, so a rotation shows from the next
/// still on with no devicectl read; the scale is learned once per phone from the fallback's points (devicectl's
/// display read). Before any frame, and after a still that fell back, the points are the fallback's.
public final class CableLiveScreen: IPhoneCableScreen, Sendable {
    private struct Phone {
        var frame: (width: Int, height: Int)?
        var scale: Double?
    }

    private let capture: IPhoneLiveCapture
    private let fallback: any IPhoneCableScreen
    private let wait: Duration
    private let phones = Mutex([String: Phone]())

    public init(capture: IPhoneLiveCapture, fallback: any IPhoneCableScreen, wait: Duration = IPhoneLiveCapture.firstFrameWait) {
        self.capture = capture
        self.fallback = fallback
        self.wait = wait
    }

    public func screenshot(_ udid: String, to file: URL) async throws {
        // The worker checks the frame's shape against these (the UDID check beside the name).
        let points = try? await fallback.screenPoints(udid)
        do {
            let still = try await capture.still(udid, points: points, to: file, wait: wait)
            phones.withLock { phones in
                phones[udid, default: Phone()].frame = (still.width, still.height)
                if phones[udid]?.scale == nil, let points { phones[udid]?.scale = Self.scale(still, points: points) }
            }
            return
        } catch {
            logger.info("live capture gave no still, using the session's: \(String(describing: error), privacy: .public)")
            _ = phones.withLock { $0[udid]?.frame = nil }
        }
        try await fallback.screenshot(udid, to: file)
    }

    public func screenPoints(_ udid: String) async throws -> PhonePoint {
        if let phone = phones.withLock({ $0[udid] }), let frame = phone.frame, let scale = phone.scale {
            return PhonePoint(x: Double(frame.width) / scale, y: Double(frame.height) / scale)
        }
        return try await fallback.screenPoints(udid)
    }

    public func displayID(_ udid: String) async -> String? {
        await fallback.displayID(udid)
    }

    /// Pixels per point: the frame's long side over the screen's, whole (iPhones are 2x or 3x); nil when it is not
    /// near a whole number (the points were read in another state of the screen).
    static func scale(_ still: IPhoneLiveCapture.Still, points: PhonePoint) -> Double? {
        let long = Double(max(still.width, still.height))
        let pointsLong = max(points.x, points.y)
        guard pointsLong > 0 else { return nil }
        let ratio = long / pointsLong
        let whole = ratio.rounded()
        return whole >= 1 && abs(ratio - whole) < 0.02 ? whole : nil
    }
}
