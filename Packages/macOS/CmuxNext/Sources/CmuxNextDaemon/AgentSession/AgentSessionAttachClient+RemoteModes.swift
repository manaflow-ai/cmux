extension AgentSessionAttachClient {
    /// Remote SSH starts receive mode fields only after both keyed proof and the app's local grant.
    static func remoteStartModes(callerOwnsVM: Bool, servesKeyedReason: Bool, fullAccess: Bool,
                                 permissionMode: String?, startMode: String?) -> (permission: String?, mode: String?) {
        let allowed = callerOwnsVM || (servesKeyedReason && fullAccess)
        guard allowed else { return (nil, nil) }
        let permission = startPermissionMode(fullAccess ? (startMode ?? permissionMode) : permissionMode)
        return (permission, startMode.flatMap { $0.isEmpty ? nil : $0 })
    }
}
