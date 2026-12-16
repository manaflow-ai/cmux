import CmuxNextCompat
public import Foundation

/// How cmux knows a program again: by who signed it, never by its name or path. A developer's program is its signing
/// identifier and team (every build they sign); one of Apple's is its identifier; one signed ad hoc (built on this Mac)
/// is that one build's code hash, so a rebuild asks again.
public struct ControlProgramIdentity: Sendable, Hashable, Codable {
    public var identifier: String
    public var teamID: String?
    public var apple: Bool
    /// Only for code signed ad hoc.
    public var cdhash: String?

    public init?(_ signature: ControlCodeSignature) {
        identifier = signature.identifier
        teamID = signature.teamID
        apple = signature.teamID == nil && signature.isApple
        cdhash = signature.teamID == nil && !signature.isApple ? signature.cdhash : nil
        guard teamID != nil || apple || cdhash != nil else { return nil }
    }

    /// The key it is listed under (`cmux app access list`, `cmux app access revoke`).
    public var key: String {
        if let teamID { return "\(teamID).\(identifier)" }
        if apple { return "apple.\(identifier)" }
        return "local.\(identifier).\(cdhash?.prefix(12) ?? "")"
    }

    /// Who signed it, for the list.
    public var signer: String { teamID.map { "team \($0)" } ?? (apple ? "Apple" : "this Mac (ad hoc)") }
}

/// One program the person allowed, and what for.
public struct ControlApprovedProgram: Sendable, Equatable, Codable {
    public var identity: ControlProgramIdentity
    public var name: String
    public var path: String
    public var uses: Set<ControlSensitiveUse>
    public var approvedAt: Date

    public init(identity: ControlProgramIdentity, name: String, path: String, uses: Set<ControlSensitiveUse>, approvedAt: Date = Date()) {
        self.identity = identity
        self.name = name
        self.path = path
        self.uses = uses
        self.approvedAt = approvedAt
    }
}

/// The programs the person allowed to use parts of the sensitive tier, kept where only cmux writes: the app's
/// Keychain (``Storage``), which another program of this user cannot change without macOS asking the person. Never
/// cmux.json: a list in a file would be one any program could add itself to.
///
/// The list is read once, on first use, off the main thread (the Keychain can take seconds), then kept in memory.
public final class ControlProgramApprovals: Sendable {
    /// Where the list is kept: the app's Keychain item (CmuxNextControlConsent), memory in tests.
    public struct Storage: Sendable {
        public var load: @Sendable () -> Data?
        public var save: @Sendable (Data) -> Void

        public init(load: @escaping @Sendable () -> Data?, save: @escaping @Sendable (Data) -> Void) {
            self.load = load
            self.save = save
        }

        /// A list kept in memory only (tests, and a build that has no Keychain to keep it in).
        public static func memory(_ initial: Data? = nil) -> Storage {
            let box = Mutex(initial)
            return Storage(load: { box.withLock { $0 } }, save: { data in box.withLock { $0 = data } })
        }
    }

    private let storage: Storage
    private let state = Mutex<[ControlApprovedProgram]?>(nil)

    public init(storage: Storage) {
        self.storage = storage
    }

    private func loaded() -> [ControlApprovedProgram] {
        if let list = state.withLock({ $0 }) { return list }
        let read = storage.load().flatMap { try? JSONDecoder().decode([ControlApprovedProgram].self, from: $0) } ?? []
        return state.withLock { current in
            if let current { return current }
            current = read
            return read
        }
    }

    private func change(_ body: (inout [ControlApprovedProgram]) -> Void) -> [ControlApprovedProgram] {
        _ = loaded()
        let list = state.withLock { current -> [ControlApprovedProgram] in
            var list = current ?? []
            body(&list)
            current = list
            return list
        }
        if let data = try? JSONEncoder().encode(list) { storage.save(data) }
        return list
    }

    /// Every program allowed, oldest first.
    public var all: [ControlApprovedProgram] { loaded() }

    /// Whether `identity` may do `use`.
    public func allows(_ identity: ControlProgramIdentity, _ use: ControlSensitiveUse) -> Bool {
        loaded().contains { $0.identity == identity && $0.uses.contains(use) }
    }

    /// Remembers the person's yes for `program` and `use`.
    public func approve(_ identity: ControlProgramIdentity, name: String, path: String, use: ControlSensitiveUse) {
        _ = change { list in
            if let index = list.firstIndex(where: { $0.identity == identity }) {
                list.modify(checked: index) { program in
                    program.uses.insert(use)
                    program.name = name
                    program.path = path
                }
            } else {
                list.append(ControlApprovedProgram(identity: identity, name: name, path: path, uses: [use]))
            }
        }
    }

    /// Takes back what the person allowed a program: one use, or every use (nil). Returns whether anything changed.
    @discardableResult
    public func revoke(key: String, use: ControlSensitiveUse? = nil) -> Bool {
        var changed = false
        _ = change { list in
            list = list.compactMap { program in
                guard program.identity.key == key else { return program }
                guard let use else {
                    changed = true
                    return nil
                }
                var kept = program
                changed = kept.uses.remove(use) != nil || changed
                return kept.uses.isEmpty ? nil : kept
            }
        }
        return changed
    }
}
