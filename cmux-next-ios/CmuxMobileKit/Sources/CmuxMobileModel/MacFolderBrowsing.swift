import Foundation
import Observation

/// One folder of a Mac, as its `folders` service lists it (PROTOCOL.md `folders`).
public struct MacFolderListing: Decodable, Equatable, Sendable {
    public struct Entry: Decodable, Equatable, Sendable, Identifiable {
        public enum Kind: String, Decodable, Sendable {
            case folder, file, link, other
            public init(from decoder: any Decoder) throws {
                self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
            }
        }

        /// Why an item is shown but can't open yet. The phone hides and locks nothing of its own:
        /// T45 (Aziz: "Everything should be allowed by default."); any other lock word an older or
        /// newer Mac sends opens on a tap, and the Mac answers that tap.
        public enum Lock: String, Decodable, Sendable {
            /// A folder macOS protects (Desktop, Documents, Downloads, iCloud Drive, other disks):
            /// open only while cmux on the Mac has Full Disk Access or, from a Mac that says so
            /// (`locked_service`), that folder's own Files & Folders grant.
            case privacy
        }

        public var name: String
        public var kind: Kind
        public var size: Int64?
        public var modifiedMs: Int64?
        public var hidden: Bool
        public var locked: Lock?
        /// A locked folder's protected kind (`documents`, `desktop`, ...; hostd `locked_kind`).
        /// Nil from a Mac before per-folder grants.
        public var lockedKind: String?
        /// The TCC service whose own grant (Files & Folders) opens a locked folder (hostd
        /// `locked_service`); nil when only Full Disk Access does, or from an older Mac.
        public var lockedService: String?
        public var id: String { name }

        public init(name: String, kind: Kind, size: Int64? = nil, modifiedMs: Int64? = nil, hidden: Bool = false, locked: Lock? = nil,
                    lockedKind: String? = nil, lockedService: String? = nil) {
            self.name = name
            self.kind = kind
            self.size = size
            self.modifiedMs = modifiedMs
            self.hidden = hidden
            self.locked = locked
            self.lockedKind = lockedKind
            self.lockedService = lockedService
        }

        enum CodingKeys: String, CodingKey {
            case name, kind, size, modifiedMs = "modified_ms", hidden, locked, lockedKind = "locked_kind", lockedService = "locked_service"
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            kind = try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .other
            size = try c.decodeIfPresent(Int64.self, forKey: .size)
            modifiedMs = try c.decodeIfPresent(Int64.self, forKey: .modifiedMs)
            hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
            locked = try c.decodeIfPresent(String.self, forKey: .locked).flatMap(Lock.init(rawValue:))
            lockedKind = try? c.decodeIfPresent(String.self, forKey: .lockedKind)
            lockedService = try? c.decodeIfPresent(String.self, forKey: .lockedService)
        }

        /// What the person allows on the Mac to open this locked item: its own Files & Folders
        /// switch when the Mac named one (`locked_service`), else Full Disk Access (all an older
        /// Mac opens it with). Nil when it isn't locked.
        public var privacyAccess: MacPrivacyAccess? {
            guard locked == .privacy else { return nil }
            return lockedService == nil ? .fullDisk : .filesAndFolders(kind: lockedKind)
        }

        /// Whether tapping it opens it: a folder or file macOS doesn't keep from cmux.
        public var opens: Bool { locked == nil && (kind == .folder || kind == .file) }
    }

    /// The folder's real path on the Mac.
    public var path: String
    /// Its parent (nil at `/`).
    public var parent: String?
    /// The Mac's home folder, for `~` in titles.
    public var home: String
    /// Whether cmux on the Mac has Full Disk Access (protected folders open).
    public var fullDisk: Bool
    public var entries: [Entry]
    /// More items than one answer carries.
    public var truncated: Bool
    /// Each protected kind and whether it opens now (Full Disk Access or its own grant; hostd
    /// `grants`). Empty from a Mac before per-folder grants.
    public var grants: [String: Bool]

    public init(path: String, parent: String?, home: String, fullDisk: Bool, entries: [Entry], truncated: Bool = false,
                grants: [String: Bool] = [:]) {
        self.path = path
        self.parent = parent
        self.home = home
        self.fullDisk = fullDisk
        self.entries = entries
        self.truncated = truncated
        self.grants = grants
    }

    enum CodingKeys: String, CodingKey { case path, parent, home, fullDisk = "full_disk", entries, truncated, grants }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        parent = try c.decodeIfPresent(String.self, forKey: .parent)
        home = try c.decodeIfPresent(String.self, forKey: .home) ?? ""
        fullDisk = try c.decodeIfPresent(Bool.self, forKey: .fullDisk) ?? false
        entries = try c.decodeIfPresent([Entry].self, forKey: .entries) ?? []
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        grants = (try? c.decodeIfPresent([String: Bool].self, forKey: .grants)) ?? [:]
    }

    /// The path as the person reads it: `~/…` under the Mac's home folder.
    public var displayPath: String { Self.display(path, home: home) }

    public static func display(_ path: String, home: String) -> String {
        guard !home.isEmpty else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// The child's full path.
    /// The items whose name holds `query` (case and diacritics ignored), in listing order; all of
    /// them for a blank query.
    public func matching(_ query: String) -> [Entry] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return entries }
        return entries.filter { $0.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    public func path(of entry: Entry) -> String {
        path == "/" ? "/" + entry.name : path + "/" + entry.name
    }
}

/// Whether a Mac lists its folders for this iPhone now (its `version` capabilities).
public enum MacFolderSupport: Equatable, Sendable {
    /// `folders-v1`: the Mac serves folders.
    case serves
    /// `folders-switch-v1` alone: Let iPhones Browse Folders is off on the Mac.
    case switchedOff
    /// Neither: a cmux on the Mac from before folder browsing (or one that hasn't said yet).
    case older

    public static let capability = "folders-v1"
    public static let switchCapability = "folders-switch-v1"

    public init(capabilities: Set<String>?) {
        if capabilities?.contains(Self.capability) == true {
            self = .serves
        } else if capabilities?.contains(Self.switchCapability) == true {
            self = .switchedOff
        } else {
            self = .older
        }
    }
}

/// What the Mac says about this iPhone's folder grant there.
public struct MacFolderStatus: Decodable, Equatable, Sendable {
    public var granted: Bool
    public var home: String
    public var fullDisk: Bool
    /// Each protected kind and whether it opens now (hostd `grants`); empty from an older Mac.
    public var grants: [String: Bool]

    public init(granted: Bool, home: String = "", fullDisk: Bool = false, grants: [String: Bool] = [:]) {
        self.granted = granted
        self.home = home
        self.fullDisk = fullDisk
        self.grants = grants
    }

    enum CodingKeys: String, CodingKey { case granted, home, fullDisk = "full_disk", grants }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        granted = try c.decodeIfPresent(Bool.self, forKey: .granted) ?? false
        home = try c.decodeIfPresent(String.self, forKey: .home) ?? ""
        fullDisk = try c.decodeIfPresent(Bool.self, forKey: .fullDisk) ?? false
        grants = (try? c.decodeIfPresent([String: Bool].self, forKey: .grants)) ?? [:]
    }
}

/// Which of the person's actions a grant carries to the Mac (hostd `folders` `trigger`).
public enum MacFolderGrantTrigger: String, Sendable {
    /// OK on the first-use note "“cmux” Can See Folders on “<Mac>”", or Allow on the Mac's
    /// Settings page.
    case allowedOnIPhone = "allowed_on_iphone"
    /// Access all folders on your Macs (onboarding, Settings > Folders on Macs).
    case allowedUpFront = "allowed_up_front"
}

/// A refusal of the Mac's `folders` service, in the person's words.
/// How the folder browser retries by itself, never with a "Try Again" button
/// (scripts/cmux-next/check-retry-prompts.py; Leo, 2026-11-22: "vacuous decisions like that should be
/// just done"). While a folder page is shown it reads again with jittered backoff until it gets an
/// answer; leaving the page stops it.
public enum MacFolderRetry {
    /// A failure the link or the Mac heals by itself (the Mac asleep or unreachable, a slow answer, a
    /// garbled frame): the page keeps what it showed and says it in one quiet line only once it has
    /// lasted the shared bound (`QuietStatusGate.threshold`). Any other code is a state the person can
    /// act on (the Mac's switch, Full Disk Access, an update) and shows at once; the retries clear it
    /// when the Mac changes.
    public static func isTransient(_ error: MacFolderError) -> Bool {
        ["offline", "timeout", "error", "protocol"].contains(error.code)
    }

    /// The first wait and the longest one.
    public static let first: Duration = .seconds(1)
    public static let longest: Duration = .seconds(30)

    /// The wait before try `attempt` (1 after the first failure), doubling from `first` up to
    /// `longest`, each moved by up to a fifth either way: `jitter` in 0...1 (0.5 is none).
    public static func delay(attempt: Int, jitter: Double) -> Duration {
        let base = min(Self.longest / .seconds(1), (Self.first / .seconds(1)) * pow(2, Double(max(0, attempt - 1))))
        let spread = 1 + 0.4 * (min(1, max(0, jitter)) - 0.5)
        return .milliseconds(Int((base * spread * 1000).rounded()))
    }
}

public struct MacFolderError: Error, Equatable, Sendable {
    /// The Mac's close code (`off`, `not_granted`, `privacy`, `not_found`, `unreadable`, …). Any
    /// other refusal shows as the Mac words it.
    public var code: String
    public var message: String
    /// For a `privacy` refusal whose folder is known: the setting that opens it.
    public var access: MacPrivacyAccess?

    public init(code: String, message: String, access: MacPrivacyAccess? = nil) {
        self.code = code
        self.message = message
        self.access = access
    }

    /// The person's sentence for a close code from Mac `macName`. `path` is the folder the phone
    /// asked for: a `privacy` refusal names the grant that opens it (that folder's own Files &
    /// Folders switch, else Full Disk Access) when the path says which folder it is.
    public static func from(code: String, reason: String, macName: String, path: String? = nil) -> MacFolderError {
        if code == "privacy", let kind = path.flatMap(MacPrivacyAccess.folderKind(ofPath:)) {
            let access = MacPrivacyAccess.access(kind: kind)
            return MacFolderError(code: code, message: access.title(macName: macName) + ". " + access.settingsPath, access: access)
        }
        let message: String = switch code {
        case "off": String(localized: "Let iPhones Browse Folders is off on \(macName). Turn it on in cmux Settings > Mobile on that Mac.")
        case "unknown_service": String(localized: "Update cmux on \(macName) to browse its folders from this iPhone.")
        case "not_granted": String(localized: "\(macName) hasn't allowed this iPhone to see its folders yet.")
        case "privacy": String(localized: "macOS protects this folder. To see it, give cmux Full Disk Access on \(macName) (System Settings > Privacy & Security).")
        case "not_found": String(localized: "This folder isn't on \(macName) anymore.")
        case "unreadable": String(localized: "cmux on \(macName) can't read this folder.")
        case "not_a_folder": String(localized: "This isn't a folder.")
        default: reason.isEmpty ? String(localized: "Couldn't load folders from \(macName).") : reason
        }
        return MacFolderError(code: code, message: message)
    }
}

/// Where a phone reaches a Mac's folders (a live Mac's hostd, or the mock store).
@MainActor
public protocol MacFolderBackend: AnyObject {
    /// Whether `macID` serves folders now, from what its `version` said.
    func folderSupport(on macID: String) -> MacFolderSupport
    /// This iPhone's grant on the Mac (`folders {op: status}`).
    func folderStatus(on macID: String) async throws -> MacFolderStatus
    /// Records the person's Allow on the Mac (`folders {op: grant, trigger, name}`, with this iPhone's
    /// name for the Mac's list of allowed iPhones).
    func grantFolders(on macID: String, trigger: MacFolderGrantTrigger) async throws -> MacFolderStatus
    /// Takes this iPhone's grant back on the Mac (`folders {op: revoke}`).
    func revokeFolders(on macID: String) async throws
    /// One folder (`folders {op: list, path, hidden}`); `path` is absolute or `~`.
    func listFolder(_ path: String, hidden: Bool, on macID: String) async throws -> MacFolderListing
}

/// One run of "browse a Mac's folders": the first-use note, the grant on the Mac, the listings.
/// The views show what it says; every decision (note or not, grant or not, which trigger) is here.
@MainActor
@Observable
public final class MacFolderBrowsing {
    /// The first-use note "“cmux” Can See Folders on “<Mac>”" on screen. It only informs (T14, made
    /// inform-only by T45; Aziz: "Everything should be allowed by default."): its one button, OK,
    /// goes on to the folders.
    public struct Ask: Identifiable, Equatable {
        public var macID: String
        public var macName: String
        /// Choosing a folder for a task (the inline composer's folder chip): the browser's one
        /// button uses the folder on screen instead of starting a workspace there.
        public var choosing = false
        public var id: String { macID }
    }

    /// The browser sheet for one Mac.
    public struct Session: Identifiable, Equatable {
        public var macID: String
        public var macName: String
        /// Choosing a folder for a task (the inline composer's folder chip): the browser's one
        /// button uses the folder on screen instead of starting a workspace there.
        public var choosing = false
        public var id: String { macID }

        public init(macID: String, macName: String, choosing: Bool = false) {
            self.macID = macID
            self.macName = macName
            self.choosing = choosing
        }
    }

    public let access: MacFolderAccess
    @ObservationIgnored public weak var backend: (any MacFolderBackend)?
    /// The first-use note on screen, if any.
    public var asking: Ask? = nil
    /// The folder browser on screen, if any.
    public var browsing: Session? = nil

    /// The account's Macs, for taking grants back when Allow for every Mac ends.
    @ObservationIgnored public var knownMacs: () -> [String] = { [] }
    /// Revokes on their way to Macs, by Mac.
    @ObservationIgnored private var revoking: [String: Task<Void, Never>] = [:]

    public init(access: MacFolderAccess = .shared, backend: (any MacFolderBackend)? = nil) {
        self.access = access
        self.backend = backend
        access.onChoiceChanged { [weak self] macID, choice in self?.choiceChanged(macID, to: choice) }
    }

    /// A Mac's choice left Allow (Don't Allow or Ask First, in Settings), or Allow for
    /// every Mac ended: each Mac it covered takes this iPhone's grant back, so its list of allowed
    /// iPhones says what the person chose. Best effort: a Mac out of reach keeps the grant until its
    /// switch or Remove iPhone clears it, and this iPhone still never lists its folders without Allow.
    func choiceChanged(_ macID: String?, to choice: MacFolderChoice) {
        guard choice != .allow else { return }
        let macs = macID.map { [$0] } ?? knownMacs().filter { access.choice(for: $0) != .allow }
        for mac in macs {
            guard let backend, backend.folderSupport(on: mac) == .serves else { continue }
            let before = revoking[mac]
            revoking[mac] = Task { [weak backend] in
                await before?.value
                try? await backend?.revokeFolders(on: mac)
            }
        }
    }

    /// Waits for the revokes sent so far (tests).
    public func settleRevokes() async {
        let tasks = revoking
        for task in tasks.values { await task.value }
    }

    /// Whether the New Workspace menu offers Browse Folders… on this Mac: not after the person chose
    /// Don't Allow for it in Settings, and not on a Mac from before folder browsing.
    public func offersBrowsing(on macID: String) -> Bool {
        guard access.choice(for: macID) != .deny, let backend else { return false }
        return backend.folderSupport(on: macID) != .older
    }

    /// The person chose Browse Folders… on a Mac: the first-use note the first time, else the browser.
    public func browse(macID: String, macName: String, choosing: Bool = false) {
        switch access.choice(for: macID) {
        case .ask: asking = Ask(macID: macID, macName: macName, choosing: choosing)
        case .allow: browsing = Session(macID: macID, macName: macName, choosing: choosing)
        case .deny: break
        }
    }

    /// The person read the first-use note (`presented`, else the one on screen) and tapped OK: the
    /// Mac's folders open (the browser records the grant on the Mac), and the note never shows again
    /// for this Mac. There is no answer that stops the flow.
    public func acknowledge(_ presented: Ask? = nil) {
        guard let ask = presented ?? asking else { return }
        if asking?.macID == ask.macID { asking = nil }
        access.setChoice(.allow, for: ask.macID)
        browsing = Session(macID: ask.macID, macName: ask.macName, choosing: ask.choosing)
    }

    /// The trigger a grant for this Mac carries: its own Allow, or the person's Allow for every Mac.
    public func trigger(for macID: String) -> MacFolderGrantTrigger {
        access.hasOwnChoice(macID) ? .allowedOnIPhone : .allowedUpFront
    }

    /// The first listing of a browser session: makes sure the Mac holds this iPhone's grant
    /// (sending the person's Allow when it does not), then lists `path` (default home).
    public func open(_ path: String = "~", hidden: Bool = false, on macID: String, macName: String) async throws -> MacFolderListing {
        guard access.choice(for: macID) == .allow else {
            throw MacFolderError(code: "not_granted", message: String(localized: "Allow cmux to see folders on \(macName) in Settings > Folders on Macs."))
        }
        guard let backend else { throw MacFolderError(code: "offline", message: String(localized: "Not connected to \(macName).")) }
        switch backend.folderSupport(on: macID) {
        case .older: throw MacFolderError.from(code: "unknown_service", reason: "", macName: macName)
        case .switchedOff: throw MacFolderError.from(code: "off", reason: "", macName: macName)
        case .serves: break
        }
        try await worded(macName) {
            let status = try await backend.folderStatus(on: macID)
            if !status.granted {
                _ = try await backend.grantFolders(on: macID, trigger: self.trigger(for: macID))
            }
        }
        return try await list(path, hidden: hidden, on: macID, macName: macName)
    }

    /// A later listing in the same session. A Mac that lost the grant meanwhile (its switch was
    /// turned off and on) gets the person's standing Allow again, once.
    public func list(_ path: String, hidden: Bool = false, on macID: String, macName: String) async throws -> MacFolderListing {
        guard let backend else { throw MacFolderError(code: "offline", message: String(localized: "Not connected to \(macName).")) }
        return try await worded(macName) {
            do {
                return try await backend.listFolder(path, hidden: hidden, on: macID)
            } catch let error as MacFolderError where error.code == "not_granted" && self.access.choice(for: macID) == .allow {
                _ = try await backend.grantFolders(on: macID, trigger: self.trigger(for: macID))
                return try await backend.listFolder(path, hidden: hidden, on: macID)
            }
        }
    }

    /// A refusal that came with only the Mac's close code gets the person's sentence, with the
    /// Mac's name.
    private func worded<T>(_ macName: String, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as MacFolderError where error.message.isEmpty {
            throw MacFolderError.from(code: error.code, reason: "", macName: macName)
        }
    }
}
