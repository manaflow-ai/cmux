import Foundation

/// Resolves which Sparkle appcast feed URL the updater should use, given the URL baked
/// into the app's `Info.plist` at build time.
///
/// Stable releases ship with the stable appcast URL; `cmux NIGHTLY` and `cmux RC` have their
/// channel appcast URL injected by CI. When the `Info.plist` value is missing or empty the
/// resolver falls back to the latest-release appcast so the updater still has a feed to query.
///
/// Nightly and RC feeds are per architecture. A channel `appcast.xml` (or the older
/// `appcast-universal.xml`) URL is rewritten to `appcast-arm64.xml` or `appcast-x86_64.xml`
/// for the host machine, so a universal build migrates itself onto the thin build and an
/// x86_64 build running under Rosetta moves to the native one.
///
/// ```swift
/// let resolver = UpdateFeedResolver()
/// let resolution = resolver.resolve(infoFeedURL: Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)
/// updater.setFeedURL(resolution.url)
/// ```
public struct UpdateFeedResolver: Sendable {
    /// The release channel a feed URL belongs to, classified from its path.
    public enum Channel: String, Equatable, Sendable {
        /// The shipping release feed (or the fallback latest-release feed).
        case stable
        /// The nightly feed; its path contains `/nightly/`.
        case nightly
        /// The release-candidate feed; its path contains `/rc/`.
        case rc
        /// The cmux-next nightly feed; its path contains `/nightly-next/`. Same
        /// bundle id as cmux NIGHTLY, but its own feed, release and Sparkle key.
        case nightlyNext

        /// The `sparkle:channel` every cmux-next appcast item carries. Sparkle
        /// offers an item with a channel only to an updater that allows it, so
        /// an app that reads main's NIGHTLY feed ignores these items even if it
        /// fetched them.
        public static let nightlyNextSparkleChannel = "cmux-next"

        /// Classifies `feedURL` by the channel path segment it contains.
        static func classify(feedURL: String) -> Channel {
            if feedURL.contains("/nightly-next/") {
                return .nightlyNext
            }
            if feedURL.contains("/nightly/") {
                return .nightly
            }
            if feedURL.contains("/rc/") {
                return .rc
            }
            return .stable
        }

        /// Whether this channel publishes one appcast per architecture.
        var usesPerArchitectureFeeds: Bool {
            switch self {
            case .stable: false
            case .nightly, .rc, .nightlyNext: true
            }
        }

        /// The `sparkle:channel` values this channel's updater accepts besides
        /// the default (untagged) items, for the default ``UpdateRing/nightly`` ring.
        public var allowedSparkleChannels: Set<String> {
            allowedSparkleChannels(ring: .nightly)
        }

        /// Whether this channel's appcast uses release rings (`sparkle:channel` tags).
        /// Only the cmux-next feed has rings; stable, classic nightly, and RC follow fixed feeds.
        public var supportsRings: Bool {
            self == .nightlyNext
        }

        /// The `sparkle:channel` values accepted on `ring`. Only the cmux-next feed has rings;
        /// every other feed accepts no tagged item whatever the ring.
        public func allowedSparkleChannels(ring: UpdateRing) -> Set<String> {
            supportsRings ? ring.acceptedSparkleChannels : []
        }
    }

    /// The outcome of resolving a feed URL: the URL to use plus how it was classified.
    public struct Resolution: Equatable, Sendable {
        /// The feed URL the updater should query.
        public let url: String
        /// The channel `url` points at.
        public let channel: Channel
        /// Whether `url` came from ``UpdateFeedResolver/fallbackFeedURL`` because the
        /// `Info.plist` feed URL was missing or empty.
        public let usedFallback: Bool

        /// Whether `url` points at a nightly channel (main's `/nightly/` or cmux-next's
        /// `/nightly-next/`).
        public var isNightly: Bool { channel == .nightly || channel == .nightlyNext }

        /// Creates a resolution result.
        public init(url: String, channel: Channel, usedFallback: Bool) {
            self.url = url
            self.channel = channel
            self.usedFallback = usedFallback
        }
    }

    /// The appcast URL used when the `Info.plist` feed URL is missing or empty.
    public let fallbackFeedURL: String
    /// The architecture nightly and RC feeds are resolved for.
    public let hostArchitecture: UpdateHostArchitecture

    /// Creates a resolver.
    ///
    /// - Parameters:
    ///   - fallbackFeedURL: The appcast URL to fall back to when the build-time feed URL is
    ///     absent. Defaults to the project's latest-release appcast.
    ///   - hostArchitecture: The architecture to select nightly and RC feeds for. Defaults to the
    ///     machine's native architecture.
    public init(
        fallbackFeedURL: String = "https://github.com/manaflow-ai/cmux/releases/latest/download/appcast.xml",
        hostArchitecture: UpdateHostArchitecture = .current
    ) {
        self.fallbackFeedURL = fallbackFeedURL
        self.hostArchitecture = hostArchitecture
    }

    /// Resolves the feed URL to use.
    ///
    /// - Parameter infoFeedURL: The `SUFeedURL` value from the app's `Info.plist`, if any.
    /// - Returns: The resolved URL plus its channel and whether the fallback was used.
    public func resolve(infoFeedURL: String?) -> Resolution {
        guard let infoFeedURL, Self.isUsableFeedURL(infoFeedURL) else {
            return Resolution(url: fallbackFeedURL, channel: .stable, usedFallback: true)
        }
        let channel = Channel.classify(feedURL: infoFeedURL)
        let url = channel.usesPerArchitectureFeeds
            ? Self.architectureSpecificFeedURL(infoFeedURL, architecture: hostArchitecture)
            : infoFeedURL
        return Resolution(url: url, channel: channel, usedFallback: false)
    }

    /// Sparkle cannot fetch a feed without an absolute HTTP(S) URL. Treat malformed build-time
    /// metadata like a missing value so one bad bundle does not permanently lose automatic updates.
    private static func isUsableFeedURL(_ value: String) -> Bool {
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil else { return false }
        return true
    }

    /// Rewrites a nightly or RC feed URL whose file name is the legacy `appcast.xml` or
    /// `appcast-universal.xml` to the per-architecture feed. URLs that already name an
    /// architecture, or use another file name, are returned unchanged.
    static func architectureSpecificFeedURL(_ feedURL: String, architecture: UpdateHostArchitecture) -> String {
        for legacyName in ["/appcast.xml", "/appcast-universal.xml"] where feedURL.hasSuffix(legacyName) {
            return String(feedURL.dropLast(legacyName.count)) + "/appcast-\(architecture.rawValue).xml"
        }
        return feedURL
    }

    /// Whether `bundleIdentifier` is a cmux DEV (`com.cmuxterm.app.debug[.<tag>]`) or staging
    /// (`com.cmuxterm.app.staging[.<tag>]`) build.
    ///
    /// Such builds are produced from local source and are not on the public release train, so
    /// they must never be compared against the public Sparkle appcast (#6292).
    ///
    /// Mirrors `SocketControlSettings.isDebugLikeBundleIdentifier` +
    /// `isStagingBundleIdentifier` (in the CmuxSettings package). The classification is
    /// duplicated here deliberately to avoid introducing a `CmuxUpdater → CmuxSettings` package
    /// dependency edge for a small string check.
    package static func isDevLikeBundleIdentifier(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return bundleIdentifier == "com.cmuxterm.app.debug"
            || bundleIdentifier.hasPrefix("com.cmuxterm.app.debug.")
            || bundleIdentifier == "com.cmuxterm.app.staging"
            || bundleIdentifier.hasPrefix("com.cmuxterm.app.staging.")
    }
}
