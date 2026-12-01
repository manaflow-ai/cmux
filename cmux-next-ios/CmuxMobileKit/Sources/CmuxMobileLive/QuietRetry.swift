import CmuxMobileTransport
import Foundation

/// Spaces out the retries and polls that spend data while nobody is looking: the
/// link's redials, the presence socket's reconnects, and the Mac discovery poll.
/// They stay as fast as before on a free path in the foreground. On an expensive
/// path (cellular, a hotspot) or Low Data Mode they back off exponentially, and
/// with the app in the background (no call holding a link awake) they slow to
/// one a minute; coming back to the foreground still redials and looks at once.
///
/// Leo, 2026-11-30: "i saw that my cellular data had like 40gb of the cmux internal
/// thing", and 12-01: "make the link usable fast at ~200 kbit/s ... Do not buy
/// perceived speed with extra bytes."
///
/// Off until a real-phone run turns it on (`key`), like `fastForegroundRetry`.
public enum QuietRetry {
    /// The `UserDefaults` key that turns it on.
    public static let key = "cmuxMobile.settings.quietCellularRetry"

    public static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }

    /// The longest wait between link redials or presence reconnects on an expensive path.
    public static let expensiveCap = 60
    /// The longest wait in Low Data Mode.
    public static let constrainedCap = 120
    /// The least wait in the background with nothing holding the link awake.
    public static let backgroundFloor = 60

    /// The exponential floor for the `retry`th retry in a row (1-based) on `cost`:
    /// 1, 2, 4, 8 … s up to the cap; zero on a free path.
    public static func floorSeconds(retry: Int, cost: PathCost) -> Int {
        let cap: Int
        switch cost {
        case .free: return 0
        case .expensive: cap = expensiveCap
        case .constrained: cap = constrainedCap
        }
        let doublings = min(max(retry - 1, 0), 7)
        return min(cap, 1 << doublings)
    }

    /// A retry wait of `seconds` (the caller's own schedule) made quiet: never under the
    /// exponential floor for `cost`, nor under a minute in the background.
    public static func seconds(_ seconds: Int, retry: Int, cost: PathCost, backgrounded: Bool) -> Int {
        var result = max(seconds, floorSeconds(retry: retry, cost: cost))
        if backgrounded { result = max(result, backgroundFloor) }
        return result
    }

    /// How much longer the Mac discovery poll waits on `cost`: twice on an expensive
    /// path (the fast minute looks every 8 s, idle every 60 s), four times in Low Data Mode.
    public static func pollFactor(cost: PathCost) -> Int {
        switch cost {
        case .free: 1
        case .expensive: 2
        case .constrained: 4
        }
    }
}
