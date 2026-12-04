import XCTest

/// Capture vehicle (never merge): the lists that moved to PagedList and back, captured the same way
/// on every ref (pre-PagedList, PagedList, native again), light and dark, for the look comparison.
/// Attachments are `uistate~~lists-native~~<id>~~<look>`; a scene a ref can't reach is a `uimiss`.
final class NativeListsCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let g = "lists-native"
    private static let workspaces = ["-cmux-mobile-tab", "workspaces"]

    // MARK: Agent Chats (Search Agent Chats over the mock workspace; CaptureMockAgentChats.swift)

    /// Opens ws-cmux; CMUX_CAPTURE_SHEET (the vehicle's hook in WorkspaceTabsSource) opens the sheet.
    @MainActor
    private static func openWorkspace(_ app: XCUIApplication) -> String? {
        C.steps([{ C.tap(app.buttons["workspace.row.ws-cmux"].firstMatch, "workspace row ws-cmux") }, { C.pause(3); return nil }])
    }

    @MainActor
    private static func openPageMenuItem(_ app: XCUIApplication, _ title: String) -> String? {
        C.steps([
            { C.tap(app.buttons["workspace.row.ws-cmux"].firstMatch, "workspace row ws-cmux") },
            { openPageMenu(app) },
            { menuItem(app, title) },
        ])
    }

    /// The workspace's Page Menu: the hittable one (a list behind may hold another), tapped as an element.
    @MainActor
    private static func openPageMenu(_ app: XCUIApplication) -> String? {
        let menus = app.buttons.matching(NSPredicate(format: "label == 'Page Menu' OR identifier == 'Page Menu'"))
        let end = Date().addingTimeInterval(12)
        while Date() < end {
            if let menu = menus.allElementsBoundByIndex.first(where: { $0.isHittable }) {
                C.pause(1)
                menu.tap()
                C.pause(1.2)
                return nil
            }
            C.pause(0.5)
        }
        tree(app, "no-page-menu")
        return "no hittable Page Menu (\(menus.count) found)"
    }

    /// The screen's accessibility tree as an attachment (why a scene missed).
    @MainActor
    private static func tree(_ app: XCUIApplication, _ name: String) {
        XCTContext.runActivity(named: "tree \(name)") { activity in
            let text = XCTAttachment(string: app.debugDescription)
            text.name = "tree~~\(name)"
            text.lifetime = .keepAlways
            activity.add(text)
        }
    }

    /// Taps a menu row by its title's start, scrolling the open menu up to reach it.
    @MainActor
    private static func menuItem(_ app: XCUIApplication, _ title: String) -> String? {
        let item = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        guard item.waitForExistence(timeout: 6) else {
            tree(app, "no-\(title)")
            return "no menu item \(title)"
        }
        for _ in 0..<6 where !item.isHittable {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)))
            C.pause(0.5)
        }
        guard item.isHittable else {
            tree(app, "unhittable-\(title)")
            return "menu item \(title) is not hittable"
        }
        item.tap()
        return nil
    }

    @MainActor
    private static func agentChatsShown(_ app: XCUIApplication) -> String? {
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'agentChats.row.'")).firstMatch
        return row.waitForExistence(timeout: 15) ? nil : "no Agent Chats rows"
    }

    @MainActor
    func testAgentChats() {
        capture([
            Scene(group: Self.g, id: "agentchats-top", args: Self.workspaces, env: ["CMUX_CAPTURE_SHEET": "agentchats"]) { app in
                C.steps([{ Self.openWorkspace(app) }, { Self.agentChatsShown(app) }, { C.pause(1.5); return nil }])
            },
            Scene(group: Self.g, id: "agentchats-bottom", args: Self.workspaces, env: ["CMUX_CAPTURE_SHEET": "agentchats"]) { app in
                C.steps([{ Self.openWorkspace(app) }, { Self.agentChatsShown(app) },
                         { C.scrollDown(app, times: 6) }, { C.pause(2); return nil }])
            },
            Scene(group: Self.g, id: "agentchats-empty", args: Self.workspaces, env: ["CMUX_CAPTURE_AGENT_CHATS": "0", "CMUX_CAPTURE_SHEET": "agentchats"]) { app in
                C.steps([{ Self.openWorkspace(app) },
                         { C.wait(C.label(app, contains: "No Agent Chats"), "empty state") }])
            },
        ])
    }

    // MARK: Subagents (the list rig)

    private static func rig(_ count: Int) -> [String: String] {
        ["CMUX_MOBILE_LIST_SCREEN": "subagents", "CMUX_MOBILE_LIST_COUNT": "\(count)",
         "CMUX_MOBILE_LIST_PASSES": "0", "CMUX_MOBILE_LIST_SETTLE": "0"]
    }

    @MainActor
    func testSubagents() {
        let opened: @MainActor (XCUIApplication) -> String? = { app in
            app.navigationBars["Subagents"].waitForExistence(timeout: 40) ? nil : "the Subagents list did not open"
        }
        capture([
            Scene(group: Self.g, id: "subagents-list", args: ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore"],
                  env: Self.rig(30), settle: 4) { app in C.steps([{ opened(app) }, { C.pause(1); return nil }]) },
            Scene(group: Self.g, id: "subagents-scrolled", args: ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore"],
                  env: Self.rig(30), settle: 4) { app in C.steps([{ opened(app) }, { C.scrollDown(app, times: 2) }, { C.pause(1.5); return nil }]) },
            Scene(group: Self.g, id: "subagents-empty", args: ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore"],
                  env: Self.rig(0), settle: 4) { app in
                app.staticTexts["No subagents"].waitForExistence(timeout: 40) ? nil : "no empty state"
            },
        ])
    }

    // MARK: New Task's Drafts

    @MainActor
    private static func openDrafts(_ app: XCUIApplication) -> String? {
        C.steps([
            { C.tap(C.any(app, "workspaces.newTask"), "New Task button") },
            { C.any(app, "taskComposer.prompt").waitForExistence(timeout: 10) ? nil : "composer did not open" },
            {
                let next = app.buttons["Continue"].firstMatch
                if next.waitForExistence(timeout: 1.5), next.isHittable { next.tap() }
                return nil
            },
            { C.tap(C.any(app, "taskComposer.drafts"), "Drafts") },
            { C.pause(1.5); return nil },
        ])
    }

    @MainActor
    func testDrafts() {
        let list = Self.workspaces + ["-cmux-mobile-fresh-task-setup"]
        capture([
            Scene(group: Self.g, id: "drafts-list", args: list, env: ["CMUX_MOBILE_TASK_DRAFTS": "4"]) { app in
                C.steps([{ Self.openDrafts(app) },
                         { app.buttons.matching(identifier: "taskComposer.draftRow").firstMatch.waitForExistence(timeout: 8) ? nil : "no drafts listed" }])
            },
            Scene(group: Self.g, id: "drafts-empty", args: list) { app in
                C.steps([{ Self.openDrafts(app) }, { C.wait(C.any(app, "taskComposer.drafts.empty"), "empty Drafts", timeout: 8) }])
            },
        ])
    }

    // MARK: Move Tab to Workspace…

    @MainActor
    func testMoveTab() {
        capture([
            Scene(group: Self.g, id: "movetab-sheet", args: Self.workspaces, env: ["CMUX_CAPTURE_SHEET": "movetab"]) { app in
                C.steps([
                    { Self.openWorkspace(app) },
                    {
                        let row = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'move-to.'")).firstMatch
                        return row.waitForExistence(timeout: 10) ? nil : "no Move Tab rows"
                    },
                    { C.pause(1); return nil },
                ])
            },
        ])
    }

    // MARK: Galleries (PagedList-era refs and later; a pre-PagedList ref misses them)

    @MainActor
    func testCloudChats() {
        let rows: @MainActor (XCUIApplication) -> String? = { app in
            C.any(app, "cloudChats.row.cc-0").waitForExistence(timeout: 20) ? nil : "no Cloud chat rows"
        }
        capture([
            Scene(group: Self.g, id: "cloudchats-list", args: ["-cmux-mobile-paged-screen", "cloudchats:fast", "-cmux-mobile-paged-lab-clean"]) { app in
                C.steps([{ rows(app) }, { C.pause(1); return nil }])
            },
            Scene(group: Self.g, id: "cloudchats-end", args: ["-cmux-mobile-paged-screen", "cloudchats:end", "-cmux-mobile-paged-lab-clean"]) { app in
                C.steps([{ rows(app) }, { C.scrollDown(app, times: 14) }, { C.pause(2); return nil }])
            },
            Scene(group: Self.g, id: "cloudchats-empty", args: ["-cmux-mobile-paged-screen", "cloudchats:empty", "-cmux-mobile-paged-lab-clean"]) { app in
                C.wait(C.label(app, contains: "No chats"), "empty state")
            },
        ])
    }

    @MainActor
    func testAgentChatsGallery() {
        let rows: @MainActor (XCUIApplication) -> String? = { app in
            C.any(app, "agentChats.row.chat-0").waitForExistence(timeout: 20) ? nil : "no gallery chat rows"
        }
        capture([
            Scene(group: Self.g, id: "agentchats-gallery", args: ["-cmux-mobile-paged-lab", "agentchats:pages", "-cmux-mobile-paged-lab-clean"]) { app in
                C.steps([{ rows(app) }, { C.pause(1); return nil }])
            },
            Scene(group: Self.g, id: "agentchats-gallery-bottom", args: ["-cmux-mobile-paged-lab", "agentchats:pages", "-cmux-mobile-paged-lab-clean"]) { app in
                C.steps([{ rows(app) }, { C.scrollDown(app, times: 6) }, { C.pause(2); return nil }])
            },
        ])
    }
}
