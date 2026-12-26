extension SettingDescriptor {
    /// A security setting: only the person at this Mac changes it (`SettingsSchema.AgentRefusal.person`).
    public nonisolated var isProtected: Bool { SettingsSchema.agentRefusedKeys[id] == .person }
}

extension SettingsSchema {
    /// The Touch ID or password question for a change to settings named `names`; macOS shows it after
    /// "cmux is trying to". nil is every setting (Reset All Settings).
    public static func protectedChangeReason(_ names: [String]?) -> String {
        guard let names else { return SettingsText.text("protectedSetting.resetAllReason", "reset every cmux setting, the protected ones included") }
        return String(format: SettingsText.text("protectedSetting.reason", "change the protected setting “%@”"), names.joined(separator: ", "))
    }
}

/// SECURITY: the check of a control that can change any setting (the palette's rows, Toggle Setting, the
/// Customizations menu) before it writes as the person: a security setting needs the person at this Mac,
/// because an Accessibility press or a posted click reaches these controls too.
@MainActor
public final class SettingsPersonGate {
    /// Whether the person at this Mac makes this choice now: their own click or key, else Touch ID or the
    /// login password, asked with this text. nil refuses.
    public var ask: (@MainActor (String) async -> Bool)?

    /// `descriptors`, when the person makes the choice or none of them is a security setting. Any other
    /// writer passes: `setSetting` refuses it.
    public func passed(_ descriptors: [SettingDescriptor], by writer: SettingWriter) async throws -> [SettingDescriptor] {
        let guarded = descriptors.filter(\.isProtected)
        guard writer == .user, let first = guarded.first else { return descriptors }
        guard await ask?(SettingsSchema.protectedChangeReason(guarded.map(\.title))) == true else {
            throw SettingUserOnly(key: first.id, writer: writer)
        }
        return descriptors
    }

    /// `setSetting` of `settings` after ``passed(_:by:)``.
    public func set(_ descriptor: SettingDescriptor, to value: JSONValue?, by writer: SettingWriter, in settings: SettingsController) async throws {
        for descriptor in try await passed([descriptor], by: writer) {
            try await settings.setSetting(descriptor, to: value, by: writer)
        }
    }
}
