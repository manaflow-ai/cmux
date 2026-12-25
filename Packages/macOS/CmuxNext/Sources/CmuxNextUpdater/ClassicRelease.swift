public import CmuxUpdater
public import Foundation

/// The last cmux Classic release, the build Settings > Updates' Switch to cmux Classic installs.
///
/// cmux NEXT replaces Classic in place: the stable app keeps Classic's bundle id
/// (`com.cmuxterm.app`) and feed, so Sparkle swaps one for the other and both cannot sit side by side.
/// Classic is frozen and ships no more builds, so the build it goes back to is pinned here by its
/// release, its build number and the SHA-256 of its disk image. The download is checked against
/// that digest before it is opened, then like any other switch: Developer ID signature by this
/// app's team, bundle id, build number.
nonisolated public struct ClassicRelease: Equatable, Sendable {
    /// `CFBundleShortVersionString`, as people read it.
    public var version: String
    /// `CFBundleVersion` of the app inside the disk image.
    public var build: String
    public var diskImage: URL
    /// The disk image's SHA-256, lowercase hex.
    public var sha256: String
    /// The disk image's size in bytes.
    public var length: Int64

    /// The GitHub release Classic's last build shipped in (published 2026-10-27).
    static let tag = "v0.65.2.2"

    /// Classic's last build for `architecture` (the digests and sizes are the release's own assets).
    public static func latest(architecture: UpdateHostArchitecture = .current) -> ClassicRelease {
        var base = URLComponents()
        base.scheme = "https"
        base.host = "github.com"
        func image(_ name: String) -> URL {
            base.path = "/manaflow-ai/cmux/releases/download/\(tag)/\(name)"
            return base.url ?? URL(filePath: "/dev/null")
        }
        switch architecture {
        case .arm64:
            return ClassicRelease(version: "0.65.2", build: "113",
                                  diskImage: image("cmux-macos-arm64.dmg"),
                                  sha256: "8773e44616fa4e2f0b22f3e6efb9a262817682027dc67b44dc61a3bb23107825",
                                  length: 77_859_900)
        case .x86_64:
            return ClassicRelease(version: "0.65.2", build: "113",
                                  diskImage: image("cmux-macos-x86_64.dmg"),
                                  sha256: "839ad9f0fc5450ab271f1ed7580e24a45484add18bb3a1710bbf0c109eb4b26d",
                                  length: 91_939_771)
        }
    }

    /// Classic's release, offered only to the app that took its place: the stable bundle id. NEXT
    /// NIGHTLY, RC and DEV run beside Classic under ids of their own, so Classic is still there to open.
    public static func offered(to identity: UpdateBuildIdentity,
                               architecture: UpdateHostArchitecture = .current) -> ClassicRelease? {
        identity.bundleIdentifier == AppChannelSwitchTarget.stableBundleIdentifier ? latest(architecture: architecture) : nil
    }

    /// Whether Settings shows the row at all: the app that replaced Classic, and a development build
    /// (where the row shows with its refusal, so a dev build pictures it).
    public static func listed(for identity: UpdateBuildIdentity) -> Bool {
        offered(to: identity) != nil || identity.track == .development
    }
}
