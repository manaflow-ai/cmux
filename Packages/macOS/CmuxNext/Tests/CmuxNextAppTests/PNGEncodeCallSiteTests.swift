import Foundation
import Testing

/// Detector for hang-watch 3cbda935f7's class: a PNG encode (`NSBitmapImageRep.representation(using: .png)`,
/// `representationOfImageReps`) run on the main actor. Writing the PNG's color profile hung NIGHTLY's main thread
/// 2.1 s on page-ins under swap (cosmic-gray, 2026-11-28; a favicon encoded inside the New Tab page's main-actor
/// observation task). Every encode goes through `CGImage.pngData()` in `CmuxNextCompat/OffMainPNG.swift`
/// (`pngDataOffMain()`, `PNGDataURLCache`, `AppServices.faviconURLs`); the files listed below encode elsewhere, each with why.
struct PNGEncodeCallSiteTests {
    private static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources", isDirectory: true)

    /// Files that may still encode a PNG with AppKit, and why. Shrink it; a new entry needs a reason it is not on the
    /// main actor or is small and cached.
    private static let allowed: [String: String] = [
        "CmuxNextAgentActivity/AgentActivityMockSource.swift": "inside Task.detached (demo frames)",
        "CmuxNextImportCards/ImportAppIconCache.swift": "nonisolated renderLive, called from a detached task",
        "CmuxNextOnboarding/Page/OnboardingPageImages.swift": "@concurrent nonisolated draw",
        "CmuxNextAgentPane/AgentPaneReplyBrowsers.swift": "32 px browser icon, encoded once and cached",
        "CmuxNextAgentPane/AttachmentSourceIcons.swift": "small source icon, encoded once and cached",
        "CmuxNextAgentPane/AgentPaneReplyLinks.swift": "favicon, cached per NSImage by AgentPaneFaviconPNGs (sync reply build)",
        "CmuxNextAgentPane/HarnessSymbolImages.swift": "SF Symbol, encoded once and cached",
        "CmuxNextMobileHost/PairingQRCode.swift": "one QR code when pairing opens",
        "CmuxNextOnboarding/Immersive/ImmersiveOnboardingQRCode.swift": "one small QR code per payload, cached",
        "CmuxNextOnboarding/Immersive/ImmersiveOnboardingPageProvider.swift": "small onboarding icon, encoded once per key and cached",
        "CmuxNextAgentPane/AgentPaneImageCopies+Menu.swift": "STILL MAIN ACTOR: the lazy pasteboard provider (#68683) encodes only when an app pastes PNG, never at Copy; the provider answers synchronously",
        "CmuxNextRemoteView/Clipboard/RemoteClipboardBridge.swift": "STILL MAIN ACTOR: a screen share copy whose pasteboard has TIFF and no PNG (#68739), once per copy; next to move",
        "CmuxNextNotifications/StatusNotificationImage.swift": "small status glyph, cached by key",
        "CmuxNextSidebar/Views/GroupEditor/GroupEditorSession.swift": "32 pt icon on an explicit user pick",
        "CmuxNextDesign/Text/LabelParityProbe.swift": "debug probe, never in a user flow",
        "CmuxNextApp/Control/DebugAgentPane.swift": "debug control command",
        "CmuxNextApp/Focus/DebugPaletteCapture.swift": "debug capture command",
        "CmuxNextApp/Popups/DebugPopups.swift": "debug control command",
        "CmuxNextPages/PageWebView+Debug.swift": "debug control command",
    ]

    /// Files that encode with ImageIO (`CGImageDestinationCreateWith*`: the same ColorSync profile write that hung), and
    /// where that runs. Audited for hang-watch 3cbda935f7's class sweep; a new entry needs a reason it is off the main
    /// actor. The ones still on the main actor say so and are the next to move.
    private static let imageIOAllowed: [String: String] = [
        "CmuxNextCompat/OffMainPNG.swift": "the off-main encoder itself (pngDataOffMain, PNGDataURLCache)",
        "CmuxNextAgentPane/AgentPaneCapture.swift": "nonisolated encode under @concurrent capture",
        "CmuxNextAgentPane/AgentPaneReplyImages.swift": "nonisolated struct, reached from @concurrent local/remote",
        "CmuxNextAgentPane/AgentPaneVideoInfo.swift": "JPEG frames for AgentVideoFrames.read, @concurrent",
        "CmuxNextApp/Control/AppBrowserPage+Screenshot.swift": "@concurrent pngData",
        "CmuxNextApp/Control/DebugWindowRecord.swift": "debug control command",
        "CmuxNextApp/IconAssets/IconAssetStore.swift": "prepare(downloaded:) runs in @concurrent download",
        "CmuxNextApp/Pages/AppsGlyphResource.swift": "nonisolated png, called from Task.detached",
        "CmuxNextApp/Pages/SettingsIconAssets.swift": "@concurrent encoded",
        "CmuxNextAccounts/AccountAvatarImages.swift": "nonisolated webDataURL, called from Task.detached",
        "CmuxNextApp/Phone/PhoneChiefFeedback.swift": "nonisolated upload path",
        "CmuxNextApps/Operations/MediaAppOps+Card.swift": "STILL MAIN ACTOR: 176 px artwork, once per track (ArtworkURL); next to move",
        "CmuxNextCompat/PreviewImageCache+Compression.swift": "compressed() runs in Task.detached",
        "CmuxNextBrowser/DesignMode/BrowserDesignModeCard+Crop.swift": "nonisolated crop, called from Task.detached",
        "CmuxNextBrowserImport/Import/ImportDestination.swift": "avatarPNG called from Task.detached",
        "CmuxNextDesign/BackdropImageStore.swift": "nonisolated write in the store's detached load",
        "CmuxNextDesign/BackdropShaderRenderer.swift": "poster stills render off the main thread (detached decode)",
        "CmuxNextDesign/DesktopPicture.swift": "320x200 fill-color PNG, written once per color then reused from disk",
        "CmuxNextDesign/GlassLens/GlassBackdropImages.swift": "JPEG data URL in Task.detached",
        "CmuxNextDesign/Launch/PageImageEncoding.swift": "launch frames, encoded in detached tasks / work.run",
        "CmuxNextDesign/Windows/WindowFrame.swift": "@concurrent writeAll; writeStrip is DEBUG-only",
        "CmuxNextDictation/VoiceRoom/VoiceRoomScreenReader.swift": "@concurrent read",
        "CmuxNextFavicons/PersistedFavicons.swift": "png(of:for:) runs on the keeper's CoalescingFileWriter queue (cmux#74434)",
        "CmuxNextFeedback/FeedbackImagePreparer.swift": "JPEG in the @concurrent prepare",
        "CmuxNextFeedback/SendFeedbackView+Attachments.swift": "nonisolated pngData(fromTIFF:), called from Task.detached",
        "CmuxNextFloating/Avatars/AgentAvatars.swift": "dataURL runs in Task.detached",
        "CmuxNextFloating/Avatars/AvatarUploads.swift": "prepare runs in Task.detached",
        "CmuxNextHome/NativeTranscript/HomeFixtureMedia.swift": "test fixture media",
        "CmuxNextHomeEngine/HomeAttachmentCache.swift": "nonisolated Sendable cache, async thumbnail path",
        "CmuxNextHomeEngine/HomeChiefFiles.swift": "runs only inside Task.detached",
        "CmuxNextHomeEngine/HomeChiefPictureCrop.swift": "nonisolated render; the crop panel's Save calls it from Task.detached",
        "CmuxNextNowPlaying/SystemNowPlaying.swift": "artwork in Task.detached",
        "CmuxNextOnboarding/Model/FirstRunChoicesSettingsSource.swift": "@concurrent previews",
        "CmuxNextPages/GlassParity/GlassParityPlayground+Measure.swift": "parity playground (debug)",
        "CmuxNextBrowserCore/PastedImagePNG.swift": "@concurrent addPNG",
        "CmuxNextRemoteLayerPane/RemoteLayerHelperLook.swift": "nonisolated png, reached from the @concurrent read(path:)",
        "CmuxNextRemoteLayerPane/RemoteLayerPanes+Helpers.swift": "@concurrent encoded(_:), a helper's icon as PNG",
    ]

    @Test func imageIOEncodesAreAudited() throws {
        let pattern = try Regex(#"CGImageDestinationCreateWith"#)
        let files = try #require(FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil))
        var hits: [String] = []
        var seen: Set<String> = []
        for case let url as URL in files where url.pathExtension == "swift" {
            let relative = String(url.standardizedFileURL.path.dropFirst(Self.sources.standardizedFileURL.path.count + 1))
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let code = line.drop { $0 == " " }
                guard !code.hasPrefix("//"), line.contains(pattern) else { continue }
                seen.insert(relative)
                if Self.imageIOAllowed[relative] == nil { hits.append("\(relative):\(index + 1): \(code)") }
            }
        }
        #expect(hits.isEmpty, "encode with CGImage.pngDataOffMain() or off the main actor, then list the file with where it runs (an image encode on the main thread hung NIGHTLY 2.1 s, hang-watch 3cbda935f7):\n\(hits.joined(separator: "\n"))")
        let stale = Set(Self.imageIOAllowed.keys).subtracting(seen).sorted()
        #expect(stale.isEmpty, "these no longer encode with ImageIO; drop them from the allowlist: \(stale)")
    }

    @Test func pngEncodesGoThroughTheOffMainEncoder() throws {
        let pattern = try Regex(#"representation\(using: *\.png|representationOfImageReps"#)
        let files = try #require(FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil))
        var hits: [String] = []
        var seen: Set<String> = []
        var scanned = 0
        for case let url as URL in files where url.pathExtension == "swift" {
            scanned += 1
            let relative = String(url.standardizedFileURL.path.dropFirst(Self.sources.standardizedFileURL.path.count + 1))
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let code = line.drop { $0 == " " }
                guard !code.hasPrefix("//"), !code.hasPrefix("///"), line.contains(pattern) else { continue }
                seen.insert(relative)
                if Self.allowed[relative] == nil { hits.append("\(relative):\(index + 1): \(code)") }
            }
        }
        #expect(scanned > 100, "found no sources at \(Self.sources.path)")
        #expect(hits.isEmpty, "encode PNGs with CGImage.pngDataOffMain() or PNGDataURLCache (a main-actor PNG encode hung NIGHTLY 2.1 s, hang-watch 3cbda935f7):\n\(hits.joined(separator: "\n"))")
        let stale = Set(Self.allowed.keys).subtracting(seen).sorted()
        #expect(stale.isEmpty, "these no longer encode a PNG; drop them from the allowlist: \(stale)")
    }
}
