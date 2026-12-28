extension SettingDescriptor {
    /// A security setting: only the person at this Mac changes it (`SettingsSchema.AgentRefusal.person`).
    public nonisolated var isProtected: Bool { SettingsSchema.agentRefusedKeys[id] == .person }
}

extension SettingsSchema {
    /// The `--confirm` card's button that opens the Touch ID or password question.
    public static var protectedChangeOwnerButton: String { SettingsText.text("protectedSetting.useOwner", "Use Touch ID or Password…") }

    /// Why that question does not come now: the last one was just cancelled, and it waits for `left` (``OwnerQuestionPause``).
    public static func protectedChangeWaits(_ left: Duration) -> String {
        String(format: SettingsText.text("protectedSetting.ownerWaits", "Touch ID or your password was just cancelled. Try again in %@."), OwnerQuestionPause.text(left))
    }

    /// The Touch ID or password question for a change to settings named `names`; macOS shows it after
    /// "cmux is trying to": each of them, so nothing the yes covers goes unsaid. nil is every setting (Reset All Settings).
    public static func protectedChangeReason(_ names: [String]?) -> String {
        guard let names else { return SettingsText.text("protectedSetting.resetAllReason", "reset every cmux setting, the protected ones included") }
        return String(format: SettingsText.text("protectedSetting.reason", "change the protected setting “%@”"),
                      names.joined(separator: ", "))
    }
}

/// SECURITY: the one check before the app writes a security setting as the person, inside the write itself
/// (``SettingsController/setSettings(_:by:)``, the resets and the raw write), so no dialog, switch, menu or
/// card can go around it: an Accessibility press or a posted click reaches those too. It asks for Touch ID or
/// the login password (``ask``), unless the caller already saw the person make this change (``proven(_:_:)``).
@MainActor
public final class SettingsPersonGate {
    /// Asks the person at this Mac with this text. nil refuses.
    public var ask: (@MainActor (String) async -> Bool)?

    /// The settings whose change the person already made in the task in progress.
    private nonisolated enum Proof {
        case every
        case keys(Set<String>)
        @TaskLocal static var current: Proof?

        func covers(_ key: String) -> Bool {
            switch self {
            case .every: true
            case .keys(let keys): keys.contains(key)
            }
        }
    }

    /// SECURITY: runs `write` with the person's yes to a change of `descriptors` (nil: every setting) already
    /// had. Only for a caller that has just checked it: the Settings page after its own check, the `--confirm`
    /// card, and a batch that asked once.
    public static func proven<Result>(_ descriptors: [SettingDescriptor]?, _ write: @MainActor () async throws -> Result) async rethrows -> Result {
        let proof = descriptors.map { Proof.keys(Set($0.map(\.id))) } ?? .every
        return try await Proof.$current.withValue(proof) { try await write() } // concurrency-allow: the async overload binds inside the task of this write
    }

    /// Passes when none of `descriptors` (nil: every setting) is a security setting, or the person says yes.
    /// Any other writer than the person passes: the write's own policy refuses it.
    public func require(_ descriptors: [SettingDescriptor]?, by writer: SettingWriter) async throws {
        guard writer == .user else { return }
        let guarded = descriptors?.filter { $0.isProtected && Proof.current?.covers($0.id) != true }
        if let guarded, guarded.isEmpty { return }
        if guarded == nil, case .every? = Proof.current { return }
        guard await ask?(SettingsSchema.protectedChangeReason(guarded?.map(\.title))) == true else {
            throw SettingUserOnly(key: guarded?.first?.id ?? "*", writer: writer)
        }
    }

    /// ``require(_:by:)`` for a batch of writes. A managed key and a value its row refuses change nothing, so they
    /// ask nothing: the write says why. The older name of a security setting is that setting.
    func require(_ writes: [(path: [String], value: JSONValue?)], by writer: SettingWriter, managed: [String: ManagedSource]) async throws {
        try await require(writes.compactMap { write in
            guard let row = SettingsSchema.descriptor(for: write.path) else { return SettingsSchema.protectedSetting(replacing: write.path) }
            return managed[row.id] == nil && write.value.map({ row.accepts($0) }) ?? true ? row : nil
        }, by: writer)
    }

    /// The paths of `saved` that a restore over `root` may write, after one question for the security settings it
    /// changes. Their no takes those out, so the rest still goes back, and is returned to throw after it.
    func restorable(_ saved: SettingsFileValues, over root: JSONValue) async throws -> (paths: [[String]], refused: SettingUserOnly?) {
        let free = saved.paths.filter { !SettingsSchema.needsPersonHere($0) }
        let guarded = saved.paths.filter { SettingsSchema.needsPersonHere($0) && root.value(at: $0) != saved.values[$0] }
        let rows = Set(guarded.flatMap { SettingsSchema.protectedSettings(at: $0).map(\.id) })
        do {
            try await require(SettingsSchema.all.filter { rows.contains($0.id) }, by: .user)
        } catch let refused as SettingUserOnly {
            return (free, refused)
        }
        return (free + guarded, nil)
    }

    /// Runs `write` for each of `descriptors`, as the person, after one question for them all.
    func askingOnce(_ descriptors: [SettingDescriptor], _ write: @MainActor (SettingDescriptor) async -> Void) async throws {
        try await require(descriptors, by: .user)
        await Self.proven(descriptors) {
            for descriptor in descriptors { await write(descriptor) }
        }
    }
}
