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

extension SettingsController {
    /// SECURITY: the check of a control that can change any setting (the palette's rows, Toggle Setting, the
    /// Customizations menu) before it writes as the person: a security setting among `descriptors` needs the
    /// person at this Mac (``personHere``), because an Accessibility press or a posted click reaches these
    /// controls too. Any other setting, and any other writer (which `setSetting` refuses), passes.
    public func requirePersonHere(_ descriptors: [SettingDescriptor], by writer: SettingWriter) async throws {
        let guarded = descriptors.filter(\.isProtected)
        guard writer == .user, let first = guarded.first else { return }
        guard await personHere?(SettingsSchema.protectedChangeReason(guarded.map(\.title))) == true else {
            throw SettingUserOnly(key: first.id, writer: writer)
        }
    }

    /// `setSetting` after ``requirePersonHere(_:by:)``.
    public func setSettingHere(_ descriptor: SettingDescriptor, to value: JSONValue?, by writer: SettingWriter) async throws {
        try await requirePersonHere([descriptor], by: writer)
        try await setSetting(descriptor, to: value, by: writer)
    }
}
