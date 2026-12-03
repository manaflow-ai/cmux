import AppKit
import CmuxNextBrowser
import Foundation
import UiShellShootKit

/// The UI shell's CmuxNextBrowser host (goal auto-ui-preview-under-60s): `cmux-ui-browser --shoot DIR [--scene NAME,...]` draws
/// CmuxNextBrowser's scene into DIR from an incremental build of the module and what it needs, without the app.
@main @MainActor struct UiBrowserHostMain {
    static func main() {
        UiShellShooter.runIfAsked { _ in scenes() }
        FileHandle.standardError.write(Data("usage: cmux-ui-browser --shoot DIR [--scene NAME,...]\n".utf8))
        exit(64)
    }

    static func scenes() -> [UiShellScene] {
        #if DEBUG
        [
            UiShellScene(name: "browser-chrome", module: "CmuxNextBrowser", keeping: BrowserUiScene.show),
            // The screen-share picker and the Screen Sharing helper's grant notice, every state.
            UiShellScene(name: "screen-share-picker", module: "CmuxNextBrowser",
                         keeping: { ScreenShareUiScene.show("screen-share-picker") }),
            UiShellScene(name: "screen-share-grant", module: "CmuxNextBrowser",
                         keeping: { ScreenShareUiScene.show("screen-share-grant") }),
            // A page's location read by the helper: the page's question and each notice.
            UiShellScene(name: "page-location", module: "CmuxNextBrowser",
                         keeping: { ScreenShareUiScene.show("page-location") }),
            // A page's camera and microphone opened by the helper: the page's questions and each notice.
            UiShellScene(name: "page-camera-mic", module: "CmuxNextBrowser",
                         keeping: { ScreenShareUiScene.show("page-camera-mic") }),
        ]
        #else
        []
        #endif
    }
}
