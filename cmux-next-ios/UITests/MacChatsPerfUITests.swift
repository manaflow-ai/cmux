import XCTest

/// Base-vs-head numbers for every chat on the Mac and its folders (run both on one fleet host):
/// the Chats list of 500 chats scrolled to its end and back (hitches: dropped frames), the folder
/// browser's 1,200-entry folder scrolled the same way, and the app's memory with 500 chats listed
/// and 20 of them opened. Each prints a `MACCHATSPERF` line too, beside Xcode's metrics.
final class MacChatsPerfUITests: XCTestCase {
    static let iterations = 5

    @MainActor private func launch(_ lab: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-paged-lab", lab, "-cmux-mobile-paged-lab-clean"]
        app.launch()
        return app
    }

    @MainActor private func flick(_ list: XCUIElement) {
        for _ in 0..<4 { list.swipeUp(velocity: .fast) }
        for _ in 0..<4 { list.swipeDown(velocity: .fast) }
    }

    @MainActor func testChatListScroll500() throws {
        let app = launch("agentchats:s500")
        XCTAssertTrue(app.descendants(matching: .any)["agentChats.row.chat-0"].waitForExistence(timeout: 20))
        let list = app.collectionViews["agentChats.list"]
        // Every page read first: the run measures scrolling, not the gallery's network delay.
        let last = app.descendants(matching: .any)["agentChats.row.chat-499"]
        for _ in 0..<120 where !last.exists { list.swipeUp(velocity: .fast) }
        XCTAssertTrue(last.exists, "the 500th chat never listed")
        let options = XCTMeasureOptions()
        options.iterationCount = Self.iterations
        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric, XCTCPUMetric(application: app),
                          XCTMemoryMetric(application: app)], options: options) {
            flick(list)
        }
    }

    @MainActor func testFolderBrowserScroll() throws {
        let app = launch("folders:big")
        XCTAssertTrue(app.descendants(matching: .any)["folders.row.cmux"].waitForExistence(timeout: 20))
        let list = app.collectionViews["folders.list"]
        let options = XCTMeasureOptions()
        options.iterationCount = Self.iterations
        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric, XCTCPUMetric(application: app),
                          XCTMemoryMetric(application: app)], options: options) {
            flick(list)
        }
    }

    /// 500 chats listed, then 20 opened (each a tap the list runs to its end).
    @MainActor func testMemory500Listed20Opened() throws {
        let app = launch("agentchats:s500")
        XCTAssertTrue(app.descendants(matching: .any)["agentChats.row.chat-0"].waitForExistence(timeout: 20))
        let list = app.collectionViews["agentChats.list"]
        let last = app.descendants(matching: .any)["agentChats.row.chat-499"]
        for _ in 0..<120 where !last.exists { list.swipeUp(velocity: .fast) }
        for _ in 0..<120 where !app.descendants(matching: .any)["agentChats.row.chat-0"].isHittable { list.swipeDown(velocity: .fast) }
        let options = XCTMeasureOptions()
        options.iterationCount = 1
        measure(metrics: [XCTMemoryMetric(application: app)], options: options) {
            for n in 0..<20 {
                let row = app.descendants(matching: .any)["agentChats.row.chat-\(n)"]
                if !row.isHittable { list.swipeUp(velocity: .slow) }
                if row.exists { row.tap() }
            }
        }
    }
}
