extension AcpmuxPersonLine {
    /// Returns the refusal to show if the target could not open its permission pane.
    package static func openScreenShareGrant(_ environment: AcpmuxEnvironment?, daemonID: String,
                                            deviceID: String, grant: String, fallback: String) async -> String? {
        guard let environment, let line = await open(environment, deadline: .seconds(30)) else { return fallback }
        defer { line.close() }
        guard line.isPerson else { return fallback }
        let result = await line.call("_acpmux/screen_share_open_grant",
                                     ["daemonId": daemonID, "deviceId": deviceID, "grant": grant])
        if result?["ok"] as? Bool == true { return nil }
        return result?["error"] as? String ?? line.lastError ?? fallback
    }
}
