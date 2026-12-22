#if os(iOS)
import CmuxMobileModel
import CmuxMobileRealtime
import CmuxMobileSettings
import CmuxMobileVoice
import SwiftUI

extension ShellModel {
    /// How a Chief call shows what the person asks to see: this shell's own navigation. The call
    /// goes on in its pill, so what was opened is what is on screen.
    var callNavigator: ChiefCallNavigator {
        ChiefCallNavigator(openWorkspace: { [weak self] workspace, tabID in
            ChiefLiveCall.shared.isMinimized = true
            self?.open(target: .workspace(id: workspace.id, tabID: tabID))
        }, openScreen: { [weak self] screen in
            ChiefLiveCall.shared.isMinimized = true
            switch screen {
            case .chief: self?.navigate([.tab(.chief), .chief(NavigationPath())])
            case .workspaces: self?.navigate([.tab(.workspaces), .workspaces([], rebuild: false)])
            case .settings: self?.navigate([.tab(.settings), .settings([])])
            }
        })
    }
}

extension ChiefLiveCall {
    /// What Settings → Chief Calls offers for incoming calls; nil in a build with no voice.
    static var incomingSettings: ChiefIncomingCallSettings? {
        #if DEBUG
        ChiefIncomingCallSettings(allowMicrophone: { await MicrophonePermission().requestAccess() },
                                  tryIt: { ChiefIncomingCalls.shared.tryIt() })
        #else
        nil
        #endif
    }
}
#endif
