import XCTest

/// The Workspaces list's Pinned section is the Mac's Pinned section: the workspaces at the top level of
/// its Pinned band, in their order (verify/parity-mac/2026-12-19-pinned-matches-mac-pinned-list.md). A
/// workspace pinned inside a group stays in its group with its pin. Mock mode reads the Mac Studio's
/// sidebar document through the phone's own parser (`CMUX_MOBILE_MOCK_PINNED_PARITY`): release 0.64 and
/// design system at the top of the Pinned band, a pinned group Launch holding fleet, cmux-next-ios pinned
/// inside Ship and blog pinned inside Docs. The Mac's Pinned shows release 0.64, design system.
///
/// Before the fix the phone listed fleet (a pinned group's member, not pinned) first in Pinned, ahead of
/// release 0.64 and design system. Each step saves a frame (`pinned-parity-LOOK-N-STATE`) for the PR and
/// the report.
final class PinnedParityUITests: XCTestCase {
    private static let launchGroup = "workspace.group.grp_mock_launch"
    private static let shipGroup = "workspace.group.grp_mock_ship"
    private static let docsGroup = "workspace.group.grp_mock_docs"

    @MainActor func testPinnedMatchesTheMacLight() { check(appearance: "light") }

    @MainActor func testPinnedMatchesTheMacDark() { check(appearance: "dark") }

    /// The Mac moves design system above release 0.64 in its Pinned band; the phone follows.
    @MainActor func testTheMacsReorderLight() { macChange("reordered", appearance: "light",
                                                          pinned: ["ws-design", "ws-release"]) }

    @MainActor func testTheMacsReorderDark() { macChange("reordered", appearance: "dark",
                                                         pinned: ["ws-design", "ws-release"]) }

    /// The Mac unpins cmux-next-ios inside Ship; the phone clears its pin there and Pinned is unchanged.
    @MainActor func testTheMacsUnpinLight() { macChange("unpinned", appearance: "light", pinned: ["ws-release", "ws-design"]) }

    @MainActor func testTheMacsUnpinDark() { macChange("unpinned", appearance: "dark", pinned: ["ws-release", "ws-design"]) }

    @MainActor
    private func launch(_ variant: String, appearance: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_PINNED_PARITY"] = variant
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces",
                                "-cmuxMobile.settings.appearance", appearance, "-cmux-mobile-fresh-group-folds"]
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func check(appearance: String) {
        let app = launch("1", appearance: appearance)
        defer { app.terminate() }
        expectPinned(app, ["ws-release", "ws-design"], "the Mac's Pinned section, in its order")
        // A pinned group's member is not pinned: fleet lists under Launch, after Pinned.
        XCTAssertGreaterThan(row(app, "ws-infra").frame.minY, header(app, Self.launchGroup).frame.minY,
                             "fleet lists under its pinned group Launch")
        expectLabel(row(app, "ws-infra"), lacks: "pinned", "fleet is not pinned")
        // A pin inside a group stays in its group with its pin.
        expectInGroup(app, "ws-ios", Self.shipGroup, pinned: true, "cmux-next-ios stays in Ship, pinned")
        expectInGroup(app, "ws-blog", Self.docsGroup, pinned: true, "blog stays in Docs, pinned")
        pause(1.5, "start")
        shot(app, "pinned-parity-\(appearance)-1-mac-pins")

        // Unpin a member pinned in its group from the phone: its pin clears, it stays in Ship.
        choose(app, on: row(app, "ws-ios"), "Unpin Workspace")
        expectInGroup(app, "ws-ios", Self.shipGroup, pinned: false, "Unpin clears cmux-next-ios's pin in Ship")
        expectPinned(app, ["ws-release", "ws-design"], "Unpin inside a group leaves Pinned as it is")
        pause(1, "unpinned")
        shot(app, "pinned-parity-\(appearance)-2-unpinned-in-group")

        // Pin it again from the phone: pinned inside Ship again, never in Pinned.
        choose(app, on: row(app, "ws-ios"), "Pin Workspace")
        expectInGroup(app, "ws-ios", Self.shipGroup, pinned: true, "Pin pins cmux-next-ios inside Ship again")
        expectPinned(app, ["ws-release", "ws-design"], "Pin inside a group leaves Pinned as it is")
        pause(1, "pinned")
        shot(app, "pinned-parity-\(appearance)-3-pinned-again")

        // Unpin a band row (ungrouped): it leaves Pinned.
        choose(app, on: row(app, "ws-release"), "Unpin Workspace")
        expectPinned(app, ["ws-design"], "Unpin takes release 0.64 out of Pinned")
        pause(1.5, "end")
        shot(app, "pinned-parity-\(appearance)-4-unpinned-band-row")
    }

    @MainActor
    private func macChange(_ variant: String, appearance: String, pinned: [String]) {
        let app = launch(variant, appearance: appearance)
        defer { app.terminate() }
        expectPinned(app, pinned, "the Mac's \(variant) pinned list")
        pause(1.5, variant)
        shot(app, "pinned-parity-\(appearance)-mac-\(variant)")
    }

    /// The Pinned section lists exactly `ids`, in order: under the Pinned title, above Launch's header
    /// (the first row after Pinned), each below the one before.
    @MainActor
    private func expectPinned(_ app: XCUIApplication, _ ids: [String], _ message: String) {
        let title = app.staticTexts["Pinned"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 30), "\(message): the Pinned section shows\n\(app.debugDescription)")
        let end = header(app, Self.launchGroup)
        XCTAssertTrue(end.waitForExistence(timeout: 10), "\(message): Launch's header shows")
        let deadline = Date().addingTimeInterval(6)
        var shown: [String] = []
        repeat {
            let top = title.frame.maxY, bottom = end.frame.minY
            shown = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.'")).allElementsBoundByIndex
                .filter { $0.exists && $0.frame.minY >= top && $0.frame.maxY <= bottom + 1 }
                .sorted { $0.frame.minY < $1.frame.minY }
                .map { String($0.identifier.dropFirst("workspace.row.".count)) }
            if shown == ids { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        XCTFail("\(message): Pinned shows \(shown), the Mac lists \(ids)")
    }

    @MainActor
    private func row(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.buttons.matching(identifier: "workspace.row.\(id)").firstMatch
    }

    @MainActor
    private func header(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// The row's long-press menu, then `title`.
    @MainActor
    private func choose(_ app: XCUIApplication, on row: XCUIElement, _ title: String) {
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(row)")
        row.press(forDuration: 1.0)
        let item = app.buttons[title].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "the row menu offers \(title)\n\(app.debugDescription)")
        item.tap()
    }

    /// Row `id` lists under group header `group` (below it, outside Pinned), its pin mark as `pinned`.
    @MainActor
    private func expectInGroup(_ app: XCUIApplication, _ id: String, _ group: String, pinned: Bool, _ message: String) {
        let element = row(app, id)
        XCTAssertTrue(element.waitForExistence(timeout: 10), "\(message): \(id) shows")
        XCTAssertGreaterThan(element.frame.minY, header(app, group).frame.minY, "\(message): under its group")
        let deadline = Date().addingTimeInterval(6)
        while element.label.contains("pinned") != pinned, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertEqual(element.label.contains("pinned"), pinned, "\(message): \(element.label)")
    }

    @MainActor
    private func expectLabel(_ element: XCUIElement, lacks word: String, _ message: String) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "\(message): \(element)")
        XCTAssertFalse(element.label.contains(word), "\(message): \(element.label)")
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func pause(_ seconds: TimeInterval, _ label: String) {
        _ = XCUIApplication().buttons["never.there.\(label)"].waitForExistence(timeout: seconds)
    }
}
