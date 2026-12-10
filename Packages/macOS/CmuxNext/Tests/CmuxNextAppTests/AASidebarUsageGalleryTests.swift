import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxTheme
import Foundation
import Testing

/// Stills of the footer's plan usage readout (Leo 2026-12-10: "the bottom left i wanted the usage as an option ...
/// nothing too fancy yet, just making sure we have the good minimal-ish styling that we have"): each
/// ``SidebarUsageStyle`` with a typical reading and one near the limit, on the whole sidebar's bottom, dark, Soft
/// Blue. `CMUX_TEST_REQUIRE_GUI=1`; writes `sidebar-usage-gallery.tar` for `cmux-ci run --artifact`.
@MainActor @Suite(.serialized, .closesItsWindows) struct AASidebarUsageGalleryTests {
    static let resets = Int(Date().timeIntervalSince1970) + 2 * 3600 + 14 * 60

    static func usage(nearLimit: Bool) -> SidebarUsage {
        SidebarUsage(accounts: [
            .init(id: "claude-login", family: "claude", provider: "Claude", name: "Claude", windows: [
                .init(id: "session", label: "5-hour", short: "5h", usedPercent: nearLimit ? 96 : 42, resetsAt: resets),
                .init(id: "weekly", label: "Weekly", short: "wk", usedPercent: 18, resetsAt: resets + 3 * 86_400),
                .init(id: "weekly_opus", label: "Weekly · Opus", short: "opus", usedPercent: 7),
            ]),
            .init(id: "codex-login", family: "codex", provider: "Codex", name: "ChatGPT", plan: "pro", windows: [
                .init(id: "session", label: "5-hour", short: "5h", usedPercent: 12, resetsAt: resets),
                .init(id: "weekly", label: "Weekly", short: "wk", usedPercent: 64, resetsAt: resets + 2 * 86_400),
            ]),
        ])
    }

    static func render(style: SidebarUsageStyle, nearLimit: Bool, hovered: Bool = false) async throws -> CGImage {
        _ = NSApplication.shared
        let previousMotion = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = previousMotion }
        let width: CGFloat = 260, height: CGFloat = 120
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        root.wantsLayer = true
        root.appearance = window.appearance
        window.contentView = root
        let input = try AANestedGroupsGalleryTests.input("Soft Blue")
        _ = ThemeScope.app.store.apply(input)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec("Soft Blue"), input: input, animated: false)
        scope.root(root)
        root.layer?.backgroundColor = scope.perform { Palette.windowBackground.withAlphaComponent(1) }.cgColor

        let model = SidebarModel(sections: AASidebarLookGalleryTests.sections())
        model.profileAvatar = SidebarAvatar(name: "Lawrence", color: .blue)
        let design = DesignSettings()
        let sidebar = SidebarView(model: model, design: design)
        sidebar.usageView.style = style
        sidebar.usage = usage(nearLimit: nearLimit)
        sidebar.frame = root.bounds
        root.addSubview(sidebar)
        window.orderFrontRegardless()
        for _ in 0..<20 {
            sidebar.renderNow()
            sidebar.needsLayout = true
            sidebar.layoutSubtreeIfNeeded()
            if sidebar.footerBand.profileControl != nil { break }
            await Task.yield()
        }
        sidebar.setChromeRevealed(true)
        if hovered { sidebar.usageView.mouseEntered(with: NSEvent()) }
        sidebar.layoutSubtreeIfNeeded()
        for view in AANestedGroupsGalleryTests.all(root) {
            view.layoutSubtreeIfNeeded()
            view.layer?.removeAllAnimations()
            view.needsDisplay = true
            view.displayIfNeeded()
        }
        CATransaction.flush()
        #expect(sidebar.usageView.frame.width > 0, "the readout found room on the footer line")
        let rep = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: rep)
        let image = try #require(rep.cgImage)
        window.close()
        return image
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() async throws {
        let root = AANestedGroupsGalleryTests.packageRoot
        let out = root.appending(path: "sidebar-usage-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for style in SidebarUsageStyle.allCases {
            for nearLimit in [false, true] {
                let image = try await Self.render(style: style, nearLimit: nearLimit)
                try AAGroupHeaderDensityGalleryTests.write(image, to: out.appending(path: "\(style.rawValue)-\(nearLimit ? "near-limit" : "typical").png"))
            }
        }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = root
        tar.arguments = ["cf", "sidebar-usage-gallery.tar", "sidebar-usage-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }

    /// The tooltip names every window with its reset, and the line hides with nothing to show.
    @Test func detailListsEveryWindow() {
        let text = SidebarUsageView.detail(Self.usage(nearLimit: false), now: Date())
        #expect(text.contains("Claude · 5-hour 42%"))
        #expect(text.contains("Codex · Weekly 64%"))
        #expect(text.contains("2h"))
        let empty = SidebarUsageView()
        #expect(!empty.hasContent)
        empty.usage = SidebarUsage(accounts: [.init(id: "claude-login", family: "claude", provider: "Claude",
                                                    state: "noData", note: "run a chat", windows: [])])
        #expect(!empty.hasContent)
        #expect(empty.fittingSize == .zero)
    }

    /// acpmux's reply decodes, and each provider shows its first account.
    @Test func decodesTheDaemonReply() throws {
        let json = """
        {"checkedAt": 1800000000, "accounts": [
          {"id": "claude-login", "family": "claude", "provider": "Claude", "name": "Claude", "email": null, "plan": null,
           "default": true, "state": "ok", "windows": [{"id": "session", "label": "5-hour", "short": "5h", "kind": "session",
           "usedPercent": 42, "resetsAt": 1800003600, "windowMins": 300}],
           "peak": {"id": "session", "label": "5-hour", "short": "5h", "kind": "session", "usedPercent": 42}},
          {"id": "codex-2", "family": "codex", "provider": "Codex", "name": "Work", "default": false, "state": "skipped",
           "note": "Signed out", "windows": []},
          {"id": "codex-login", "family": "codex", "provider": "Codex", "name": "ChatGPT", "default": true, "state": "ok",
           "windows": [{"id": "weekly", "label": "Weekly", "short": "wk", "kind": "weekly", "usedPercent": 64}],
           "peak": {"id": "weekly", "label": "Weekly", "short": "wk", "kind": "weekly", "usedPercent": 64}}
        ]}
        """
        let usage = try #require(SidebarUsage.decode(Data(json.utf8)))
        #expect(usage.accounts.count == 3)
        #expect(usage.shown.map(\.id) == ["claude-login", "codex-login"])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(SidebarUsage.resetIn(1_800_003_600, now: now) == "1h 0m")
        #expect(SidebarUsage.resetIn(1_800_000_030, now: now) == "1m")
        #expect(SidebarUsage.resetIn(1_800_000_000 + 3 * 86_400 + 7200, now: now) == "3d 2h")
        #expect(SidebarUsage.resetIn(1_799_999_000, now: now) == nil)
    }
}
