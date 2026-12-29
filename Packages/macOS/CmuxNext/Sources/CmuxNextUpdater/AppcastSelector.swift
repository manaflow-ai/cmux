import CmuxNextWebUpdates
import Foundation

/// Picks what a feed offers, in Rust (`appcast.select`, cmux-app-ffi src/updater/appcast.rs) with
/// Sparkle's version ordering and its OS filter: an item is offered only when
/// `minimumSystemVersion <= macOS <= maximumSystemVersion`, and the newest offered item wins.
nonisolated public enum AppcastSelector {
    public static func select(from items: [AppcastItem], currentBuild: String, system: SystemVersion) -> UpdateProbeOutcome {
        let candidates = items.map { item -> [String: Any] in
            var candidate: [String: Any] = ["version": item.version]
            candidate["min"] = item.minimumSystemVersion?.description
            candidate["max"] = item.maximumSystemVersion?.description
            return candidate
        }
        let reply = UpdaterRust.call("appcast.select", ["items": candidates, "currentBuild": currentBuild, "system": system.description])
            as? [String: Any]
        switch reply?["kind"] as? String {
        case "updateAvailable": return .updateAvailable(items[reply?["item"] as? Int ?? 0])
        case "requiresNewerSystem":
            return .requiresNewerSystem(items[reply?["item"] as? Int ?? 0], required: (reply?["required"] as? String).flatMap(SystemVersion.init) ?? system)
        default: return .upToDate(latest: (reply?["latest"] as? Int).map { items[$0] })
        }
    }

    /// Sparkle's ordering of `CFBundleVersion` strings.
    public static func isOlder(_ lhs: String, than rhs: String) -> Bool {
        UpdaterRust.call("appcast.is_older", ["lhs": lhs, "rhs": rhs]) as? Bool ?? false
    }
}
