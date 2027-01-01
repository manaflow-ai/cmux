import AppKit
import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
import CmuxNextBridge
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxTheme
import Foundation
import Testing

/// The Priority view with a Home Chief's own turn and compactor sessions present, rendered from the real path: the
/// watch's `_acpmux/session_changed` lines (synthetic rows) into the lane store, `SidebarPriorityFeed.panel()`, then
/// the sidebar view. "before" sends each Chief session's lane as an acpmux without the fix decided it
/// (`requiresOpen: false`), "after" as it decides it now (`true`). Light and dark, narrow and wide, the filter chips
/// on and off, the empty state, and a purge's frames. Artifact `priority-chief-internal-gallery.tar`
/// (`CMUX_TEST_REQUIRE_GUI=1`).
@MainActor @Suite(.serialized, .closesItsWindows) struct AAPriorityChiefInternalGalleryTests {
    struct Row {
        let id: String, title: String, cwd: String, state: String, harness: String
        var chiefRole: String?
        var unread = false
    }

    static let people: [Row] = [
        Row(id: "chat-api", title: "Run the migration?", cwd: "/src/api", state: "input", harness: "codex"),
        Row(id: "chat-web", title: "Fix the flaky login test", cwd: "/src/web", state: "idle", harness: "claude", unread: true),
        Row(id: "chat-core", title: "Port ranking to Rust", cwd: "/src/core", state: "working", harness: "codex"),
    ]
    static let chief: [Row] = [
        Row(id: "chief-turn-1", title: "optchat-chief-a1b2-turn", cwd: "/home/chief/session", state: "working", harness: "claude",
            chiefRole: "turn"),
        Row(id: "chief-turn-2", title: "optchat-chief-a1b2-turn", cwd: "/home/chief/session", state: "idle", harness: "claude",
            chiefRole: "turn", unread: true),
        Row(id: "chief-compact-2", title: "optchat-compact-a1b2-slot-2", cwd: "/home/chief/codex/slot-2", state: "idle",
            harness: "claude", chiefRole: "compactor", unread: true),
    ]

    static func change(_ row: Row, fixed: Bool) throws -> AgentTurnStateFeed.Message {
        var tags: [String: String] = [:]
        if let role = row.chiefRole { tags = ["cmux.chief": "a1b2", "cmux.chief.role": role] }
        let since = Date().addingTimeInterval(-4 * 60).timeIntervalSince1970 * 1000
        let object: [String: Any] = ["jsonrpc": "2.0", "method": "_acpmux/session_changed", "params": [
            "sessionId": row.id, "kind": "status",
            "session": ["sessionId": row.id, "name": row.title, "cwd": row.cwd, "harness": row.harness, "unread": row.unread,
                        "tags": tags,
                        "lane": ["state": row.state, "since": since, "title": row.title,
                                 "requiresOpen": fixed && row.chiefRole != nil]],
        ]]
        return try #require(AgentTurnStateFeed.Message(line: try JSONSerialization.data(withJSONObject: object)))
    }

    static func purge(_ id: String) throws -> AgentTurnStateFeed.Message {
        let object: [String: Any] = ["jsonrpc": "2.0", "method": "_acpmux/session_changed", "params": [
            "sessionId": id, "session": ["sessionId": id], "kind": "purged", "recordKind": "purged", "seq": 9,
        ]]
        return try #require(AgentTurnStateFeed.Message(line: try JSONSerialization.data(withJSONObject: object)))
    }

    /// The watch, the lane store and the Priority feed one window's sidebar reads.
    @MainActor final class Rig {
        let lanes = AgentLaneStore()
        let watch: AgentTurnStateFeed
        let priority: SidebarPriorityFeed
        init(filters: Bool) {
            watch = AgentTurnStateFeed(socketPath: "/nonexistent/priority-chief-gallery.sock", turns: AgentTurnStateStore(), lanes: lanes)
            let chats = AgentPriorityChats(marks: AgentPriorityMarks(defaults: nil), stores: [lanes], checksFailing: { _ in false }) { _, _ in }
            priority = SidebarPriorityFeed(settings: .init(enabled: { true }, shown: { true }, filters: { filters }),
                                           hooks: .init(shortcut: { nil }, open: { _ in }, rowAction: { _ in }, toggleShown: {}),
                                           chats: chats)
        }
    }

    static func render(_ panel: SidebarPriorityPanel?, dark: Bool, width: CGFloat) throws -> CGImage {
        let (_, sidebar, window) = SidebarRowCloseSpotTests.sidebar()
        defer { window.close() }
        let size = NSSize(width: width, height: 900)
        window.setContentSize(size)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        root.appearance = window.appearance
        window.contentView = root
        sidebar.frame = root.bounds
        root.addSubview(sidebar)
        let theme = dark ? "Soft Blue" : "Soft Blue Light"
        let input = try AANestedGroupsGalleryTests.input(theme)
        _ = ThemeScope.app.store.apply(input)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec(theme), input: input, animated: false)
        scope.root(root)
        root.layer?.backgroundColor = scope.perform { Palette.windowBackground.withAlphaComponent(1) }.cgColor
        window.orderFrontRegardless()
        sidebar.showPriority(panel)
        sidebar.renderNow()
        for view in AANestedGroupsGalleryTests.all(root) { view.layoutSubtreeIfNeeded(); view.needsDisplay = true; view.displayIfNeeded() }
        CATransaction.flush()
        let shown = NSRect(x: 0, y: root.bounds.height - 520, width: root.bounds.width, height: 520)
        let rep = try #require(root.bitmapImageRepForCachingDisplay(in: shown))
        root.cacheDisplay(in: shown, to: rep)
        return try #require(rep.cgImage)
    }

    @Test func beforeTheFixChiefRowsListAndAfterItTheyDoNot() throws {
        for fixed in [false, true] {
            let rig = Rig(filters: false)
            for row in Self.people + Self.chief { rig.watch.handle(try Self.change(row, fixed: fixed)) }
            let ids = Set(rig.priority.panel()?.entries.map(\.id) ?? [])
            #expect(ids.isSuperset(of: Self.people.map(\.id)))
            #expect(ids.isDisjoint(with: Self.chief.map(\.id)) == fixed, "fixed: \(fixed), rows: \(ids)")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderThePriorityViewWithChiefSessions() throws {
        let root = AANestedGroupsGalleryTests.packageRoot
        let out = root.appending(path: "priority-chief-internal-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let previous = AgentTurnStateFeed.purged
        AgentTurnStateFeed.purged = { _ in }
        defer { AgentTurnStateFeed.purged = previous }
        func shoot(_ rig: Rig, _ name: String, widths: [CGFloat] = [240, 380]) throws {
            let panel = rig.priority.panel()
            for dark in [false, true] {
                for width in widths {
                    let image = try Self.render(panel, dark: dark, width: width)
                    let file = "\(name)-\(dark ? "dark" : "light")-\(Int(width)).png"
                    try AAGroupHeaderDensityGalleryTests.write(image, to: out.appending(path: file))
                }
            }
        }
        for fixed in [false, true] {
            for filters in [false, true] {
                let rig = Rig(filters: filters)
                for row in Self.people + Self.chief { rig.watch.handle(try Self.change(row, fixed: fixed)) }
                try shoot(rig, "\(fixed ? "after" : "before")-filters-\(filters ? "on" : "off")")
            }
        }
        // Only the Chief's own sessions: before, three dead rows; after, the empty Priority view.
        for fixed in [false, true] {
            let rig = Rig(filters: false)
            for row in Self.chief { rig.watch.handle(try Self.change(row, fixed: fixed)) }
            try shoot(rig, "\(fixed ? "after" : "before")-chief-only")
        }
        // A purge: before the fix the Chief's rows list until each is purged; a person's chat purged goes at once.
        let rig = Rig(filters: false)
        for row in Self.people + Self.chief { rig.watch.handle(try Self.change(row, fixed: false)) }
        var frame = 0
        func step() throws {
            let image = try Self.render(rig.priority.panel(), dark: true, width: 300)
            try AAGroupHeaderDensityGalleryTests.write(image, to: out.appending(path: String(format: "purge-%02d.png", frame)))
            frame += 1
        }
        try step()
        for id in ["chief-compact-2", "chief-turn-1", "chief-turn-2", "chat-web"] {
            rig.watch.handle(try Self.purge(id))
            #expect(rig.lanes.lanes[id] == nil)
            #expect(!(rig.priority.panel()?.entries.map(\.id) ?? []).contains(id), "\(id) stayed after its purge")
            try step()
        }
        let tar = Process(); tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar"); tar.currentDirectoryURL = root
        tar.arguments = ["cf", "priority-chief-internal-gallery.tar", "priority-chief-internal-gallery"]
        try tar.run(); tar.waitUntilExit(); #expect(tar.terminationStatus == 0)
    }
}
