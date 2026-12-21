public import Foundation

/// cmux classic and cmux NEXT share one app slot: NEXT updates classic in place (same bundle id,
/// same Developer ID team, a higher build), so both read one defaults domain. This is the one key
/// both use to know which of the two the person picked:
///
/// - `classic`: NEXT's Switch to cmux classic wrote it before it restarted into classic. Classic
///   then takes no NEXT item from its feed (``isClassic(displayVersion:)``), so it does not update
///   straight back into NEXT.
/// - `next`: classic's Try cmux NEXT wrote it. Classic then reads NEXT's feed for its channel
///   (``UpdateFeedResolver/Channel/nextEditionFeedURL(architecture:)``, stable only) and updates into NEXT; a check that finds no NEXT
///   update drops the choice again (``UpdateDriver/settleEditionChoice(checkFailed:)``). NEXT does not offer to go back
///   on its first launch.
/// - absent: the person never chose; classic follows its own feed (which may offer NEXT).
///
/// A classic build that honours this key says so with `CMUXEditionAware` in its Info.plist; NEXT's Switch to
/// cmux classic installs only such a build, so an older classic never updates the person back into NEXT.
///
/// NEXT keeps the same key in `CmuxNextUpdater/ClassicSwitch/ClassicEdition.swift` on feat-cmux-next.
public struct EditionPreference {
    public static let key = "cmux.edition.preferred"
    public static let classicValue = "classic"
    public static let nextValue = "next"

    /// The defaults domain the choice lives in: the app's own, which NEXT shares.
    public let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// Failed checks in a row a `next` choice survives before classic goes back to its own feed.
    public static let failedChecksAllowed = 3
    static let failedChecksKey = "cmux.edition.nextFailedChecks"

    /// The person's choice, or nil when they made none.
    public var current: String? {
        defaults.string(forKey: Self.key)
    }

    /// Records `value` as the person's choice, or clears it with nil; either starts the failed-check count over.
    public func set(_ value: String?) {
        if let value { defaults.set(value, forKey: Self.key) } else { defaults.removeObject(forKey: Self.key) }
        defaults.removeObject(forKey: Self.failedChecksKey)
    }

    /// Update checks in a row that failed while the choice was `next`.
    var failedChecks: Int {
        defaults.integer(forKey: Self.failedChecksKey)
    }

    func recordFailedChecks(_ count: Int) {
        defaults.set(count, forKey: Self.failedChecksKey)
    }

    /// A classic release: its version is 0.x (every cmux NEXT release is 1.0 or later).
    public static func isClassic(displayVersion: String) -> Bool {
        displayVersion.split(separator: ".").first.flatMap { Int($0) } == 0
    }

    /// Classic (0.x) offered a cmux NEXT release (a numbered 1.0 or later): the one upgrade that changes
    /// what a new tab opens, shortcuts and themes. A nightly's commit hash or an unreadable version is neither.
    public static func isNextEditionUpgrade(running: String, offered: String) -> Bool {
        guard let major = offered.split(separator: ".").first.flatMap({ Int($0) }) else { return false }
        return isClassic(displayVersion: running) && major >= 1
    }

    /// What the update prompt says before classic installs cmux NEXT, or nil for any other update.
    /// `running` defaults to this app's version.
    public static func nextEditionNotice(offered: String, running: String? = nil) -> String? {
        let running = running ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        guard isNextEditionUpgrade(running: running, offered: offered) else { return nil }
        return String(localized: "update.popover.nextEditionNotice",
                      defaultValue: "This installs cmux NEXT. New tabs may open an agent. For a shell, choose Terminals in Settings → General. Shortcuts and themes may change.")
    }
}

public extension UpdateFeedResolver.Channel {
    /// cmux NEXT's feed for this classic channel on a Mac of `architecture`, or nil when this classic has
    /// no NEXT to go to: an Intel Mac (NEXT is Apple silicon only), an RC, or NIGHTLY. NEXT's NIGHTLY is
    /// signed with another EdDSA key than classic NIGHTLY's and tags its items `cmux-next`, so
    /// classic's Sparkle could not take it; NEXT stable is signed with classic stable's key.
    func nextEditionFeedURL(architecture: UpdateHostArchitecture = .current) -> String? {
        guard architecture == .arm64 else { return nil }
        switch self {
        case .stable: return "https://files.cmux.com/stable/appcast-arm64.xml"
        case .nightly, .rc: return nil
        }
    }
}

public extension UpdateFeedResolver {
    /// Whether this classic can go to cmux NEXT: an official build on a channel NEXT ships, on this
    /// resolver's architecture.
    func canTryNext(infoFeedURL: String?) -> Bool {
        let resolved = resolve(infoFeedURL: infoFeedURL)
        let official = ["https://github.com/manaflow-ai/cmux/releases/", "https://files.cmux.com/"]
        guard official.contains(where: { resolved.url.hasPrefix($0) }) else { return false }
        return resolved.channel.nextEditionFeedURL(architecture: hostArchitecture) != nil
    }
}
