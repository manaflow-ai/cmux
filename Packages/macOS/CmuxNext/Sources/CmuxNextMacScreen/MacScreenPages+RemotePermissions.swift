import CmuxNextRemoteView

extension MacScreenPages {
    /// The app-owned permission policy for upstream media requests in remote view tabs.
    public var remoteUpstreamPermissions: any RemoteUpstreamPermissions {
        RemoteUpstreamPermissionsProvider { [weak self] kind in
            guard let self else { return false }
            if kind == .screen {
                await self.hubHost.share.requestAndWait(screenRecording: true)
                return self.hubHost.share.screenRecordingGranted
            }
            return await SystemUpstreamPermissions().request(kind)
        }
    }
}
