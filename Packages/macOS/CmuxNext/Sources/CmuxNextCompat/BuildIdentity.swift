public import Foundation

/// Which cmux build this process belongs to, and the state roots it owns.
///
/// Lawrence, 2026-10-14: "each dev app chiefs/imessage stuff is isolated".
/// One build never reads, starts, stops or adopts another build's state, so
/// every root that holds state is derived from one key here: the bundle id,
/// plus the tag the bundle ships (`LSEnvironment` `CMUX_TAG`) when the
/// bundle id does not end in it. The tag comes from the bundle only, never
/// from an inherited environment, so a terminal of one build cannot make a
/// child resolve another build's roots.
///
/// NIGHTLY (`com.cmuxterm.app.nightly`, Lawrence's daily build) keeps the
/// roots every build shared before (`~/.cmux/chief/<account>`, `~/.acpmux`,
/// App Support `cmux/`) and adopts them in place. Every other build (DEV,
/// staging, cmux NEXT's `com.cmuxterm.app.nightly.cmux-next`, RC, release)
/// gets roots of its own under its key.
///
/// It lives in CmuxNextCompat because every CmuxNext target already depends
/// on it (it can move to its own target later; hq-6d 2026-10-14). The Rust mirror is cmux-tui `cmux_agent_pane_policy::build_identity`;
/// both follow
/// `schemas/build-identity/vectors.json`.
public nonisolated struct BuildIdentity: Sendable, Equatable {
    /// The kind of build a bundle id names.
    public enum Kind: String, Sendable {
        /// `com.cmuxterm.app.nightly[.<suffix>]` (cmux NEXT's `.cmux-next`).
        case nightly
        /// `com.cmuxterm.app`.
        case release
        /// `com.cmuxterm.app.rc[.<suffix>]`.
        case rc
        /// `com.cmuxterm.app.debug[.<tag>]`, and any other `com.cmuxterm.app.*`
        /// bundle (an unknown bundle is isolated like a DEV build).
        case dev
        /// `com.cmuxterm.app.staging[.<tag>]`.
        case staging
        /// No bundle id: a standalone process.
        case unbundled
    }

    /// The one bundle that keeps the shared roots of older builds.
    public static let nightlyBundleID = "com.cmuxterm.app.nightly"
    /// The key of a process outside any app bundle.
    public static let unbundledKey = "unbundled"

    /// The bundle id prefixes, longest first, and the kind each one names.
    private static let kinds: [(String, Kind)] = [
        ("com.cmuxterm.app.nightly", .nightly), ("com.cmuxterm.app.staging", .staging),
        ("com.cmuxterm.app.debug", .dev), ("com.cmuxterm.app.rc", .rc), ("com.cmuxterm.app", .release),
    ]
    private static let kindBytes: [([UInt8], Kind)] = kinds.map { (Array($0.0.utf8), $0.1) }
    private static let nightlyBytes: [UInt8] = Array(nightlyBundleID.utf8)
    private static let debugBytes: [UInt8] = Array("com.cmuxterm.app.debug".utf8)
    private static let stagingBytes: [UInt8] = Array("com.cmuxterm.app.staging".utf8)
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    /// Classic's shipping channels, stable first: the saves the classic import restores (cmux-classic-import
    /// `source::CHANNELS`); a classic debug build's save is never restored.
    public static let classicShippingChannels: [String] = {
        let order: [Kind] = [.release, .nightly, .rc, .staging]
        return order.compactMap { kind in kinds.first { $0.1 == kind }?.0 }
    }()

    /// Whether `bundleID` names a classic cmux channel (stable, nightly, rc, staging, debug, or a dotted suffix of
    /// a non-stable channel), matching `cmux-classic-import/src/decode.rs`.
    public static func isClassicSessionBundleID(_ bundleID: String) -> Bool {
        let utf8 = bundleID.utf8
        for (head, kind) in Self.kindBytes {
            if utf8.elementsEqual(head) { return true }
            if kind != .release, utf8.count > head.count, utf8.starts(with: head),
               utf8[utf8.index(utf8.startIndex, offsetBy: head.count)] == 0x2E {
                return true
            }
        }
        return false
    }

    public let bundleID: String?
    /// The sanitized tag (`[a-z0-9-]`): the one the bundle ships, else the
    /// bundle id's suffix.
    public let tag: String?
    public let kind: Kind
    /// The path component of this build's roots: the bundle id (plus
    /// `--<fnv1a32 of the id>` when the id is not already a path component of
    /// `[A-Za-z0-9._-]`), plus `--<tag>` when the bundle ships a tag its id
    /// does not end in; `unbundled` outside any bundle.
    public let key: String
    /// The app names this build keeps from before per-build isolation
    /// (``appSession``); nil: names of its key.
    let kept: KeptNames?

    /// The build of `bundleID` (`CFBundleIdentifier`) with the tag its bundle
    /// ships (`LSEnvironment` `CMUX_TAG`), if any. A suffix after the kind's
    /// prefix (`com.cmuxterm.app.debug.<tag>`) is the tag. Blank values
    /// count as absent.
    public init(bundleID rawBundleID: String?, bundledTag: String?) {
        guard let rawBundleID else {
            self.bundleID = nil; tag = nil; kind = .unbundled; key = Self.unbundledKey; kept = nil
            return
        }
        let bundleID = Self.trimWhitespaceAndNewlines(rawBundleID)
        guard !bundleID.isEmpty else {
            self.bundleID = nil; tag = nil; kind = .unbundled; key = Self.unbundledKey; kept = nil
            return
        }
        // Byte comparisons, as in Rust: `hasPrefix` and `==` on String
        // compare canonical equivalents.
        let utf8 = bundleID.utf8
        var kind = Kind.dev
        var suffix: String?
        for (head, candidate) in Self.kindBytes {
            if utf8.elementsEqual(head) {
                kind = candidate
                break
            }
            if utf8.count > head.count, utf8.starts(with: head) {
                let dotIdx = utf8.index(utf8.startIndex, offsetBy: head.count)
                if utf8[dotIdx] == 0x2E {
                    kind = candidate
                    suffix = String(decoding: utf8[utf8.index(after: dotIdx)...], as: UTF8.self)
                    break
                }
            }
        }
        // `com.cmuxterm.app.<other>` is no known kind: isolated as DEV.
        if kind == .release, suffix != nil { kind = .dev }
        let suffixTag = suffix.flatMap(Self.tagSlug(of:))
        let shipped = bundledTag.flatMap(Self.tagSlug(of:))
        let tag = shipped ?? suffixTag
        // A bundle id that is not already a path component (an empty suffix,
        // other characters) gets a hash of the exact id, so two such ids
        // never share roots.
        var key: String
        switch Self.component(of: bundleID) {
        case let name? where name.utf8.elementsEqual(utf8): key = name
        case let name?: key = "\(name)--\(Self.fnv1a32(utf8))"
        case nil: key = "\(Self.unbundledKey)--\(Self.fnv1a32(utf8))"
        }
        // A shipped tag the id does not end in (two builds of one bundle id
        // with different tags) keeps the builds apart.
        if let shipped, shipped != suffixTag { key += "--" + shipped }
        self.bundleID = bundleID
        self.tag = tag
        self.kind = kind
        self.key = key
        kept = KeptNames.of(bundleID: bundleID, suffix: suffix, shipped: shipped)
    }

    /// The running app: its bundle id and the `CMUX_TAG` its Info.plist
    /// ships in `LSEnvironment` (never the process environment). A copy named
    /// `cmux DEV <tag>.app` whose Info.plist lost `LSEnvironment` ships its
    /// name's tag, as `LaunchIdentity` and the `cmux` CLI (cmux-tui
    /// app_identity.rs) read it, so its state never collapses onto the
    /// untagged DEV build's.
    public init(bundle: Bundle) {
        let environment = bundle.object(forInfoDictionaryKey: "LSEnvironment") as? [String: Any]
        let shipped = (environment?["CMUX_TAG"] as? String).flatMap(Self.tagSlug(of:))
            ?? Self.appNameTag(bundle.bundleURL.deletingPathExtension().lastPathComponent)
        self.init(bundleID: bundle.bundleIdentifier, bundledTag: shipped)
    }

    /// The tag in a `cmux DEV <tag>.app` name (the name without `.app`), sanitized; nil for any other name.
    public static func appNameTag(_ name: String?) -> String? {
        guard let name, name.hasPrefix("cmux DEV ") else { return nil }
        return tagSlug(of: String(name.dropFirst("cmux DEV ".count)))
    }

    /// The tag of a tagged dev build (`com.cmuxterm.app.debug.<tag>`, `com.cmuxterm.app.staging.<tag>`, or a DEV
    /// bundle that ships `CMUX_TAG`): the cloud build space its requests carry (`X-Cmux-Build-Space`). Nil for
    /// NIGHTLY (also cmux NEXT's `.cmux-next`), RC, release, an untagged DEV build and a standalone process, which
    /// share the cloud's default space.
    public var devTag: String? {
        switch kind {
        case .dev, .staging: tag
        case .nightly, .release, .rc, .unbundled: nil
        }
    }

    /// Whether this build must have a cloud build space of its own: every DEV build (`com.cmuxterm.app.debug`,
    /// tagged or not) and a tagged staging build (`com.cmuxterm.app.staging.<tag>`). Without a usable ``devTag``
    /// such a build refuses cloud calls instead of sharing nightly's data (`CMUXBuildSpaceState`).
    public var needsBuildSpace: Bool {
        guard let bundleID else { return false }
        let utf8 = bundleID.utf8
        @inline(__always) func within(_ head: [UInt8], bare: Bool) -> Bool {
            if utf8.elementsEqual(head) { return bare }
            return utf8.count > head.count && utf8.starts(with: head)
                && utf8[utf8.index(utf8.startIndex, offsetBy: head.count)] == 0x2E
        }
        return within(Self.debugBytes, bare: true) || within(Self.stagingBytes, bare: false)
    }

    /// FNV-1a 32 of the key, 8 hex digits: for names that must stay short
    /// (socket paths, session names).
    public var keyHash: String { Self.fnv1a32(key.utf8) }

    private static func fnv1a32<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var hash: UInt32 = 0x811c_9dc5
        for byte in bytes {
            hash ^= UInt32(byte)
            hash = hash &* 0x0100_0193
        }
        var out = [UInt8](repeating: 0, count: 8)
        for i in 0..<8 {
            out[7 - i] = Self.hexDigits[Int((hash >> (i * 4)) & 0x0F)]
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Whether this build keeps the shared roots of older builds in place:
    /// NIGHTLY (`com.cmuxterm.app.nightly`) only.
    public var keepsSharedRoots: Bool { bundleID.map { $0.utf8.elementsEqual(Self.nightlyBytes) } ?? false }

    /// The Stable lane's bundles: the release bundle and cmux NEXT Stable
    /// (`scripts/ci/stable-next-identity.sh`), which ships the nightly's bits under its own id.
    public static let stableBundleIDs: Set<String> = ["com.cmuxterm.app", "com.cmuxterm.app.nightly.cmux-next-stable"]

    /// How a person tells this build from another cmux on the same Mac, where it names itself to
    /// other devices (the iPhone app lists each build as its own Mac): nil for the Stable lane,
    /// which carries no decoration; `NIGHTLY` for cmux NIGHTLY; else the kind plus its tag
    /// (`DEV my-tag`, `RC`, `STAGING my-tag`, `NIGHTLY other`).
    public var instanceLabel: String? {
        guard let bundleID else { return "DEV" }
        if Self.stableBundleIDs.contains(bundleID) { return nil }
        let kindLabel: String = switch kind {
        case .nightly: "NIGHTLY"
        case .rc: "RC"
        case .staging: "STAGING"
        case .dev, .release, .unbundled: "DEV"
        }
        // cmux NIGHTLY itself has no tag; a tagged build of any kind names its tag.
        guard let tag, !tag.isEmpty, bundleID != Self.nightlyBundleID else { return kindLabel }
        return "\(kindLabel) \(tag)"
    }

    private var ownsRoots: Bool { !keepsSharedRoots && kind != .unbundled }

    /// The folder of every build's Chief home: `~/.cmux/chief`.
    public static func chiefHomesRoot(userHome: URL) -> URL {
        userHome.appendingPathComponent(".cmux/chief", isDirectory: true)
    }

    /// The Chief home: `~/.cmux/chief/<account>` for NIGHTLY and outside any
    /// bundle, else `~/.cmux/chief/<key>[@<account>]` (`account` other than
    /// `default`; `@` never appears in a key, so no account of one build
    /// names another build's home). `ChiefHome` moves to this rule when it
    /// adopts this type; today it writes `<bundle id>.<account>`.
    public func chiefHome(userHome: URL, account: String = "default") -> URL {
        let base = Self.chiefHomesRoot(userHome: userHome)
        let account = Self.component(of: account) ?? "default"
        let name = !ownsRoots ? account : account == "default" ? key : "\(key)@\(account)"
        return base.appendingPathComponent(name, isDirectory: true)
    }

    /// The acpmux home (`ACPMUX_HOME`): `~/.acpmux` for NIGHTLY and a
    /// standalone process, else `~/.acpmux/builds/<key>`.
    public func acpmuxHome(userHome: URL) -> URL {
        acpmuxHome(root: userHome.appendingPathComponent(".acpmux", isDirectory: true))
    }

    /// ``acpmuxHome(userHome:)`` with `root` standing for `~/.acpmux` (a test root).
    public func acpmuxHome(root: URL) -> URL {
        ownsRoots ? root.appendingPathComponent("builds/\(key)", isDirectory: true) : root
    }

    /// This build's directory under the app's support root `appSupport`
    /// (`~/Library/Application Support/cmux-next`): the root itself for
    /// NIGHTLY and outside any bundle, else `builds/<key>` below it.
    public func appSupport(_ appSupport: URL) -> URL {
        ownsRoots ? appSupport.appendingPathComponent("builds/\(key)", isDirectory: true) : appSupport
    }

    private static func trimWhitespaceAndNewlines(_ text: String) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex, end = utf8.endIndex
        @inline(__always) func isASCIIWS(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }
        while start < end, isASCIIWS(utf8[start]) { start = utf8.index(after: start) }
        while end > start {
            let p = utf8.index(before: end)
            if isASCIIWS(utf8[p]) { end = p } else { break }
        }
        if start < end, utf8[start] >= 0x80 || utf8[utf8.index(before: end)] >= 0x80 {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if start == utf8.startIndex && end == utf8.endIndex { return text }
        return String(decoding: utf8[start..<end], as: UTF8.self)
    }

    /// A path component: runs outside `[A-Za-z0-9._]` become one `-`; no
    /// leading or trailing `-` or `.`; nil when nothing is left.
    public static func component(of raw: String) -> String? {
        var out: [UInt8] = []
        out.reserveCapacity(raw.utf8.count)
        var lastWasDash = false
        for b in raw.utf8 {
            if (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2E || b == 0x5F {
                out.append(b)
                lastWasDash = false
            } else if !lastWasDash {
                out.append(0x2D)
                lastWasDash = true
            }
        }
        var start = 0, end = out.count
        while start < end && (out[start] == 0x2D || out[start] == 0x2E) { start += 1 }
        while end > start && (out[end - 1] == 0x2D || out[end - 1] == 0x2E) { end -= 1 }
        guard start < end else { return nil }
        return String(decoding: out[start..<end], as: UTF8.self)
    }

    /// A tag as the app sanitizes it (`ControlSocketPath.sanitize`):
    /// lowercase, runs outside `[a-z0-9]` become one `-`, no leading or
    /// trailing `-`. Unicode scalars, as Rust's `char`s.
    public static func tagSlug(of raw: String) -> String? {
        var isASCII = true
        for b in raw.utf8 where b >= 0x80 { isASCII = false; break }
        var out: [UInt8] = []
        out.reserveCapacity(raw.utf8.count)
        var lastWasDash = false
        if isASCII {
            for b in raw.utf8 {
                if (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) {
                    out.append(b); lastWasDash = false
                } else if b >= 0x41 && b <= 0x5A {
                    out.append(b | 0x20); lastWasDash = false
                } else if !lastWasDash {
                    out.append(0x2D); lastWasDash = true
                }
            }
        } else {
            for scalar in raw.lowercased().unicodeScalars {
                let v = scalar.value
                if (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) {
                    out.append(UInt8(v)); lastWasDash = false
                } else if !lastWasDash {
                    out.append(0x2D); lastWasDash = true
                }
            }
        }
        var start = 0, end = out.count
        while start < end && out[start] == 0x2D { start += 1 }
        while end > start && out[end - 1] == 0x2D { end -= 1 }
        guard start < end else { return nil }
        return String(decoding: out[start..<end], as: UTF8.self)
    }
}
