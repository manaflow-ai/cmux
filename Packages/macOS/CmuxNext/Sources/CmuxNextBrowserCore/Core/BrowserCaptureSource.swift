public import Foundation

/// A display or window the Screen Sharing helper can capture for a page's screen share (its worker's `sources`
/// answer, cmux-tui/crates/cmux-rd-host/src/browser_capture.rs): what the person picks in the prompt bar.
public nonisolated struct BrowserCaptureSource: Hashable, Sendable {
    public nonisolated enum Kind: Hashable, Sendable {
        case display
        case window
    }

    /// The worker's id: `display:<CGDirectDisplayID>` or `window:<CGWindowID>`.
    public var id: String
    public var kind: Kind
    /// A window's title (its app's name when untitled); empty for a display.
    public var title: String
    public var width: Int
    public var height: Int
    /// The display with the menu bar.
    public var isMain: Bool

    public init(id: String, kind: Kind, title: String, width: Int, height: Int, isMain: Bool = false) {
        self.id = id
        self.kind = kind
        self.title = title
        self.width = width
        self.height = height
        self.isMain = isMain
    }
}

/// Where the Screen Sharing helper stands for a page's screen share, as the prompt bar tells it
/// (`BrowserPromptKind.helperCaptureOff`).
public nonisolated enum BrowserHelperGrantStage: Hashable, Sendable {
    /// Before macOS asks: the page wants to share and the helper needs the person's OK once (Continue asks macOS).
    case ask
    /// Off: where to turn the helper on in System Settings. The page's request waits; cmux does not restart.
    case needed
    /// The person came back to cmux and the helper is still off.
    case stillOff
    /// The helper did not start or did not answer: the page's request was refused (answered `.accept`, OK).
    case notRunning
}

/// Why a page cmux allowed gets no location from the Screen Sharing helper, as the prompt bar tells it
/// (`BrowserPromptKind.helperLocationOff`; plans/cmux-next/browser-permissions-shared-helper.md §7.2).
public nonisolated enum BrowserHelperLocationOff: Hashable, Sendable {
    /// macOS keeps Location Services off for the helper (the person said no, or turned it off).
    case denied
    /// Location Services are off for the whole Mac.
    case servicesOff
    /// The helper did not start or did not answer.
    case notRunning

    /// System Settings' Location Services list, where the person turns the helper (or the service) on.
    public var settingsURL: URL? {
        self == .notRunning ? nil : URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")
    }
}
