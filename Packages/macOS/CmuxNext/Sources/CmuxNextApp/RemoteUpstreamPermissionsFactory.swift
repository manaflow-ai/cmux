import CmuxNextMacScreen
import CmuxNextRemoteView

@MainActor
func makeRemoteUpstreamPermissions(for pages: MacScreenPages) -> any RemoteUpstreamPermissions {
    RemoteUpstreamPermissionsProvider { kind in
        if kind == .screen {
            await pages.hubHost.share.requestAndWait(screenRecording: true)
            return pages.hubHost.share.screenRecordingGranted
        }
        return await SystemUpstreamPermissions().request(kind)
    }
}
