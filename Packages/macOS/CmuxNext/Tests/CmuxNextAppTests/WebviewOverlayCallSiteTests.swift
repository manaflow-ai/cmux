import Foundation
import Testing

/// Toasts, hints, cards and popovers that float over native surfaces (the terminal, the sidebar, the tab bar,
/// panes) are drawn natively, never as a web page. Lawrence, 2026-12-01, on the "Option or Shift + drag selects
/// text" hint over a terminal: "is this a webview? if so we need to make it native swift". That hint was native
/// (`CmuxToastView`); the browser's Import Cookies card next to it was a transparent WebKit page in native glass,
/// and is native now (`BrowserCookieImportCard`).
///
/// A web page that floats over the window has to be a transparent WebKit page (a Chromium page is an opaque child
/// window): ``PageWebKitReason/transparentOverlay``, or the browser chrome's `BrowserChromeWebHost`. This test
/// lists every file that makes one. A new one fails: draw it natively (`CmuxToastView` and `CmuxToastCenter` for a
/// toast or hint, `CmuxDialogView` for a dialog, AppKit on `Glass.makeSurface` for a card), or add it here with why
/// it has to be a web page. Shrink the list; an entry whose file no longer makes one fails too.
struct WebviewOverlayCallSiteTests {
    private static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources", isDirectory: true)

    /// Files that still make a web overlay page, and why. Each one not marked as staying is a port to native still owed.
    private static let allowed: [String: String] = [
        "CmuxNextApp/IconPicker/IconPickerService.swift":
            "PORT OWED: the icon picker panel (SF Symbols and emoji grid with search) beside a sidebar row",
        "CmuxNextApp/Pages/UpdateSurfaceIsland.swift":
            "PORT OWED: the sidebar's update islands draw the changelog page's release notes renderer",
        "CmuxNextCloudUI/CloudPricingSheet.swift":
            "PORT OWED: the pricing sheet renders the Studio Cards page shared with the chat upgrade dialog",
        "CmuxNextOnboarding/Immersive/ImmersiveOnboardingController.swift":
            "STAYS: the immersive tour renders into its own transparent stage windows around the live app",
        "CmuxNextOnboarding/SetupModal/SetupModalController.swift":
            "PORT OWED: the first run's setup page over the first workspace, covering its whole window (#86725)",
        "CmuxNextOnboarding/Page/SetupCardPage.swift":
            "PORT OWED: Home's Set Up cmux card",
        "CmuxNextServer/AddDevice/AddDeviceSheet.swift":
            "PORT OWED: the glass sheet hosts the unified device setup and pairing flow",
        "CmuxNextServer/ServerPage/ServerPanelPopover.swift":
            "PORT OWED: the server panel popover (server cards)",
        "CmuxNextSidebar/Views/GroupEditor/GroupEditorService.swift":
            "PORT OWED: the sidebar group editor popover",
        "CmuxNextSidebar/Views/SidebarChatHistoryHost.swift":
            "PORT OWED: the sidebar's chat history blocks",
        "CmuxNextPages/BrowserChromeWebHost.swift":
            "STAYS: the host itself; its only pages are Page Info's own windows, not overlays on native surfaces",
        "CmuxNextBrowser/PageInfo/UI/PageInfoWindows.swift":
            "STAYS: Page Info's Site settings, site data and certificate windows are windows of their own",
        "CmuxNextPages/GlassParity/GlassParityPlayground.swift":
            "STAYS: the debug playground that compares WebKit glass with native glass draws a web page on purpose",
    ]

    @Test func everyWebOverlayPageIsListedWithWhy() throws {
        // What makes a web page that floats over native surfaces.
        let patterns = [try Regex(#"\.transparentOverlay\b"#), try Regex(#"BrowserChromeWebHost\b"#)]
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
                guard !code.hasPrefix("//"), patterns.contains(where: { line.contains($0) }) else { continue }
                seen.insert(relative)
                if Self.allowed[relative] == nil { hits.append("\(relative):\(index + 1): \(code)") }
            }
        }
        #expect(scanned > 100, "found no sources at \(Self.sources.path)")
        #expect(hits.isEmpty, """
            a new web page floats over native surfaces; draw it natively (CmuxToastView, CmuxDialogView, AppKit on \
            Glass.makeSurface) or list it in WebviewOverlayCallSiteTests with why it must be a web page:
            \(hits.joined(separator: "\n"))
            """)
        let stale = Set(Self.allowed.keys).subtracting(seen).sorted()
        #expect(stale.isEmpty, "these no longer make a web overlay page; drop them from the list: \(stale)")
    }
}
