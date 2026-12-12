import AppKit
import CmuxNextBrowser
import Foundation
import UiShellShootKit

// CmuxNextBrowser's scenes as a library: the host (UiBrowserHost) shoots them and the gallery (cmux-ui-gallery, UiGallery) browses
// them, so both draw the same windows. Names stay literal `UiShellScene(name: "...")`:
// scripts/cmux-next/check-ui-shell-scenes.py reads them.
@MainActor
public enum UiBrowserScenes {
    public static func all() -> [UiShellScene] {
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
            // A page's link to another app ("wants to open Slack"): short and long hosts, narrow panes, a popup.
            UiShellScene(name: "prompt-external-app", module: "CmuxNextBrowser", keeping: ExternalAppUiScene.show),
        ]
        #else
        []
        #endif
    }
}
