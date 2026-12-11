import Vision
import XCTest

/// Workspaces at every Dynamic Type size, Large up to the largest accessibility size (AX5), in light
/// and dark (T40, found in T34's screenshots, 2026-12-05):
/// - the status pill over the list ("Offline · Retry", "Reconnecting…") covered the "Needs You"
///   title and the first row at AX5: it floated over a list that runs under the bars. It now takes
///   its own room: its frame meets neither the title's nor the first row's, at every size;
/// - on an iPhone 16e at AX5 the names broke inside words ("cmu / x", "ghost- / ty", and
///   "cmux.- / com" on a 17 Pro Max). Every word of every name on screen at an accessibility size is
///   read whole on one line of the row (Vision reads the row's pixels: the rendered line breaks).
///
/// Each look attaches a frame per size (`large-type-<size>-<banner>-<look>`) and its numbers
/// (`…-measure`, also printed as a `LARGE-TYPE` line). Run it on both phones:
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=WorkspacesLargeTypeUITests --arg device=iPhone,16e --arg video
final class WorkspacesLargeTypeUITests: XCTestCase {
    /// Large (the default) up to AX5, by `UIPreferredContentSizeCategoryName`.
    static let sizes: [(name: String, category: String)] = [
        ("L", "UICTContentSizeCategoryL"),
        ("XL", "UICTContentSizeCategoryXL"),
        ("XXL", "UICTContentSizeCategoryXXL"),
        ("XXXL", "UICTContentSizeCategoryXXXL"),
        ("AX1", "UICTContentSizeCategoryAccessibilityM"),
        ("AX2", "UICTContentSizeCategoryAccessibilityL"),
        ("AX3", "UICTContentSizeCategoryAccessibilityXL"),
        ("AX4", "UICTContentSizeCategoryAccessibilityXXL"),
        ("AX5", "UICTContentSizeCategoryAccessibilityXXXL"),
    ]

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    /// The pill takes its own room at every size; names wrap only between words at accessibility sizes.
    @MainActor func testEverySizeLight() { everySize("light") }
    @MainActor func testEverySizeDark() { everySize("dark") }

    /// AX5 with the other banners and with none: "Reconnecting…" (a spinner, no button) and the list alone.
    @MainActor func testLargestOtherBannersLight() { largestOtherBanners("light") }
    @MainActor func testLargestOtherBannersDark() { largestOtherBanners("dark") }

    /// Home at AX5, for the review's frames (its rows already stack at accessibility sizes).
    @MainActor func testHomeAtLargestLight() { home("light") }
    @MainActor func testHomeAtLargestDark() { home("dark") }

    // MARK: Cases

    @MainActor
    private func everySize(_ look: String) {
        for size in Self.sizes {
            let name = "large-type-\(size.name)-macoffline-\(look)"
            let app = launch(look, size.category, banner: "mac-offline")
            if ready(app, name, banner: true) {
                checkPill(app, name)
                if size.name.hasPrefix("AX") { checkNames(app, name) }
            }
            app.terminate()
        }
    }

    @MainActor
    private func largestOtherBanners(_ look: String) {
        let ax5 = Self.sizes.last!.category
        for banner in ["reconnecting", nil] as [String?] {
            let name = "large-type-AX5-\(banner ?? "none")-\(look)"
            let app = launch(look, ax5, banner: banner)
            if ready(app, name, banner: banner != nil) {
                if banner != nil { checkPill(app, name) } else { attach(app.screenshot(), name) }
                checkNames(app, name)
            }
            app.terminate()
        }
    }

    @MainActor
    private func home(_ look: String) {
        let name = "large-type-AX5-home-\(look)"
        let app = launch(look, Self.sizes.last!.category, banner: nil, tab: "home")
        defer { app.terminate() }
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "\(name): no tab bar\n\(app.debugDescription)")
        settle(2.5)
        attach(app.screenshot(), name)
    }

    // MARK: Checks

    /// The banner's frame meets neither the "Needs You" title's nor the first row's.
    @MainActor
    private func checkPill(_ app: XCUIApplication, _ name: String) {
        let pill = app.descendants(matching: .any).matching(identifier: "connection.banner").firstMatch
        guard pill.exists else {
            attach(app.screenshot(), "\(name)-no-pill")
            XCTFail("\(name): no banner\n\(app.debugDescription)")
            return
        }
        let shot = app.screenshot()
        attach(shot, name)
        let banner = pill.frame
        let header = title(app, "Needs You")
        let first = firstRow(app)
        note(name, "pill=\(f(banner.minY))-\(f(banner.maxY)) x=\(f(banner.minX))-\(f(banner.maxX)) "
             + "header=\(header.map { "\(f($0.minY))-\(f($0.maxY)) x=\(f($0.minX))-\(f($0.maxX))" } ?? "-") "
             + "first=\(first.map { "\(f($0.minY))-\(f($0.maxY))" } ?? "-")")
        if let header {
            XCTAssertFalse(banner.intersects(header),
                           "\(name): the pill \(banner) covers the \"Needs You\" title \(header)")
        } else {
            XCTFail("\(name): no \"Needs You\" title on screen\n\(app.debugDescription)")
        }
        if let first {
            XCTAssertFalse(banner.intersects(first), "\(name): the pill \(banner) covers the first row \(first)")
        }
    }

    /// Every word of every name on screen is read whole on one line of its row; then once more a
    /// screen further down.
    @MainActor
    private func checkNames(_ app: XCUIApplication, _ name: String) {
        var checked: [String] = []
        for pass in 0..<2 {
            if pass == 1 {
                app.swipeUp(velocity: .slow)
                settle(1.5)
            }
            let shot = app.screenshot()
            // Rows clear of the bar and of the pill, which a scrolled list runs under.
            let bar = app.navigationBars.firstMatch.exists ? app.navigationBars.firstMatch.frame.maxY : 0
            let pill = app.descendants(matching: .any).matching(identifier: "connection.banner").firstMatch
            let top = max(bar, pill.exists ? pill.frame.maxY : 0)
            let bottom = app.tabBars.firstMatch.exists ? app.tabBars.firstMatch.frame.minY : app.frame.maxY
            let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.row."))
                .allElementsBoundByIndex
                .filter { $0.exists && $0.frame.minY >= top && $0.frame.maxY <= bottom && $0.frame.height > 0 }
            for row in rows {
                let title = Self.name(fromLabel: row.label)
                guard !title.isEmpty, !checked.contains(title) else { continue }
                checked.append(title)
                guard let crop = try? Self.crop(shot.image, to: row.frame), let lines = try? Self.text(in: crop) else {
                    XCTFail("\(name): couldn't read the row \"\(title)\"")
                    continue
                }
                // A word is whole when one line, in any of its readings, holds it: a word split across
                // two lines is in no line's reading.
                let read = lines.flatMap { $0 }
                let broken = Self.wrapWords(title).filter { word in !read.contains { Self.reads(word, in: $0) } }
                attachImage(crop, "\(name)-row-\(title.replacingOccurrences(of: ".", with: "_"))")
                if !broken.isEmpty {
                    XCTFail("\(name): \"\(title)\" is split inside \(broken); its row reads \(lines.compactMap(\.first))")
                }
            }
        }
        note("\(name)-names", "checked \(checked)")
        XCTAssertFalse(checked.isEmpty, "\(name): no workspace row on screen\n\(app.debugDescription)")
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ look: String, _ category: String, banner: String?, tab: String = "workspaces") -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", tab,
                                "-cmuxMobile.settings.appearance", look,
                                "-AppleInterfaceStyle", look == "dark" ? "Dark" : "Light",
                                "-UIPreferredContentSizeCategoryName", category]
        if let banner { app.launchArguments += ["-cmux-mobile-banner-demo", banner] }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    /// The rows are in, the banner (if any) is up, and its entrance and the list's move are over.
    @MainActor
    private func ready(_ app: XCUIApplication, _ name: String, banner: Bool) -> Bool {
        guard app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30) else {
            attach(app.screenshot(), "\(name)-no-rows")
            XCTFail("\(name): the mock rows never showed\n\(app.debugDescription)")
            return false
        }
        if banner, !app.descendants(matching: .any).matching(identifier: "connection.banner").firstMatch
            .waitForExistence(timeout: 15) {
            attach(app.screenshot(), "\(name)-no-pill")
            XCTFail("\(name): no banner\n\(app.debugDescription)")
            return false
        }
        settle(1.5)
        return true
    }

    /// A section title's frame (the innermost element that says it).
    @MainActor
    private func title(_ app: XCUIApplication, _ text: String) -> CGRect? {
        let frames = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", text))
            .allElementsBoundByIndex.filter(\.exists).map(\.frame).filter { !$0.isEmpty }
        return frames.first { frame in !frames.contains { $0 != frame && frame.contains($0) } }
    }

    /// The topmost workspace row's frame.
    @MainActor
    private func firstRow(_ app: XCUIApplication) -> CGRect? {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "workspace.row."))
            .allElementsBoundByIndex.filter(\.exists).map(\.frame).filter { !$0.isEmpty }
            .min { $0.minY < $1.minY }
    }

    /// A row's name: its spoken label up to the first ", " ("cmux, Claude is waiting, …").
    static func name(fromLabel label: String) -> String {
        label.components(separatedBy: ", ").first ?? ""
    }

    /// Where a name may wrap: at spaces, and after a hyphen a letter follows (the app's
    /// `WorkspaceRow.wrapWords`). Each piece must be read whole.
    static func wrapWords(_ title: String) -> [String] {
        var words: [String] = []
        for word in title.split(whereSeparator: \.isWhitespace) {
            let characters = Array(word)
            var piece = ""
            for (index, character) in characters.enumerated() {
                piece.append(character)
                if character == "-", piece.count > 1, index + 1 < characters.count, characters[index + 1].isLetter {
                    words.append(piece)
                    piece = ""
                }
            }
            if !piece.isEmpty { words.append(piece) }
        }
        return words
    }

    private static func crop(_ image: UIImage, to rect: CGRect) throws -> UIImage {
        let cg = try XCTUnwrap(image.cgImage)
        let scale = CGFloat(cg.width) / image.size.width
        let pixels = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
            .integral.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return UIImage(cgImage: try XCTUnwrap(cg.cropping(to: pixels)), scale: image.scale, orientation: .up)
    }

    /// Vision reads SF's semibold "cmux" as the Cyrillic "стих" (iOS 27.2, with English asked for):
    /// lowercased, each Cyrillic letter it takes for a Latin one reads as that letter. A split stays a
    /// split: "cmu" and "x" are still two lines.
    static let lookalikes: [Character: Character] = [
        "а": "a", "с": "c", "е": "e", "и": "u", "к": "k", "м": "m", "о": "o", "п": "n", "р": "p", "т": "m",
        "у": "y", "х": "x",
    ]

    static func latin(_ text: String) -> String {
        String(text.lowercased().map { lookalikes[$0] ?? $0 })
    }

    /// `word` read whole in `line`: exactly (spaces aside), or with one letter read as another in a
    /// word of 4 or more (Vision read "cmux.com" whole as "cmix.com", 2026-12-06). A split word stays
    /// a split: where its missing letters would be, its line reads a space, a digit or its end
    /// ("cmu 1m", "ghost- 25m"), never a letter.
    static func reads(_ word: String, in line: String) -> Bool {
        let word = Array(latin(word)), line = Array(latin(line))
        if String(line.filter { $0 != " " }).contains(String(word)) { return true }
        guard word.count >= 4, line.count >= word.count else { return false }
        return (0...(line.count - word.count)).contains { start in
            var misses = 0
            for (offset, letter) in word.enumerated() where line[start + offset] != letter {
                guard line[start + offset].isLetter, letter.isLetter else { return false }
                misses += 1
            }
            return misses <= 1
        }
    }

    /// Text in an image, one string per line Vision reads, with its other readings of that line.
    private static func text(in image: UIImage) throws -> [[String]] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.automaticallyDetectsLanguage = false
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: try XCTUnwrap(image.cgImage)).perform([request])
        return (request.results ?? []).map { $0.topCandidates(3).map(\.string) }.filter { !$0.isEmpty }
    }

    private func settle(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    private func f(_ value: CGFloat) -> String { String(format: "%.1f", value) }

    @MainActor
    private func attach(_ shot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func attachImage(_ image: UIImage, _ name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func note(_ name: String, _ line: String) {
        print("LARGE-TYPE \(name) \(line)")
        let attachment = XCTAttachment(string: line)
        attachment.name = "\(name)-measure"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
