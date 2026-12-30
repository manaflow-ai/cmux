public import CmuxNextCompat
public import Foundation

public typealias BrowserMediaState = CmuxNextCompat.BrowserMediaState
public typealias BrowserMediaAction = CmuxNextCompat.BrowserMediaAction

public typealias BrowserMediaCommand = CmuxNextCompat.BrowserMediaCommand

/// What ``BrowserMediaCommand/pictureInPicture`` did in the page.
public nonisolated enum BrowserPictureInPicture: String, Sendable {
    /// A video started to float.
    case entered
    /// The floating video went back into its tab.
    case exited
    /// The page has no video to float.
    case noVideo
    /// The page's video may not float (`disablePictureInPicture`, an engine without it).
    case unsupported
}

/// A page whose tab can be muted (cx-d0d.24): Mute Tab keeps every sound of
/// the page muted, across navigations, until Unmute, as Chrome's Mute site.
/// The engine mutes the page (Chromium's `SetAudioMuted`, WebKit's page
/// mute): media, Web Audio and every frame. The media scripts also set the
/// elements' `muted`, which the page sees, so its own controls show the mute.
@MainActor
public protocol BrowserAudioMuting: AnyObject {
    func setAudioMuted(_ muted: Bool)
}
