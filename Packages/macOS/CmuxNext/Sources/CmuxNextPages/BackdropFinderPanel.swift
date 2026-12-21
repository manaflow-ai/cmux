public import AppKit
import UniformTypeIdentifiers

/// Choose in Finder… for the background (`cmux.settings.backdrop.image.finder`): the native macOS open panel beside
/// the cmux picker. Leo, 2026-12-10: "for wallpaper selection potentially we want to go or be able to fall back to
/// the actual findr that's native." One folder (shuffled) or one picture or movie (used as a picked file is), a
/// sheet on `window` when there is one; nil when the person cancels.
@MainActor
public struct BackdropFinderPanel {
    public init() {}
    /// What the panel lets the person pick: folders always, and these files.
    static let fileTypes: [UTType] = [.image, .movie]

    public static func choose(in window: NSWindow?) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = true
        panel.allowedContentTypes = fileTypes
        panel.prompt = PageStrings.finderPrompt
        panel.message = PageStrings.finderMessage
        let response = await withCheckedContinuation { done in
            if let window, window.attachedSheet == nil {
                panel.beginSheetModal(for: window) { done.resume(returning: $0) }
            } else {
                panel.begin { done.resume(returning: $0) }
            }
        }
        return response == .OK ? panel.url : nil
    }
}
