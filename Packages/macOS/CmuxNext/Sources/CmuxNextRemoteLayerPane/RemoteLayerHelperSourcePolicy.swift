public import CmuxNextSettings

/// Read the current policy for each check, start and attach, including a restart in an existing pane.
public nonisolated struct RemoteLayerHelperSourcePolicy: Sendable {
    let current: @MainActor @Sendable () -> RemoteLayerHelperAllowedSources

    public init(_ sources: RemoteLayerHelperAllowedSources = .any) {
        current = { sources }
    }

    public init(settings: @escaping @MainActor @Sendable () -> SettingsController?) {
        current = {
            // A tab may be restored before the first settings load. Never assume a permissive policy then.
            guard let controller = settings(), controller.loadCount > 0 else { return .developerID }
            return HelpersAllowedSourcesSetting.read(controller.snapshot.root)
        }
    }
}

nonisolated extension RemoteLayerCode {
    // Developer ID intermediate and Developer ID Application leaf. A Team ID alone also matches
    // development signatures. Check macOS's view of the actual code, never the certificate's display name.
    static let developerIDRequirement = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
        + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

    func allowed(by sources: RemoteLayerHelperAllowedSources) -> Bool {
        Self.allowed(by: sources, sealed: sealed, teamID: signer.teamID, satisfies: satisfies)
    }

    static func allowed(by sources: RemoteLayerHelperAllowedSources, sealed: Bool, teamID: String?,
                        satisfies: (String) -> Bool) -> Bool {
        switch sources {
        case .any: true
        case .developerID: sealed && teamID != nil && satisfies(developerIDRequirement)
        }
    }
}
