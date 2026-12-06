import UIKit
import XCTest

/// EXPERIMENT ONLY (not for the PR): Messages', Safari's, the chat's and Chief's glass fields at
/// one, three and many lines, dark and light, for the rim comparison. Full screens plus the
/// fields' frames (in points) as attachments; the lumas are read offline.
final class ExpSystemFieldsProbeUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    private var frames: [String] = []

    override func tearDown() {
        let note = XCTAttachment(string: frames.joined(separator: "\n"))
        note.name = "frames-\(name)"
        note.lifetime = .keepAlways
        add(note)
        XCUIDevice.shared.appearance = .dark
    }

    private func body(_ lines: Int) -> String {
        (1...lines).map { "Line \($0) of a draft" }.joined(separator: "\n")
    }

    @MainActor
    func testMessages() throws {
        let sms = XCUIApplication(bundleIdentifier: "com.apple.MobileSMS")
        for (look, appearance) in [("dark", XCUIDevice.Appearance.dark), ("light", .light)] {
            XCUIDevice.shared.appearance = appearance
            for lines in [1, 3, 6, 10, 20] {
                sms.terminate()
                let text = body(lines).addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
                XCUIDevice.shared.system.open(URL(string: "sms:5555550100&body=\(text)")!)
                Thread.sleep(forTimeInterval: 4)
                snap(sms, "messages-\(look)-\(lines)")
                if lines == 20 {
                    let field = sms.textViews.firstMatch
                    if field.exists { field.swipeDown(velocity: .slow); Thread.sleep(forTimeInterval: 2); snap(sms, "messages-\(look)-20-scrolled") }
                    if sms.keyboards.firstMatch.exists == false, field.exists { field.tap(); Thread.sleep(forTimeInterval: 2); snap(sms, "messages-\(look)-20-kbdup") }
                }
            }
        }
        let tree = XCTAttachment(string: sms.debugDescription)
        tree.name = "messages-tree"
        tree.lifetime = .keepAlways
        add(tree)
    }

    @MainActor
    func testSafari() throws {
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        for (look, appearance) in [("dark", XCUIDevice.Appearance.dark), ("light", .light)] {
            XCUIDevice.shared.appearance = appearance
            safari.terminate()
            safari.launch()
            Thread.sleep(forTimeInterval: 4)
            snap(safari, "safari-\(look)-rest")
            let address = safari.textFields.firstMatch
            if address.exists { address.tap(); Thread.sleep(forTimeInterval: 2); snap(safari, "safari-\(look)-kbdup") }
        }
        let tree = XCTAttachment(string: safari.debugDescription)
        tree.name = "safari-tree"
        tree.lifetime = .keepAlways
        add(tree)
    }

    @MainActor
    func testChatComposer() throws { try chat(prefix: "chat", extra: [], looks: [("dark", .dark), ("light", .light)]) }

    @MainActor
    func testChatComposerEdgeShown() throws { try chat(prefix: "chatedge", extra: ["-cmuxExpChatGlass", "2"], looks: [("dark", .dark)]) }

    @MainActor
    func testChiefComposerEdgeHidden() throws { try chief(prefix: "chiefnoedge", extra: ["-cmuxExpChiefEdge", "1"], looks: [("dark", .dark)]) }

    @MainActor
    func testChatComposerDump() throws { dumpMode = true; try chat(prefix: "chatdump", extra: ["-cmuxExpDump", "1"], looks: [("dark", .dark)]) }

    private var dumpMode = false

    @MainActor
    func testChatComposerForcedDark() throws { dumpMode = true; try chat(prefix: "chatdark", extra: ["-cmuxExpChatGlass", "3", "-cmuxExpDump", "1"], looks: [("dark", .dark), ("light", .light)]) }

    @MainActor
    func testChainChatChief() throws {
        dumpMode = true
        try chat(prefix: "chainchat", extra: ["-cmuxExpDump", "1", "-cmuxExpChain", "1"], looks: [("dark", .dark)])
        try chief(prefix: "chainchief", extra: ["-cmuxExpDump", "1", "-cmuxExpChain", "1"], looks: [("dark", .dark)])
        try chief(prefix: "chainchiefnoedge", extra: ["-cmuxExpDump", "1", "-cmuxExpChain", "1", "-cmuxExpChiefEdge", "1"], looks: [("dark", .dark), ("light", .light)])
        try chat(prefix: "tabchat", extra: [], looks: [("dark", .dark)], demo: "kbd-tab")
    }

    @MainActor
    func testChiefEdgeVariants() throws {
        dumpMode = true
        try chief(prefix: "chiefplus", extra: ["-cmuxExpDump", "1", "-cmuxExpChain", "1", "-cmuxExpChiefEdge", "2"], looks: [("dark", .dark)])
        try chief(prefix: "chiefhard", extra: ["-cmuxExpDump", "1", "-cmuxExpChain", "1", "-cmuxExpChiefEdge", "3"], looks: [("dark", .dark)])
    }

    @MainActor
    func testChiefComposerDump() throws { dumpMode = true; try chief(prefix: "chiefdump", extra: ["-cmuxExpDump", "1"], looks: [("dark", .dark)]) }

    @MainActor
    func testChatComposerUIKitGlass() throws { try chat(prefix: "chatuikit", extra: ["-cmuxExpChatGlass", "1"], looks: [("dark", .dark)]) }

    @MainActor
    private func chat(prefix: String, extra: [String], looks: [(String, XCUIDevice.Appearance)], demo: String = "kbd-chat") throws {
        for (look0, appearance) in looks {
            let look = prefix == "chat" ? look0 : look0
            XCUIDevice.shared.appearance = appearance
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", demo] + extra
            app.launch()
            let field = app.textViews["chat.composer.field"]
            if !field.waitForExistence(timeout: 30) { app.buttons["agentChat.composer.collapsed"].firstMatch.tap() }
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            if !app.keyboards.firstMatch.exists { field.tap() }
            _ = app.keyboards.firstMatch.waitForExistence(timeout: 10)
            field.typeText("one")
            Thread.sleep(forTimeInterval: 1.5)
            snap(app, "\(prefix)-\(look)-1", field: field)
            field.typeText("\ntwo\nthree")
            Thread.sleep(forTimeInterval: 1.5)
            snap(app, "\(prefix)-\(look)-3", field: field)
            field.typeText((4...12).map { "\nline \($0)" }.joined())
            Thread.sleep(forTimeInterval: 1.5)
            snap(app, "\(prefix)-\(look)-max", field: field)
            field.swipeDown(velocity: .slow)
            Thread.sleep(forTimeInterval: 2)
            snap(app, "\(prefix)-\(look)-max-scrolled", field: field)
            app.terminate()
        }
    }

    @MainActor
    func testChiefComposer() throws { try chief(prefix: "chief", extra: [], looks: [("dark", .dark), ("light", .light)]) }

    @MainActor
    private func chief(prefix: String, extra: [String], looks: [(String, XCUIDevice.Appearance)]) throws {
        for (look, appearance) in looks {
            XCUIDevice.shared.appearance = appearance
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open"] + extra
            app.launch()
            let field = app.textViews["conversation.composer.text"]
            XCTAssertTrue(field.waitForExistence(timeout: 30))
            Thread.sleep(forTimeInterval: 3)
            field.tap()
            _ = app.keyboards.firstMatch.waitForExistence(timeout: 10)
            field.typeText("one")
            Thread.sleep(forTimeInterval: 1.5)
            snap(app, "\(prefix)-\(look)-1", field: field)
            field.typeText("\ntwo\nthree")
            Thread.sleep(forTimeInterval: 1.5)
            snap(app, "\(prefix)-\(look)-3", field: field)
            field.typeText((4...14).map { "\nline \($0)" }.joined())
            Thread.sleep(forTimeInterval: 1.5)
            snap(app, "\(prefix)-\(look)-max", field: field)
            field.swipeDown(velocity: .slow)
            Thread.sleep(forTimeInterval: 2)
            snap(app, "\(prefix)-\(look)-max-scrolled", field: field)
            app.terminate()
        }
    }

    @MainActor
    private func snap(_ app: XCUIApplication, _ name: String, field: XCUIElement? = nil) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        if dumpMode {
            let probe = app.descendants(matching: .any)["exp.glassdump"].firstMatch
            Thread.sleep(forTimeInterval: 1.2)
            let note = XCTAttachment(string: (probe.value as? String) ?? "(no dump)")
            note.name = "dump-\(name)"
            note.lifetime = .keepAlways
            add(note)
        }
        var line = "\(name) window=\(app.windows.firstMatch.frame)"
        if let field, field.exists { line += " field=\(field.frame)" }
        for (index, view) in app.textViews.allElementsBoundByIndex.prefix(4).enumerated() where view.exists {
            line += " tv\(index)[\(view.identifier)]=\(view.frame)"
        }
        for (index, view) in app.textFields.allElementsBoundByIndex.prefix(2).enumerated() where view.exists {
            line += " tf\(index)[\(view.identifier)]=\(view.frame)"
        }
        frames.append(line)
    }
}
