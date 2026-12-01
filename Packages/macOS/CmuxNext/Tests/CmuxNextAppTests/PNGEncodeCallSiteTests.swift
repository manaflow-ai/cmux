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
        "CmuxNextBrowser/UI/BrowserCookieImportCard.swift": "64 px app icon for a one-shot card",
        "CmuxNextMobileHost/PairingQRCode.swift": "one QR code when pairing opens",
        "CmuxNextNotifications/StatusNotificationImage.swift": "small status glyph, cached by key",
        "CmuxNextSidebar/Views/GroupEditor/GroupEditorSession.swift": "32 pt icon on an explicit user pick",
        "CmuxNextDesign/Text/LabelParityProbe.swift": "debug probe, never in a user flow",
        "CmuxNextApp/Control/DebugAgentPane.swift": "debug control command",
        "CmuxNextApp/Focus/DebugPaletteCapture.swift": "debug capture command",
        "CmuxNextApp/Popups/DebugPopups.swift": "debug control command",
        "CmuxNextPages/PageWebView+Debug.swift": "debug control command",
    ]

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
